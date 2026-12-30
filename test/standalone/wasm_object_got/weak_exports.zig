//! Several exports have the same name. A strong one wins, and otherwise the first one.

const std = @import("std");

const one: u32 = 1;
const two: u32 = 2;

fn returnOne() callconv(.c) u32 {
    return 1;
}

fn returnTwo() callconv(.c) u32 {
    return 2;
}

comptime {
    @export(&two, .{ .name = "strong_data", .linkage = .strong });
    @export(&one, .{ .name = "strong_data", .linkage = .weak });
    @export(&returnTwo, .{ .name = "strong_function", .linkage = .strong });
    @export(&returnOne, .{ .name = "strong_function", .linkage = .weak });
    @export(&two, .{ .name = "weak_data", .linkage = .weak });
    @export(&one, .{ .name = "weak_data", .linkage = .weak });
}

extern const strong_data: u32;
extern fn strong_function() u32;
extern const weak_data: u32;

pub fn main() void {
    std.debug.print("{d} {d} {d}\n", .{ strong_data, strong_function(), weak_data });
}
