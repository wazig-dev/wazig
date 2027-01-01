const std = @import("std");

extern fn entry(number: u32) u32;

export fn callback() void {
    std.debug.dumpCurrentStackTrace(.{});
}

pub fn main() void {
    if (entry(5) != 6) @panic("wrong result");
}
