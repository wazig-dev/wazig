const std = @import("std");

const five: u32 = 5;
var six: u32 = 6;
fn seven() u32 {
    return 7;
}

threadlocal var number: u64 = 0x1122334455667788;
threadlocal var zero: u32 = 0;
threadlocal var to_constant: *const u32 = &five;
threadlocal var to_variable: *u32 = &six;
threadlocal var to_function: *const fn () u32 = &seven;
threadlocal var slice: []const u8 = "eight";
threadlocal var array: [3]*const u32 = .{ &six, &five, &six };
threadlocal var aligned: u32 align(64) = 9;
threadlocal var in_section: *const u32 linksection("threads") = &five;

fn print(stdout: *std.Io.Writer) !void {
    try stdout.print("{x} {d}, ", .{ number, zero });
    try stdout.print("{d} {d} {d} {s} ", .{ to_constant.*, to_variable.*, to_function(), slice });
    try stdout.print("{d} {d} {d}, ", .{ array[0].*, array[1].*, array[2].* });
    try stdout.print("{d} {}, {d}\n", .{ aligned, std.mem.isAligned(@intFromPtr(&aligned), 64), in_section.* });

    // Another thread does not see this.
    number = 1;
    zero = 1;
    to_constant = &six;
    slice = "changed";
    array[1] = &six;
    aligned = 1;
    in_section = &six;
}

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try print(&stdout.interface);
    const thread = try std.Thread.spawn(.{}, print, .{&stdout.interface});
    thread.join();
    try print(&stdout.interface);
}
