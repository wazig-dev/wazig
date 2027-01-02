//! Runs code on the stack, as GCC does for pointers to nested functions.

pub fn main() void {
    var code = [_]u8{ 0xb8, 7, 0, 0, 0, 0xc3 }; // mov $7,%eax; ret
    const function: *const fn () callconv(.c) c_int = @ptrCast(&code);
    if (function() != 7) @panic("wrong result");
}
