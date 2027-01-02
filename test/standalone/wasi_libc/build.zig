const std = @import("std");

/// Enough for the names not to fit in one `readdir` buffer.
const file_count = 200;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const link_step = b.step("link", "Link C code that uses WASI libc");
    const run_step = b.step("run", "Run the executables in Wasmtime");
    b.default_step = link_step;

    const files = b.addWriteFiles();
    for (0..file_count) |i| {
        _ = files.add(b.fmt("file-with-a-long-name-{d}.txt", .{i}), "hello");
    }

    const preview2_object = b.addObject(.{
        .name = "errno_p2",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip2 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    preview2_object.root_module.addCSourceFile(.{ .file = b.path("errno_p2.c") });

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("libc-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("main.c"),
            .flags = &.{b.fmt("-DFILE_COUNT={d}", .{file_count})},
        });
        exe.root_module.addObject(preview2_object);
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) run: {
            break :run addRunPreview3(b, exe, files.getDirectory());
        } else run: {
            const run = b.addRunArtifact(exe);
            run.setPreopen("/files", files.getDirectory());
            break :run run;
        };
        run.addArgs(&.{ "one", "two words" });
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }

    addPosixTests(b, optimize, files.getDirectory(), link_step, run_step);
    addDescriptorsTests(b, optimize, files.getDirectory(), link_step, run_step);
    addCancelTests(b, optimize, link_step, run_step);
    addThreadExportsTests(b, optimize, link_step, run_step);
    addImportWaitsTests(b, optimize, link_step, run_step);
    addTimerTests(b, optimize, link_step, run_step);
    addMathTests(b, optimize, link_step, run_step);
    addArgumentsTests(b, optimize, link_step, run_step);
    addPollTests(b, optimize, .wasip2, files.getDirectory(), link_step, run_step);
    addSetjmpTests(b, optimize, link_step, run_step);
    addPollTests(b, optimize, .wasip3, files.getDirectory(), link_step, run_step);
    addPollReadTests(b, optimize, .wasip3, link_step, run_step);
    addErrnoTests(b, optimize, link_step, run_step);
    addMetadataTests(b, optimize, link_step, run_step);
    addVersionTests(b, optimize, link_step, run_step);
    addPruneTests(b, link_step, run_step);
    addPartOfWasiTests(b, optimize, link_step, run_step);
    addWitDepsTests(b, optimize, link_step, run_step);
    addFailedComponentTest(b, run_step);
    addWorldItemsTests(b, optimize, link_step, run_step);
    addResourcesTests(b, optimize, link_step, run_step);
    addWitErrorTests(b, optimize, link_step);
    addPollReadTests(b, optimize, .wasip2, link_step, run_step);
    addStdinTests(b, optimize, link_step, run_step);
    addFilesTests(b, optimize, link_step, run_step);
    addClosedStreamTests(b, optimize, link_step, run_step);
    addOpenedFoldersTests(b, optimize, link_step, run_step);
    addFcloseThreadsTest(b, optimize, link_step, run_step);
    addPathThreadsTest(b, optimize, link_step, run_step);
    addExitTests(b, optimize, link_step, run_step);

    @import("headers.zig").addTests(b, link_step);
    run_step.dependOn(link_step);

    // `wasi_sockets` tests the flags on Preview 2 and 3.
    const recv_flags = b.addExecutable(.{
        .name = "recv-flags",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    recv_flags.root_module.addCSourceFile(.{ .file = b.path("recv_flags.c") });
    link_step.dependOn(&recv_flags.step);

    const run_recv_flags = b.addRunArtifact(recv_flags);
    run_recv_flags.expectStdOutEqual("ok\n");
    run_step.dependOn(&run_recv_flags.step);

    const waitables = b.addExecutable(.{
        .name = "poll-waitables",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    waitables.root_module.addCSourceFile(.{ .file = b.path("poll_waitables.c") });
    link_step.dependOn(&waitables.step);

    const run_waitables = addRunPreview3(b, waitables, null);
    run_waitables.expectStdOutEqual("ok\n");
    run_step.dependOn(&run_waitables.step);

    addPollStartTests(b, optimize, link_step, run_step);
    addStreamNamesTests(b, optimize, files.getDirectory(), link_step, run_step);
    addNestedFuturesTest(b, optimize, link_step, run_step);
    addErrorContextTests(b, optimize, link_step, run_step);
    addUtf16Tests(b, optimize, link_step, run_step);
    addSyncCallsTests(b, optimize, files.getDirectory(), link_step, run_step);
    addPartsOfInterfaceTests(b, link_step, run_step);
    addReallocTests(b, optimize, link_step, run_step);

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        const getsockopt = b.addExecutable(.{
            .name = b.fmt("getsockopt-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        getsockopt.root_module.addCSourceFile(.{ .file = b.path("getsockopt.c") });
        link_step.dependOn(&getsockopt.step);

        const run_getsockopt = if (os_tag == .wasip3) run: {
            break :run addRunPreview3(b, getsockopt, null);
        } else run: {
            const run = b.addSystemCommand(&.{
                "wasmtime",
                "run",
                "-S",
                "inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y",
            });
            run.addArtifactArg(getsockopt);
            break :run run;
        };
        run_getsockopt.expectStdOutEqual("ok\n");
        run_step.dependOn(&run_getsockopt.step);
    }
}

const wasmtime_preview3 = [_][]const u8{
    "wasmtime",
    "run",
    "-W",
    "component-model-async=y,component-model-more-async-builtins=y",
    "-S",
    "p3=y,inherit-network=y,allow-ip-name-lookup=y",
};

/// `-fwasmtime` does not pass the flags that Preview 3 components need.
fn addRunPreview3(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    files: ?std.Build.LazyPath,
) *std.Build.Step.Run {
    const run = b.addSystemCommand(&wasmtime_preview3);
    if (files) |dir| {
        run.addArg("--dir");
        run.addDirectoryArg2(dir, .{ .suffix = "::/files" });
    }
    run.addArtifactArg(exe);
    return run;
}

fn addPollReadTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    os_tag: std.Target.Os.Tag,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]bool{ false, true }) |use_socket| {
        const exe = b.addExecutable(.{
            .name = b.fmt("poll-read{s}-{t}", .{ if (use_socket) "-socket" else "", os_tag }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("poll_read.c"),
            .flags = if (use_socket) &.{"-DUSE_SOCKET"} else &.{},
        });
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&([_][]const u8{ "sh", "-c", run_with_pipe, "sh" } ++ wasmtime_preview3));
        run.addArtifactArg(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

fn addPollStartTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 });
    const start = b.addExecutable(.{
        .name = "poll-start",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    start.root_module.addCSourceFile(.{ .file = b.path("poll_start.c") });
    link_step.dependOn(&start.step);

    const run_start = b.addSystemCommand(&([_][]const u8{ "sh", "-c", run_with_pipe, "sh" } ++ wasmtime_preview3));
    run_start.addArtifactArg(start);
    run_start.expectStdOutEqual("ok\n");
    run_step.dependOn(&run_start.step);

    // Between the start and the end of its waits, this one returns to the host.
    const callback = b.addExecutable(.{
        .name = "poll-callback",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    callback.wasi_exec_model = .reactor;
    callback.wit_path = b.path("poll_callback.wit");
    callback.wit_world = "poll-callback";
    callback.root_module.addCSourceFile(.{ .file = b.path("poll_callback.c") });
    link_step.dependOn(&callback.step);

    const run_callback = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "--invoke", "wait()" }));
    run_callback.addArtifactArg(callback);
    run_callback.expectStdOutEqual(b.fmt("{d}\n", .{'x'}));
    run_step.dependOn(&run_callback.step);
}

fn addStreamNamesTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    files: std.Build.LazyPath,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { cpu_arch: std.Target.Cpu.Arch, use_lld: bool }{
        .{ .cpu_arch = .wasm32, .use_lld = false },
        .{ .cpu_arch = .wasm32, .use_lld = true },
        .{ .cpu_arch = .wasm64, .use_lld = false },
    }) |case| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = case.cpu_arch, .os_tag = .wasip3 });
        const wit_bindgen_names = b.addObject(.{
            .name = "wit_bindgen_names",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        wit_bindgen_names.root_module.addCSourceFile(.{
            .file = b.path("stream_names.c"),
            .flags = &.{"-DWIT_BINDGEN"},
        });
        const exe = b.addExecutable(.{
            .name = b.fmt("stream-names-{t}{s}", .{ case.cpu_arch, if (case.use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
            .use_lld = case.use_lld,
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("stream_names.c") });
        exe.root_module.addObject(wit_bindgen_names);
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&wasmtime_preview3);
        run.addArgs(&.{ "-W", "component-model-memory64=y", "--dir" });
        run.addDirectoryArg2(files, .{ .suffix = "::/files" });
        run.addArtifactArg(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

fn addNestedFuturesTest(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const exe = b.addExecutable(.{
        .name = "nested-futures",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.wasi_exec_model = .reactor;
    exe.wit_path = b.path("nested_futures.wit");
    exe.root_module.addCSourceFile(.{ .file = b.path("nested_futures.c") });
    link_step.dependOn(&exe.step);

    const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "--invoke", "test()" }));
    run.addArtifactArg(exe);
    run.expectStdOutEqual("0\n");
    run_step.dependOn(&run.step);
}

fn addErrorContextTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { cpu_arch: std.Target.Cpu.Arch, use_lld: bool }{
        .{ .cpu_arch = .wasm32, .use_lld = false },
        .{ .cpu_arch = .wasm32, .use_lld = true },
        .{ .cpu_arch = .wasm64, .use_lld = false },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("error-context-{t}{s}", .{ case.cpu_arch, if (case.use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = case.cpu_arch, .os_tag = .wasip3 }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("error_context.c") });
        link_step.dependOn(&exe.step);

        if (case.cpu_arch == .wasm64) {
            // Wasmtime 52 writes messages as if pointers had 32 bits, so this only checks that the component is valid.
            const compile = b.addSystemCommand(&.{ "wasmtime", "compile", "-W", "component-model-async=y," ++
                "component-model-more-async-builtins=y,component-model-error-context=y,component-model-memory64=y", "-o" });
            _ = compile.addOutputFileArg("error_context.cwasm");
            compile.addArtifactArg(exe);
            run_step.dependOn(&compile.step);
            continue;
        }
        const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "-W", "component-model-error-context=y" }));
        run.addArtifactArg(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

/// Bindings can use UTF-16 strings, also next to other bindings and libc.
fn addUtf16Tests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    // Many programs for Preview 2 need the adapter for Preview 1.
    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = b.fmt("utf16-{t}{s}", .{ os_tag, if (use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = use_lld,
        });
        exe.wasi_exec_model = .reactor;
        exe.root_module.addCSourceFile(.{ .file = b.path("utf16.c") });
        exe.root_module.addAssemblyFile(b.path("utf16.s"));
        link_step.dependOn(&exe.step);
        addUtf16Run(b, exe.getEmittedBin(), "greet(\"Zo\u{eb}\")", "4 units, 6 bytes\n\"Gr\u{fc}\u{df} Zo\u{eb}\"\n", run_step);
        addUtf16Run(b, exe.getEmittedBin(), "size(\"Zo\u{eb}\")", "4\n", run_step);
    };

    // Other generators, such as that for C#, write a WIT file for the linker.
    for ([_][]const []const u8{
        &.{ "build-exe", "-lc", "-fwit-string-encoding=utf16", "-fwit-path=" },
        &.{ "cc", "-Wl,--string-encoding=utf16", "-Wl,--component-type," },
    }) |args| {
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, args[0], "-target", "wasm32-wasip3", "-mexec-model=reactor" });
        link.addArgs(args[1 .. args.len - 1]);
        link.addPrefixedFileArg(args[args.len - 1], b.path("utf16.wit"));
        link.addFileArg(b.path("utf16.c"));
        const is_build_exe = args.len == 4;
        const wasm = if (is_build_exe) link.addPrefixedOutputFileArg("-femit-bin=", "utf16.wasm") else wasm: {
            link.addArg("-o");
            break :wasm link.addOutputFileArg("utf16.wasm");
        };
        addUtf16Run(b, wasm, "greet(\"Zo\u{eb}\")", "4 units, 6 bytes\n\"Gr\u{fc}\u{df} Zo\u{eb}\"\n", run_step);
    }
}

