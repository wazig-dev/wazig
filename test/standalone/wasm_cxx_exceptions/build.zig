const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const link_step = b.step("link", "Link C++ code that throws and catches exceptions");
    const run_step = b.step("run", "Run the executables");
    b.default_step = link_step;

    const target_with_exceptions = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
    const feature_only = b.addObject(.{
        .name = "feature-only",
        .root_module = b.createModule(.{
            .target = target_with_exceptions,
            .optimize = optimize,
        }),
    });
    feature_only.root_module.addCSourceFile(.{ .file = b.path("feature_only.c") });
    link_step.dependOn(&feature_only.step);
    run_step.dependOn(&feature_only.step);

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = os_tag,
            .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
        });
        const exe = b.addExecutable(.{
            .name = b.fmt("eh-{t}", .{os_tag}),
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = true,
            }),
        });
        exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = &.{"-fwasm-exceptions"} });
        link_step.dependOn(&exe.step);

        const run = if (os_tag == .wasip3) run: {
            const run = b.addSystemCommand(&.{
                "wasmtime",
                "run",
                "-W",
                "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y",
                "-S",
                "p3=y,inherit-network=y,allow-ip-name-lookup=y",
            });
            run.addArtifactArg(exe);
            break :run run;
        } else b.addRunArtifact(exe);
        run.expectStdOutEqual("caught: boom\nrethrown: 42\n");
        run_step.dependOn(&run.step);
    }

    const auto_feature = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-fwasm-exceptions",
        switch (optimize) {
            .debug => "-O0",
            .safe, .fast => "-O2",
            .small => "-Os",
        },
    });
    auto_feature.addFileArg(b.path("main.cpp"));
    auto_feature.addArg("-o");
    const auto_feature_wasm = auto_feature.addOutputFileArg("auto-feature.wasm");
    const run_auto_feature = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_auto_feature.addFileArg(auto_feature_wasm);
    run_auto_feature.expectStdOutEqual("caught: boom\nrethrown: 42\n");
    run_step.dependOn(&run_auto_feature.step);

    const explicitly_disabled = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic-exception_handling",
        "-fwasm-exceptions",
        "-c",
    });
    explicitly_disabled.addFileArg(b.path("main.cpp"));
    explicitly_disabled.addArgs(&.{ "-o", "/dev/null" });
    explicitly_disabled.expectExitCode(1);
    explicitly_disabled.expectStdErrMatch("-fwasm-exceptions requires the exception_handling CPU feature");
    run_step.dependOn(&explicitly_disabled.step);

    const sjlj = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-mllvm",
        "-wasm-enable-sjlj",
        "-c",
    });
    sjlj.addFileArg(b.path("sjlj.c"));
    sjlj.addArg("-o");
    _ = sjlj.addOutputFileArg("sjlj.o");
    run_step.dependOn(&sjlj.step);

    const legacy = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-fwasm-exceptions",
        "-mllvm",
        "-wasm-use-legacy-eh=true",
        "-c",
    });
    legacy.addFileArg(b.path("main.cpp"));
    legacy.addArg("-o");
    _ = legacy.addOutputFileArg("legacy.o");
    run_step.dependOn(&legacy.step);
}
