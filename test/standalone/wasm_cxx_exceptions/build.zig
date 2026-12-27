const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const link_step = b.step("link", "Link C++ code that throws and catches exceptions");
    const run_step = b.step("run", "Run the executables");
    b.default_step = link_step;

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