fn addUtf16Run(b: *std.Build, wasm: std.Build.LazyPath, call: []const u8, expected: []const u8, run_step: *std.Build.Step) void {
    const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{
        "--env", "GREETING=Gr\u{fc}\u{df}", "--invoke", call,
    }));
    run.addFileArg(wasm);
    run.expectStdOutEqual(expected);
    run_step.dependOn(&run.step);
}

/// C code and libc can import the same async function of WASI for synchronous and asynchronous calls.
fn addSyncCallsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    files: std.Build.LazyPath,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { cpu_arch: std.Target.Cpu.Arch, use_lld: bool }{
        .{ .cpu_arch = .wasm32, .use_lld = false },
        .{ .cpu_arch = .wasm32, .use_lld = true },
        .{ .cpu_arch = .wasm64, .use_lld = false },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("sync-calls-{t}{s}", .{ case.cpu_arch, if (case.use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = case.cpu_arch, .os_tag = .wasip3 }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("sync_calls.c") });
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&wasmtime_preview3);
        run.addArgs(&.{ "-W", "component-model-memory64=y", "--dir" });
        run.addDirectoryArg2(files, .{ .suffix = "::/files" });
        run.addArtifactArg(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

/// A C# program has a WIT file for its own world, and one from the HTTP library of .NET. A C library has its world
/// in an object. All of them can have a part of the same interface.
fn addPartsOfInterfaceTests(b: *std.Build, link_step: *std.Build.Step, run_step: *std.Build.Step) void {
    const wit = b.addWriteFiles();
    const worlds = [_]std.Build.LazyPath{
        wit.add("app.wit",
            \\package test:app;
            \\world app { import wasi:clocks/monotonic-clock@0.3.0; export twice: func(n: u32) -> u32; }
            \\package wasi:clocks@0.3.0 {
            \\  interface monotonic-clock { type duration = u64; get-resolution: func() -> duration; }
            \\}
        ),
        wit.add("http.wit",
            \\package dotnet:http-client;
            \\world wasi-http-client { import wasi:http/types@0.3.0; import wasi:http/client@0.3.0; }
        ),
    };
    for ([_]bool{ false, true }) |use_lld| for ([_]bool{ false, true }) |is_reversed| {
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasip3" });
        if (use_lld) link.addArg("-fuse-ld=lld");
        link.addFileArg(b.path("parts_of_interface.c"));
        link.addFileArg(b.path("parts_of_interface.s"));
        for ([_]usize{ 0, 1 }) |i| link.addPrefixedFileArg("-Wl,--component-type,", worlds[if (is_reversed) 1 - i else i]);
        link.addArg("-o");
        const wasm = link.addOutputFileArg("parts-of-interface.wasm");
        link_step.dependOn(&link.step);

        const run = b.addSystemCommand(&wasmtime_preview3);
        run.addFileArg(wasm);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);

        const call = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "--invoke", "twice(4)" }));
        call.addFileArg(wasm);
        call.expectStdOutEqual("8\n");
        run_step.dependOn(&call.step);
    };
}

