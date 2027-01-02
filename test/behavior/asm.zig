const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const is_x86_64_linux = builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux;

comptime {
    if (builtin.zig_backend != .stage2_arm and
        !(builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) and // MSVC doesn't support inline assembly
        is_x86_64_linux)
    {
        asm (
            \\.globl this_is_my_alias;
        );
        // test multiple asm per comptime block
        asm (
            \\.type this_is_my_alias, @function;
            \\.set this_is_my_alias, derp;
        );
    } else if (builtin.zig_backend == .stage2_spirv) {
        asm (
            \\%a = OpString "hello there"
        );
    }
}

test "module level assembly" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_x86_64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    if (is_x86_64_linux) {
        try expect(this_is_my_alias() == 1234);
    }
}

test "discarded volatile asm register output" {
    if (builtin.zig_backend != .stage2_x86_64) return error.SkipZigTest;

    const X = extern struct { x: u64 };
    const obj = X{ .x = 1 };
    _ = asm volatile ("movq %[obj], %[ret]"
        : [ret] "={rbx}" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    _ = asm volatile ("movq %[obj], %[ret]"
        : [ret] "=r" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    const result = asm volatile ("movq %[obj], %[ret]"
        : [ret] "={rbx}" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    try expectEqual(@as(u64, 1), result);
}

test "output constraint modifiers" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    // This is only testing compilation.
    var a: u32 = 3;
    asm volatile (""
        : [_] "=m,r" (a),
        :
        : .{});
    asm volatile (""
        : [_] "=r,m" (a),
        :
        : .{});
}

test "alternative constraints" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    // Make sure we allow commas as a separator for alternative constraints.
    var a: u32 = 3;
    asm volatile (""
        : [_] "=r,m" (a),
        : [_] "r,m" (a),
    );
}

test "sized integer/float in asm input" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    asm volatile (""
        :
        : [_] "m" (@as(usize, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i15, -3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(u3, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i3, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(u121, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i121, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(f32, 3.17)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(f64, 3.17)),
    );
}

test "struct/array/union types as input values" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    asm volatile (""
        :
        : [_] "m" (@as([1]u32, undefined)),
    ); // fails
    asm volatile (""
        :
        : [_] "m" (@as(struct { x: u32, y: u8 }, undefined)),
    ); // fails
    asm volatile (""
        :
        : [_] "m" (@as(union { x: u32, y: u8 }, undefined)),
    ); // fails
}

extern fn this_is_my_alias() i32;

export fn derp() i32 {
    return 1234;
}

test "rw constraint (x86_64)" {
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;

    var res: i32 = 5;
    asm ("addl %[b], %[a]"
        : [a] "+r" (res),
        : [b] "r" (@as(i32, 13)),
        : .{ .flags = true });
    try expectEqual(@as(i32, 18), res);
}

test "float equality as register input (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    var x: f32 = 2.0;
    _ = &x;
    const eq = asm ("movb %[in], %[out]"
        : [out] "=r" (-> u8),
        : [in] "r" (x == 1.0),
    );
    try expectEqual(0, eq);
}

test "asm modifiers (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    var x: u32 = 15;
    _ = &x;
    const double = asm ("add %[ret:w], %[in:w], %[in:w]"
        : [ret] "=r" (-> u32),
        : [in] "r" (x),
    );
    try expectEqual(2 * x, double);
}

fn pinCalleeSavedInput(x: u64) callconv(.c) void {
    asm volatile (""
        :
        : [x] "{x19}" (x),
    );
}

fn pinCalleeSavedInputsWithRegister(x: u64, y: u64, z: u64) callconv(.c) void {
    asm volatile (""
        :
        : [x] "{x19}" (x),
          [y] "{x20}" (y),
          [z] "{x0}" (z +% 2),
          [w] "r" (z +% 1),
    );
}

test "asm inputs pinned to callee-saved registers (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    // Both callees must preserve x19 and x20 for their caller.
    const preserved = asm volatile (
        \\mov x19, #0x1234
        \\mov x20, #0x5678
        \\mov x0, #7
        \\bl %[f]
        \\mov x0, #7
        \\mov x1, #8
        \\mov x2, #9
        \\bl %[g]
        \\add %[ret], x19, x20, lsl #16
        : [ret] "=r" (-> u64),
        : [f] "X" (&pinCalleeSavedInput),
          [g] "X" (&pinCalleeSavedInputsWithRegister),
        : .{ .memory = true, .nzcv = true, .x0 = true, .x1 = true, .x2 = true, .x3 = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true, .x8 = true, .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .x15 = true, .x16 = true, .x17 = true, .x19 = true, .x20 = true, .x30 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v16 = true, .v17 = true, .v18 = true, .v19 = true, .v20 = true, .v21 = true, .v22 = true, .v23 = true, .v24 = true, .v25 = true, .v26 = true, .v27 = true, .v28 = true, .v29 = true, .v30 = true, .v31 = true });
    try expectEqual(@as(u64, 0x5678_1234), preserved);
}

