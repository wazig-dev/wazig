//! Links with wazig's own WebAssembly linker and with `wasm-ld`, which must agree.

const std = @import("std");
const archives = @import("archives.zig");
const zig_symbols = @import("zig_symbols.zig");

pub const Linker = enum {
    own,
    lld,

    pub fn flag(linker: Linker) []const u8 {
        return switch (linker) {
            .own => "-fno-lld",
            .lld => "-flld",
        };
    }
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const run_step = b.step("run", "Run the programs of both WebAssembly linkers");

    for (std.enums.values(Linker)) |linker| {
        const sources = link(b, optimize, linker, "sources");
        for ([_][]const u8{ "first.c", "second.c", "third.c", "init.c" }) |source| sources.addFileArg(b.path(source));
        expectOutput(b, run_step, sources, "constructors 123, weak function 1\n");

        const objects = link(b, optimize, linker, "objects");
        objects.addFileArg(compile(b, optimize, "main.c"));
        objects.addFileArg(compile(b, optimize, "constructor.c"));
        expectOutput(b, run_step, objects, "constructors 4\n");

        const hook = link(b, optimize, linker, "a weak function that Zig code defines");
        hook.addArg(switch (linker) {
            .own => "-fno-llvm",
            .lld => "-fllvm",
        });
        hook.addFileArg(b.path("hook.zig"));
        hook.addFileArg(b.path("hook.c"));
        expectOutput(b, run_step, hook, "hook called 1 times\n");

        const ar = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        const archive = ar.addOutputFileArg("libconstructor.a");
        ar.addFileArg(compile(b, optimize, "constructor.c"));
        const whole_archive = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasi" });
        whole_archive.addArg(switch (linker) {
            .own => "-fuse-ld=wazig",
            .lld => "-fuse-ld=lld",
        });
        whole_archive.setName(b.fmt("link whole archive with {t}", .{linker}));
        whole_archive.addFileArg(compile(b, optimize, "main.c"));
        whole_archive.addArg("-Wl,--whole-archive");
        whole_archive.addFileArg(archive);
        const program = whole_archive.addPrefixedOutputFileArg("-o", "program.wasm");
        expectProgramOutput(b, run_step, whole_archive, program, "constructors 4\n");
    }

    // A string can be the end of one in another file. LLD does not do that in Debug.
    const strings = link(b, optimize, .own, "equal strings");
    strings.addArgs(&.{ "-cflags", "-DMAIN", "--" });
    strings.addFileArg(b.path("strings.c"));
    strings.addFileArg(compile(b, optimize, "strings.c"));
    expectOutput(b, run_step, strings, "1 1 out\n");

    const groups = [_]std.Build.LazyPath{
        compileGroup(b, "first", 1, &.{}),
        compileGroup(b, "second", 2, &.{}),
    };
    for (std.enums.values(Linker)) |linker| for ([_][]const u8{ "--gc-sections", "--no-gc-sections" }) |option| {
        const command = link(b, optimize, linker, b.fmt("COMDAT groups with {s}", .{option}));
        command.addArg(option);
        command.addFileArg(compile(b, optimize, "group_main.c"));
        for (groups) |group| command.addFileArg(group);
        const program = command.addPrefixedOutputFileArg("-femit-bin=", "program.wasm");
        expectProgramOutput(b, run_step, command, program, "1 1 1, constructors 122\n");

        const check = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
        check.addFileArg(b.path("check_strings.zig"));
        check.addArg("--");
        check.addFileArg(program);
        check.addArg("copy 1");
        // LLD keeps the data of the second copy.
        if (linker == .own or std.mem.eql(u8, option, "--gc-sections")) check.addArg("!copy 2");
        run_step.dependOn(&check.step);
    };

    // The member with the second copy is linked while the first file is read. No member is needed for the
    // symbol of the group, as the first file defines it later. LLD reports a duplicate symbol.
    const nested = link(b, optimize, .own, "COMDAT groups in archives");
    for ([_]std.Build.LazyPath{ compile(b, optimize, "group_unneeded.c"), groups[1] }) |member| {
        const ar = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        nested.addFileArg(ar.addOutputFileArg("library.a"));
        ar.addFileArg(member);
    }
    nested.addFileArg(compileGroup(b, "first", 1, &.{"-DNEEDS=second"}));
    nested.addFileArg(compile(b, optimize, "group_main.c"));
    expectOutput(b, run_step, nested, "1 1 1, constructors 212\n");

    for (std.enums.values(Linker)) |merge_linker| {
        // The group stays one, so the next linker can still drop it.
        const merge_groups = join(b, merge_linker);
        merge_groups.addFileArg(groups[1]);
        merge_groups.addFileArg(compile(b, optimize, "group_main.c"));
        const merged_groups = merge_groups.addPrefixedOutputFileArg("-o", "groups.o");
        for (std.enums.values(Linker)) |linker| {
            const command = link(b, optimize, linker, b.fmt("COMDAT groups joined by {t}", .{merge_linker}));
            command.addFileArg(groups[0]);
            command.addFileArg(merged_groups);
            expectOutput(b, run_step, command, "1 1 1, constructors 122\n");
        }

        // The result is a valid module with the right indexes and addresses, even without its relocations.
        for ([_][]const u8{ "-fno-PIC", "-fPIC" }) |option| {
            const indexes = join(b, merge_linker);
            indexes.addArgs(&.{ option, "-fno-sanitize=undefined" });
            for ([_][]const u8{ "join_first.c", "join_second.c", "indexes.c" }) |source| indexes.addFileArg(b.path(source));
            const joined = indexes.addPrefixedOutputFileArg("-o", "indexes.o");
            const validate = b.addSystemCommand(&.{ "wasmtime", "compile" });
            validate.addFileArg(joined);
            _ = validate.addPrefixedOutputFileArg("-o", "indexes.cwasm");
            validate.setName(b.fmt("validate the object joined by {t} with {s}", .{ merge_linker, option }));
            run_step.dependOn(&validate.step);
            for (std.enums.values(Linker)) |linker| {
                const command = link(b, optimize, linker, b.fmt("indexes joined by {t} with {s}", .{ merge_linker, option }));
                command.addFileArg(joined);
                expectOutput(b, run_step, command, "22\n");
            }
        }

        const merge = zig(b, "build-obj", optimize, merge_linker);
        merge.addFileArg(compile(b, optimize, "main.c"));
        merge.addFileArg(compile(b, optimize, "constructor.c"));
        const merged = merge.addPrefixedOutputFileArg("-femit-bin=", "merged.o");
        for (std.enums.values(Linker)) |linker| {
            const command = link(b, optimize, linker, b.fmt("merged by {t}", .{merge_linker}));
            command.addFileArg(merged);
            expectOutput(b, run_step, command, "constructors 4\n");
        }

        const second = join(b, merge_linker);
        second.addFileArg(compile(b, optimize, "join_empty.c"));
        second.addFileArg(compile(b, optimize, "join_second.c"));
        const both = join(b, merge_linker);
        both.addFileArg(second.addPrefixedOutputFileArg("-o", "second.o"));
        const first = compile(b, optimize, "join_first.c");
        switch (merge_linker) {
            .own => {
                // Nothing but `-u` needs the member of the library.
                const archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
                both.addFileArg(archive.addOutputFileArg("libfirst.a"));
                archive.addFileArg(first);
                both.addArg("-Wl,-u,original");
            },
            .lld => both.addFileArg(first), // It does not support `-u` with `-r`.
        }
        const both_object = both.addPrefixedOutputFileArg("-o", "both.o");
        for (std.enums.values(Linker)) |linker| {
            const command = link(b, optimize, linker, b.fmt("joined by {t}", .{merge_linker}));
            command.addFileArg(both_object);
            command.addFileArg(compile(b, optimize, "join_main.c"));
            expectOutput(b, run_step, command, "2 10 5\n");
        }
    }

    for (std.enums.values(Linker)) |linker| {
        const shared_library = join(b, linker);
        shared_library.addFileArg(compile(b, optimize, "join_first.c"));
        shared_library.addFileArg(b.addWriteFiles().add("library.so", ""));
        _ = shared_library.addPrefixedOutputFileArg("-o", "output.o");
        shared_library.expectStdErrMatch("shared librar");
        shared_library.expectExitCode(1);
        run_step.dependOn(&shared_library.step);
    }

    for (std.enums.values(Linker)) |linker| {
        const host_symbols = b.addSystemCommand(&.{
            b.graph.zig_exe,                                          "cc",
            "-target",                                                "wasm32-freestanding",
            "-g0",                                                    "-mreference-types",
            "-Wl,--no-entry",                                         "-Wl,--export=run",
            if (linker == .own) "-fuse-ld=wazig" else "-fuse-ld=lld",
        });
        host_symbols.addFileArg(b.path("host_symbols.S"));
        const run = b.addSystemCommand(&.{ "wasmtime", "run" });
        run.addPrefixedFileArg("--preload=host=", b.path("host_symbols.wat"));
        run.addArgs(&.{ "--invoke", "run" });
        run.addFileArg(host_symbols.addPrefixedOutputFileArg("-o", "host_symbols.wasm"));
        run.expectStdErrMatch("warning: using `--invoke`");
        run.expectStdOutEqual("42\n");
        run_step.dependOn(&run.step);
    }

    // Without the feature `reference-types`, an object has no relocation for the table that it uses.
    const indirect_call = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-mcpu=mvp", "-c" });
    indirect_call.addFileArg(b.path("indirect_call.c"));
    const indirect_call_object = indirect_call.addPrefixedOutputFileArg("-o", "indirect_call.o");
    for ([_]bool{ false, true }) |has_other_table| {
        const indirect = b.addSystemCommand(&.{
            b.graph.zig_exe,  "cc",                "-target",        "wasm32-freestanding", "-g0",
            "-fuse-ld=wazig", "-mreference-types", "-Wl,--no-entry", "-Wl,--export=call",
        });
        indirect.addFileArg(indirect_call_object);
        if (has_other_table) {
            indirect.addArg("-Wl,--export=run");
            indirect.addFileArg(b.path("host_symbols.S"));
            indirect.expectStdErrMatch("object uses the first table for function pointers, but the output imports other tables");
            indirect.expectExitCode(1);
            _ = indirect.addPrefixedOutputFileArg("-o", "indirect_call.wasm");
            run_step.dependOn(&indirect.step);
        } else {
            const validate = b.addSystemCommand(&.{ "wasmtime", "compile" });
            validate.addFileArg(indirect.addPrefixedOutputFileArg("-o", "indirect_call.wasm"));
            _ = validate.addPrefixedOutputFileArg("-o", "indirect_call.cwasm");
            run_step.dependOn(&validate.step);
        }
    }

    // Imported globals come before the stack pointer.
    const zig_host_symbols = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-exe", "-target",    "wasm32-wasi",    "-mcpu=generic+reference_types",
        "-fno-llvm",     "-fno-lld",  "-fno-entry", "--export=print", "-fstrip",
    });
    zig_host_symbols.addFileArg(b.path("host_symbols.zig"));
    zig_host_symbols.addFileArg(b.path("host_symbols.S"));
    const run_zig = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig.addPrefixedFileArg("--preload=host=", b.path("host_symbols.wat"));
    run_zig.addArgs(&.{ "--invoke", "print" });
    run_zig.addFileArg(zig_host_symbols.addPrefixedOutputFileArg("-femit-bin=", "host_symbols.wasm"));
    run_zig.expectStdErrMatch("42\n");
    run_step.dependOn(&run_zig.step);

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    archives.add(b, optimize, run_step, link_step);
    zig_symbols.add(b, optimize, run_step, link_step);
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }

    // C++ names are readable in errors and in the output.
    for (std.enums.values(Linker)) |linker| {
        const missing = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target", "wasm32-wasi", "-fno-entry", linker.flag(),
        });
        missing.setName(b.fmt("an undefined C++ function with {t}", .{linker}));
        missing.addFileArg(b.path("missing.cpp"));
        missing.expectExitCode(1);
        missing.expectStdErrMatch(": app::missing(char const*, unsigned long)");
        link_step.dependOn(&missing.step);

        const names = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target", "wasm32-wasi", "-fno-entry", "--export=run", linker.flag(),
        });
        names.setName(b.fmt("C++ names with {t}", .{linker}));
        names.addFileArg(b.path("names.cpp"));
        const check = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
        check.addFileArg(b.path("check_strings.zig"));
        check.addArg("--");
        const program = names.addPrefixedOutputFileArg("-femit-bin=", "names.wasm");
        check.addFileArg(program);
        check.addArg("app::length(app::Point const&, unsigned int)");
        link_step.dependOn(&check.step);

        // Wasmtime shows the name of the module.
        const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
        run.addFileArg(program);
        run.expectExitCode(134);
        run.expectStdErrMatch("names.wasm!app::length(app::Point const&, unsigned int)");
        run_step.dependOn(&run.step);
    }

    // The linkers sort data by name, so the names in runtime libraries must be the same in each build. If
    // they depend on the thread that compiles the library, the number of threads makes a difference.
    const compare = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    compare.addFileArg(b.path("compare.zig"));
    compare.addArg("--");
    for ([_][]const u8{ "-j2", "-j8" }) |threads| {
        const library = zig(b, "build-lib", optimize, .lld);
        library.addArgs(&.{ "-fcompiler-rt", "-fstrip", threads, "--global-cache-dir" });
        _ = library.addOutputDirectoryArg("cache");
        library.addFileArg(compile(b, optimize, "constructor.c"));
        compare.addFileArg(library.addPrefixedOutputFileArg("-femit-bin=", "library.a"));
    }
    compare.setName("compare libraries that different threads compiled");
    link_step.dependOn(&compare.step);

    run_step.dependOn(link_step);
    b.default_step = link_step;
}