/// Both the program and libc have a function for the results of the component's imports.
fn addReallocTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = b.fmt("cabi-realloc-{t}{s}", .{ os_tag, if (use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = use_lld,
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("cabi_realloc.c") });
        link_step.dependOn(&exe.step);

        const run = addRunPreview3(b, exe, null);
        run.addArg("x");
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    };
}

fn addErrnoTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    // Code for Preview 3 always calls a function to get `errno`, so other tests are enough for it.
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2 }) |os_tag| {
        for ([_]std.zig.LtoMode{ .none, .full }) |lto| {
            const exe = b.addExecutable(.{
                .name = b.fmt("errno-{t}-lto-{t}", .{ os_tag, lto }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("errno.zig"),
                    .target = b.resolveTargetQuery(.{
                        .cpu_arch = .wasm32,
                        .os_tag = os_tag,
                        // With these features, LLVM keeps thread-local variables.
                        .cpu_features_add = if (lto == .none)
                            std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory })
                        else
                            .empty,
                    }),
                    .optimize = optimize,
                    .link_libc = true,
                    .link_libcpp = true,
                }),
            });
            exe.lto = lto;
            exe.root_module.addCSourceFile(.{ .file = b.path("errno.cpp") });
            link_step.dependOn(&exe.step);

            const run = b.addRunArtifact(exe);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);
        }
    }
}

/// Objects from wit-bindgen have metadata for their own world, which can lack interfaces that libc or
/// the standard library use.
fn addMetadataTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { os_tag: std.Target.Os.Tag, link_libc: bool, is_c: bool = false }{
        .{ .os_tag = .wasip2, .link_libc = false },
        .{ .os_tag = .wasip2, .link_libc = true },
        .{ .os_tag = .wasip3, .link_libc = true },
        // Needs the adapter for Preview 1, unlike the program in Zig.
        .{ .os_tag = .wasip2, .link_libc = true, .is_c = true },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("metadata-{t}{s}{s}", .{
                case.os_tag,
                if (case.link_libc) "-libc" else "",
                if (case.is_c) "-c" else "",
            }),
            .root_module = b.createModule(.{
                .root_source_file = if (case.is_c) null else b.path("metadata.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = case.os_tag }),
                .optimize = optimize,
                .link_libc = case.link_libc,
            }),
        });
        if (case.is_c) exe.root_module.addCSourceFile(.{ .file = b.path("metadata.c") });
        exe.root_module.addAssemblyFile(b.path("metadata.s"));
        link_step.dependOn(&exe.step);

        const run = if (case.os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

/// An option leaves out the interfaces of the metadata, which the program does not use.
fn addPruneTests(b: *std.Build, link_step: *std.Build.Step, run_step: *std.Build.Step) void {
    for ([_]struct { args: []const []const u8, keeps_world: bool = false }{
        .{ .args = &.{ "build-exe", "-lc" }, .keeps_world = true },
        .{ .args = &.{ "build-exe", "-lc", "-fwit-prune" } },
        .{ .args = &.{ "build-exe", "-lc", "-fwit-prune", "-flld" } },
        .{ .args = &.{ "cc", "-Wl,--wit-prune" } },
    }) |case| {
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, case.args[0], "-target", "wasm32-wasip3" });
        link.addArgs(case.args[1..]);
        link.addFileArg(b.path("metadata.c"));
        link.addFileArg(b.path("metadata.s"));
        const is_cc = std.mem.eql(u8, case.args[0], "cc");
        if (is_cc) link.addArg("-o");
        const wasm = link.addPrefixedOutputFileArg(if (is_cc) "" else "-femit-bin=", "prune.wasm");
        link_step.dependOn(&link.step);

        const run = b.addSystemCommand(&wasmtime_preview3);
        run.addFileArg(wasm);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);

        const find = b.addSystemCommand(&.{ "grep", "-q", "wasi:clocks/monotonic-clock@0.2.0" });
        find.addFileArg(wasm);
        find.expectExitCode(if (case.keeps_world) 0 else 1);
        run_step.dependOn(&find.step);
    }
}