test "asm that changes the return address and the frame pointer (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        var calls: u32 = 0;
        fn increment() callconv(.c) void {
            calls += 1;
        }
        noinline fn last(add: u32) u32 {
            return calls + add;
        }
        // There is no other call before the tail call, which would save x30.
        noinline fn tail() u32 {
            asm volatile ("mov x30, #0" ::: .{ .x30 = true });
            return @call(.never_inline, last, .{1});
        }
        noinline fn leaf(x: u64) u64 {
            return asm volatile (
                \\mov x30, %[x]
                \\add %[ret], x30, #1
                : [ret] "=r" (-> u64),
                : [x] "r" (x),
                : .{ .x30 = true });
        }
        noinline fn named(x: u64) u64 {
            return asm volatile ("add x30, x30, #1"
                : [ret] "={x30}" (-> u64),
                : [x] "{x30}" (x),
            );
        }
        fn changeFramePointer() callconv(.c) void {
            asm volatile ("mov x29, #0" ::: .{ .x29 = true });
        }
        noinline fn callChangeFramePointer() u64 {
            return asm volatile (
                \\mov x19, x29
                \\mov x29, #1234
                \\bl %[f]
                \\mov %[ret], x29
                \\mov x29, x19
                : [ret] "=r" (-> u64),
                : [f] "X" (&changeFramePointer),
                : .{ .x19 = true, .x30 = true });
        }
    };
    S.increment();
    try expectEqual(2, S.tail());
    try expectEqual(8, S.leaf(7));
    try expectEqual(10, S.named(9));
    // In other modes, functions use x29 as the frame pointer, so assembly must not change it.
    if (builtin.zig_backend == .stage2_llvm and builtin.mode == .small) try expectEqual(1234, S.callChangeFramePointer());
}

test "asm that changes the return address (Arm)" {
    if (!builtin.target.cpu.arch.isArm()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    const is_thumb = comptime builtin.target.cpu.arch.isThumb() or builtin.cpu.has(.arm, .thumb_mode);
    if (comptime is_thumb and !builtin.cpu.has(.arm, .thumb2)) return error.SkipZigTest;

    const S = struct {
        noinline fn leaf(x: u32) u32 {
            return asm volatile (
                \\mov r14, %[x]
                \\add %[ret], r14, #1
                : [ret] "=r" (-> u32),
                : [x] "r" (x),
                : .{ .r14 = true });
        }
        noinline fn named(x: u32) u32 {
            return asm volatile ("add r14, r14, #1"
                : [ret] "={r14}" (-> u32),
                : [x] "{r14}" (x),
            );
        }
    };
    try expectEqual(8, S.leaf(7));
    try expectEqual(10, S.named(9));
}

const AsmResult = struct { value: u64, len: u64, tag: u16 };

/// Returns `AsmResult` through the indirect result register x8 while the asm
/// takes an input in x8 and defines x0, like a Linux syscall wrapper inlined
/// into a function returning an error union by reference.
noinline fn asmUsesIndirectResultRegister(a: u64, b: u64, len: u64) AsmResult {
    const r = asm volatile ("add x0, x0, x8"
        : [ret] "={x0}" (-> u64),
        : [number] "{x8}" (@as(u64, 216)),
          [a] "{x0}" (a),
          [b] "{x1}" (b),
          [c] "{x2}" (len),
        : .{ .memory = true });
    if (r & 0xfff != 0) return .{ .value = 0, .len = 0, .tag = 1 };
    return .{ .value = r, .len = len, .tag = 0 };
}

test "asm with an x8 input in a function returning through x8 (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const r = asmUsesIndirectResultRegister(0x10000 - 216, 5, 4096);
    try expectEqual(AsmResult{ .value = 0x10000, .len = 4096, .tag = 0 }, r);
}

