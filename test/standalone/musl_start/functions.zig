//! With Zig code, wazig's part of the libc is in the same compilation, and has safety checks in Debug.

const std = @import("std");

extern fn c_main() c_int;

pub fn main() u8 {
    // On 32-bit targets, `std.c` has 32-bit times, and C has 64-bit ones.
    var times: [2]std.c.timespec = @splat(.{ .sec = 1, .nsec = -1 });
    if (std.c.clock_gettime(.REALTIME, &times[0]) != 0) return 2;
    if (times[0].sec < 1_600_000_000 or times[0].nsec < 0 or times[0].nsec >= std.time.ns_per_s) return 3;
    if (times[1].sec != 1 or times[1].nsec != -1) return 4;

    return @intCast(c_main());
}
