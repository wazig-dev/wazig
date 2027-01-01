//! Starts threads for `thread_exports.c` and `thread_exports.zig`, with its own copy of `std.Thread`.
const std = @import("std");

extern fn run_thread(value: usize) ?*anyopaque;

var threads: [3]std.Thread = undefined;

fn run(value: usize) void {
    _ = run_thread(value);
}

export fn start_zig_threads(first_value: c_int) void {
    for (&threads, @intCast(first_value)..) |*thread, value| {
        thread.* = std.Thread.spawn(.{}, run, .{value}) catch unreachable;
    }
}

export fn join_zig_threads() void {
    for (threads) |thread| thread.join();
}
