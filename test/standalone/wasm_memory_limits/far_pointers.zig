//! Pointers 5 GiB past or before a variable, from object files.

export var data: [4]c_uint = undefined;
const distance = 5 << 30;

extern fn asm_past() usize;
extern fn asm_before() usize;
extern var asm_past_pointer: usize;
extern var asm_before_pointer: usize;
extern fn zig_past() usize;
extern fn zig_own() usize;
extern fn zig_past_own() usize;
extern var zig_past_pointer: usize;

/// Returns a bit for each wrong pointer.
export fn check() u32 {
    const base = @intFromPtr(&data);
    var wrong: u32 = 0;
    if (asm_past() != base + distance) wrong |= 1 << 0;
    if (asm_before() != base -% distance) wrong |= 1 << 1;
    if (asm_past_pointer != base + distance) wrong |= 1 << 2;
    if (asm_before_pointer != base -% distance) wrong |= 1 << 3;
    if (zig_past() != base + distance) wrong |= 1 << 4;
    if (zig_past_own() != zig_own() + distance) wrong |= 1 << 5;
    if (zig_past_pointer != base + distance) wrong |= 1 << 6;
    return wrong;
}
