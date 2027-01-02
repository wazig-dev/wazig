//! An object or a static library from the self-hosted backend.

const name = @import("options").name;

comptime {
    @export(&function, .{ .name = name });
}

fn function(x: c_int) callconv(.c) c_int {
    if (x == 0) @panic("oh no");
    return x + 1;
}

// This is only in the debug information, so no linker must look for it.
extern fn nowhere() void;
comptime {
    _ = &nowhere;
}