fn zig(
    b: *std.Build,
    subcommand: []const u8,
    optimize: std.builtin.OptimizeMode,
    linker: Linker,
) *std.Build.Step.Run {
    return b.addSystemCommand(&.{
        b.graph.zig_exe,
        subcommand,
        "-target",
        "wasm32-wasi",
        b.fmt("-O{t}", .{optimize}),
        "-lc",
        linker.flag(),
    });
}

fn link(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    linker: Linker,
    name: []const u8,
) *std.Build.Step.Run {
    const command = zig(b, "build-exe", optimize, linker);
    command.setName(b.fmt("link {s} with {t}", .{ name, linker }));
    return command;
}

/// Joins objects to one.
fn join(b: *std.Build, linker: Linker) *std.Build.Step.Run {
    return b.addSystemCommand(&.{
        b.graph.zig_exe, "cc", "-target", "wasm32-wasi", "-r",
        switch (linker) {
            .own => "-fuse-ld=wazig",
            .lld => "-fuse-ld=lld",
        },
    });
}

fn compile(b: *std.Build, optimize: std.builtin.OptimizeMode, source: []const u8) std.Build.LazyPath {
    const command = zig(b, "build-obj", optimize, .own);
    command.addFileArg(b.path(source));
    return command.addPrefixedOutputFileArg("-femit-bin=", b.fmt("{s}.o", .{source}));
}

