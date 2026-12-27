const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link C++ thread-local destructor tests");
    const run_step = b.step("run", "Run C++ thread-local destructor tests");
    b.default_step = link_step;

    const single = addTest(b, "single", .wasip2, optimize, true, &.{"-fno-exceptions"});
    link_step.dependOn(&single.step);
    const run_single = b.addRunArtifact(single);
    run_single.expectStdOutEqual("single tls dtor ok\n");
    run_step.dependOn(&run_single.step);

    const threaded = addTest(b, "threaded", .wasip3, optimize, false, &.{ "-DCOOP_THREADS", "-fno-exceptions" });
    link_step.dependOn(&threaded.step);
    const run_threaded = b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y,component-model-threading=y",
        "-S",
        "p3=y,inherit-network=y,allow-ip-name-lookup=y",
    });
    run_threaded.addArtifactArg(threaded);
    run_threaded.expectStdOutEqual("worker tls dtor ok\n");
    run_step.dependOn(&run_threaded.step);
}

fn addTest(
    b: *std.Build,
    name: []const u8,
    os_tag: std.Target.Os.Tag,
    optimize: std.builtin.OptimizeMode,
    single_threaded: bool,
    flags: []const []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = os_tag,
            }),
            .optimize = optimize,
            .single_threaded = single_threaded,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = flags });
    return exe;
}
