const std = @import("std");

extern fn first() c_int;
extern fn second() c_int;
extern fn next() i32;
extern const last_symbols: extern struct { weak: *const u32, local: *const u32 };
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;

const Function = fn () callconv(.c) c_int;

fn weak(comptime name: []const u8) ?*const Function {
    return @extern(?*const Function, .{ .name = name, .linkage = .weak });
}

const missing = @extern(?*const Function, .{ .name = "missing", .linkage = .weak });

fn weakInDll(comptime name: []const u8) ?*const Function {
    return @extern(?*const Function, .{ .name = name, .library_name = "kernel32", .linkage = .weak });
}

export fn defined() c_int {
    return 5;
}

pub fn main() !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(threaded.io(), &buffer);

    try stdout.interface.print("libraries {d} {d}\n", .{ first(), second() });
    const is_missing = missing == null and weakInDll("NotInKernel32") == null;
    try stdout.interface.print("weak {d} {}\n", .{ (weak("defined") orelse return error.Undefined)(), is_missing });
    const imported = @extern(*const fn () callconv(.winapi) u32, .{
        .name = "GetCurrentThreadId",
        .library_name = "kernel32",
        .is_dll_import = true,
    });
    try stdout.interface.print("import {}\n", .{imported() == GetCurrentThreadId()});
    try stdout.interface.print("thread-local {d} {d}\n", .{ next(), next() });
    try stdout.interface.print("symbols {d} {d}\n", .{ last_symbols.weak.*, last_symbols.local.* });
    try stdout.interface.flush();
}
