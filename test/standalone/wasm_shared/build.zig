//! Shared libraries and position-independent programs for WebAssembly. No runtime of these tests can
//! load them, so text modules do what the dynamic linker does.

const std = @import("std");

const Linker = enum { wazig, lld };

const Code = struct {
    extension: []const u8,
    flags: []const []const u8 = &.{},

    fn isSelfHosted(code: Code) bool {
        for (code.flags) |flag| if (std.mem.eql(u8, flag, "-fno-llvm")) return true;
        return false;
    }
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link the modules without running them");
    const run_step = b.step("run", "Load the modules of both WebAssembly linkers");
    // Only link by default, because running needs Wasmtime.
    b.default_step = link_step;
    run_step.dependOn(link_step);

    const test_context: Context = .{
        .b = b,
        .optimize = optimize,
        .link_step = link_step,
        .run_step = run_step,
    };
    for (std.enums.values(Linker)) |linker| {
        for ([_]Code{
            .{ .extension = "c", .flags = &.{"--export=__wasm_call_ctors"} },
            .{ .extension = "zig", .flags = &.{"-fllvm"} },
            .{ .extension = "zig", .flags = &.{"-fno-llvm"} },
        }) |code| {
            // `wasm-ld` can only link objects of the self-hosted backend.
            if (linker == .lld and code.isSelfHosted()) continue;
            test_context.addCode(linker, code);
        }
        test_context.addDependencies(linker);
        test_context.addThreadLocalExport(linker);
        test_context.addSymbolic(linker);
    }
    test_context.addFunctionIndex();
    test_context.addAddress32();
}

