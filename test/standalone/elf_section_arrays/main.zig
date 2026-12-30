//! Uses sections as arrays, to which this file and a C file add entries.

const std = @import("std");

const Function = *const fn () callconv(.c) void;

// Entries can have the same value.
export const first: u32 linksection("numbers") = 100;
export const second: u32 linksection("numbers") = 100;
// The C code has variables in the same section.
export const constant: u32 linksection("variables") = 10;

export const first_constructor: Function linksection(".init_array") = &construct;
export const second_constructor: Function linksection(".init_array") = &construct;
export const first_destructor: Function linksection(".fini_array") = &destruct;
export const second_destructor: Function linksection(".fini_array") = &destruct;

const symbols = struct {
    extern const __start_numbers: u32;
    extern const __stop_numbers: u32;
    extern const __start_variables: u32;
    extern const __stop_variables: u32;
};

export var constructed: u32 = 0;
var destructed: u32 = 0;

fn construct() callconv(.c) void {
    constructed += 1;
}

fn destruct() callconv(.c) void {
    destructed += 1;
    if (destructed == 2) print("end\n", .{});
}

fn section(start: *const u32, stop: *const u32) []const u32 {
    const entries: [*]const u32 = @ptrCast(start);
    return entries[0..@divExact(@intFromPtr(stop) - @intFromPtr(start), @sizeOf(u32))];
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch unreachable;
    if (std.c.write(1, text.ptr, text.len) != text.len) std.c.abort();
}

extern fn increment() void;

pub fn main() void {
    increment();
    const numbers = section(&symbols.__start_numbers, &symbols.__stop_numbers);
    const variables = section(&symbols.__start_variables, &symbols.__stop_variables);
    var sums: [2]u32 = @splat(0);
    for (numbers) |number| sums[0] += number;
    for (variables) |number| sums[1] += number;
    print("{d} numbers {d}, {d} variables {d}, {d} constructors\n", .{ numbers.len, sums[0], variables.len, sums[1], constructed });
}