/// The component only imports the newest one of compatible versions of an interface.
fn addVersionTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const World = enum { libc, @"no-libc", @"other-packages" };
    for (std.enums.values(World)) |world| for ([_]bool{ false, true }) |use_lld| {
        // This one needs the adapter for Preview 1.
        const is_command = world == .libc;
        const exe = b.addExecutable(.{
            .name = b.fmt("versions-{t}{s}", .{ world, if (use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip2 }),
                .optimize = optimize,
                .link_libc = world != .@"no-libc",
            }),
            .use_lld = use_lld,
        });
        if (!is_command) {
            exe.wasi_exec_model = .reactor;
            exe.entry = .disabled;
        }
        exe.wit_path = b.path("versions.wit");
        exe.wit_world = @tagName(world);
        exe.root_module.addCSourceFile(.{
            .file = b.path("versions.c"),
            .flags = switch (world) {
                .libc => &.{},
                .@"no-libc" => &.{"-DNO_LIBC"},
                .@"other-packages" => &.{"-DOTHER_PACKAGES"},
            },
        });
        exe.root_module.addAssemblyFile(b.path("metadata.s"));
        link_step.dependOn(&exe.step);

        if (world == .@"other-packages") {
            // Nothing provides the imports, so only check that the component is valid.
            const compile = b.addSystemCommand(&.{
                "wasmtime", "compile", "-W", "component-model-async=y,component-model-more-async-builtins=y", "-o",
            });
            _ = compile.addOutputFileArg("versions.cwasm");
            compile.addArtifactArg(exe);
            run_step.dependOn(&compile.step);
            continue;
        }
        const run = b.addRunArtifact(exe);
        run.expectStdOutEqual(if (is_command) "ok\n" else "");
        run_step.dependOn(&run.step);
    };
}

