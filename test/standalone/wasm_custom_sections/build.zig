//! Links objects that have custom sections, with wazig's own WebAssembly linker and with `wasm-ld`.

const std = @import("std");

const Linker = enum {
    own,
    lld,

    fn flag(linker: Linker) []const u8 {
        return switch (linker) {
            .own => "-fno-lld",
            .lld => "-flld",
        };
    }
};

fn outputFile(command: *std.Build.Step.Run) std.Build.LazyPath {
    return command.addPrefixedOutputFileArg("-femit-bin=", "module.wasm");
}

const Context = struct {
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    check_exe: *std.Build.Step.Compile,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,

    fn zig(c: Context, subcommand: []const u8, target: []const u8) *std.Build.Step.Run {
        const b = c.b;
        return b.addSystemCommand(&.{
            b.graph.zig_exe, subcommand, "-target", target, b.fmt("-O{t}", .{c.optimize}),
        });
    }

    /// Without libc, so that all sections come from this folder.
    fn link(c: Context, linker: Linker) *std.Build.Step.Run {
        const command = c.zig("build-exe", "wasm32-freestanding");
        command.addArgs(&.{ "-fno-entry", linker.flag() });
        return command;
    }

    fn compile(c: Context, source: []const u8) std.Build.LazyPath {
        const command = c.zig("build-obj", "wasm32-freestanding");
        command.addArg("-fno-strip");
        command.addFileArg(c.b.path(source));
        return command.addPrefixedOutputFileArg("-femit-bin=", c.b.fmt("{s}.o", .{source}));
    }

    /// Joins objects to one.
    fn join(c: Context, options: []const []const u8) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{ c.b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-r" });
        command.addArg(switch (c.optimize) {
            .debug => "-O0",
            .safe, .fast => "-O2",
            .small => "-Os",
        });
        command.addArg("-g"); // With -Os, `zig cc` removes debug information otherwise.
        command.addArgs(options);
        return command;
    }

    /// Adds the output file to the command, which must be complete apart from that. See `check.zig`
    /// for the arguments.
    fn check(c: Context, command: *std.Build.Step.Run, args: []const []const u8) void {
        c.checkFile(outputFile(command), args);
    }

    fn checkFile(c: Context, module: std.Build.LazyPath, args: []const []const u8) void {
        const run = c.b.addRunArtifact(c.check_exe);
        run.addFileArg(module);
        run.addArgs(args);
        run.expectExitCode(0);
        c.link_step.dependOn(&run.step);
    }

    /// Runs a program with trap.c, and compares the places in the stack trace.
    fn checkTrace(c: Context, module: std.Build.LazyPath) void {
        const trap = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
        trap.addFileArg(module);
        trap.addArg("0");
        trap.setEnvironmentVariable("WASMTIME_BACKTRACE_DETAILS", "1");
        for ([_][]const u8{ "trap.c:7:", "trap.c:12:", "trap.c:16:" }) |line| trap.expectStdErrMatch(line);
        trap.expectExitCode(if (c.b.graph.host.result.os.tag == .windows) 3 else 134);
        c.run_step.dependOn(&trap.step);
    }
};

