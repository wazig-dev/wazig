extern fn variadic(u32, ...) u32;
extern fn variadicFour(u32, u32, u32, u32, ...) u32;
extern fn variadicVector(@Vector(8, u8), ...) u32;
extern fn variadicBig(Big, ...) u32;
extern fn variadicBigOnStack(u64, u64, Big, ...) u32;
const Big = extern struct { values: [17]u32 };
const vector: @Vector(2, u32) = .{ 1, 2 };

export fn callFits(a: u32, ...) u32 {
    return @call(.always_tail, variadic, .{ a, vector });
}

// LLVM stores three registers in the stack frame.
export fn callAfterVaStart(a: u32, ...) u32 {
    var args = @cVaStart();
    const b = @cVaArg(&args, u32);
    @cVaEnd(&args);
    return @call(.always_tail, variadic, .{b + a});
}

// Here, no register is left.
export fn callFourAfterVaStart(a: u32, b: u32, c: u32, d: u32, ...) u32 {
    var args = @cVaStart();
    const e = @cVaArg(&args, u32);
    @cVaEnd(&args);
    return @call(.always_tail, variadicFour, .{ a, b, c + d, e });
}

// With soft float, each element is in a register.
export fn callWithVector(a: @Vector(8, u8), ...) u32 {
    return @call(.always_tail, variadicVector, .{ a, @as(u32, 1) });
}

// LLVM also stores the first part of the struct in the stack frame.
export fn callWithBig(a: Big, ...) u32 {
    return @call(.always_tail, variadicBig, .{a});
}
export fn callWithBigOnStack(a: u64, b: u64, big: Big, ...) u32 {
    return @call(.always_tail, variadicBigOnStack, .{ b, a, big });
}

// error
// backend=llvm
// target=arm-linux-gnueabi,thumb-linux-gnueabi
// emit_asm=true
//
// :35:8: error: TODO (LLVM): tail call of a variadic function with a parameter of type 'tmp.Big', which is partly in registers
// :30:8: error: TODO (LLVM): tail call with variadic arguments that may not fit into registers
// :14:8: error: TODO (LLVM): tail call in a function that uses '@cVaStart'
