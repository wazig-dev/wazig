extern fn variadic(c_int, ...) c_int;
export fn callWithoutArguments(a: c_int, ...) c_int {
    return @call(.always_tail, variadic, .{a});
}

// On x86_64, LLVM overwrites them with the arguments of this function. On the others, they are on the stack.
export fn callWithArgument(a: c_int, ...) c_int {
    return @call(.always_tail, variadic, .{ a, a });
}

const Big = extern struct { values: [4]u64 };
export fn callWithStruct(a: c_int, ...) c_int {
    const big: Big = .{ .values = @splat(@intCast(a)) };
    return @call(.always_tail, variadic, .{ a, big });
}

// error
// backend=llvm
// target=x86_64-linux,x86_64-windows,x86-linux,aarch64-macos
// emit_asm=true
//
// :12:8: error: TODO (LLVM): tail call with variadic arguments, which LLVM can't pass correctly for this target
// :7:8: error: TODO (LLVM): tail call with variadic arguments, which LLVM can't pass correctly for this target