pub fn build(b: *std.Build) void {
    const c: Context = .{
        .b = b,
        .optimize = b.standardOptimizeOption(.{}),
        .check_exe = b.addExecutable(.{
            .name = "check",
            .root_module = b.createModule(.{ .root_source_file = b.path("check.zig"), .target = b.graph.host }),
        }),
        .link_step = b.step("link", "Check the programs without running them"),
        .run_step = b.step("run", "Check and run the programs"),
    };
    c.run_step.dependOn(c.link_step);
    b.default_step = c.link_step; // Running needs Wasmtime.

    const archive_command = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
    const archive = archive_command.addOutputFileArg("liblibrary.a");
    for ([_][]const u8{ "needed.c", "only_metadata.c", "unneeded.c" }) |source| {
        archive_command.addFileArg(c.compile(source));
    }

    for (std.enums.values(Linker)) |linker| {
        for ([_][]const u8{ "-fstrip", "-fno-strip" }) |strip| {
            const sections = c.link(linker);
            sections.addArg(strip);
            sections.addFileArg(c.compile("main.c"));
            sections.addFileArg(c.compile("same_group.c"));
            sections.addFileArg(archive);
            c.check(sections, &.{
                "section=joined:main;same_group;needed;only_metadata;",
                "section=group:main;",
                "no-section=group_of_data",
                "section=__llvm_covfun:main;...same_group;",
                "no-section=unneeded",
            });

            // The group of the program counts, although the members of the library come before it.
            const library_first = c.link(linker);
            library_first.addArg(strip);
            library_first.addFileArg(archive);
            library_first.addFileArg(c.compile("main.c"));
            c.check(library_first, &.{ "section=joined:needed;only_metadata;main;", "section=group:main;" });

            const references = c.link(linker);
            references.addArg(strip);
            references.addFileArg(b.path("before_references.c"));
            references.addFileArg(b.path("references.c"));
            // With `-fstrip`, `wasm-ld` makes code shorter, but writes the offsets from before that.
            if (linker == .own or std.mem.eql(u8, strip, "-fno-strip")) c.check(references, &.{"references"});

            // Counted from the start of the thread-local data of a thread.
            const thread_local = c.link(linker);
            thread_local.addArgs(&.{ strip, "-mcpu=lime1+atomics+bulk_memory", "--shared-memory", "--max-memory=67108864" });
            thread_local.addFileArg(b.path("thread_local.c"));
            c.check(thread_local, &.{"section=thread_local:\x04..."});

            for ([_]struct { []const u8, []const u8 }{
                .{ "fast", "build-id=16:5" },
                .{ "uuid", "build-id=16:4" },
                .{ "sha1", "build-id=20:" },
                .{ "0x0123456789ab42", "build-id=7:4" },
            }) |build_id| {
                const command = c.link(linker);
                command.addArg(strip);
                command.addArg(b.fmt("--build-id={s}", .{build_id[0]}));
                command.addFileArg(b.path("needed.c"));
                c.check(command, &.{build_id[1]});
            }
        }

        // The target has a feature that the object does not use.
        const metadata = c.link(linker);
        metadata.addArgs(&.{ "-fno-strip", "-mcpu=lime1+simd128" });
        metadata.addFileArg(c.compile("needed.c"));
        c.check(metadata, &.{
            "producer=language:C11", "producer=processed-by:clang", "no-producer=language:Zig",
            "feature=multivalue",    "no-feature=simd128",
        });

        // The world of a component, as in the objects of wit-bindgen.
        const component = c.zig("build-exe", "wasm32-wasip2");
        component.addArgs(&.{ linker.flag(), "-fstrip", "-lc", "-mexec-model=reactor" });
        component.addFileArg(b.path("component.c"));
        component.addFileArg(b.path("component_type.s"));
        const invoke = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "add(3, 4)" });
        invoke.addFileArg(outputFile(component));
        invoke.expectStdOutEqual("304\n");
        c.run_step.dependOn(&invoke.step);
    }

    // The optimizer of the self-hosted backend removes functions, and moves the others.
    const mixed = c.link(.own);
    mixed.addArgs(&.{ "-fno-llvm", "-fno-strip" });
    mixed.addFileArg(b.path("mixed.zig"));
    mixed.addFileArg(b.path("before_references.c"));
    mixed.addFileArg(b.path("references.c"));
    c.check(mixed, &.{ "references", "producer=language:Zig" });

    addDebugInfoTests(c);
    addRelocatableTests(c, archive);
}

fn addDebugInfoTests(c: Context) void {
    const b = c.b;
    for (std.enums.values(Linker)) |linker| {
        // The first one has another definition of a function, and its debug information does not match
        // the one in the output. `wasm-ld` does not see that.
        const objects: []const []const u8 = switch (linker) {
            .own => &.{ "weak_pick.c", "trap.c" },
            .lld => &.{"trap.c"},
        };
        const command = c.link(linker);
        command.addArg("-fno-strip");
        for (objects) |source| command.addFileArg(c.compile(source));
        const module = outputFile(command);
        c.checkFile(module, &.{switch (linker) {
            .own => "debug-references=3",
            .lld => "debug-references=1",
        }});
        c.checkTrace(module);

        const lto = c.link(linker);
        lto.addArgs(&.{ "-fno-strip", "-flto" });
        lto.addFileArg(b.path("trap.c"));
        lto.addFileArg(b.path("needed.c"));
        const lto_module = outputFile(lto);
        c.checkFile(lto_module, &.{ "debug-references=1", "section=joined:needed;" });
        c.checkTrace(lto_module);

        const stripped = c.link(linker);
        stripped.addArg("-fstrip");
        stripped.addFileArg(c.compile("trap.c"));
        c.check(stripped, &.{ "no-section=.debug_info", "no-section=.debug_line" });
    }

    // The optimizer moves code, so the debug information of the C code would be wrong.
    const mixed = c.link(.own);
    mixed.addArgs(&.{ "-fno-llvm", "-fno-strip" });
    mixed.addFileArg(b.path("mixed.zig"));
    mixed.addFileArg(c.compile("trap.c"));
    c.check(mixed, &.{ "no-section=.debug_info", "no-section=.debug_line" });
}