/// WIT files can define a part of a WASI package. libc needs other parts of it.
fn addPartOfWasiTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { os_tag: std.Target.Os.Tag, use_lld: bool, is_incomplete: bool = false }{
        .{ .os_tag = .wasip2, .use_lld = false },
        .{ .os_tag = .wasip3, .use_lld = false },
        .{ .os_tag = .wasip3, .use_lld = true },
        .{ .os_tag = .wasip3, .use_lld = false, .is_incomplete = true },
        .{ .os_tag = .wasip3, .use_lld = true, .is_incomplete = true },
    }) |case| {
        const is_preview3 = case.os_tag == .wasip3;
        const exe = b.addExecutable(.{
            .name = b.fmt("part-of-{t}{s}{s}", .{
                case.os_tag,
                if (case.is_incomplete) "-incomplete" else "",
                if (case.use_lld) "-lld" else "",
            }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = case.os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.wasi_exec_model = .reactor;
        exe.wit_path = b.path(if (case.is_incomplete) "part_of_wasi_incomplete.wit" else "part_of_wasi.wit");
        exe.wit_world = if (is_preview3) "preview3" else "preview2";
        exe.root_module.addCSourceFile(.{
            .file = b.path("part_of_wasi.c"),
            .flags = &.{if (is_preview3) "-DWASI_VERSION=\"0.3.0\"" else "-DWASI_VERSION=\"0.2.6\""},
        });
        link_step.dependOn(&exe.step);
        if (case.is_incomplete) {
            // Without it, the program is not linked.
            _ = exe.getEmittedBin();
            exe.expect_errors = .{ .contains = "error: the program needs 'write-via-stream' of 'wasi:cli/stdout@0.3.0', " ++
                "but the WIT files define this interface without it; if they do not define the interface, the bundled one is used" };
            continue;
        }

        const run = if (is_preview3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

/// The packages that a WIT package needs are in its folder `deps`. Here, another step writes the files.
fn addWitDepsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const wit = b.addWriteFiles();
    _ = wit.add("world.wit",
        \\package test:deps;
        \\world deps {
        \\  export test:file/api;
        \\  export test:versions/api@1.0.0;
        \\  export test:versions/api@2.0.0;
        \\  export version: func() -> u32;
        \\}
    );
    _ = wit.add("deps/file.wit", "package test:file; interface api { use test:folder/types.{number}; f: func(n: number); }");
    _ = wit.add("deps/folder/package.wit", "package test:folder; interface unused {}");
    _ = wit.add("deps/folder/types.wit", "interface types { type number = u32; }");
    _ = wit.add("deps/versions-1.0.0.wit", "package test:versions@1.0.0; interface api { version: func() -> u32; }");
    _ = wit.add("deps/versions-2.0.0/api.wit", "package test:versions@2.0.0; interface api { version: func() -> u64; }");
    _ = wit.add("deps/README.md", "This is ignored.");

    // An object can have metadata for another world, which is added.
    for ([_]struct { use_lld: bool, has_metadata: bool }{
        .{ .use_lld = false, .has_metadata = false },
        .{ .use_lld = true, .has_metadata = false },
        .{ .use_lld = false, .has_metadata = true },
        .{ .use_lld = true, .has_metadata = true },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("wit-deps{s}{s}", .{
                if (case.has_metadata) "-metadata" else "",
                if (case.use_lld) "-lld" else "",
            }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.wasi_exec_model = .reactor;
        exe.wit_path = wit.getDirectory();
        exe.root_module.addCSourceFile(.{ .file = b.path("wit_deps.c") });
        if (case.has_metadata) exe.root_module.addAssemblyFile(b.path("metadata.s"));
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "--invoke", "version()" }));
        run.addArtifactArg(exe);
        run.expectStdOutEqual("3\n");
        run_step.dependOn(&run.step);
    }

    const duplicate_wit = b.addWriteFiles();
    _ = duplicate_wit.add("world.wit", "package test:deps; world deps { export version: func() -> u32; }");
    _ = duplicate_wit.add("deps/file.wit", "package test:file@1.0.0; interface a {}");
    _ = duplicate_wit.add("deps/folder/file.wit", "package test:file@1.0.0; interface b {}");
    const duplicate = b.addExecutable(.{
        .name = "wit-deps-duplicate",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    duplicate.wasi_exec_model = .reactor;
    duplicate.wit_path = duplicate_wit.getDirectory();
    duplicate.root_module.addCSourceFile(.{ .file = b.path("wit_deps.c") });
    // Without it, the program is not linked.
    _ = duplicate.getEmittedBin();
    duplicate.expect_errors = .{ .contains = "error: the WIT package 'test:file@1.0.0' is defined in two places: '/?/deps/folder'" };
    link_step.dependOn(&duplicate.step);
}

/// If making the component fails, LLD's output must not stay there.
fn addFailedComponentTest(b: *std.Build, run_step: *std.Build.Step) void {
    const script =
        \\dir=$(mktemp -d) || exit 1
        \\"$@" "-femit-bin=$dir/out.wasm" 2>&1 | grep -o "the WIT world exports.*"
        \\ls "$dir"; rm -r "$dir"
    ;
    const run = b.addSystemCommand(&.{
        "sh",            "-c",                   script, "sh",    b.graph.zig_exe,     "build-exe", "-target",
        "wasm32-wasip3", "-mexec-model=reactor", "-lc",  "-flld", "-fwit-world=files",
    });
    run.addPrefixedFileArg("-fwit-path=", b.path("files.wit"));
    run.addFileArg(b.path("wit_deps.c"));
    run.expectStdOutEqual("the WIT world exports 'test-files', but the program does not\n");
    run_step.dependOn(&run.step);
}

/// A world has types, functions and interfaces of its own. On Preview 2, the program needs the adapter for
/// Preview 1, because it prints.
fn addWorldItemsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const Kind = enum { exporter, importer, command };
    for ([_]struct { os_tag: std.Target.Os.Tag, kind: Kind = .exporter, use_lld: bool = false }{
        .{ .os_tag = .wasip3 },
        .{ .os_tag = .wasip3, .use_lld = true },
        .{ .os_tag = .wasip3, .kind = .importer },
        .{ .os_tag = .wasip3, .kind = .command },
        .{ .os_tag = .wasip3, .kind = .command, .use_lld = true },
        .{ .os_tag = .wasip2 },
        .{ .os_tag = .wasip2, .use_lld = true },
        .{ .os_tag = .wasip2, .kind = .importer },
        .{ .os_tag = .wasip2, .kind = .command },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("world-items-{t}-{t}{s}", .{ case.kind, case.os_tag, if (case.use_lld) "-lld" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = case.os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.wasi_exec_model = if (case.kind == .command) .command else .reactor;
        exe.wit_path = b.path("world_items.wit");
        exe.wit_world = if (case.kind == .importer) "importer" else "exporter";
        exe.root_module.addCSourceFile(.{
            .file = b.path("world_items.c"),
            .flags = switch (case.kind) {
                .exporter => &.{},
                .importer => &.{"-DIMPORTER"},
                .command => &.{"-DCOMMAND"},
            },
        });
        link_step.dependOn(&exe.step);

        if (case.kind == .command) {
            // The world does not export `wasi:cli/run`.
            const run = if (case.os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
            run.expectStdOutEqual("started\nmain\n");
            run_step.dependOn(&run.step);
            continue;
        }
        if (case.kind == .importer) {
            // Nothing provides the imports, so only check that the component is valid.
            const compile = b.addSystemCommand(&.{
                "wasmtime", "compile", "-W",
                "component-model-async=y,component-model-more-async-builtins=y," ++
                    "component-model-fixed-length-lists=y,component-model-implements=y,component-model-accessors=y",
                "-o",
            });
            _ = compile.addOutputFileArg("world_items.cwasm");
            compile.addArtifactArg(exe);
            run_step.dependOn(&compile.step);
            continue;
        }
        for ([_][2][]const u8{
            .{ "greet({name: \"Zig\", place: {x: 3, y: 4}}, sad)", "\"Zig is sad at 3, 4\"\n" },
            .{ "sum([{x: 1, y: 2}, {x: 30, y: 40}])", "{x: 31, y: 42}\n" },
            .{ "next-two(5)", "ok(7)\n" },
            .{ "next-two(-1)", "err(\"negative\")\n" },
        }) |call| {
            const run = b.addSystemCommand(if (case.os_tag == .wasip3) &wasmtime_preview3 else &.{ "wasmtime", "run" });
            run.addArgs(&.{ "--invoke", call[0] });
            run.addArtifactArg(exe);
            run.expectStdOutEqual(b.fmt("started\n{s}", .{call[1]}));
            run_step.dependOn(&run.step);
        }
    }
}

/// One component uses a resource of the other one.
fn addResourcesTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const compose_exe = b.addExecutable(.{
        .name = "compose",
        .root_module = b.createModule(.{ .root_source_file = b.path("compose.zig"), .target = b.graph.host }),
    });
    for ([_]std.Target.Cpu.Arch{ .wasm32, .wasm64 }) |cpu_arch| {
        const compose = b.addRunArtifact(compose_exe);
        for ([_][]const u8{ "provider", "user" }) |world| {
            const exe = b.addExecutable(.{
                .name = b.fmt("resources-{s}-{t}", .{ world, cpu_arch }),
                .root_module = b.createModule(.{
                    .target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .wasip3 }),
                    .optimize = optimize,
                    // `compose.zig` does not support components that import WASI.
                    .link_libc = false,
                    .sanitize_c = .trap,
                }),
            });
            exe.wasi_exec_model = .reactor;
            exe.wit_path = b.path("resources.wit");
            exe.wit_world = world;
            exe.root_module.addCSourceFile(.{
                .file = b.path("resources.c"),
                .flags = if (std.mem.eql(u8, world, "user")) &.{ "-ffreestanding", "-DUSER" } else &.{"-ffreestanding"},
            });
            link_step.dependOn(&exe.step);
            compose.addArtifactArg(exe);
        }
        compose.addArgs(&.{ "test:resources/counters", "run" });
        const component = compose.addOutputFileArg("resources.wasm");

        const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{
            "-W", "component-model-memory64=y", "--invoke", "run()",
        }));
        run.addFileArg(component);
        run.expectStdOutEqual("0\n");
        run_step.dependOn(&run.step);
    }
}
/// A message says where the mistake in the WIT files is.
fn addWitErrorTests(b: *std.Build, optimize: std.builtin.OptimizeMode, link_step: *std.Build.Step) void {
    const files = b.addWriteFiles();
    _ = files.add("wit/interface.wit", "interface i {\n    f: func( -> s32;\n}\n");
    _ = files.add("wit/world.wit", "package a:b;\n\nworld w {\n    export i;\n}\n");
    for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = if (use_lld) "wit-error-lld" else "wit-error",
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = use_lld,
        });
        exe.wasi_exec_model = .reactor;
        exe.wit_path = files.getDirectory().path(b, "wit");
        exe.root_module.addCSourceFile(.{ .file = b.path("world_items.c") });
        // Without it, the program is not linked.
        _ = exe.getEmittedBin();
        exe.expect_errors = .{ .contains = "interface.wit:2:14: expected the name of a parameter or `)`, found `->`" };
        link_step.dependOn(&exe.step);
    }
}

/// Standard error is the other end of standard input, so the program decides when there is input.
const run_with_pipe =
    \\dir=$(mktemp -d) && mkfifo "$dir/pipe" || exit 1
    \\"$@" <> "$dir/pipe" 2>&0
    \\status=$?; rm -r "$dir"; exit $status
