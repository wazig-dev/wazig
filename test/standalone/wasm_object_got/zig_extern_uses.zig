extern fn used_twice() i32;
extern fn call_host() i32;

export fn direct() i32 {
    const result = used_twice();
    comptime {
        _ = @extern(*const fn () callconv(.c) i32, .{ .name = "used_twice" });
    }
    return result;
}

/// Only C code calls `used_in_c`.
export fn indirect() i32 {
    comptime {
        _ = @extern(*const fn () callconv(.c) i32, .{ .name = "used_in_c" });
    }
    return call_host();
}
