//! The same command has to make the same file each time. The analysis, the code generation, the linker and the
//! jobs that build its inputs run at the same time, so `check.zig` runs the compiler more than once.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const check = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("check.zig"), .target = b.graph.host }),
    });
    for ([_][]const []const u8{
        &.{ "-target", "x86_64-linux", "-fno-new-linker" },
        &.{ "-target", "x86_64-linux", "-fnew-linker" },
        &.{ "-target", "aarch64-linux" },

        &.{ "-target", "aarch64-macos" },
        &.{ "-target", "x86_64-windows" },
        &.{ "-target", "wasm32-wasi" },
    }) |args| {
        const run = b.addRunArtifact(check);
        run.addFileArg(.zig_exe);
        run.addDirectoryArg(.zig_lib);
        run.addFileArg(b.path("app.zig"));
        run.addArgs(args);
        run.setCwd(b.tmpPath());
        run.has_side_effects = true;
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }

    // The linker gets the objects in the order of the C files, and prefers the first weak definition.
    for ([_]bool{ false, true }) |use_new_linker| {
        const weak = b.addExecutable(.{
            .name = "weak",
            .root_module = b.createModule(.{
                .root_source_file = b.path("weak.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux }),
            }),
            .use_llvm = false,
            .use_lld = false,
        });
        weak.use_new_linker = use_new_linker;
        weak.root_module.addCSourceFiles(.{ .files = &.{ "first.c", "second.c" } });
        const run = b.addRunArtifact(weak);
        run.skip_foreign_checks = true;
        run.expectExitCode(1);
        test_step.dependOn(&run.step);
    }
}
