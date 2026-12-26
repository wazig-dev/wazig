const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    // These need 8, 9, 16, 17, and 32 bits.
    for ([_]u32{ 255, 256, 32768, 65536, std.math.maxInt(u32) }) |error_limit| {
        for ([_]std.lang.Optimize{ .debug, .fast }) |optimize| {
            const exe = b.addExecutable(.{
                .name = b.fmt("error_limit_{d}_{t}", .{ error_limit, optimize }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("main.zig"),
                    .target = b.graph.host,
                    .optimize = optimize,
                }),
            });
            exe.error_limit = error_limit;
            test_step.dependOn(&b.addRunArtifact(exe).step);

            // The self-hosted WebAssembly backend. This runs only with `-fwasmtime`.
            const wasm_exe = b.addExecutable(.{
                .name = b.fmt("error_limit_wasm_{d}_{t}", .{ error_limit, optimize }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("main.zig"),
                    .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
                    .optimize = optimize,
                }),
                .use_llvm = false,
                .use_lld = false,
            });
            wasm_exe.error_limit = error_limit;
            const wasm_run = b.addRunArtifact(wasm_exe);
            wasm_run.skip_foreign_checks = true;
            wasm_run.expectExitCode(0);
            test_step.dependOn(&wasm_run.step);
        }
    }

    // With a limit of 255, an error is one byte, so the last errors here don't fit.
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator, "var errors = [_]anyerror{ ") catch @panic("OOM");
    for (0..300) |i| source.print(b.allocator, "error.E{d}, ", .{i}) catch @panic("OOM");
    source.appendSlice(b.allocator,
        \\};
        \\pub fn main() u8 {
        \\    return @truncate(@intFromError(errors[0]) + comptime @intFromError(error.E299));
        \\}
        \\
    ) catch @panic("OOM");
    const too_many = b.addExecutable(.{
        .name = "error_limit_too_many",
        .root_module = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("too_many.zig", source.items),
            .target = b.graph.host,
        }),
    });
    too_many.error_limit = 255;
    too_many.expect_errors = .{ .contains = "error: ZCU used more errors than possible: used /?/, max 255" };
    test_step.dependOn(&too_many.step);
}
