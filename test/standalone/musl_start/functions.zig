//! With Zig code, wazig's part of the libc is in the same compilation, and has safety checks in Debug.

extern fn c_main() c_int;

pub fn main() u8 {
    return @intCast(c_main());
}