test "packed output types (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = packed struct(u32) { x: u32 };
    {
        const s: S = asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (-> S),
        );
        try expect(s.x == 123);
    }
    {
        var s: S = undefined;
        asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (s),
        );
        try expect(s.x == 123);
    }

    const U = packed union(u32) { x: u32 };
    {
        const u: U = asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (-> U),
        );
        try expect(u.x == 123);
    }
    {
        var u: U = undefined;
        asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (u),
        );
        try expect(u.x == 123);
    }
}

test "abi register aliases as clobbers (RISC-V)" {
    if (!builtin.target.cpu.arch.isRISCV()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    // Verify that ABI alias names are accepted as clobbers for RISC-V.
    asm volatile ("" ::: .{ .ra = true, .sp = true, .gp = true, .tp = true });
    asm volatile ("" ::: .{ .a0 = true, .a1 = true, .a2 = true, .a3 = true, .a4 = true, .a5 = true, .a6 = true, .a7 = true });
    asm volatile ("" ::: .{ .t0 = true, .t1 = true, .t2 = true, .t3 = true, .t4 = true, .t5 = true, .t6 = true });
    asm volatile ("" ::: .{ .s0 = true, .fp = true, .s1 = true, .s2 = true, .s3 = true, .s4 = true, .s5 = true, .s6 = true, .s7 = true, .s8 = true, .s9 = true, .s10 = true, .s11 = true });
    asm volatile ("" ::: .{ .fa0 = true, .fa1 = true, .ft0 = true, .fs0 = true });
}

test "asm comments and numeric local labels (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        noinline fn increment(value: u64) u64 {
            return asm volatile (
                \\// comment-only line before the instruction
                \\add %[result], %[value], #1 // trailing comment; ignored text
                \\// final comment-only line
                : [result] "=r" (-> u64),
                : [value] "r" (value),
            );
        }
        noinline fn atEnd() u64 {
            return asm volatile ("mov %[result], #42// no terminating newline"
                : [result] "=r" (-> u64),
            );
        }
        noinline fn localBranches(input: u64) u64 {
            return asm volatile (
                \\uxtw x9, %[input:w]
                \\mov %[result], #0
                \\cbz x9, 2f // label at the end of this assembly
                \\1: add %[result], %[result], #1
                \\sub w9, w9, #1
                \\cbnz w9, 1b
                \\cbnz %[result], 1f
                \\mov %[result], #99
                \\1: b 2f
                \\mov %[result], #100
                \\2:
                : [result] "=r" (-> u64),
                : [input] "r" (input),
                : .{ .x9 = true });
        }
    };
    var input: u64 = 41;
    const ptr: *volatile u64 = &input;
    try expect(S.increment(ptr.*) == 42);
    try expect(S.atEnd() == 42);
    ptr.* = 0xffff_ffff_0000_0003;
    try expect(S.localBranches(ptr.*) == 3);
    ptr.* = 0xffff_ffff_0000_0000;
    try expect(S.localBranches(ptr.*) == 0);
}

test "asm describing the highest SIMD registers in CFI (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    const S = struct {
        noinline fn boundary(value: u64) u64 {
            asm volatile (
                \\.cfi_undefined v30
                \\.cfi_undefined v31
                ::: .{ .memory = true });
            return value +% 1;
        }
    };
    try expect(S.boundary(41) == 42);
}

test "asm reading the current instruction address (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        noinline fn currentPC() usize {
            return asm volatile ("adr %[pc], ."
                : [pc] "=r" (-> usize),
            );
        }
    };
    const pc = S.currentPC();
    const function = @intFromPtr(&S.currentPC);
    try expect(pc >= function and pc - function < 256 and pc & 3 == 0);
}

test "asm with SIMD register operands (AArch64)" {
    if (!builtin.target.cpu.arch.isAARCH64()) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // SIMD register constraints ("w", "x") and the crypto instructions are not supported by the inline assembler

    var a: @Vector(4, u32) = .{ 1, 2, 3, 4 };
    var b: @Vector(4, u32) = .{ 10, 20, 30, 40 };
    _ = .{ &a, &b };
    const sum = asm ("add %[out].4s, %[a].4s, %[b].4s"
        : [out] "=w" (-> @Vector(4, u32)),
        : [a] "w" (a),
          [b] "w" (b),
    );
    try expectEqual(@Vector(4, u32){ 11, 22, 33, 44 }, sum);

    if (comptime !builtin.cpu.has(.aarch64, .aes)) return;
    var block: @Vector(16, u8) = @splat(0);
    _ = &block;
    const zero: @Vector(16, u8) = @splat(0);
    // SubBytes(0) is 0x63 in every byte, which MixColumns leaves unchanged.
    const round = asm (
        \\ mov   %[out].16b, %[in].16b
        \\ aese  %[out].16b, %[zero].16b
        \\ aesmc %[out].16b, %[out].16b
        : [out] "=&x" (-> @Vector(16, u8)),
        : [in] "x" (block),
          [zero] "x" (zero),
    );
    try expectEqual(@as(@Vector(16, u8), @splat(0x63)), round);
}