;

fn addPollTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    os_tag: std.Target.Os.Tag,
    files: std.Build.LazyPath,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { name: []const u8, use_lld: bool = true, use_socket: bool = false }{
        .{ .name = "poll" },
        .{ .name = "poll-no-lld", .use_lld = false },
        .{ .name = "poll-socket", .use_socket = true },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("{s}-{t}", .{ case.name, os_tag }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_lld = case.use_lld,
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("poll.c"),
            .flags = if (case.use_socket) &.{"-DUSE_SOCKET"} else &.{},
        });
        link_step.dependOn(&exe.step);

        const scripts = [_][]const u8{
            run_with_pipe,
            // Input arrives while the program waits for it.
            \\(sleep 1; echo) | "$@" wait
            ,
            \\"$@" wait < /dev/null
            ,
        };
        for (scripts) |script| {
            const run = b.addSystemCommand(&([_][]const u8{ "sh", "-c", script, "sh" } ++ wasmtime_preview3));
            run.addArg("--dir");
            run.addDirectoryArg2(files, .{ .suffix = "::/files" });
            run.addArtifactArg(exe);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);
        }

        if (!case.use_socket) {
            // Programs that do not use sockets must not need them.
            const run = b.addSystemCommand(&.{ "grep", "-c", "wasi:sockets" });
            run.addArtifactArg(exe);
            run.expectStdOutEqual("0\n");
            run.expectExitCode(1);
            run_step.dependOn(&run.step);
        }
    }
}

fn addPosixTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    files: std.Build.LazyPath,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("posix-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("posix.c") });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, files) else run: {
            const run = b.addRunArtifact(exe);
            run.setPreopen("/files", files);
            break :run run;
        };
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

fn addDescriptorsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    files: std.Build.LazyPath,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        for ([_]bool{ false, true }) |link_libc| {
            const exe = b.addExecutable(.{
                .name = b.fmt("{s}-{t}", .{ if (link_libc) "descriptors" else "terminal", os_tag }),
                .root_module = b.createModule(.{
                    .root_source_file = if (link_libc) null else b.path("terminal.zig"),
                    .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                    .optimize = optimize,
                    .link_libc = link_libc,
                }),
            });
            if (link_libc) exe.root_module.addCSourceFile(.{ .file = b.path("descriptors.c") });
            link_step.dependOn(&exe.step);

            const run = b.addSystemCommand(&wasmtime_preview3);
            const run_in_terminal = b.addSystemCommand(&([_][]const u8{
                "python3", "-c", "import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))",
            } ++ wasmtime_preview3));
            for ([_]*std.Build.Step.Run{ run, run_in_terminal }) |step| {
                step.addArg("--dir");
                step.addDirectoryArg2(files, .{ .suffix = "::/files" });
                step.addArtifactArg(exe);
                run_step.dependOn(&step.step);
            }
            run.expectStdOutEqual("ok\n");
            run_in_terminal.addArg("terminal");
            run_in_terminal.expectStdOutEqual("ok\r\n");
        }
    }
}

fn addCancelTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Cpu.Arch{ .wasm32, .wasm64 }) |cpu_arch| {
        for ([_]bool{ false, true }) |link_libc| {
            const exe = b.addExecutable(.{
                .name = b.fmt("cancel-{t}{s}", .{ cpu_arch, if (link_libc) "-libc" else "" }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("cancel.zig"),
                    .target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .wasip3 }),
                    .optimize = optimize,
                    .link_libc = link_libc,
                    .single_threaded = false,
                }),
                // `std.Thread` needs this on Preview 3.
                .use_llvm = false,
            });
            link_step.dependOn(&exe.step);

            // The program creates the file `ready` when it wants to have the input.
            const run = b.addSystemCommand(&.{
                "sh", "-c",
                \\exe=$1; shift
                \\dir=$(mktemp -d) || exit 1
                \\(until [ -e "$dir/ready" ]; do sleep 0.1; done; echo input) |
                \\    { "$@" --dir "$dir::/" "$exe"; status=$?; touch "$dir/ready"; exit $status; }
                \\status=$?; rm -r "$dir"; exit $status
                ,
                "sh",
            });
            run.addArtifactArg(exe);
            run.addArgs(&wasmtime_preview3);
            // A task that can't be canceled waits forever.
            const features = [_][]const u8{ "-W", "component-model-threading=y,component-model-memory64=y,timeout=60s" };
            run.addArgs(&features);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);

            const run_writers = b.addSystemCommand(&.{ "sh", "-c", "\"$@\" | tr -d x", "sh" });
            run_writers.addArgs(&wasmtime_preview3);
            run_writers.addArgs(&features);
            run_writers.addArtifactArg(exe);
            run_writers.addArg("two-writers");
            // The last line shows that the program did not fail, because `sh` only knows the exit code of `tr`.
            run_writers.expectStdOutEqual("ok\ncanceled\n");
            run_step.dependOn(&run_writers.step);
        }
    }
}

fn addThreadExportsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const Variant = enum { c, c_with_object, zig, zig_with_object };
    for ([_]std.Target.Cpu.Arch{ .wasm32, .wasm64 }) |cpu_arch| for (std.enums.values(Variant)) |variant| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .wasip3 });
        const is_zig = variant == .zig or variant == .zig_with_object;
        const with_object = variant == .c_with_object or variant == .zig_with_object;
        const exe = b.addExecutable(.{
            .name = b.fmt("thread-exports-{t}-{t}", .{ cpu_arch, variant }),
            .root_module = b.createModule(.{
                .root_source_file = if (is_zig) b.path("thread_exports.zig") else null,
                .target = target,
                .optimize = optimize,
                .link_libc = !is_zig,
                .single_threaded = false,
            }),
            // `std.Thread` needs this on Preview 3.
            .use_llvm = if (is_zig) false else null,
        });
        exe.wasi_exec_model = .reactor;
        exe.wit_path = b.path("thread_exports.wit");
        exe.wit_world = "thread-exports";
        // Another copy of `std.Thread`. It comes before the C code.
        if (with_object) exe.root_module.addObject(b.addObject(.{
            .name = "thread-exports-object",
            .root_module = b.createModule(.{
                .root_source_file = b.path("thread_exports_object.zig"),
                .target = target,
                .optimize = optimize,
                .single_threaded = false,
            }),
            .use_llvm = false,
        }));
        if (is_zig) {
            const options = b.addOptions();
            options.addOption(bool, "with_object", with_object);
            exe.root_module.addOptions("options", options);
        } else {
            exe.root_module.addCSourceFile(.{
                .file = b.path("thread_exports.c"),
                .flags = &.{if (with_object) "-DZIG_THREADS=1" else "-DZIG_THREADS=0"},
            });
        }
        link_step.dependOn(&exe.step);

        for ([_][]const u8{ "word", "overflow" }) |argument| {
            const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{
                "-W", "component-model-threading=y,component-model-memory64=y,timeout=60s",
            }));
            run.addArtifactArg(exe);
            run.addArg(argument);
            if (std.mem.eql(u8, argument, "word")) {
                run.expectStdOutEqual("ok\n");
            } else {
                // The one of libc traps without a message, but Wasmtime shows the names of the functions, if there are any.
                run.addCheck(.{ .expect_stderr_match = if (is_zig)
                    "stack overflow in a call from the host"
                else if (optimize == .small)
                    "wasm trap"
                else
                    "stackOverflowInCallFromHost" });
                // The code of Wasmtime for a trap.
                run.expectExitCode(if (b.graph.host.result.os.tag == .windows) 3 else 134);
            }
            run_step.dependOn(&run.step);
        }
    };
}

