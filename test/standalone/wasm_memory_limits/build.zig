const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const wasm32_wasi = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const wasm32_freestanding = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm64_freestanding = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
    });

    const grow = b.addExecutable(.{
        .name = "growable-heap",
        .root_module = b.createModule(.{
            .target = wasm32_wasi,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_lld = false,
    });
    grow.initial_memory = 32 * 1024 * 1024;
    grow.max_memory = 4 * 1024 * 1024 * 1024;
    grow.root_module.addCSourceFile(.{ .file = b.path("grow.c") });

    const memory4g = b.addExecutable(.{
        .name = "memory-4g",
        .root_module = b.createModule(.{
            .root_source_file = b.path("empty.zig"),
            .target = wasm32_freestanding,
            .optimize = optimize,
        }),
        .use_lld = false,
    });
    memory4g.entry = .disabled;
    memory4g.initial_memory = 4 * 1024 * 1024 * 1024;
    memory4g.max_memory = 4 * 1024 * 1024 * 1024;

    const memory64 = b.addExecutable(.{
        .name = "memory-64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("empty.zig"),
            .target = wasm64_freestanding,
            .optimize = optimize,
        }),
        .use_lld = false,
    });
    memory64.entry = .disabled;
    memory64.initial_memory = 4 * 1024 * 1024 * 1024;
    memory64.max_memory = std.math.maxInt(u64) - (std.wasm.page_size - 1);

    const too_large = invalidMemoryCommand(b, "--max-memory=4295032832");
    too_large.expectExitCode(1);
    too_large.expectStdErrMatch("maximum memory value 4295032832 exceeds maximum 4294967296");

    const unaligned = invalidMemoryCommand(b, "--initial-memory=65537");
    unaligned.expectExitCode(1);
    unaligned.expectStdErrMatch("initial memory value 65537 is not 65536-byte aligned");

    const run = b.addRunArtifact(grow);
    const run_step = b.step("run", "Run memory limit tests");
    run_step.dependOn(&run.step);
    run_step.dependOn(&memory4g.step);
    run_step.dependOn(&memory64.step);
    run_step.dependOn(&too_large.step);
    run_step.dependOn(&unaligned.step);
    b.default_step = run_step;
}

fn invalidMemoryCommand(b: *std.Build, option: []const u8) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-fno-lld",
        "-fno-entry",
        option,
    });
    command.addFileArg(b.path("empty.zig"));
    _ = command.addPrefixedOutputFileArg("-femit-bin=", "invalid.wasm");
    return command;
}
