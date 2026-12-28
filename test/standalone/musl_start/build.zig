//! Programs with musl start, and their threads work.

const std = @import("std");

const Test = enum { run, compile };

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const all_targets = b.option(bool, "all-targets", "Also build for the targets that need QEMU") orelse false;
    const targets = [_]struct { std.Target.Query, Test }{
        .{ .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }, .run },
        .{ .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl }, .run },
        .{ .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .musleabihf }, .compile },
    };
    for (targets) |target| addTest(b, test_step, target[0], target[1]);
    if (all_targets) for ([_]struct { std.Target.Cpu.Arch, std.Target.Abi }{
        .{ .aarch64, .musl },     .{ .aarch64_be, .musl },  .{ .loongarch64, .musl },
        .{ .mips, .musleabihf },  .{ .mips64, .muslabi64 }, .{ .powerpc, .musleabihf },
        .{ .powerpc64, .musl },   .{ .powerpc64le, .musl }, .{ .riscv32, .musl },
        .{ .riscv64, .musl },     .{ .s390x, .musl },       .{ .thumb, .musleabihf },
        .{ .armeb, .musleabihf }, .{ .arm, .musleabi },
    }) |target| {
        addTest(b, test_step, .{ .cpu_arch = target[0], .os_tag = .linux, .abi = target[1] }, .run);
    };
}

fn addTest(b: *std.Build, test_step: *std.Build.Step, query: std.Target.Query, what: Test) void {
    const target = b.resolveTargetQuery(query);
    for ([_]std.builtin.OptimizeMode{ .debug, .safe }) |optimize| {
        const zig_program = b.addExecutable(.{
            .name = "threads-zig",
            .root_module = b.createModule(.{
                .root_source_file = b.path("threads.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const c_program = b.addExecutable(.{
            .name = "threads-c",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        c_program.root_module.addCSourceFile(.{ .file = b.path("threads.c") });
        for ([_]*std.Build.Step.Compile{ zig_program, c_program }) |program| {
            switch (what) {
                .compile => program.getEmittedBin().addStepDependencies(test_step),
                .run => {
                    const run = b.addRunArtifact(program);
                    // Linux on x86_64 also runs programs for x86.
                    const host = &b.graph.host.result;
                    const is_native = host.os.tag == .linux and host.cpu.arch == .x86_64 and target.result.cpu.arch.isX86();
                    run.skip_foreign_checks = !is_native;
                    run.expectExitCode(0);
                    test_step.dependOn(&run.step);
                },
            }
        }
    }
}
