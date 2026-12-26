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

        // Running Preview 3 components needs Wasmtime's component-model async flags, which the
        // generic `-fwasmtime` runner doesn't pass; link-only coverage for that target.
        if (os_tag == .wasip3) continue;

        const run = b.addRunArtifact(exe);
        run.expectStdOutEqual("caught: boom\nrethrown: 42\n");
        run_step.dependOn(&run.step);
    }
}
