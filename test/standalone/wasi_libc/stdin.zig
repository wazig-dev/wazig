//! With libc, C and Zig code read from the same standard input.
const std = @import("std");

extern "c" fn testStdin() c_int;

pub fn main(init: std.process.Init) !u8 {
    var reader = std.Io.File.stdin().readerStreaming(init.io, &.{});
    var line: [5]u8 = undefined;
    try reader.interface.readSliceAll(&line);
    if (!std.mem.eql(u8, &line, "zig 1")) return error.UnexpectedInput;
    if (testStdin() != 0) return 1;
    try std.Io.File.stdout().writeStreamingAll(init.io, "ok\n");
    return 0;
}
