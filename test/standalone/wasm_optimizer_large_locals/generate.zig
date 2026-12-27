const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var file = try std.Io.Dir.cwd().createFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(init.io, &buffer);
    const writer = &file_writer.interface;

    try writer.writeAll(
        \\.functype check () -> (i32)
        \\.section .text.check,"",@
        \\.globl check
        \\.type check,@function
        \\check:
        \\ .functype check () -> (i32)
        \\ .local
    );
    for (0..50_001) |i| {
        if (i != 0) try writer.writeAll(",");
        try writer.writeAll(" i32");
    }
    try writer.writeAll(
        \\
        \\ i32.const 0
        \\ end_function
        \\
    );
    try file_writer.end();
}
