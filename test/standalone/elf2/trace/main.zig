const std = @import("std");

extern fn callFromC(callback: *const fn () callconv(.c) void) void;

fn callback() callconv(.c) void {
    std.debug.dumpCurrentStackTrace(.{});
}

pub fn main() void {
    callFromC(&callback);
}