test "integer constants as sse register asm inputs" {
    if (builtin.zig_backend != .stage2_x86_64) return error.SkipZigTest;

    const S = struct {
        fn check(comptime T: type, comptime value: T) !void {
            const Abi = @Int(.unsigned, 8 * @sizeOf(T));
            const Ext = @Int(@typeInfo(T).int.signedness, 8 * @sizeOf(T));
            try expectEqual(@as(Abi, @bitCast(@as(Ext, value))), asm ("movaps %[in], %[out]"
                : [out] "=x" (-> Abi),
                : [in] "x" (value),
            ));
        }
    };
    try S.check(u1, 1);
    try S.check(u8, 0);
    try S.check(u8, 0x7f);
    try S.check(u8, 0xff);
    try S.check(i8, -1);
    try S.check(i8, -2);
    try S.check(u16, 0x1234);
    try S.check(i16, -1);
    try S.check(u24, std.math.maxInt(u24));
    try S.check(i24, -1);
    try S.check(u32, 5);
    try S.check(u32, 0x80000000);
    try S.check(u32, std.math.maxInt(u32));
    try S.check(i32, -1);
    try S.check(i32, std.math.minInt(i32));
    try S.check(u48, std.math.maxInt(u48));
    try S.check(u64, 0x80000000);
    try S.check(u64, 0x123456789abcdef0);
    try S.check(u64, std.math.maxInt(u64));
    try S.check(i64, -1);
    try S.check(i64, -2);
}

test "clobbered registers are not used for class operands (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        noinline fn output() u64 {
            return asm volatile (
                \\ movq $777, %[r]
                \\ movq $0, %%rax
                \\ movq $0, %%rcx
                \\ movq $0, %%rdx
                : [r] "=r" (-> u64),
                :
                : .{ .rax = true, .rcx = true, .rdx = true });
        }
        noinline fn subRegister() u64 {
            return asm volatile (
                \\ movq $777, %[r]
                \\ movb $0, %%al
                \\ movl $0, %%ecx
                \\ movw $0, %%dx
                : [r] "=r" (-> u64),
                :
                : .{ .al = true, .ecx = true, .dx = true });
        }
        noinline fn input(a: u64, b: u64) u64 {
            // Both parameters arrive in a clobbered register, and they are needed after it.
            const r = asm volatile (
                \\ movq $0, %%rdi
                \\ movq $0, %%rsi
                \\ movq $0, %%rcx
                \\ movq $0, %%rdx
                \\ movq %[a], %[r]
                \\ addq %[b], %[r]
                : [r] "=&r" (-> u64),
                : [a] "r" (a),
                  [b] "r" (b),
                : .{ .rdi = true, .rsi = true, .rcx = true, .rdx = true });
            return r +% a *% 1000 +% b *% 1000000;
        }
        noinline fn inputOutput(a: u64) u64 {
            var v = a;
            asm volatile (
                \\ movq $0, %%rax
                \\ movq $0, %%rdi
                \\ addq $1, %[v]
                : [v] "+r" (v),
                :
                : .{ .rax = true, .rdi = true });
            return v;
        }
        noinline fn tied(a: u64) u64 {
            return asm volatile (
                \\ movq $0, %%rax
                \\ movq $0, %%rdi
                \\ addq $1, %[r]
                : [r] "=r" (-> u64),
                : [a] "0" (a),
                : .{ .rax = true, .rdi = true });
        }
        noinline fn oneLeft(a: u64) u64 {
            return asm volatile (
                \\ movq $0, %%rax
                \\ movq $0, %%rdi
                \\ movq $0, %%r14
                \\ addq $1, %[r]
                : [r] "=r" (-> u64),
                : [a] "0" (a),
                : .{ .rax = true, .rcx = true, .rdx = true, .rbx = true, .rsi = true, .rdi = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .r12 = true, .r13 = true, .r14 = true });
        }
        noinline fn sse(a: f64) f64 {
            var v = a;
            asm volatile (
                \\ xorps %%xmm0, %%xmm0
                \\ xorps %%xmm1, %%xmm1
                \\ addsd %[v], %[v]
                : [v] "+x" (v),
                :
                : .{ .xmm0 = true, .ymm1 = true });
            return v;
        }
        noinline fn named(a: u64) u64 {
            return asm volatile (
                \\ movq %%rdi, %%rcx
                : [r] "={rcx}" (-> u64),
                : [a] "{rdi}" (a),
                : .{ .rcx = true, .edi = true });
        }
    };
    try expectEqual(777, S.output());
    try expectEqual(777, S.subRegister());
    try expectEqual(5007012, S.input(7, 5));
    try expectEqual(778, S.inputOutput(777));
    try expectEqual(778, S.tied(777));
    try expectEqual(778, S.oneLeft(777));
    try expectEqual(3.0, S.sse(1.5));
    // C does not allow clobbers of registers which operands use.
    if (builtin.zig_backend != .stage2_c) try expectEqual(777, S.named(777));
}

