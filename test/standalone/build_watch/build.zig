//! `zig build --watch` starts a new update when a source file changes, even if the compiler crashed
//! or refused its arguments. `compiler.zig` is in place of the compiler, and `main.zig` changes the
//! source files.

const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    switch (builtin.os.tag) {
        .linux, .windows, .macos => {},
        else => return, // `--watch` does not work there, or is not tested.
    }

    const run = b.addRunArtifact(addProgram(b, "main", b.path("main.zig")));
    run.addArtifactArg(addProgram(b, "maker", std.Build.LazyPath.zig_lib.path(b, "compiler/Maker.zig")));
    run.addArtifactArg(addProgram(b, "compiler", b.path("compiler.zig")));
    run.addArg(b.graph.zig_exe);
    run.addDirectoryArg(.zig_lib);
    run.setCwd(b.tmpPath());
    run.has_side_effects = true;
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

fn addProgram(b: *std.Build, name: []const u8, root: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .root_source_file = root, .target = b.graph.host }),
    });
}
