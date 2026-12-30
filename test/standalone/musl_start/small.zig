const std = @import("std");

pub const panic = std.debug.no_panic;

pub export fn main() c_int {
    return @intFromBool(std.c.write(1, "hi\n", 3) != 3);
}
