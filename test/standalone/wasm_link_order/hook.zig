const std = @import("std");

var calls: u32 = 0;

export fn hook() void {
    calls += 1;
}

pub fn main(init: std.process.Init) !void {
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    try stdout.interface.print("hook called {} times\n", .{calls});
}
