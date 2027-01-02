// Without libc, no symbol has a version.
export fn five() c_int {
    return pointer.*;
}

threadlocal var pointer: *const c_int = &number;
const number: c_int = 5;

// So many symbols that the linker has to make the hash table larger.
comptime {
    for (0..40) |i| @export(&Constant(i).get, .{ .name = @import("std").fmt.comptimePrint("constant{d}", .{i}) });
}

fn Constant(comptime value: c_int) type {
    return struct {
        fn get() callconv(.c) c_int {
            return value;
        }
    };
}
