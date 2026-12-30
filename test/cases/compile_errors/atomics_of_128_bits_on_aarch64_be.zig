export fn integer(p: *u128) u128 {
    return @atomicLoad(u128, p, .seq_cst);
}
export fn float(p: *f128) void {
    _ = @atomicRmw(f128, p, .Add, 1, .seq_cst);
}

// error
// target=aarch64_be-linux
//
// :2:24: error: expected 64-bit integer type or smaller; found 128-bit integer type
// :5:20: error: expected 64-bit float type or smaller; found 128-bit float type