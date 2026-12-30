//! The modules have different CPU features, but have to agree about the types of functions.

const std = @import("std");
const other = @import("other");

const V = @Vector(4, u32);

fn add(a: V, b: V) callconv(.c) V {
    return a +% b;
}

pub fn main() void {
    var add_ptr: *const fn (V, V) callconv(.c) V = &add;
    _ = &add_ptr;
    var rest_ptr: *const fn ([]const u8) []const u8 = &other.rest;
    _ = &rest_ptr;
    std.debug.print("{any} {any} {any} {any} {s}\n", .{
        other.add(.{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 }),
        other.callAdd(add_ptr),
        other.isThree(.{ 3, 4, 3, 4 }),
        other.unlessZero(5),
        rest_ptr("abc"),
    });
}
