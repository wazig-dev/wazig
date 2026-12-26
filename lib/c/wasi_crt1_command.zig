const std = @import("std");
const builtin = @import("builtin");

extern fn __wasm_call_ctors() callconv(.c) void;
extern fn __main_void() callconv(.c) c_int;
extern fn __wasm_call_dtors() callconv(.c) void;
extern "[task-return]wasi:cli/run@0.3.0#run" fn @"task-return"(result: i32) callconv(.c) void;

var started: c_int = 0;

fn runMain() c_int {
    const prev: *volatile c_int = &started;
    if (prev.* != 0) {
        @trap();
    }
    prev.* = 1;

    __wasm_call_ctors();

    const r = __main_void();

    __wasm_call_dtors();

    return r;
}

export fn _start() callconv(.c) void {
    const r = runMain();
    if (r != 0) {
        std.os.wasi.proc_exit(@bitCast(r));
    }
}

fn startWasip3Command() callconv(.c) void {
    const r = runMain();
    if (r == 0) {
        @"task-return"(0);
    } else {
        std.os.wasi.proc_exit(@bitCast(r));
    }
}

comptime {
    _ = @import("wasi_cabi_realloc.zig");
    if (builtin.os.tag == .wasip3) {
        @export(&startWasip3Command, .{ .name = "wasi:cli/run@0.3.0#run" });
    }
}
