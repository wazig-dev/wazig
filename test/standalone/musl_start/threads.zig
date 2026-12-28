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

    // These are calls of `fmaf` and `fma` if the CPU has no instruction for them.
    var x: f32 = 2;
    var y: f64 = 2;
    _ = .{ &x, &y };
    if (@mulAdd(f32, x, x, 1) != 5 or @mulAdd(f64, y, y, 1) != 5) return error.WrongMulAdd;
}
