const builtin = @import("builtin");
const std = @import("std");

const c = std.c;
const testing = std.testing;

test "swab" {
    if (builtin.target.cpu.arch.isMIPS64() and @sizeOf(usize) == 4) return error.SkipZigTest; // TODO
    if (builtin.target.cpu.arch == .x86_64 and @sizeOf(usize) == 4) return error.SkipZigTest; // TODO
    if (builtin.target.os.tag == .netbsd) return error.SkipZigTest; // TODO
    if (builtin.target.cpu.arch.isX86() and builtin.target.os.tag == .windows and builtin.target.abi == .msvc) return error.SkipZigTest; // TODO

    var a: [4]u8 = undefined;
    @memset(a[0..], '\x00');
    c.swab("abcd", &a, 4);
    try testing.expectEqualSlices(u8, "badc", &a);

    // Partial copy
    @memset(a[0..], '\x00');
    c.swab("abcd", &a, 2);
    try testing.expectEqualSlices(u8, "ba\x00\x00", &a);

    // n < 1
    @memset(a[0..], '\x00');
    c.swab("abcd", &a, 0);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &a);
    c.swab("abcd", &a, -1);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &a);

    // Odd n
    @memset(a[0..], '\x00');
    c.swab("abcd", &a, 1);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &a);
    c.swab("abcd", &a, 3);
    try testing.expectEqualSlices(u8, "ba\x00\x00", &a);
}

test "fork can take the locks of other libc functions" {
    if (!builtin.target.isMuslLibC()) return error.SkipZigTest;
    if (builtin.link_mode == .dynamic) return error.SkipZigTest; // The symbols are hidden.

    // `fork` finds these locks through pointers, which are null when the function is not linked.
    const locks = struct {
        extern const __at_quick_exit_lockptr: ?*const c_int;
        extern const __atexit_lockptr: ?*const c_int;
        extern const __syslog_lockptr: ?*const c_int;
    };
    try testing.expectEqual(0, (locks.__at_quick_exit_lockptr orelse return error.TestUnexpectedResult).*);
    try testing.expectEqual(0, (locks.__atexit_lockptr orelse return error.TestUnexpectedResult).*);
    try testing.expectEqual(0, (locks.__syslog_lockptr orelse return error.TestUnexpectedResult).*);
}
