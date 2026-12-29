const std = @import("std");
const windows = std.os.windows;

extern fn add(a: i32, b: i32) i32;
extern fn remainder(a: *const u128, b: *const u128) u64;

pub fn main() !void {
    const answer = @extern(*const i32, .{ .name = "answer", .is_dll_import = true });
    var threaded: std.Io.Threaded = .init_single_threaded;
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(threaded.io(), &buffer);
    const zero = @extern(*const i32, .{ .name = "zero", .is_dll_import = true });
    try stdout.interface.print("{d} {d} {d} {d}", .{ add(40, 2), answer.*, remainder(&((1 << 100) + 2), &(1 << 90)), zero.* });

    const rcdata: [*:0]align(1) const u16 = @ptrFromInt(10);
    for ([_][2][*:0]align(1) const u16{
        .{ std.unicode.utf8ToUtf16LeStringLiteral("FOO"), std.unicode.utf8ToUtf16LeStringLiteral("MYTYPE") },
        .{ std.unicode.utf8ToUtf16LeStringLiteral("FOO"), rcdata },
        .{ @ptrFromInt(2), rcdata },
        .{ @ptrFromInt(3), rcdata },
    }) |resource| {
        const info = FindResourceW(null, resource[0], resource[1]) orelse continue;
        const data = LoadResource(null, info) orelse return error.LoadResource;
        const bytes: [*]const u8 = @ptrCast(LockResource(data) orelse return error.LockResource);
        try stdout.interface.print(" {s}", .{bytes[0..SizeofResource(null, info)]});
    }
    try stdout.interface.writeAll("\n");
    try stdout.interface.flush();
}

const Resource = *opaque {};

extern "kernel32" fn FindResourceW(?windows.HMODULE, [*:0]align(1) const u16, [*:0]align(1) const u16) callconv(.winapi) ?Resource;
extern "kernel32" fn LoadResource(?windows.HMODULE, Resource) callconv(.winapi) ?Resource;
extern "kernel32" fn LockResource(Resource) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn SizeofResource(?windows.HMODULE, Resource) callconv(.winapi) windows.DWORD;
