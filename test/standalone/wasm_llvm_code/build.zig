//! Tests that the linker does not undo what LLVM did, and that release builds are small.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const check = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("check.zig"), .target = b.graph.host }),
    });
    const run_step = b.step("run", "Check and run the programs");
    const link_step = b.step("link", "Check the programs without running them");
    run_step.dependOn(link_step);
    b.default_step = link_step; // Running needs Wasmtime.

    // Only our own linker has an optimizer. It runs for Zig code that was compiled without LLVM, and
    // then sees the C code too. `volatile` loads and stores of shared memory must stay as they are.
    for ([_]bool{ false, true }) |with_zig| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,             "build-exe",
            "-fno-lld",                  "-target",
            "wasm32-freestanding",       "-mcpu=generic+atomics+bulk_memory",
            "--import-memory",           "--shared-memory",
            "--max-memory=16777216",     "-fno-entry",
            b.fmt("-O{t}", .{optimize}),
        });
        if (with_zig) {
            link.addArg("-fno-llvm");
            link.addFileArg(b.path("mixed.zig"));
        }
        link.addArgs(&.{ "-cflags", "-O2", "-fno-sanitize=undefined", "--" });
        link.addFileArg(b.path("volatile.c"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "volatile.wasm");
        const checks = [_][]const []const u8{
            &.{ "wait_for_flag", "0340", "280200" }, // The load is in the loop.
            &.{ "load_twice", "280200", "280200" },
            &.{ "store_three", "360200", "360200", "360204" },
            &.{ "copy_once", "fc0a0000" }, // memory.copy
        };
        for (checks[0..if (with_zig) 4 else 3]) |args| {
            const run = b.addRunArtifact(check);
            run.addArg("code");
            run.addFileArg(wasm);
            run.addArgs(args);
            run.expectExitCode(0);
            link_step.dependOn(&run.step);
        }
    }

    for ([_][]const u8{ "-flld", "-fno-lld" }) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,             "build-exe",
            linker,                      "-target",
            "wasm32-freestanding",       "-fno-entry",
            b.fmt("-O{t}", .{optimize}), "-fno-strip",
        });
        link.addFileArg(b.path("noinline.c"));
        const run = b.addRunArtifact(check);
        run.addArg("names");
        run.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "noinline.wasm"));
        run.addArgs(&.{ "first", "second", "third" });
        run.expectExitCode(0);
        link_step.dependOn(&run.step);
    }

    // Both linkers leave out the padding of numbers in stripped programs.
    const size = b.addRunArtifact(check);
    size.addArg("size");
    for ([_][]const u8{ "-fno-lld", "-flld" }) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe",                 linker,    "-target",
            "wasm32-wasi",   b.fmt("-O{t}", .{optimize}), "-fstrip", "-lc",
        });
        link.addFileArg(b.path("hello.c"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "hello.wasm");
        size.addFileArg(wasm);

        const run = b.addSystemCommand(&.{ "wasmtime", "run" });
        run.addFileArg(wasm);
        run.expectStdOutEqual("42 0.500000 text\n");
        run_step.dependOn(&run.step);
    }
    size.expectExitCode(0);
    link_step.dependOn(&size.step);
}
