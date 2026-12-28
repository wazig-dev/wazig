//! Checks which strings a file has. Those that start with an exclamation mark must be missing.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    for (args[2..]) |arg| {
        const missing = arg[0] == '!';
        const string = if (missing) arg[1..] else arg;
        if ((std.mem.find(u8, bytes, string) == null) != missing) {
            std.log.err("{s} {s} '{s}'", .{ args[1], if (missing) "has" else "lacks", string });
            std.process.exit(1);
        }
    }
}
