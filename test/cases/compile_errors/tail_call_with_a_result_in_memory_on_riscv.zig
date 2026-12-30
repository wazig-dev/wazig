fn fits(a: *const @Vector(4, u32)) @Vector(4, u32) {
    return a.*;
}
fn callFits(a: *const @Vector(4, u32)) @Vector(4, u32) {
    return @call(.always_tail, fits, .{a});
}

// This CPU has registers for vectors of integers, but not of floats.
fn floats(a: *const @Vector(4, f32)) @Vector(4, f32) {
    return a.*;
}
fn callFloats(a: *const @Vector(4, f32)) @Vector(4, f32) {
    return @call(.always_tail, floats, .{a});
}

export fn entry(a: *@Vector(4, u32), b: *@Vector(4, f32)) void {
    a.* = callFits(a);
    b.* = callFloats(b);
}

// error
// backend=llvm
// target=riscv32-linux
// cpu_features=baseline+zve32x+zvl128b
// emit_asm=true
//
// :12:1: error: TODO (LLVM): tail call with a result in memory