test "class operands next to operands in named registers (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        noinline fn raxOutputs() u64 {
            var x: u64 = 0;
            var y: u64 = 0;
            asm volatile (
                \\ movq $1, %[x]
                \\ movq $2, %[y]
                : [x] "=r" (x),
                  [y] "={rax}" (y),
            );
            return x * 10 + y;
        }
        noinline fn raxInputs(a: u64, b: u64) u64 {
            return asm volatile (
                \\ movq %[a], %[r]
                \\ subq %[b], %[r]
                : [r] "=&r" (-> u64),
                : [a] "r" (a),
                  [b] "{rax}" (b),
            );
        }
        noinline fn rcxOutputs() u64 {
            var x: u64 = 0;
            var y: u64 = 0;
            asm volatile (
                \\ movq $1, %[x]
                \\ movq $2, %[y]
                : [x] "=r" (x),
                  [y] "={rcx}" (y),
            );
            return x * 10 + y;
        }
        noinline fn rcxInputs(a: u64, b: u64) u64 {
            return asm volatile (
                \\ movq %[a], %[r]
                \\ subq %[b], %[r]
                : [r] "=&r" (-> u64),
                : [a] "r" (a),
                  [b] "{rcx}" (b),
            );
        }
        noinline fn rdxOutputs() u64 {
            var x: u64 = 0;
            var y: u64 = 0;
            asm volatile (
                \\ movq $1, %[x]
                \\ movq $2, %[y]
                : [x] "=r" (x),
                  [y] "={rdx}" (y),
            );
            return x * 10 + y;
        }
        noinline fn rdxInputs(a: u64, b: u64) u64 {
            return asm volatile (
                \\ movq %[a], %[r]
                \\ subq %[b], %[r]
                : [r] "=&r" (-> u64),
                : [a] "r" (a),
                  [b] "{rdx}" (b),
            );
        }
        noinline fn rdiOutputs() u64 {
            var x: u64 = 0;
            var y: u64 = 0;
            asm volatile (
                \\ movq $1, %[x]
                \\ movq $2, %[y]
                : [x] "=r" (x),
                  [y] "={rdi}" (y),
            );
            return x * 10 + y;
        }
        noinline fn rdiInputs(a: u64, b: u64) u64 {
            return asm volatile (
                \\ movq %[a], %[r]
                \\ subq %[b], %[r]
                : [r] "=&r" (-> u64),
                : [a] "r" (a),
                  [b] "{rdi}" (b),
            );
        }
    };
    try expectEqual(12, S.raxOutputs());
    try expectEqual(9, S.raxInputs(14, 5));
    try expectEqual(12, S.rcxOutputs());
    try expectEqual(9, S.rcxInputs(14, 5));
    try expectEqual(12, S.rdxOutputs());
    try expectEqual(9, S.rdxInputs(14, 5));
    try expectEqual(12, S.rdiOutputs());
    try expectEqual(9, S.rdiInputs(14, 5));
}

test "high byte registers next to memory operands in extended registers (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = struct {
        // The last parameter arrives in r9.
        noinline fn swapBytes(_: u64, _: u64, _: u64, _: u64, _: u64, p: *[2]u8) u16 {
            var low: u8 = 0;
            var high: u8 = 0;
            asm volatile ("xchgb %%al, %%ah"
                : [low] "={al}" (low),
                  [high] "={ah}" (high),
                : [a] "{al}" (p[0]),
                  [b] "{ah}" (p[1]),
            );
            p[1] = high;
            return low;
        }
    };
    var bytes: [2]u8 = .{ 0x34, 0x12 };
    try expectEqual(0x12, S.swapBytes(0, 0, 0, 0, 0, &bytes));
    try expectEqual([2]u8{ 0x34, 0x34 }, bytes);
}