fn addImportWaitsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Cpu.Arch{ .wasm32, .wasm64 }) |cpu_arch| for ([_]bool{ false, true }) |is_c| {
        const exe = b.addExecutable(.{
            .name = b.fmt("import-waits-{t}{s}", .{ cpu_arch, if (is_c) "-c" else "" }),
            .root_module = b.createModule(.{
                .root_source_file = if (is_c) null else b.path("import_waits.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .wasip3 }),
                .optimize = optimize,
                .link_libc = is_c,
                .single_threaded = false,
            }),
            // `std.Thread` needs this on Preview 3.
            .use_llvm = if (is_c) null else false,
        });
        if (is_c) exe.root_module.addCSourceFile(.{ .file = b.path("import_waits.c") });
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{
            "-W", "component-model-threading=y,component-model-memory64=y",
        }));
        run.addArtifactArg(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    };
}

fn addTimerTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    // `posix.c` waits with libc.
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("timer-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("timer.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
            }),
        });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run_step.dependOn(&run.step);
    }
}

fn addMathTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("math-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("math.c") });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

fn addArgumentsTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const object = b.addObject(.{
        .name = "arguments_p2",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip2 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    object.root_module.addCSourceFile(.{ .file = b.path("arguments_p2.c") });

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("arguments-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addObject(object);
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.addArgs(&.{ "one", "two words", "" });
        run.expectStdOutEqual("one\ntwo words\n\n");
        run_step.dependOn(&run.step);
    }

    // `translate-c` uses another C compiler, Aro.
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("c.h", "#include <wasi/wasip2.h>\n"),
        .target = object.root_module.resolved_target.?,
        .optimize = optimize,
        .link_libc = true,
    });
    const zig_exe = b.addExecutable(.{
        .name = "arguments-translate-c",
        .root_module = b.createModule(.{
            .root_source_file = b.path("arguments_p2.zig"),
            .target = object.root_module.resolved_target.?,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zig_exe.root_module.addImport("c", translate_c.createModule());
    link_step.dependOn(&zig_exe.step);

    const run = b.addRunArtifact(zig_exe);
    run.addArgs(&.{ "one", "two words" });
    run_step.dependOn(&run.step);
}

fn addStdinTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("stdin-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("stdin.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("stdin.c") });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.setStdIn(.{ .bytes = "zig 1c 2word 3\n" ++ @as([10000]u8, @splat('.')) });
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    }
}

fn addFilesTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]struct { os_tag: std.Target.Os.Tag, reactor: bool = false }{
        .{ .os_tag = .wasi },
        .{ .os_tag = .wasip2 },
        // Preview 2 has another adapter for these.
        .{ .os_tag = .wasip2, .reactor = true },
        .{ .os_tag = .wasip3 },
    }) |case| {
        const exe = b.addExecutable(.{
            .name = b.fmt("files-{t}{s}", .{ case.os_tag, if (case.reactor) "-reactor" else "" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = case.os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("files.c"),
            .flags = if (case.reactor) &.{"-DREACTOR"} else &.{},
        });
        if (case.reactor) {
            exe.wasi_exec_model = .reactor;
            exe.wit_path = b.path("files.wit");
            exe.wit_world = "files";
        }
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&.{ "sh", "-c", run_with_folder, "sh" });
        run.addArtifactArg(exe);
        run.addArg(if (case.reactor) "" else "many arguments");
        run.addArgs(if (case.os_tag == .wasip3) &wasmtime_preview3 else &.{ "wasmtime", "run" });
        if (case.reactor) run.addArgs(&.{ "--invoke", "test-files()" });
        run.expectStdOutEqual(if (case.reactor) "ok\n0\n" else "ok\n");
        run_step.dependOn(&run.step);

        // Wasmtime's Preview 1 does not say how much it has written before an error.
        if (case.os_tag == .wasip2 and !case.reactor) {
            const run_closed_pipe = b.addSystemCommand(&.{
                "sh", "-c", "{ wasmtime run \"$1\" 2>&3 | head -c 6000 >/dev/null; } 3>&1", "sh",
            });
            run_closed_pipe.addArtifactArg(exe);
            run_closed_pipe.expectStdOutEqual("ok\n");
            run_step.dependOn(&run_closed_pipe.step);
        }
    }
}

/// `closed_streams.c`, and `preview1_functions.zig` without libc.
fn addClosedStreamTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        for ([_]bool{ false, true }) |link_libc| {
            const exe = b.addExecutable(.{
                .name = b.fmt("{s}-{t}", .{ if (link_libc) "closed-streams" else "preview1-functions", os_tag }),
                .root_module = b.createModule(.{
                    .root_source_file = if (link_libc) null else b.path("preview1_functions.zig"),
                    .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                    .optimize = optimize,
                    .link_libc = link_libc,
                }),
            });
            if (link_libc) exe.root_module.addCSourceFile(.{ .file = b.path("closed_streams.c") });
            link_step.dependOn(&exe.step);

            const run = b.addSystemCommand(&.{ "sh", "-c", run_with_folder, "sh" });
            run.addArtifactArg(exe);
            run.addArg("");
            run.addArgs(if (os_tag == .wasip3) &wasmtime_preview3 else &.{ "wasmtime", "run", "-S", "tcp=y,udp=y" });
            run.expectStdOutEqual(if (link_libc and os_tag != .wasi) "ok\nfrom exit\n" else "ok\n");
            run_step.dependOn(&run.step);
        }
    }
}