/// `zig cc -r` joins objects to one, which either linker can link later.
fn addRelocatableTests(c: Context, archive: std.Build.LazyPath) void {
    const b = c.b;
    for ([_]struct { Linker, []const []const u8 }{
        .{ .own, &.{} },
        .{ .own, &.{"-fuse-ld=wazig"} },
        .{ .lld, &.{"-fuse-ld=lld"} },
    }) |how| {
        const joined_by, const options = how;
        const sections = c.join(options);
        sections.addFileArg(c.compile("main.c"));
        sections.addFileArg(c.compile("same_group.c"));
        sections.addFileArg(archive);
        const references = c.join(options);
        references.addFileArg(c.compile("before_references.c"));
        references.addFileArg(c.compile("references.c"));
        const both = c.join(options);
        both.addFileArg(sections.addPrefixedOutputFileArg("-o", "sections.o"));
        both.addFileArg(references.addPrefixedOutputFileArg("-o", "references.o"));
        const both_object = both.addPrefixedOutputFileArg("-o", "both.o");

        const trap = c.join(options);
        // See `addDebugInfoTests`.
        trap.addFileArg(c.compile(if (joined_by == .own) "weak_pick.c" else "needed.c"));
        trap.addFileArg(c.compile("trap.c"));
        const trap_object = trap.addPrefixedOutputFileArg("-o", "trap.o");

        for (std.enums.values(Linker)) |linker| {
            const link_both = c.link(linker);
            link_both.addArg("-fno-strip");
            link_both.addFileArg(both_object);
            c.check(link_both, &.{
                "section=joined:main;same_group;needed;only_metadata;",
                "section=group:main;",
                "section=__llvm_covfun:main;...same_group;",
                "no-section=group_of_data",
                "no-section=unneeded",
                "references",
            });

            const link_trap = c.link(linker);
            link_trap.addArg("-fno-strip");
            link_trap.addFileArg(trap_object);
            const module = outputFile(link_trap);
            c.checkFile(module, &.{if (joined_by == .own) "debug-references=3" else "debug-references=1"});
            c.checkTrace(module);
        }
    }

    // LLVM compiles bitcode to one object, and removes what is not needed later.
    for ([_][]const []const u8{ &.{"-flto"}, &.{ "-flto", "-fuse-ld=lld" } }) |options| {
        const bitcode = c.join(options);
        for ([_][]const u8{ "needed.c", "trap.c" }) |source| {
            const compile = c.zig("build-obj", "wasm32-freestanding");
            compile.addArgs(&.{ "-fno-strip", "-flto" });
            compile.addFileArg(b.path(source));
            bitcode.addFileArg(compile.addPrefixedOutputFileArg("-femit-bin=", b.fmt("{s}.bc", .{source})));
        }
        const object = bitcode.addPrefixedOutputFileArg("-o", "bitcode.o");
        for (std.enums.values(Linker)) |linker| {
            const link = c.link(linker);
            link.addArg("-fno-strip");
            link.addFileArg(object);
            const module = outputFile(link);
            c.checkFile(module, &.{ "debug-references=1", "section=joined:needed;" });
            c.checkTrace(module);
        }
    }

    // `-c` with several files and one output joins them too.
    const compile_several = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-O2", "-c" });
    compile_several.addFileArg(b.path("before_references.c"));
    compile_several.addFileArg(b.path("references.c"));
    const link_several = c.link(.lld);
    link_several.addArg("-fno-strip");
    link_several.addFileArg(compile_several.addPrefixedOutputFileArg("-o", "several.o"));
    c.check(link_several, &.{"references"});

    // Zig and C code in one object.
    const mixed = c.zig("build-obj", "wasm32-freestanding");
    mixed.addArgs(&.{ "-fno-strip", "-fllvm" });
    mixed.addFileArg(b.path("mixed.zig"));
    mixed.addFileArg(b.path("before_references.c"));
    mixed.addFileArg(b.path("references.c"));
    const mixed_object = mixed.addPrefixedOutputFileArg("-femit-bin=", "mixed.o");
    for (std.enums.values(Linker)) |linker| {
        const link = c.link(linker);
        link.addArgs(&.{ "-fno-strip", "--export=go" });
        link.addFileArg(mixed_object);
        c.check(link, &.{ "references", "export=go", "producer=language:Zig" });
    }
}
