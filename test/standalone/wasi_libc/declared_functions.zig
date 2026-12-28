//! Writes a C++ program with a call of every function in the output of `translate-c`.

const std = @import("std");

/// `translate-c` leaves out functions with complex numbers.
const complex_functions = [_][]const u8{
    "cabs",  "cacos", "cacosh", "carg", "casin", "casinh", "catan", "catanh", "ccos",  "ccosh", "cexp",
    "cimag", "clog",  "conj",   "cpow", "cproj", "creal",  "csin",  "csinh",  "csqrt", "ctan",  "ctanh",
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const translated_path, const output_path = args[1..3].*;
    const undefined_functions = args[3..];

    const translated = try std.Io.Dir.cwd().readFileAlloc(init.io, translated_path, arena, .unlimited);
    var output: std.Io.Writer.Allocating = .init(arena);
    const w = &output.writer;
    try w.writeAll(
        \\#include "all_headers.h"
        \\
        \\template <typename T> T any() {
        \\    static T *value;
        \\    return *value;
        \\}
        \\
        \\template <auto function> struct Call;
        \\template <typename Result, typename... Args, Result (*function)(Args...)> struct Call<function> {
        \\    static void call() { function(any<Args>()...); }
        \\};
        \\template <typename Result, typename... Args, Result (*function)(Args..., ...)> struct Call<function> {
        \\    static void call() { function(any<Args>()...); }
        \\};
        \\
        \\void (*volatile calls[])() = {
        \\
    );

    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, translated, '\n');
    next_line: while (lines.next()) |line| {
        const declaration = std.mem.cutPrefix(u8, line, "pub extern fn ") orelse continue;
        const name = declaration[0..std.mem.findScalar(u8, declaration, '(').?];
        for (undefined_functions) |undefined_name| {
            if (std.mem.eql(u8, name, undefined_name)) continue :next_line;
        }
        try w.print("    Call<{s}>::call,\n", .{name});
        count += 1;
    }
    for (complex_functions) |name| {
        for ([_][]const u8{ "", "f", "l" }) |suffix| try w.print("    Call<{s}{s}>::call,\n", .{ name, suffix });
    }
    if (count < 900) std.process.fatal("only found {d} functions", .{count});

    try w.writeAll("};\n\nint main(void) {\n    return calls[0] == 0;\n}\n");
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output_path, .data = output.written() });
}
