const std = @import("std");

/// Which linker for ELF the compiler uses if it can't use LLD. Only the new one supports some CPUs, and only the
/// old one supports others. No program runs here, so nothing else than the compiler is necessary.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "build-obj -target aarch64-linux -fno-llvm -fincremental", null },
        .{ "build-obj -target aarch64-linux -fno-llvm", null },
        .{ "build-obj -target aarch64-linux -fllvm -fno-lld -fincremental", null },
        .{ "build-obj -target riscv64-linux -fllvm -fno-lld -fincremental", null },
        .{ "build-obj -target x86_64-linux -fno-llvm -fincremental -fnew-linker", null },
        .{ "build-obj -target x86_64-linux -fno-llvm -fincremental -fno-new-linker", null },
        .{ "build-obj -target loongarch64-linux -fllvm -fno-lld -fincremental", null },
        .{ "build-obj -target aarch64_be-linux -fno-llvm -fincremental", null },
        .{ "build-lib -target aarch64_be-linux -fno-llvm", null },
        // The old linker only adds the object to the archive.
        .{ "build-lib -target x86-linux -fllvm -fno-lld", null },
        .{
            "build-obj -target aarch64-linux -fno-llvm -fincremental -fnew-linker",
            "the new ELF linker does not support aarch64; use -fno-new-linker",
        },
        .{
            "build-obj -target aarch64-linux -fllvm -fnew-linker",
            "the new ELF linker does not support aarch64; use -fno-new-linker",
        },
        .{
            "build-obj -target loongarch64-linux -fllvm -fno-lld",
            "the old ELF linker does not support loongarch64; use -fnew-linker",
        },
        .{
            "build-obj -target arm-linux -fllvm -fno-lld -fincremental",
            "the old ELF linker does not support arm; use -fllvm -flld",
        },
        .{
            "build-obj -target powerpc64le-linux -fllvm -fnew-linker",
            "the new ELF linker does not support powerpc64le; use -fllvm -flld",
        },
        .{
            "build-obj -target aarch64_be-linux -fllvm -fno-lld",
            "the old ELF linker does not support aarch64_be; use -fllvm -flld",
        },
    }) |case| {
        const args, const maybe_error = case;
        const run = b.addSystemCommand(&.{b.graph.zig_exe});
        run.setName(args);
        run.setCwd(b.tmpPath()); // The compiler saves the state of incremental builds there.
        var it = std.mem.tokenizeScalar(u8, args, ' ');
        while (it.next()) |arg| run.addArg(arg);
        run.addFileArg(b.path("main.zig"));
        _ = run.addPrefixedOutputFileArg("-femit-bin=", "output");
        if (maybe_error) |message| {
            run.expectExitCode(1);
            run.expectStdErrEqual(b.fmt("error: {s}\n", .{message}));
        } else {
            run.expectExitCode(0);
        }
        test_step.dependOn(&run.step);
    }

    // No linker is necessary.
    const check = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-obj", "-target", "aarch64-linux", "-fno-llvm", "-fnew-linker", "-fno-emit-bin",
    });
    check.addFileArg(b.path("main.zig"));
    check.expectExitCode(0);
    test_step.dependOn(&check.step);
}
