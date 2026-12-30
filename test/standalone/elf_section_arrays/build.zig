const std = @import("std");

/// The linker for ELF that Debug builds use for Zig code without LLVM, also with LLVM.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    for ([_]bool{ false, true }) |use_llvm| for ([_]bool{ false, true }) |pie| {
        const exe = b.addExecutable(.{
            .name = b.fmt("arrays-{s}{s}", .{ if (use_llvm) "llvm" else "selfhosted", if (pie) "-pie" else "" }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .target = target,
                .optimize = .debug,
                .link_libc = true,
            }),
            .linkage = .static,
            .use_llvm = use_llvm,
            .use_lld = false,
        });
        exe.use_new_linker = false;
        exe.pie = pie;
        exe.root_module.addCSourceFile(.{ .file = b.path("entries.c") });

        const run = b.addRunArtifact(exe);
        run.expectStdOutEqual("4 numbers 202, 2 variables 12, 3 constructors\nend\n");
        run.expectExitCode(0);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    };
}
