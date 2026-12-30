//! Reads sections as arrays, to which this file and two C files add entries.

const std = @import("std");

const Entry = extern struct { id: u64, value: u8 };
const Function = *const fn () callconv(.c) c_int;

export const entry_in_zig: Entry linksection("entries") = .{ .id = 100, .value = 1 };
export const other_entry_in_zig: Entry linksection("entries") = .{ .id = 200, .value = 2 };
export const numbers_in_zig: [3]u16 linksection("only_in_zig") = .{ 1, 2, 3 };
export const aligned_number_in_zig: u32 linksection("aligned") = 2000;
export const byte_in_zig: [4]u8 linksection("aligned") = @splat(1);
export const function_in_zig: Function linksection("functions") = &three;
export var counter_in_zig: u32 linksection("counters") = 5;

fn three() callconv(.c) c_int {
    return 3;
}

const symbols = struct {
    extern const __start_entries: Entry;
    extern const __stop_entries: Entry;
    extern const __start_only_in_zig: u16;
    extern const __stop_only_in_zig: u16;
    extern const __start_aligned: u32;
    extern const __stop_aligned: u32;
    extern const __start_functions: Function;
    extern const __stop_functions: Function;
    extern var __start_counters: u32;
    extern var __stop_counters: u32;
};
extern fn countersInC() c_int;
extern fn isAligned() bool;
extern fn hasMissingSection() bool;

fn section(comptime T: type, start: *const T, stop: *const T) []const T {
    const entries: [*]const T = @ptrCast(start);
    return entries[0..@divExact(@intFromPtr(stop) - @intFromPtr(start), @sizeOf(T))];
}

pub fn main(init: std.process.Init) !void {
    var ids: u64 = 0;
    const entries = section(Entry, &symbols.__start_entries, &symbols.__stop_entries);
    for (entries) |entry| ids += entry.id;
    var numbers: u32 = 0;
    for (section(u16, &symbols.__start_only_in_zig, &symbols.__stop_only_in_zig)) |number| numbers += number;
    for (section(u32, &symbols.__start_aligned, &symbols.__stop_aligned)) |number| numbers += number;
    for (section(Function, &symbols.__start_functions, &symbols.__stop_functions)) |function| numbers += @intCast(function());
    // The program changes this section.
    for (@constCast(section(u32, &symbols.__start_counters, &symbols.__stop_counters))) |*counter| counter.* += 1;

    const text = try init.arena.allocator().print("{d} entries {d}, numbers {d}, counters {d} {}, aligned {}, missing {}\n", .{
        entries.len, ids, numbers, countersInC(), counter_in_zig == 6, isAligned(), hasMissingSection(),
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}