test "functions with the calling convention of Windows keep xmm6 to xmm15 (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    const S = struct {
        const win64: std.lang.CallingConvention = .{ .x86_64_win = .{} };
        const V = @Vector(2, u64);

        fn clobbers() callconv(win64) void {
            asm volatile (
                \\ xorps %%xmm6, %%xmm6
                \\ xorps %%xmm7, %%xmm7
                \\ xorps %%xmm8, %%xmm8
                \\ xorps %%xmm9, %%xmm9
                \\ xorps %%xmm10, %%xmm10
                \\ xorps %%xmm11, %%xmm11
                \\ xorps %%xmm12, %%xmm12
                \\ xorps %%xmm13, %%xmm13
                \\ xorps %%xmm14, %%xmm14
                \\ xorps %%xmm15, %%xmm15
                ::: .{
                    .xmm6 = true,
                    .xmm7 = true,
                    .xmm8 = true,
                    .xmm9 = true,
                    .xmm10 = true,
                    .xmm11 = true,
                    .xmm12 = true,
                    .xmm13 = true,
                    .xmm14 = true,
                    .xmm15 = true,
                });
        }
        fn callsZig() callconv(win64) void {
            zig();
        }
        fn callsFloats() callconv(win64) void {
            result = floats(1, 2, 3, 4, 5, 6, 7, 8);
        }
        fn callsWindows() callconv(win64) void {
            @call(.never_inline, clobbers, .{});
            result = 9;
        }
        noinline fn zig() void {
            asm volatile ("xorps %%xmm15, %%xmm15" ::: .{ .xmm15 = true });
        }
        noinline fn floats(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64) f64 {
            return a + b + c + d + e + f + g + h;
        }
        var result: f64 = 0;

        fn check(function: *const fn () callconv(win64) void) !void {
            var in: [10]V = undefined;
            for (&in, 6..) |*v, i| v.* = .{ 0x1111 * i, ~(0x1111 * i) };
            var x6: V = undefined;
            var x7: V = undefined;
            var x8: V = undefined;
            var x9: V = undefined;
            var x10: V = undefined;
            var x11: V = undefined;
            var x12: V = undefined;
            var x13: V = undefined;
            var x14: V = undefined;
            var x15: V = undefined;
            asm volatile (
                \\ movq %%rsp, %%rbx
                \\ leaq -160(%%rsp), %%rsp
                \\ andq $-16, %%rsp
                \\ callq *%%r12
                \\ movq %%rbx, %%rsp
                : [x6] "={xmm6}" (x6),
                  [x7] "={xmm7}" (x7),
                  [x8] "={xmm8}" (x8),
                  [x9] "={xmm9}" (x9),
                  [x10] "={xmm10}" (x10),
                  [x11] "={xmm11}" (x11),
                  [x12] "={xmm12}" (x12),
                  [x13] "={xmm13}" (x13),
                  [x14] "={xmm14}" (x14),
                  [x15] "={xmm15}" (x15),
                : [function] "{r12}" (function),
                  [i6] "{xmm6}" (in[0]),
                  [i7] "{xmm7}" (in[1]),
                  [i8] "{xmm8}" (in[2]),
                  [i9] "{xmm9}" (in[3]),
                  [i10] "{xmm10}" (in[4]),
                  [i11] "{xmm11}" (in[5]),
                  [i12] "{xmm12}" (in[6]),
                  [i13] "{xmm13}" (in[7]),
                  [i14] "{xmm14}" (in[8]),
                  [i15] "{xmm15}" (in[9]),
                : .{
                  .rax = true,
                  .rbx = true,
                  .rcx = true,
                  .rdx = true,
                  .r8 = true,
                  .r9 = true,
                  .r10 = true,
                  .r11 = true,
                  .xmm0 = true,
                  .xmm1 = true,
                  .xmm2 = true,
                  .xmm3 = true,
                  .xmm4 = true,
                  .xmm5 = true,
                  .memory = true,
                  .cc = true,
                });
            for (in, [10]V{ x6, x7, x8, x9, x10, x11, x12, x13, x14, x15 }) |expected, actual|
                try expectEqual(@as([2]u64, expected), @as([2]u64, actual));
        }
    };
    try S.check(&S.clobbers);
    try S.check(&S.callsZig);
    try S.check(&S.callsFloats);
    try expectEqual(36, S.result);
    try S.check(&S.callsWindows);
    try expectEqual(9, S.result);
}
