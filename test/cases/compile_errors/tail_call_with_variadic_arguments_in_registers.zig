const Big = extern struct { values: [5]u64 };
const constant: Big = .{ .values = .{ 1, 2, 3, 4, 5 } };

extern fn variadic(u64, Big, ...) u64;
export fn callFits(a: u64, big: Big, ...) u64 {
    return @call(.always_tail, variadic, .{ a, big, constant, a });
}

// The memory of this function does not exist any more when the callee reads the struct.
export fn callWithNewStruct(a: u64, big: Big, ...) u64 {
    const new: Big = .{ .values = @splat(a) };
    return @call(.always_tail, variadic, .{ a, big, new });
}

// There is no memory for them on the stack.
export fn callWithMany(a: u64, big: Big, ...) u64 {
    return @call(.always_tail, variadic, .{ a, big, a, a, a, a, a, a, a });
}

// error
// backend=llvm
// target=aarch64-linux,aarch64-windows,loongarch64-linux,riscv64-linux,s390x-linux
// emit_asm=true
//
// :16:8: error: TODO (LLVM): tail call with variadic arguments that may not fit into registers
// :10:8: error: TODO (LLVM): tail call with a new value of type 'tmp.Big', which is passed in memory
