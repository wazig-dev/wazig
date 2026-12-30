extern fn six(u64, u64, u64, u64, u64, u64) u64;
export fn callSix(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64) u64 {
    return @call(.always_tail, six, .{ a, b, c, d, e, f });
}

// There are six registers. The struct needs two, and skips one before that because of its alignment.
const Aligned = extern struct { value: u64 align(16) };
extern fn aligned(u64, Aligned, u64, u64, u64) u64;
export fn callAligned(a: u64, b: Aligned, c: u64, d: u64, e: u64) u64 {
    return @call(.always_tail, aligned, .{ a, b, c, d, e });
}

// error
// backend=llvm
// target=sparc64-linux
// emit_asm=true
//
// :9:8: error: TODO (LLVM): tail call with arguments on the stack
