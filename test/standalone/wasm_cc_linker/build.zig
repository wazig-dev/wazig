const std = @import("std");

/// Tests the options of `zig cc` that choose the linker, and how they work with LTO.
pub fn build(b: *std.Build) void {
    const link_step = b.step("link", "Link C code with each linker");
    const run_step = b.step("run", "Run the executables");
    b.default_step = link_step;
    run_step.dependOn(link_step);

    const optimize = b.standardOptimizeOption(.{});
    const level = switch (optimize) {
        .debug => "-O0",
        .safe, .fast => "-O2",
        .small => "-Os",
    };

    // Clang does not use these options to compile, so if it gets them, -Werror makes this fail.
    for ([_][]const []const u8{
        &.{"-fuse-ld=wazig"},
        &.{"-fuse-ld=lld"},
        // As in Clang, the last one wins, and `--ld-path=` wins over `-fuse-ld=`.
        &.{ "-fuse-ld=mold", "-fuse-ld=wazig" },
        &.{ "--ld-path=/usr/bin/wasm-ld-22", "-fuse-ld=mold" },
        // .NET passes the path of this linker of the WASI SDK.
        &.{"-fuse-ld=C:\\wasi-sdk\\bin\\wasm-component-ld.exe"},
        &.{"-flto=auto"},
        &.{ "-flto", "-fuse-ld=wazig" },
        &.{ "-flto=thin", "-fuse-ld=lld" },
        // This is not for the libraries that wazig adds.
        &.{"-Wl,--no-gc-sections"},
        &.{ "-flto", "-Wl,--no-gc-sections" },
    }) |options| {
        for ([_][]const u8{ "wasm32-wasip1", "wasm32-wasip2" }) |target| {
            const cc = addCc(b, target, level, options);
            const exe = cc.addPrefixedOutputFileArg("-o", "main.wasm");
            link_step.dependOn(&cc.step);

            const run = b.addSystemCommand(&.{ "wasmtime", "run" });
            run.addFileArg(exe);
            run.expectStdOutEqual("5\n");
            run_step.dependOn(&run.step);
        }
    }

    const all_sections = addCc(b, "wasm32-wasip3", level, &.{"-Wl,--no-gc-sections"});
    const run_all_sections = b.addSystemCommand(&.{
        "wasmtime", "run", "-Wcomponent-model-async=y,component-model-more-async-builtins=y", "-Sp3=y",
    });
    run_all_sections.addFileArg(all_sections.addPrefixedOutputFileArg("-o", "main.wasm"));
    run_all_sections.expectStdOutEqual("5\n");
    run_step.dependOn(&run_all_sections.step);
    for ([_][]const u8{ "-fuse-ld=wazig", "-fuse-ld=lld" }) |linker| {
        const unsupported = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasip2", linker });
        unsupported.addFileArg(b.path("set_rights.c"));
        expectLinkError(link_step, unsupported, "-o", "the program needs 'fd_fdstat_set_rights' of WASI Preview 1");
    }
    const undefined_option = addCc(b, "wasm32-wasip2", level, &.{ "-Wl,--no-gc-sections", "-Wl,-u,__wasi_fd_fdstat_set_rights" });
    expectLinkError(link_step, undefined_option, "-o", "the program needs 'fd_fdstat_set_rights' of WASI Preview 1");

    // Which linker was used.
    expectMessage(b, run_step, "wasm32-wasip1", &.{ "-v", "-fuse-ld=lld" }, 0, "wasm-ld ");
    // LLD is only used if an option asks for it. It has another text for this error.
    for ([_]bool{ false, true }) |lld| {
        const message = if (lld) "symbol exported via --export not found: missing" else "manually specified export name 'missing' undefined";
        for ([_][]const u8{ "-fno-lto", "-flto", "-flto=thin", "-fPIE", "-shared" }) |mode| {
            const cc = b.addSystemCommand(&.{
                b.graph.zig_exe, "cc", "-target", "wasm32-wasip1", mode, "-nostdlib", "-Wl,--no-entry,--export=missing",
            });
            if (lld) cc.addArg("-fuse-ld=lld");
            cc.addFileArg(b.path("add.c"));
            expectLinkError(link_step, cc, "-o", message);
        }
        for ([_][]const u8{ "add.c", "main.zig" }) |source| {
            for ([_][]const []const u8{
                &.{"build-exe"},
                &.{ "build-exe", "-flto" },
                &.{ "build-exe", "-fPIE" },
                &.{ "build-lib", "-dynamic" },
            }) |mode| {
                const command = b.addSystemCommand(&.{b.graph.zig_exe});
                command.addArgs(mode);
                // `zig cc` calls this target `wasm32-wasip1`.
                command.addArgs(&.{ "-target", "wasm32-wasi", "-fllvm", "-fno-entry", "--export=missing" });
                if (lld) command.addArg("-flld");
                command.addFileArg(b.path(source));
                expectLinkError(link_step, command, "-femit-bin=", message);
            }
        }
    }
    expectMessage(b, run_step, "x86_64-linux-musl", &.{ "-flto", "-fuse-ld=wazig" }, 1, "LTO requires LLD for elf files, so it cannot be used with -fuse-ld=wazig");

    for ([_][]const u8{ "wasm32-wasip3", "wasm64-wasip3" }) |target| addThreads(b, link_step, run_step, target, level);

    // Clang does not accept unknown linkers for WebAssembly either, but only if it links.
    expectMessage(b, run_step, "wasm32-wasip1", &.{"-fuse-ld=mold"}, 1, "option '-fuse-ld=mold' is not supported");
    expectMessage(b, run_step, "wasm32-wasip1", &.{ "-fuse-ld=mold", "-r" }, 1, "option '-fuse-ld=mold' is not supported");
    const compile = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasip1", "-Werror", "-fuse-ld=mold", "-c" });
    compile.addFileArg(b.path("add.c"));
    _ = compile.addPrefixedOutputFileArg("-o", "add.o");
    compile.expectStdErrEqual("");
    compile.expectExitCode(0);
    run_step.dependOn(&compile.step);

    // LTO needs the LLVM backend, also for targets where Debug builds use another one.
    for ([_]?[]const u8{ null, "-fno-llvm" }) |option| {
        const exe = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-flto", "-target", "x86_64-linux-musl" });
        if (option) |arg| {
            exe.addArg(arg);
            exe.expectStdErrMatch("LTO requires the LLVM backend, so it cannot be used with -fno-llvm");
        }
        exe.expectExitCode(if (option == null) 0 else 1);
        exe.addFileArg(b.path("main.zig"));
        _ = exe.addPrefixedOutputFileArg("-femit-bin=", "main");
        run_step.dependOn(&exe.step);
    }

    // `-r` merges bitcode to one object with all functions.
    for ([_][]const u8{ "-flto", "-flto=thin" }) |lto| {
        const merge = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl", lto, "-r" });
        for ([_][]const u8{ "main.c", "add.c" }) |source| {
            const compile_bitcode = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl", lto, "-c" });
            compile_bitcode.addFileArg(b.path(source));
            merge.addFileArg(compile_bitcode.addPrefixedOutputFileArg("-o", b.fmt("{s}.o", .{source})));
        }
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl" });
        link.addFileArg(merge.addPrefixedOutputFileArg("-o", "merged.o"));
        _ = link.addPrefixedOutputFileArg("-o", "main");
        run_step.dependOn(&link.step);

        // `-c` does not link a runtime library.
        const compile_only = b.addSystemCommand(&.{
            b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl", lto, "-rtlib=compiler-rt", "-c",
        });
        compile_only.addFileArg(b.path("add.c"));
        const only_bitcode = b.addCheckFile(
            compile_only.addPrefixedOutputFileArg("-o", "add.o"),
            .{ .expected_matches = &.{"BC\xc0\xde"} },
        );
        run_step.dependOn(&only_bitcode.step);
    }
    const merge_bpf = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "bpfel-freestanding", "-O2", "-r" });
    merge_bpf.addFileArg(b.path("add.c"));
    merge_bpf.addFileArg(b.path("add.c"));
    _ = merge_bpf.addPrefixedOutputFileArg("-o", "merged.o");
    merge_bpf.expectStdErrMatch("LLD cannot merge object files for bpfel");
    merge_bpf.expectExitCode(1);
    run_step.dependOn(&merge_bpf.step);

    // For native targets, build systems ask for linkers that we do not have.
    expectMessage(b, run_step, "x86_64-linux-musl", &.{"-fuse-ld=mold"}, 0, "'-fuse-ld=mold' has no effect");
    expectMessage(b, run_step, "aarch64-macos", &.{"-fuse-ld=lld"}, 0, "'-fuse-ld=lld' has no effect");

    // LLD needs symbols that only LLVM and LLD itself refer to, and weak ones of our libraries.
    const windows = "x86_64-windows-gnu";
    const windows_c = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", windows, level, "-flto" });
    windows_c.addFileArg(b.path("main.c"));
    windows_c.addFileArg(b.path("add.c"));
    _ = windows_c.addPrefixedOutputFileArg("-o", "main.exe");
    run_step.dependOn(&windows_c.step);
    const windows_zig = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-target", windows, b.fmt("-O{t}", .{optimize}), "-flto" });
    windows_zig.addFileArg(b.path("thread_local.zig"));
    _ = windows_zig.addPrefixedOutputFileArg("-femit-bin=", "main.exe");
    run_step.dependOn(&windows_zig.step);
}