/// Runs the program with an empty folder, which has 41 names, with `/dev`, and with the arguments that `files.c`
/// expects unless `$2` is empty. Then prints the file `result`, if there is one.
const run_with_folder =
    \\exe=$1; arguments=$2; shift 2
    \\dir=$(mktemp -d) || exit 1
    \\set -- "$@" --dir "$dir::/files"
    \\for i in $(seq 40); do set -- "$@" --dir "$dir::/folder$i"; done
    \\set -- "$@" --dir /dev "$exe"
    \\if [ "$arguments" ]; then
    \\    long=$(printf %01000d 0)
    \\    for i in $(seq 150); do set -- "$@" "$long"; done
    \\    set -- "$@" $(seq 40000)
    \\fi
    \\echo "standard input" | "$@"
    \\status=$?; [ ! -e "$dir/result" ] || cat "$dir/result"
    \\rm -r "$dir"; exit $status
;

fn addOpenedFoldersTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const node = b.findProgram(.{ .names = &.{"node"} });
    for ([_]bool{ false, true }) |link_libc| {
        const exe = b.addExecutable(.{
            .name = if (link_libc) "opened-folders-libc" else "opened-folders",
            .root_module = b.createModule(.{
                .root_source_file = b.path("opened_folders.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
                .optimize = optimize,
                .link_libc = link_libc,
            }),
        });
        link_step.dependOn(&exe.step);

        const run = b.addSystemCommand(&.{ "sh", "-c", run_with_folder, "sh" });
        run.addArtifactArg(exe);
        run.addArgs(&.{ "", "wasmtime", "run" });
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);

        const run_node = b.addSystemCommand(&.{
            "sh", "-c",
            \\exe=$1; shift
            \\dir=$(mktemp -d) || exit 1
            \\"$@" "$exe" "$dir"
            \\status=$?; rm -r "$dir"; exit $status
            ,
            "sh",
        });
        run_node.addArtifactArg(exe);
        run_node.addArgs(&.{ node orelse continue, "--no-warnings" });
        run_node.addFileArg(b.path("node.mjs"));
        run_node.expectStdOutEqual("ok\n");
        run_step.dependOn(&run_node.step);
    }
}

fn addFcloseThreadsTest(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const exe = b.addExecutable(.{
        .name = "fclose-threads",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("fclose_threads.c") });
    link_step.dependOn(&exe.step);

    const run = b.addSystemCommand(&(wasmtime_preview3 ++ [_][]const u8{ "-W", "component-model-threading=y" }));
    run.addArtifactArg(exe);
    run.expectStdOutEqual("ok\n");
    run_step.dependOn(&run.step);
}

fn addPathThreadsTest(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const exe = b.addExecutable(.{
        .name = "path-threads",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("path_threads.c") });
    // It fills its memory.
    exe.max_memory = 64 << 20;
    link_step.dependOn(&exe.step);

    const run = b.addSystemCommand(&.{ "sh", "-c", run_with_folder, "sh" });
    run.addArtifactArg(exe);
    run.addArg("");
    run.addArgs(&wasmtime_preview3);
    // Only with a timeout, Wasmtime lets other threads run while a thread waits for a file.
    run.addArgs(&.{ "-W", "component-model-threading=y,timeout=60s" });
    run.expectStdOutEqual("ok\n");
    run_step.dependOn(&run.step);
}

/// With the same files as the test for musl.
fn addExitTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| for ([_]bool{ false, true }) |is_too_late| {
        const exe = b.addExecutable(.{
            .name = b.fmt("{s}-{t}", .{ if (is_too_late) "exit-too-late" else "exit", os_tag }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("../musl_start/exit.c"),
            .flags = if (is_too_late) &.{"-DFIRST_CALL_IS_TOO_LATE"} else &.{},
        });
        if (!is_too_late) exe.root_module.addCSourceFile(.{
            .file = b.path("../musl_start/exit.cpp"),
            .flags = &.{ "-fno-exceptions", "-fno-threadsafe-statics" },
        });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe, null) else b.addRunArtifact(exe);
        run.expectStdOutEqual("ok\n");
        run_step.dependOn(&run.step);
    };
}

fn addSetjmpTests(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
) void {
    const no_libc = b.addExecutable(.{
        .name = "exception-feature-no-libc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("exception_feature_no_libc.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasip2,
                .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
            }),
            .optimize = optimize,
        }),
    });
    link_step.dependOn(&no_libc.step);
    const run_no_libc = b.addRunArtifact(no_libc);
    run_step.dependOn(&run_no_libc.step);

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        for ([_]struct { name: []const u8, use_lld: bool, lto: std.zig.LtoMode }{
            .{ .name = "lld", .use_lld = true, .lto = .none },
            .{ .name = "no-lld", .use_lld = false, .lto = .none },
            .{ .name = "full-lto", .use_lld = true, .lto = .full },
            .{ .name = "thin-lto", .use_lld = true, .lto = .thin },
        }) |variant| {
            const exe = b.addExecutable(.{
                .name = b.fmt("setjmp-{t}-{s}", .{ os_tag, variant.name }),
                .root_module = b.createModule(.{
                    .target = b.resolveTargetQuery(.{
                        .cpu_arch = .wasm32,
                        .os_tag = os_tag,
                        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
                    }),
                    .optimize = optimize,
                }),
                .use_lld = variant.use_lld,
            });
            exe.lto = variant.lto;
            exe.root_module.addCSourceFile(.{
                .file = b.path("setjmp.c"),
                .flags = &.{ "-mllvm", "-wasm-enable-sjlj" },
            });
            exe.root_module.linkSystemLibrary("setjmp", .{});
            exe.rdynamic = true;
            link_step.dependOn(&exe.step);

            const run = if (os_tag == .wasip2)
                b.addRunArtifact(exe)
            else
                addRunPreview3(b, exe, null);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);
        }
    }

    const workaround = b.addExecutable(.{
        .name = "setjmp-external-tag",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasip2,
                .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
            }),
            .optimize = optimize,
        }),
    });
    workaround.root_module.addCSourceFile(.{
        .file = b.path("setjmp.c"),
        .flags = &.{ "-mllvm", "-wasm-enable-sjlj" },
    });
    workaround.root_module.addCSourceFile(.{ .file = b.path("setjmp_tag.c") });
    workaround.root_module.linkSystemLibrary("setjmp", .{});
    link_step.dependOn(&workaround.step);

    const run_workaround = b.addRunArtifact(workaround);
    run_workaround.expectStdOutEqual("ok\n");
    run_step.dependOn(&run_workaround.step);
}
