//! Without libc. `descriptors.c` tests the same with libc. With an argument, the standard streams are a terminal.
const std = @import("std");
const File = std.Io.File;
const expectEqual = std.testing.expectEqual;

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const is_terminal = args.next() != null;
    for ([_]File{ .stdin(), .stdout(), .stderr() }) |file| {
        try expectEqual(is_terminal, try file.isTty(init.io));
        const kind: File.Kind = if (is_terminal) .character_device else .unknown;
        try expectEqual(kind, (try file.stat(init.io)).kind);
    }
    try File.stdout().writeStreamingAll(init.io, "ok\n");
}
