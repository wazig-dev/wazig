extern fn fits(u64, ...) u64;
export fn callFits(a: u64, ...) u64 {
    return @call(.always_tail, fits, .{ a, a, a, a, a, a });
}

// There are six registers, also for arguments that are not parameters.
extern fn variadic(u64, ...) u64;
export fn callVariadic(a: u64, ...) u64 {
    return @call(.always_tail, variadic, .{ a, a, a, a, a, a, a });
}

// error
// backend=llvm
// target=sparc64-linux
// emit_asm=true
//
// :8:8: error: TODO (LLVM): tail call with arguments on the stack
