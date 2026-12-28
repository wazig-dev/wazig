//! Links C programs with wazig's own WebAssembly linker and with `wasm-ld`, which must agree.

const std = @import("std");

const Linker = enum { wazig, lld };

const mismatch = "function signature mismatch: ";
const invoke_warning = "warning: using `--invoke`";

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link the programs without running them");
    const run_step = b.step("run", "Run the programs of both WebAssembly linkers");
    // Only link by default, because running needs Wasmtime.
    b.default_step = link_step;
    run_step.dependOn(link_step);

    const test_context: Context = .{
        .b = b,
        .optimize = optimize,
        .link_step = link_step,
        .run_step = run_step,
    };
    for (std.enums.values(Linker)) |linker| test_context.addTests(linker);
}

const Context = struct {
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,

    fn addTests(c: Context, linker: Linker) void {
        // CMake and Autoconf declare functions like this to find out whether they exist.
        const wrong_type = c.link(linker, &.{"wrong_type.c"});
        wrong_type.command.expectStdErrMatch(mismatch ++ "read");
        wrong_type.command.expectExitCode(0);
        c.run(wrong_type).expectStdOutEqual("not called\n");
        const trap = c.run(wrong_type);
        trap.addArg("call");
        trap.expectStdErrMatch("signature_mismatch:read");
        trap.expectExitCode(134);

        const only_address = c.link(linker, &.{"wrong_type_address.c"});
        only_address.command.expectStdErrEqual("");
        c.run(only_address).expectStdOutEqual("ok\n");

        // Nobody knows which type the import must have.
        const undefined_function = c.link(linker, &.{ "undefined_int.c", "undefined_void.c" });
        undefined_function.command.addArg("-Wl,--import-symbols");
        undefined_function.command.expectStdErrMatch(mismatch ++ "undefined_function");
        undefined_function.command.expectExitCode(1);

        if (linker == .wazig) {
            const constructor = c.link(linker, &.{ "weak_constructor.c", "constructor_with_argument.c" });
            constructor.command.expectStdErrMatch("constructor function 'initialize' has non-empty parameter list");
            constructor.command.expectExitCode(1);
        }

        const fatal = c.link(linker, &.{"wrong_type.c"});
        fatal.command.addArg("-Wl,--fatal-warnings");
        fatal.command.expectStdErrMatch(mismatch ++ "read");
        fatal.command.expectExitCode(1);

        for ([_][]const []const u8{ &.{ "global.c", "global_user.c" }, &.{ "global_user.c", "global.c" } }) |sources| {
            c.run(c.link(linker, sources)).expectStdOutEqual("global 7\n");
        }
        const externref_table = c.link(linker, &.{"externref_table.c"});
        externref_table.command.addArg("-mreference-types");
        c.run(externref_table).expectStdOutEqual("table 3\n");

        const externref_global = c.link(linker, &.{ "externref_global.c", "externref_global.s" });
        externref_global.command.addArg("-mreference-types");
        c.run(externref_global).expectStdOutEqual("null 1\n");

        // The object uses table numbers, so the imported table can be the first one.
        const two_tables = c.link(linker, &.{"two_tables.s"});
        two_tables.command.addArgs(&.{ "-mreference-types", "-nostdlib", "-Wl,--import-symbols,--no-entry,--export=call" });
        const other_table = c.b.addWriteFiles().add("other_table.wat", "(module (table (export \"other_table\") 1 funcref))");
        const call = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "call" });
        call.addPrefixedFileArg("--preload=env=", other_table);
        call.addFileArg(two_tables.output);
        call.expectStdErrMatch(invoke_warning);
        call.expectStdOutEqual("7\n");
        c.run_step.dependOn(&call.step);

        const wasm64 = c.b.addSystemCommand(&.{ c.b.graph.zig_exe, "cc", "-target", "wasm64-freestanding", "-c" });
        wasm64.addFileArg(c.b.path("global.c"));
        const wrong_architecture = c.link(linker, &.{"global_user.c"});
        wrong_architecture.command.addFileArg(wasm64.addPrefixedOutputFileArg("-o", "global.o"));
        wrong_architecture.command.expectStdErrMatch(switch (linker) {
            .wazig => "a file for wasm64 cannot be linked for wasm32",
            .lld => "must specify -mwasm64 to process wasm64 object files",
        });
        wrong_architecture.command.expectExitCode(1);

        // Only one of the files uses a feature that the target does not have.
        const simd = c.link(linker, &.{"simd_user.c"});
        const object = c.b.addSystemCommand(&.{
            c.b.graph.zig_exe, "cc", "-target", "wasm32-wasi", "-msimd128", "-O2", "-c",
        });
        object.addFileArg(c.b.path("simd.c"));
        simd.command.addFileArg(object.addPrefixedOutputFileArg("-o", "simd.o"));
        c.run(simd).expectStdOutEqual("simd 10\n");

        // The linker defines `__start_items` and `__stop_items`.
        c.run(c.link(linker, &.{ "section_bounds.c", "section_items.c" })).expectStdOutEqual("items 1234\n");
        c.run(c.link(linker, &.{ "relative_address.c", "relative_address.s" })).expectStdOutEqual("relative 9\n");

        // Nothing calls `__wasm_call_ctors` in a library, so each export has to do it.
        const library = c.link(linker, &.{ "constructors.cpp", "destructors.c" });
        library.command.addArgs(&.{ "-target", "wasm32-freestanding", "-Wl,--no-entry" });
        c.invoke(library.output, &.{ "add", "1", "2" }, invoke_warning).expectStdOutEqual("45\n");
        c.invoke(library.output, &.{"trap_in_destructor"}, "!__wasm_call_dtors").expectExitCode(134);
        const only_constructors = c.link(linker, &.{"trap_in_constructor.c"});
        only_constructors.command.addArgs(&.{ "-target", "wasm32-freestanding", "-Wl,--entry=__wasm_call_ctors" });
        c.invoke(only_constructors.output, &.{"__wasm_call_ctors"}, "!the_constructor").expectExitCode(134);

        if (linker == .wazig) {
            const command = c.b.addSystemCommand(&.{
                c.b.graph.zig_exe, "build-exe", "-target",   "wasm32-freestanding", "-fno-entry",
                "-rdynamic",       "-fno-lld",  "-fno-llvm",
            });
            command.addFileArg(c.b.path("section_bounds.zig"));
            command.addFileArg(c.b.path("section_items.c"));
            const program = command.addPrefixedOutputFileArg("-femit-bin=", "section_bounds.wasm");
            c.link_step.dependOn(&command.step);
            c.invoke(program, &.{"sum"}, invoke_warning).expectStdOutEqual("12\n");
            c.invoke(program, &.{"sumOfZigSection"}, invoke_warning).expectStdOutEqual("300\n");
        }

        if (linker == .wazig) for ([_][]const u8{ "-fllvm", "-fno-llvm" }) |backend| {
            const command = c.b.addSystemCommand(&.{
                c.b.graph.zig_exe, "build-exe", "-target", "wasm32-wasi", "-lc", "-fno-lld", backend,
            });
            command.addFileArg(c.b.path("wrong_type.zig"));
            command.addFileArg(c.b.path("wrong_type_zig.c"));
            command.expectStdErrMatch(mismatch ++ "defined_in_c");
            command.expectStdErrMatch(mismatch ++ "defined_in_zig");
            command.expectExitCode(0);
            const program = command.addPrefixedOutputFileArg("-femit-bin=", "wrong_type.wasm");
            c.link_step.dependOn(&command.step);
            c.run(.{ .command = command, .output = program }).expectStdOutEqual("");
        };
    }

    const Program = struct {
        command: *std.Build.Step.Run,
        output: std.Build.LazyPath,
    };

    fn link(c: Context, linker: Linker, sources: []const []const u8) Program {
        const command = c.b.addSystemCommand(&.{
            c.b.graph.zig_exe,
            "cc",
            "-target",
            "wasm32-wasi",
            c.b.fmt("-fuse-ld={t}", .{linker}),
            switch (c.optimize) {
                .debug => "-O0",
                .safe, .fast => "-O2",
                .small => "-Os",
            },
        });
        if (c.optimize == .small) command.addArg("-g"); // Without this, functions have no names.
        command.setName(c.b.fmt("link {s} with {t}", .{ sources[0], linker }));
        for (sources) |source| command.addFileArg(c.b.path(source));
        const output = command.addPrefixedOutputFileArg("-o", "program.wasm");
        c.link_step.dependOn(&command.step);
        return .{ .command = command, .output = output };
    }

    fn invoke(
        c: Context,
        program: std.Build.LazyPath,
        function_and_args: []const []const u8,
        expected_stderr: []const u8,
    ) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", function_and_args[0] });
        command.addFileArg(program);
        command.addArgs(function_and_args[1..]);
        command.expectStdErrMatch(expected_stderr);
        c.run_step.dependOn(&command.step);
        return command;
    }

    fn run(c: Context, program: Program) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{ "wasmtime", "run" });
        command.setName(c.b.fmt("run: {s}", .{program.command.step.name}));
        command.addFileArg(program.output);
        c.run_step.dependOn(&command.step);
        return command;
    }
};
