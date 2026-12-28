//! Links a thin archive, and again after its member changed. The archive itself stays the same, so
//! this fails if the cache does not know the member. Only `zig build` uses that cache.

const std = @import("std");

const build_file =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const module = b.createModule(.{
    \\        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
    \\    });
    \\    module.addObjectFile(b.path("main.o"));
    \\    module.addObjectFile(b.path("lib.a"));
    \\    const exe = b.addExecutable(.{ .name = "program", .root_module = module });
    \\    exe.entry = .disabled;
    \\    exe.use_lld = b.option(bool, "lld", "Use LLD").?;
    \\    b.installArtifact(exe);
    \\}
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    const zig = try cwd.realPathFileAlloc(io, args[1], arena);

    var random: [8]u8 = undefined;
    io.random(&random);
    const dir_path = try std.fmt.allocPrint(arena, "thin-{x}", .{&random});
    var dir = try cwd.createDirPathOpen(io, dir_path, .{});
    defer cwd.deleteTree(io, dir_path) catch {};
    defer dir.close(io);
    try dir.createDirPath(io, "objects");
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = build_file });
    try cwd.copyFile(args[2], dir, "main.o", io, .{});

    var stdout_buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    for ([_][]const u8{ "-Dlld=false", "-Dlld=true" }, 0..) |linker, i| {
        for (args[3..], 0..) |object, j| {
            try cwd.copyFile(object, dir, "objects/member.o", io, .{});
            if (i == 0 and j == 0) _ = try execute(init, dir, &.{ zig, "ar", "rcs", "--thin", "lib.a", "objects/member.o" });
            _ = try execute(init, dir, &.{ zig, "build", linker });
            const result = try execute(init, dir, &.{ "wasmtime", "run", "--invoke", "run", "zig-out/bin/program.wasm" });
            if (i + j != 0) try stdout.interface.writeByte(' ');
            try stdout.interface.writeAll(std.mem.trimEnd(u8, result, "\r\n"));
        }
    }
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn execute(init: std.process.Init, dir: std.Io.Dir, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(init.arena.allocator(), init.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    switch (result.term) {
        .exited => |code| if (code == 0) return result.stdout,
        else => {},
    }
    std.log.err("{s} failed: {s}", .{ argv[1], result.stderr });
    std.process.exit(1);
}
