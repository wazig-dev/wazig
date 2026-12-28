//! Checks that two files are the same.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    const first = try cwd.readFileAlloc(init.io, args[1], arena, .unlimited);
    const second = try cwd.readFileAlloc(init.io, args[2], arena, .unlimited);
    const index = std.mem.findDiff(u8, first, second) orelse return;
    std.log.err("{s} and {s} differ at byte {d}", .{ args[1], args[2], index });
    std.process.exit(1);
}