/// With `-pthread`, the threads of WASI 0.3 have their own thread-local variables.
fn addThreads(
    b: *std.Build,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
    target: []const u8,
    level: []const u8,
) void {
    const cc: []const []const u8 = &.{ b.graph.zig_exe, "cc", "-target", target, level };
    const shared_message = "threads could share thread-local variables";

    for ([_]struct { []const []const u8, ?[]const u8 }{
        .{ &.{"-pthread"}, "4 finished, 0 wrong\n" },
        .{ &.{ "-pthread", "-flto" }, "4 finished, 0 wrong\n" },
        .{ &.{}, null },
        .{ &.{ "-pthread", "-no-pthread" }, null },
        .{ &.{"-flto"}, null },
        .{ &.{"-DNO_THREAD_LOCAL"}, "4 finished, 0 wrong\n" },
        .{ &.{ "-DNO_THREAD_LOCAL", "-flto" }, "4 finished, 0 wrong\n" },
        // Programs without threads run in an engine that does not support them.
        .{ &.{"-DNO_THREADS"}, "1 finished, 0 wrong\n" },
        .{ &.{ "-DNO_THREADS", "-pthread" }, "1 finished, 0 wrong\n" },
    }) |case| {
        const options, const expected = case;
        const link = b.addSystemCommand(cc);
        link.addArgs(options);
        link.addFileArg(b.path("threads.c"));
        if (expected) |stdout| {
            const has_threads = !std.mem.eql(u8, options[0], "-DNO_THREADS");
            addThreadsRun(b, run_step, link.addPrefixedOutputFileArg("-o", "threads.wasm"), has_threads, stdout);
        } else expectLinkError(link_step, link, "-o", shared_message);
    }

    for ([_]bool{ false, true }) |compile_with| {
        const compile = b.addSystemCommand(cc);
        if (compile_with) compile.addArg("-pthread");
        compile.addArg("-c");
        compile.addFileArg(b.path("threads.c"));
        const object = compile.addPrefixedOutputFileArg("-o", "threads.o");
        for ([_]bool{ false, true }) |link_with| {
            const link = b.addSystemCommand(cc);
            if (link_with) link.addArg("-pthread");
            link.addFileArg(object);
            if (compile_with and link_with) {
                addThreadsRun(b, run_step, link.addPrefixedOutputFileArg("-o", "threads.wasm"), true, "4 finished, 0 wrong\n");
            } else expectLinkError(link_step, link, "-o", shared_message);
        }
    }

    // LLVM compiles the Zig code, but not the code of libc that switches between the threads.
    const mixed = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", target, "-O2", "-pthread" });
    mixed.addFileArg(b.path("threads.c"));
    mixed.addFileArg(b.path("empty.zig"));
    addThreadsRun(b, run_step, mixed.addPrefixedOutputFileArg("-o", "threads.wasm"), true, "4 finished, 0 wrong\n");

    // The output is not an object.
    for ([_][]const []const u8{ &.{"-E"}, &.{ "-x", "c-header" } }) |options| {
        const compile = b.addSystemCommand(cc);
        compile.addArg("-pthread");
        compile.addArgs(options);
        compile.addFileArg(b.path("add.c"));
        _ = compile.addPrefixedOutputFileArg("-o", "output");
        link_step.dependOn(&compile.step);
    }
}