fn compileGroup(b: *std.Build, caller: []const u8, value: u8, options: []const []const u8) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasi", "-c" });
    command.addArgs(&.{
        b.fmt("-DCALLER={s}", .{caller}),
        b.fmt("-DVALUE={d}", .{value}),
        b.fmt("-DCOPY=\"copy {d}\"", .{value}),
    });
    command.addArgs(options);
    command.addFileArg(b.path("group.S"));
    return command.addPrefixedOutputFileArg("-o", b.fmt("{s}.o", .{caller}));
}

/// Adds the output file to the command, which must be complete apart from that, and runs the program.
fn expectOutput(
    b: *std.Build,
    run_step: *std.Build.Step,
    command: *std.Build.Step.Run,
    expected: []const u8,
) void {
    const program = command.addPrefixedOutputFileArg("-femit-bin=", "program.wasm");
    expectProgramOutput(b, run_step, command, program, expected);
}

fn expectProgramOutput(
    b: *std.Build,
    run_step: *std.Build.Step,
    command: *std.Build.Step.Run,
    program: std.Build.LazyPath,
    expected: []const u8,
) void {
    const run = b.addSystemCommand(&.{ "wasmtime", "run" });
    run.addFileArg(program);
    run.setName(b.fmt("run: {s}", .{command.step.name}));
    run.expectStdOutEqual(expected);
    run_step.dependOn(&run.step);
}
