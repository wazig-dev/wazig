const std = @import("std");

threadlocal var counter: u32 = 1;

fn increment(result: *u32) void {
    counter += 1;
    result.* = counter;
}

pub fn main() !void {
    var result: u32 = 0;
    const thread = try std.Thread.spawn(.{}, increment, .{&result});
    thread.join();
    if (result != 2 or counter != 1) return error.WrongThreadLocal;
}
