// As long as there are registers for floats, they are used for this struct. After that, and for variadic arguments,
// it is passed in memory.
const S = extern struct { a: f64, b: f64 };

extern fn fixed(S, S, S, S, S) void;
export fn callFixed(a: S, b: S, c: S, d: S, e: S) void {
    return @call(.always_tail, fixed, .{ d, c, b, a, e });
}
export fn callFixedSwapped(a: S, b: S, c: S, d: S, e: S) void {
    return @call(.always_tail, fixed, .{ e, b, c, d, a });
}

extern fn variadic(S, ...) void;
export fn callVariadic(a: S, ...) void {
    return @call(.always_tail, variadic, .{ a, a });
}

// error
// backend=llvm
// target=riscv32-linux,loongarch32-linux
// emit_asm=true
//
// :14:8: error: TODO (LLVM): tail call with a new value of type 'tmp.S', which is passed in memory
// :9:8: error: TODO (LLVM): tail call with a new value of type 'tmp.S', which is passed in memory