const Context = struct {
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,

    const shared_memory_flags: []const []const u8 = &.{
        "-mcpu=generic+atomics+bulk_memory", "-fno-single-threaded",     "--shared-memory",
        "--max-memory=4294967296",           "--export=__wasm_init_tls",
    };

    fn addCode(c: Context, linker: Linker, code: Code) void {
        const loader = std.mem.replaceOwned(
            u8,
            c.b.allocator,
            @embedFile("loader.wat"),
            "\"library\" \"__wasm_call_ctors\"",
            if (std.mem.eql(u8, code.extension, "zig")) "\"library\" \"initialize\"" else "\"library\" \"__wasm_call_ctors\"",
        ) catch @panic("OOM");
        const loader_file = c.b.addWriteFiles().add("loader.wat", loader);
        for ([_][]const []const u8{ &.{ "build-lib", "-dynamic" }, &.{ "build-exe", "-fPIE", "-fno-entry", "-rdynamic", "--import-memory" } }) |mode| {
            const command = c.link(linker, mode, code);
            command.addArg("--import-symbols");
            command.addFileArg(c.b.path(c.b.fmt("library.{s}", .{code.extension})));
            c.expectSum(loader_file, command.addPrefixedOutputFileArg("-femit-bin=", "library.wasm"), command);
        }
        if (std.mem.eql(u8, code.extension, "c")) for ([_][]const []const u8{
            &.{ "-shared", "-fPIC" },
            &.{ "-fPIE", "-Wl,--no-entry,--export-dynamic,--import-memory" },
        }) |flags| {
            const command = c.b.addSystemCommand(&.{
                c.b.graph.zig_exe,
                "cc",
                "-target",
                "wasm32-freestanding",
                "-nostdlib",
                "-fno-sanitize=undefined",
                c.b.fmt("-fuse-ld={t}", .{linker}),
                if (c.optimize == .debug) "-O0" else "-O2",
                "-Wl,--experimental-pic,--allow-undefined,--export=__wasm_call_ctors",
            });
            command.addArgs(flags);
            command.setName(c.b.fmt("cc {s} with {t}", .{ flags[0], linker }));
            command.addFileArg(c.b.path("library.c"));
            c.expectSum(loader_file, command.addPrefixedOutputFileArg("-o", "library.wasm"), command);
        };

        const command = c.link(linker, &.{ "build-lib", "-dynamic" }, code);
        command.addArgs(shared_memory_flags);
        command.addFileArg(c.b.path(c.b.fmt("threads.{s}", .{code.extension})));
        const module = command.addPrefixedOutputFileArg("-femit-bin=", "threads.wasm");

        const run = c.b.addSystemCommand(&.{ "wasmtime", "run", "-Wthreads=y,shared-memory=y", "--invoke", "check" });
        preload(run, "env", c.b.path("threads_environment.wat"));
        preload(run, "main", module);
        preload(run, "thread", module);
        run.addFileArg(c.b.path("threads_loader.wat"));
        c.expectOutput(run, command, "1\n");
    }

    fn expectSum(c: Context, loader: std.Build.LazyPath, module: std.Build.LazyPath, link_command: *std.Build.Step.Run) void {
        const run = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "sum" });
        preload(run, "env", c.b.path("environment.wat"));
        preload(run, "GOT.mem", c.b.path("got_mem.wat"));
        preload(run, "GOT.func", c.b.path("got_func.wat"));
        preload(run, "library", module);
        run.addFileArg(loader);
        c.expectOutput(run, link_command, "33733\n");
    }

    /// Modules that need a shared library.
    fn addDependencies(c: Context, linker: Linker) void {
        const library_command = c.link(linker, &.{ "build-lib", "-dynamic", "--import-symbols" }, .{ .extension = "c" });
        library_command.addFileArg(c.b.path("library.c"));
        // The linker has to read all of the module that it makes from these.
        library_command.addArg("-mcpu=generic+reference_types");
        library_command.addFileArg(c.b.path("reference.s"));
        const library = library_command.addPrefixedOutputFileArg("-femit-bin=", "library.so");

        const user = c.link(linker, &.{ "build-lib", "-dynamic" }, .{ .extension = "c" });
        user.addFileArg(c.b.path("user.c"));
        user.addFileArg(library);
        const module = user.addPrefixedOutputFileArg("-femit-bin=", "user.wasm");
        c.link_step.dependOn(&c.b.addCheckFile(module, .{ .expected_matches = &.{"library.so"} }).step);

        const wrong_type = c.zig(linker, &.{ "build-lib", "-dynamic" }, .{ .extension = "c" });
        wrong_type.addFileArg(c.b.path("wrong_type.c"));
        wrong_type.addFileArg(library);
        wrong_type.expectStdErrMatch("function signature mismatch: twice");
        wrong_type.expectExitCode(1);

        const undefined_function = c.zig(linker, &.{ "build-lib", "-dynamic" }, .{ .extension = "c" });
        undefined_function.addFileArg(c.b.path("undefined.c"));
        undefined_function.expectStdErrMatch(switch (linker) {
            .wazig => "undefined function: missing",
            .lld => "undefined symbol: missing",
        });
        undefined_function.expectExitCode(1);

        // This module has no functions except for those of the linker.
        const thread_local_command = c.link(linker, &.{ "build-lib", "-dynamic" }, .{ .extension = "c", .flags = shared_memory_flags });
        thread_local_command.addFileArg(c.b.path("thread_local.c"));
        const thread_local = thread_local_command.addPrefixedOutputFileArg("-femit-bin=", "thread_local.so");
        const thread_local_user = c.zig(linker, &.{ "build-lib", "-dynamic" }, .{ .extension = "c", .flags = shared_memory_flags });
        thread_local_user.addFileArg(c.b.path("thread_local_user.c"));
        thread_local_user.addFileArg(thread_local);
        thread_local_user.expectStdErrMatch(switch (linker) {
            .wazig => "undefined thread-local data: value",
            .lld => "cannot be used against non-TLS symbol `value`",
        });
        thread_local_user.expectExitCode(1);

        const static = c.zig(linker, &.{ "build-exe", "-fno-entry" }, .{ .extension = "c" });
        static.addFileArg(c.b.path("user.c"));
        static.addFileArg(library);
        static.expectStdErrMatch(switch (linker) {
            .wazig => "only a position-independent program or library can use a shared library; add -fPIE",
            .lld => "attempted static link of dynamic object",
        });
        static.expectExitCode(1);
    }

    /// The dynamic linker has to know which exports are thread-local, also without shared memory.
    fn addThreadLocalExport(c: Context, linker: Linker) void {
        const compile = c.b.addSystemCommand(&.{
            c.b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-matomics", "-mbulk-memory", "-fPIC", "-c",
        });
        compile.addFileArg(c.b.path("thread_local.c"));
        const command = c.link(linker, &.{ "build-lib", "-dynamic" }, .{
            .extension = "o",
            .flags = &.{"-mcpu=generic+atomics+bulk_memory"},
        });
        command.addFileArg(compile.addPrefixedOutputFileArg("-o", "thread_local.o"));
        const module = command.addPrefixedOutputFileArg("-femit-bin=", "thread_local.wasm");
        // One export with its name and its flags, and a memory that is not shared.
        const expected: []const []const u8 = &.{ "\x01\x05value\x80\x02", "\x03env\x06memory\x02\x00" };
        c.link_step.dependOn(&c.b.addCheckFile(module, .{ .expected_matches = expected }).step);
    }

    /// With `-Bsymbolic`, the library does not import the addresses of its own variables. This one also
    /// needs no function table.
    fn addSymbolic(c: Context, linker: Linker) void {
        const command = c.link(linker, &.{ "build-lib", "-dynamic", "-Bsymbolic", "-rpath", "/libs" }, .{ .extension = "c" });
        command.addFileArg(c.b.path("symbolic.c"));
        const module = command.addPrefixedOutputFileArg("-femit-bin=", "symbolic.wasm");
        // The part of `dylink.0` for `-rpath`.
        c.link_step.dependOn(&c.b.addCheckFile(module, .{ .expected_matches = &.{"\x05\x07\x01\x05/libs"} }).step);
        const run = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "next" });
        preload(run, "env", c.b.path("environment_small.wat"));
        run.addFileArg(module);
        c.expectOutput(run, command, "41\n");
    }

    /// The index of a function does not depend on where the module is loaded. `wasm-ld` does not support it.
    fn addFunctionIndex(c: Context) void {
        const command = c.link(.wazig, &.{ "build-lib", "-dynamic" }, .{ .extension = "s" });
        command.addFileArg(c.b.path("function_index.s"));
        const module = command.addPrefixedOutputFileArg("-femit-bin=", "function_index.wasm");
        const run = c.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "get_index" });
        preload(run, "env", c.b.path("environment.wat"));
        run.addFileArg(module);
        c.expectOutput(run, command, "1\n");

        // The optimizer for code of the self-hosted backend must not remove the function.
        const optimized_command = c.link(.wazig, &.{ "build-lib", "-dynamic" }, .{ .extension = "zig", .flags = &.{"-fno-llvm"} });
        optimized_command.addFileArg(c.b.path("function_index.zig"));
        optimized_command.addFileArg(c.b.path("function_index.s"));
        const optimized = optimized_command.addPrefixedOutputFileArg("-femit-bin=", "function_index.wasm");
        c.link_step.dependOn(&c.b.addCheckFile(optimized, .{ .expected_matches = &.{"\x41\xc0\xc4\x07\x1a"} }).step);
    }

    /// A 64-bit library can store the lower half of an address. `wasm-ld` writes an invalid module then.
    fn addAddress32(c: Context) void {
        const command = c.link(.wazig, &.{ "build-lib", "-dynamic" }, .{ .extension = "s", .flags = &.{ "-target", "wasm64-freestanding" } });
        command.addFileArg(c.b.path("address32.s"));
        const module = command.addPrefixedOutputFileArg("-femit-bin=", "address32.wasm");
        const run = c.b.addSystemCommand(&.{ "wasmtime", "run", "-Wmemory64=y", "--invoke", "check" });
        preload(run, "env", c.b.path("environment64.wat"));
        preload(run, "library", module);
        run.addFileArg(c.b.path("loader64.wat"));
        c.expectOutput(run, command, "7\n");
    }

    fn link(c: Context, linker: Linker, mode: []const []const u8, code: Code) *std.Build.Step.Run {
        const command = c.zig(linker, mode, code);
        if (linker == .lld) {
            command.expectStdErrMatch("is not yet stable");
            command.expectExitCode(0);
        }
        return command;
    }

    fn zig(c: Context, linker: Linker, mode: []const []const u8, code: Code) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{c.b.graph.zig_exe});
        command.addArgs(mode);
        command.addArgs(&.{ "-target", "wasm32-freestanding" });
        command.addArgs(code.flags);
        command.addArgs(&.{
            switch (linker) {
                .wazig => "-fno-lld",
                .lld => "-flld",
            },
            switch (c.optimize) {
                .debug => "-ODebug",
                .safe => "-OReleaseSafe",
                .fast => "-OReleaseFast",
                .small => "-OReleaseSmall",
            },
        });
        command.setName(c.b.fmt("{s} {s} with {t}", .{ mode[0], code.extension, linker }));
        c.link_step.dependOn(&command.step);
        return command;
    }

    fn preload(run: *std.Build.Step.Run, name: []const u8, module: std.Build.LazyPath) void {
        run.addArg("--preload");
        run.addPrefixedFileArg(run.step.owner.fmt("{s}=", .{name}), module);
    }

    fn expectOutput(c: Context, run: *std.Build.Step.Run, link_command: *std.Build.Step.Run, output: []const u8) void {
        run.setName(c.b.fmt("load: {s}", .{link_command.step.name}));
        run.expectStdErrMatch("warning: using `--invoke`");
        run.expectStdOutEqual(output);
        c.run_step.dependOn(&run.step);
    }
};
