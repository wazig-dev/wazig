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
        for ([_]std.zig.LtoMode{.none}) |lto| {
            const exe = addExecutable(b, target, optimize, b.fmt("eh-{t}-{t}", .{ os_tag, lto }));
            exe.lto = lto;
            link_step.dependOn(&exe.step);
            addRun(b, run_step, exe, os_tag);
        }

        const no_lld = addExecutable(b, target, optimize, b.fmt("eh-{t}-no-lld", .{os_tag}));
        no_lld.use_lld = false;
        link_step.dependOn(&no_lld.step);
        addRun(b, run_step, no_lld, os_tag);

        const archive = b.addLibrary(.{
            .linkage = .static,
            .name = b.fmt("eh-archive-{t}", .{os_tag}),
            .root_module = createModule(b, target, optimize),
            .use_lld = false,
        });
        archive.root_module.addCSourceFile(.{ .file = b.path("exceptions.cpp"), .flags = &.{"-fwasm-exceptions"} });

        const archive_exe = b.addExecutable(.{
            .name = b.fmt("eh-{t}-archive-no-lld", .{os_tag}),
            .root_module = createModule(b, target, optimize),
            .use_lld = false,
        });
        archive_exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = &.{"-fwasm-exceptions"} });
        archive_exe.root_module.export_symbol_names = &.{"__cpp_exception"};
        archive_exe.root_module.linkLibrary(archive);
        link_step.dependOn(&archive_exe.step);
        addRun(b, run_step, archive_exe, os_tag);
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

fn addExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = createModule(b, target, optimize),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = &.{"-fwasm-exceptions"} });
    exe.root_module.addCSourceFile(.{ .file = b.path("exceptions.cpp"), .flags = &.{"-fwasm-exceptions"} });
    return exe;
}

fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
}

fn addRun(
    b: *std.Build,
    run_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    os_tag: std.Target.Os.Tag,
) void {
    const run = if (os_tag == .wasip3) b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y",
        "-S",
        "p3=y,inherit-network=y,allow-ip-name-lookup=y",
    }) else b.addRunArtifact(exe);
    if (os_tag == .wasip3) run.addArtifactArg(exe);
    run.expectStdOutEqual("caught: boom\nrethrown: 42\n");
    run_step.dependOn(&run.step);
}
