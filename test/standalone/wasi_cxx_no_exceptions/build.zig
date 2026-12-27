const std = @import("std");

const expected_output =
    \\vector=3 string=wazig stoi=42 any=7 variant=ok rtti=ok
    \\thread=ok
    \\
;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const link_step = b.step("link", "Link C++ without exceptions on WASI");
    const run_step = b.step("run", "Run C++ without exceptions on WASI");
    b.default_step = link_step;

    for ([_]std.Target.Os.Tag{ .wasi, .wasip2, .wasip3 }) |os_tag| {
        const exe = b.addExecutable(.{
            .name = b.fmt("no-exceptions-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(.{
                    .cpu_arch = .wasm32,
                    .os_tag = os_tag,
                }),
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = true,
                .single_threaded = os_tag != .wasip3,
            }),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("main.cpp"),
            .flags = if (os_tag == .wasip3) &.{"-DWASIP3"} else &.{},
        });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) addRunPreview3(b, exe) else b.addRunArtifact(exe);
        run.expectStdOutEqual(if (os_tag == .wasip3)
            expected_output
        else
            "vector=3 string=wazig stoi=42 any=7 variant=ok rtti=ok\n");
        run_step.dependOn(&run.step);
    }

    const throw_disabled = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasi",
        "-c",
    });
    throw_disabled.addFileArg(b.path("throw.cpp"));
    throw_disabled.addArgs(&.{ "-o", "/dev/null" });
    throw_disabled.expectExitCode(1);
    throw_disabled.expectStdErrMatch("cannot use 'throw' with exceptions disabled");
    link_step.dependOn(&throw_disabled.step);

    const explicit_no_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasi",
        "-fno-exceptions",
        "-Werror",
    });
    explicit_no_exceptions.addFileArg(b.path("main.cpp"));
    explicit_no_exceptions.addArg("-o");
    _ = explicit_no_exceptions.addOutputFileArg("explicit-no-exceptions.wasm");
    link_step.dependOn(&explicit_no_exceptions.step);

    const exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-fwasm-exceptions",
    });
    exceptions.addFileArg(b.path("exceptions.cpp"));
    exceptions.addArg("-o");
    const exceptions_wasm = exceptions.addOutputFileArg("exceptions.wasm");
    link_step.dependOn(&exceptions.step);

    const run_exceptions = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_exceptions.addFileArg(exceptions_wasm);
    run_exceptions.expectStdOutEqual("caught=42\n");
    run_step.dependOn(&run_exceptions.step);

    const response_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-target",
        "wasm32-wasi",
        "-lc++",
        "-cflags",
        "@exceptions.rsp",
        "--",
    });
    response_exceptions.setCwd(b.path("."));
    response_exceptions.addFileInput(b.path("exceptions.rsp"));
    response_exceptions.addFileArg(b.path("exceptions.cpp"));
    _ = response_exceptions.addPrefixedOutputFileArg("-femit-bin=", "response-exceptions.o");
    link_step.dependOn(&response_exceptions.step);

    const cxx_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-target",
        "wasm32-wasi",
        "-lc++",
        "-cflags",
        "-fcxx-exceptions",
        "--",
    });
    cxx_exceptions.addFileArg(b.path("exceptions.cpp"));
    _ = cxx_exceptions.addPrefixedOutputFileArg("-femit-bin=", "cxx-exceptions.o");
    link_step.dependOn(&cxx_exceptions.step);

    const config_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasi",
        "-c",
    });
    config_exceptions.addPrefixedFileArg("--config=", b.path("exceptions.cfg"));
    config_exceptions.addFileArg(b.path("exceptions.cpp"));
    config_exceptions.addArg("-o");
    _ = config_exceptions.addOutputFileArg("config-exceptions.o");
    link_step.dependOn(&config_exceptions.step);

    const ignored_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasi",
        "-fignore-exceptions",
        "-c",
    });
    ignored_exceptions.addFileArg(b.path("throw.cpp"));
    ignored_exceptions.addArg("-o");
    _ = ignored_exceptions.addOutputFileArg("ignored-exceptions.o");
    link_step.dependOn(&ignored_exceptions.step);

    const target_with_exceptions = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
    const target_without_exceptions = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
    });

    addMixedTargetTest(
        b,
        link_step,
        run_step,
        optimize,
        "root-exceptions-child-without",
        target_with_exceptions,
        target_without_exceptions,
        "guarded.cpp",
        "guarded=107\n",
    );
    addMixedTargetTest(
        b,
        link_step,
        run_step,
        optimize,
        "root-without-child-exceptions",
        target_without_exceptions,
        target_with_exceptions,
        "vector_child.cpp",
        "child-vector=3\n",
    );
}

fn addMixedTargetTest(
    b: *std.Build,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    root_target: std.Build.ResolvedTarget,
    child_target: std.Build.ResolvedTarget,
    cxx_source: []const u8,
    expected_stdout: []const u8,
) void {
    const child = b.createModule(.{
        .root_source_file = b.path("child.zig"),
        .target = child_target,
        .optimize = optimize,
    });
    child.addCSourceFile(.{ .file = b.path(cxx_source) });

    const root = b.createModule(.{
        .root_source_file = b.path("module_root.zig"),
        .target = root_target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    root.addImport("child", child);

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = root,
    });
    link_step.dependOn(&exe.step);

    const run = b.addRunArtifact(exe);
    run.expectStdOutEqual(expected_stdout);
    run_step.dependOn(&run.step);
}

fn addRunPreview3(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y,component-model-threading=y",
        "-S",
        "p3=y,inherit-network=y,allow-ip-name-lookup=y",
    });
    run.addArtifactArg(exe);
    return run;
}
