//! Files change while the compiler uses them. The next build must not take the result of the one before
//! from the cache.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const main = b.addExecutable(.{
        .name = "main",
        .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = b.graph.host }),
    });
    const maker = b.addExecutable(.{
        .name = "maker",
        .root_module = b.createModule(.{
            .root_source_file = std.Build.LazyPath.zig_lib.path(b, "compiler/Maker.zig"),
            .target = b.graph.host,
        }),
    });
    for ([_][]const u8{ "zig", "c", "object", "run" }) |test_name| {
        const run = b.addRunArtifact(main);
        run.addFileArg(.zig_exe);
        run.addDirectoryArg(.zig_lib);
        run.addArg(test_name);
        if (std.mem.eql(u8, test_name, "run")) run.addArtifactArg(maker);
        run.setCwd(b.tmpPath());
        run.has_side_effects = true;
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}
