const std = @import("std");

var counter: u32 = 0;

fn add() void {
    for (0..1000) |_| counter += 1;
}

pub fn main() !void {
    const a: std.Thread = try .spawn(.{}, add, .{});
    const b: std.Thread = try .spawn(.{}, add, .{});
    a.join();
    b.join();
}
