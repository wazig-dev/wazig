extern fn hook() c_int;
extern fn needed() c_int;
extern fn call_wrapper() c_int;

/// Only the data has the address of `needed`.
var functions = [_]*const fn () callconv(.c) c_int{ &needed, &wrapper };
var index: usize = 0;
var divisor: u128 = 1 << 70;

/// The library needs it.
export fn wrapper() c_int {
    return 100;
}

export fn run() c_int {
    const index_ptr: *volatile usize = &index;
    const divisor_ptr: *volatile u128 = &divisor;
    // Needs compiler-rt.
    const three: c_int = @intCast((@as(u128, 3) << 70) / divisor_ptr.*);
    return hook() + functions[index_ptr.*]() + call_wrapper() + three;
}
