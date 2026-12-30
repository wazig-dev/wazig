//! Prints the values of a function and a variable that may not exist, or `null`.

const std = @import("std");

const Function = *const fn () callconv(.c) c_int;
const Variable = *const c_int;

fn function() ?Function {
    return @extern(?Function, .{ .name = "weak_function", .linkage = .weak });
}
fn variable() ?Variable {
    return @extern(?Variable, .{ .name = "weak_variable", .linkage = .weak });
}
/// A definition in a shared library does not count.
fn hidden() ?Variable {
    return @extern(?Variable, .{ .name = "weak_hidden_variable", .linkage = .weak, .visibility = .hidden });
}
var pointers: struct { function: ?Function, variable: ?Variable } = .{
    .function = @extern(?Function, .{ .name = "weak_function", .linkage = .weak }),
    .variable = @extern(?Variable, .{ .name = "weak_variable", .linkage = .weak }),
};
extern fn cFunction() c_int;

pub fn main(init: std.process.Init) !void {
    const in_memory: *volatile @TypeOf(pointers) = &pointers;
    const text = try init.arena.allocator().print("{?d} {?d} {?d} {?d} {?d} {d}\n", .{
        if (function()) |f| f() else null,
        if (variable()) |v| v.* else null,
        if (hidden()) |v| v.* else null,
        if (in_memory.function) |f| f() else null,
        if (in_memory.variable) |v| v.* else null,
        cFunction(),
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}
