const std = @import("std");

extern fn run() c_int;

// Needs memory on the stack.
fn digits(buffer: []u8, value: c_int) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}\n", .{value}) catch unreachable;
}

export fn print() void {
    var buffer: [16]u8 = undefined;
    std.debug.print("{s}", .{digits(&buffer, run())});
}
