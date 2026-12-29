//! Reads musl's list of its public symbols, and prints an assembly file that needs each of them.

const std = @import("std");

/// musl has these only in its dynamic linker, which isn't part of a static program.
const not_static = [_][]const u8{
    "__dls2b",
    "__dls3",
    "__dlstart",
    "_dl_debug_addr",
    "_dl_debug_state",
    "_dlstart",
    "_dlstart_data",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const list = try std.Io.Dir.cwd().readFileAlloc(io, args[1], init.arena.allocator(), .unlimited);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const w = &stdout.interface;
    // The linker only looks at what the program needs, and that starts at `main`.
    try w.writeAll(".data\n.globl main\nmain:\n");
    var count: usize = 0;
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    next: while (lines.next()) |line| {
        const name = std.mem.cutSuffix(u8, std.mem.trim(u8, line, " \t"), ":") orelse continue;
        for (not_static) |other| if (std.mem.eql(u8, name, other)) continue :next;
        try w.print(".dc.a {s}\n", .{name});
        count += 1;
    }
    if (count < 1000) return error.ListTooShort;
    try w.flush();
}
