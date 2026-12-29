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

    // Without `single_threaded = false`, both threads would use the same variable.
    const shared = addTest(b, optimize, .{ .name = "shared", .source = "separate.cpp" });
    shared.expect_errors = .{
        .contains = "error: threads could share thread-local variables; compile and link with -pthread, " ++
            "or with -fno-single-threaded if it is not zig cc",
    };
    // Without this, the program is not linked.
    _ = shared.getEmittedBin();
    link_step.dependOn(&shared.step);
    run_step.dependOn(&shared.step);

    for ([_]struct { TestOptions, []const u8 }{
        .{
            .{ .name = "threaded", .single_threaded = false, .flags = &.{ "-DCOOP_THREADS", "-fno-exceptions" } },
            "worker tls dtor ok\n",
        },
        .{
            .{ .name = "separate", .source = "separate.cpp", .single_threaded = false },
            "destroyed: from the thread\ninitial\ndestroyed: initial\n",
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
        addThreadedRun(b, run_step, exe, expected);
    }

    // libc++abi has thread-local variables too, also if the program is only linked.
    const threaded: TestOptions = .{ .single_threaded = false, .flags = &.{ "-DCOOP_THREADS", "-fno-exceptions" } };
    const object = b.addObject(.{ .name = "object", .root_module = createModule(b, optimize, threaded) });
    object.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = threaded.flags });
    const linked = b.addExecutable(.{ .name = "linked", .root_module = createModule(b, optimize, threaded) });
    linked.root_module.addObject(object);
    link_step.dependOn(&linked.step);
    addThreadedRun(b, run_step, linked, "worker tls dtor ok\n");
}

fn addThreadedRun(b: *std.Build, run_step: *std.Build.Step, exe: *std.Build.Step.Compile, expected: []const u8) void {
    const run = b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-more-async-builtins=y,component-model-threading=y",
        "-S",
        "p3=y,inherit-network=y,allow-ip-name-lookup=y",
    });
    run.addArtifactArg(exe);
    run.expectStdOutEqual(expected);
    run_step.dependOn(&run.step);
}

const TestOptions = struct {
    name: []const u8 = "",
    source: []const u8 = "main.cpp",
    os_tag: std.Target.Os.Tag = .wasip3,
    single_threaded: bool = true,
    exceptions: bool = false,
    flags: []const []const u8 = &.{"-fno-exceptions"},
};

fn addTest(b: *std.Build, optimize: std.builtin.OptimizeMode, options: TestOptions) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{ .name = options.name, .root_module = createModule(b, optimize, options) });
    exe.root_module.addCSourceFile(.{ .file = b.path(options.source), .flags = options.flags });
    return exe;
}

fn createModule(b: *std.Build, optimize: std.builtin.OptimizeMode, options: TestOptions) *std.Build.Module {
    return b.createModule(.{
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
    });
}
