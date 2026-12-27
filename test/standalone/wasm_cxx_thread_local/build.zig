const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link C++ thread-local destructor tests");
    const run_step = b.step("run", "Run C++ thread-local destructor tests");
    b.default_step = link_step;

    const single = addTest(b, optimize, .{ .name = "single", .os_tag = .wasip2 });
    link_step.dependOn(&single.step);
    const run_single = b.addRunArtifact(single);
    run_single.expectStdOutEqual("single tls dtor ok\n");
    run_step.dependOn(&run_single.step);

    for ([_]struct { TestOptions, []const u8 }{
        .{
            .{ .name = "threaded", .single_threaded = false, .flags = &.{ "-DCOOP_THREADS", "-fno-exceptions" } },
            "worker tls dtor ok\n",
        },
        .{
            .{ .name = "shared", .source = "shared.cpp" },
            "from the thread\ndestroyed: from the thread\n",
        },
        .{
            .{
                .name = "terminate",
                .source = "terminate.cpp",
                .single_threaded = false,
                .exceptions = true,
                .flags = &.{"-fwasm-exceptions"},
            },
            "terminated: boom\n",
        },
    }) |case| {
        const options, const expected = case;
        const exe = addTest(b, optimize, options);
        link_step.dependOn(&exe.step);
        const run = b.addSystemCommand(&.{
            "wasmtime",
            "run",
            "-W",
            "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y,component-model-threading=y",
            "-S",
            "p3=y,inherit-network=y,allow-ip-name-lookup=y",
        });
        run.addArtifactArg(exe);
        run.expectStdOutEqual(expected);
        run_step.dependOn(&run.step);
    }
}

const TestOptions = struct {
    name: []const u8,
    source: []const u8 = "main.cpp",
    os_tag: std.Target.Os.Tag = .wasip3,
    single_threaded: bool = true,
    exceptions: bool = false,
    flags: []const []const u8 = &.{"-fno-exceptions"},
};

fn addTest(b: *std.Build, optimize: std.builtin.OptimizeMode, options: TestOptions) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = options.name,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = options.os_tag,
                .cpu_features_add = if (options.exceptions)
                    std.Target.wasm.featureSet(&.{.exception_handling})
                else
                    .empty,
            }),
            .optimize = optimize,
            .single_threaded = options.single_threaded,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path(options.source), .flags = options.flags });
    return exe;
}
