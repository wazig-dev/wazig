const builtin = @import("builtin");

extern fn defined_in_c(x: u64) void;
extern fn call_zig(x: c_int) void;

export var not_called: bool = false;

export fn defined_in_zig(x: c_int) c_int {
    return x;
}

pub fn main() void {
    if (not_called) defined_in_c(1);
    call_zig(0);

    // With the right type, the call works. LLVM only looks at the declaration.
    if (builtin.zig_backend != .stage2_llvm) {
        const function: *const fn (c_int) callconv(.c) c_int = @ptrCast(&defined_in_c);
        if (function(5) != 5) @panic("wrong result");
    }
}
