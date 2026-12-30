//! Reads sections with contents that need different flags. All of it has to be in the same section.

const std = @import("std");

const constant: u32 linksection("only_in_zig") = 100;
var variable: u32 linksection("only_in_zig") = 200;

const symbols = struct {
    extern const __start_pointers: *const c_int;
    extern const __stop_pointers: *const c_int;
    extern const __start_without_flags: *const c_int;
    extern const __stop_without_flags: *const c_int;
    extern const __start_only_in_zig: u32;
    extern const __stop_only_in_zig: u32;
    extern var __start_zeros: c_int;
    extern var __stop_zeros: c_int;
    extern const __start_code: u8;
    extern const __stop_code: u8;
};
extern fn functionInCode() c_int;

fn section(comptime T: type, start: *const T, stop: *const T) []const T {
    const entries: [*]const T = @ptrCast(start);
    return entries[0..@divExact(@intFromPtr(stop) - @intFromPtr(start), @sizeOf(T))];
}

/// A separate function, so that the linker gets the variable after the constant.
fn increment() void {
    variable += 1;
}

pub fn main(init: std.process.Init) !void {
    std.mem.doNotOptimizeAway(&constant);
    increment();
    var numbers: u32 = 0;
    const in_zig = section(u32, &symbols.__start_only_in_zig, &symbols.__stop_only_in_zig);
    for (in_zig) |number| numbers += number;

    var pointees: [2]c_int = @splat(0);
    for (
        &pointees,
        [_][]const *const c_int{
            section(*const c_int, &symbols.__start_pointers, &symbols.__stop_pointers),
            section(*const c_int, &symbols.__start_without_flags, &symbols.__stop_without_flags),
        },
    ) |*sum, pointers| for (pointers) |pointer| {
        sum.* += pointer.*;
    };

    const zeros = section(c_int, &symbols.__start_zeros, &symbols.__stop_zeros);
    var sum_in_zeros: c_int = 0;
    for (@constCast(zeros)) |*number| {
        number.* += 1;
        sum_in_zeros += number.*;
    }

    const code = section(u8, &symbols.__start_code, &symbols.__stop_code);
    const has_number_in_code = std.mem.find(u8, code, &.{ 3, 0, 0, 0 }) != null;

    const text = try init.arena.allocator().print("zig {d} {d}, pointers {d} {d}, zeros {d} {d}, code {d} {}\n", .{
        in_zig.len,       numbers,
        pointees[0],      pointees[1],
        zeros.len,        sum_in_zeros,
        functionInCode(), has_number_in_code,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}