fn addThreadsRun(b: *std.Build, step: *std.Build.Step, exe: std.Build.LazyPath, has_threads: bool, stdout: []const u8) void {
    const run = b.addSystemCommand(&.{
        "wasmtime",                                                        "run",    "-Wcomponent-model-memory64=y",
        "-Wcomponent-model-async=y,component-model-more-async-builtins=y", "-Sp3=y",
    });
    if (has_threads) run.addArg("-Wcomponent-model-threading=y");
    run.addFileArg(exe);
    run.expectStdOutEqual(stdout);
    step.dependOn(&run.step);
}

fn addCc(b: *std.Build, target: []const u8, level: []const u8, options: []const []const u8) *std.Build.Step.Run {
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", target, level, "-Werror" });
    cc.addArgs(options);
    cc.addFileArg(b.path("main.c"));
    cc.addFileArg(b.path("add.c"));
    return cc;
}

fn expectLinkError(step: *std.Build.Step, command: *std.Build.Step.Run, output_option: []const u8, message: []const u8) void {
    _ = command.addPrefixedOutputFileArg(output_option, "output.wasm");
    command.expectExitCode(1);
    command.expectStdErrMatch(message);
    step.dependOn(&command.step);
}

fn expectMessage(
    b: *std.Build,
    step: *std.Build.Step,
    target: []const u8,
    options: []const []const u8,
    exit_code: u8,
    message: []const u8,
) void {
    const cc = addCc(b, target, "-O0", options);
    _ = cc.addPrefixedOutputFileArg("-o", "main");
    cc.expectExitCode(exit_code);
    cc.expectStdErrMatch(message);
    step.dependOn(&cc.step);
}
