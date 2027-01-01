const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

const supports_128_bit_atomics = switch (builtin.cpu.arch) {
    // TODO: Ideally this could be sync'd with the logic in Sema.
    .aarch64 => true,
    .aarch64_be => builtin.cpu.has(.aarch64, .lse),
    .x86_64 => builtin.cpu.has(.x86, .cx16),
    else => false,
};

/// LLVM generates wrong code for `.Max` and `.Min` of 8 and 16 bits on mips, also for C: comparisons of the
/// old value with a large unsigned constant, and without optimization on big-endian also the new value.
inline fn hasWrongAtomicMax(comptime T: type) bool {
    return builtin.cpu.arch.isMIPS() and @sizeOf(T) < 4 and !@inComptime() and
        (@typeInfo(T).int.signedness == .unsigned or comptime (builtin.cpu.arch.endian() == .big and builtin.mode == .debug));
}

test "cmpxchg" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testCmpxchg();
    try comptime testCmpxchg();
}

fn testCmpxchg() !void {
    var x: i32 = 1234;
    if (@cmpxchgWeak(i32, &x, 99, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(i32, &x, 1234, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    }
    try expect(x == 5678);

    try expect(@cmpxchgStrong(i32, &x, 5678, 42, .seq_cst, .seq_cst) == null);
    try expect(x == 42);
}

test "atomicrmw and atomicload" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var data: u8 = 200;
    try testAtomicRmw(&data);
    try expect(data == 42);
    try testAtomicLoad(&data);
}

fn testAtomicRmw(ptr: *u8) !void {
    const prev_value = @atomicRmw(u8, ptr, .Xchg, 42, .seq_cst);
    try expect(prev_value == 200);
    comptime {
        var x: i32 = 1234;
        const y: i32 = 12345;
        try expect(@atomicLoad(i32, &x, .seq_cst) == 1234);
        try expect(@atomicLoad(i32, &y, .seq_cst) == 12345);
    }
}

fn testAtomicLoad(ptr: *u8) !void {
    const x = @atomicLoad(u8, ptr, .seq_cst);
    try expect(x == 42);
}

test "cmpxchg with ptr" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var data1: i32 = 1234;
    var data2: i32 = 5678;
    var data3: i32 = 9101;
    var x: *i32 = &data1;
    if (@cmpxchgWeak(*i32, &x, &data2, &data3, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == &data1);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(*i32, &x, &data1, &data3, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == &data1);
    }
    try expect(x == &data3);

    try expect(@cmpxchgStrong(*i32, &x, &data3, &data2, .seq_cst, .seq_cst) == null);
    try expect(x == &data2);
}

test "cmpxchg with ignored result" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var x: i32 = 1234;

    _ = @cmpxchgStrong(i32, &x, 1234, 5678, .monotonic, .monotonic);

    try expect(5678 == x);
}

test "128-bit cmpxchg" {
    // TODO: this must appear first
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    try test_u128_cmpxchg();
    try comptime test_u128_cmpxchg();
}

fn test_u128_cmpxchg() !void {
    var x: u128 align(16) = 1234;
    if (@cmpxchgWeak(u128, &x, 99, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(u128, &x, 1234, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    }
    try expect(x == 5678);

    try expect(@cmpxchgStrong(u128, &x, 5678, 42, .seq_cst, .seq_cst) == null);
    try expect(x == 42);

    var a: u128 align(16) = 40;
    var b: u128 align(16) = 2;
    _ = &a;
    _ = &b;
    try expect(@cmpxchgStrong(u128, &x, a | b, a & b, .seq_cst, .seq_cst) == null);
    try expect(x == 0);
}

test "the result of cmpxchg is stored through a pointer" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    try testStoreCmpxchgResult(u32);
    if (supports_128_bit_atomics) inline for (.{ u65, i80, u96, i127, u128 }) |T| try testStoreCmpxchgResult(T);
}

fn testStoreCmpxchgResult(comptime T: type) !void {
    const S = struct {
        before: u8 = 1,
        result: ?T = 3,
        after: u8 = 2,

        noinline fn store(ptr: *T, expected: T, result: *?T) void {
            result.* = @cmpxchgStrong(T, ptr, expected, 6, .seq_cst, .seq_cst);
        }
        noinline fn storeField(ptr: *T, expected: T, s: *volatile @This()) void {
            s.result = @cmpxchgStrong(T, ptr, expected, 7, .seq_cst, .seq_cst);
        }
        noinline fn storeElem(ptr: *T, expected: T, results: []?T, index: usize) void {
            results[index] = @cmpxchgStrong(T, ptr, expected, 8, .seq_cst, .seq_cst);
        }
        /// This address is not mapped, so the store must not happen.
        noinline fn storeToAddress(ptr: *T, expected: T, call: bool) void {
            if (!call) return;
            const result: *?T = @ptrFromInt(@as(usize, @truncate(0x1234_5678_9abc_de00)));
            result.* = @cmpxchgStrong(T, ptr, expected, 9, .seq_cst, .seq_cst);
        }
    };
    const old: T = std.math.maxInt(T) - 4;
    var x: T align(16) = old;
    var results: [3]?T = @splat(3);
    S.store(&x, 5, &results[1]);
    try expect(results[0].? == 3 and results[1].? == old and results[2].? == 3);
    S.store(&x, old, &results[1]);
    try expect(results[0].? == 3 and results[1] == null and results[2].? == 3);

    var s: S = .{};
    S.storeField(&x, 5, &s);
    try expect(s.before == 1 and s.result.? == 6 and s.after == 2);
    S.storeField(&x, 6, &s);
    try expect(s.before == 1 and s.result == null and s.after == 2);

    S.storeElem(&x, 5, &results, 2);
    try expect(results[1] == null and results[2].? == 7);
    S.storeElem(&x, 7, &results, 2);
    try expect(results[0].? == 3 and results[2] == null);

    S.storeToAddress(&x, 8, false);
    try expect(x == 8);
}

var a_global_variable = @as(u32, 1234);

test "cmpxchg on a global variable" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    _ = @cmpxchgStrong(u32, &a_global_variable, 1234, 42, .acquire, .monotonic);
    try expect(a_global_variable == 42);
}

test "atomic load and rmw with enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    const Value = enum(u8) { a, b, c };
    var x = Value.a;

    try expect(@atomicLoad(Value, &x, .seq_cst) != .b);

    _ = @atomicRmw(Value, &x, .Xchg, .c, .seq_cst);
    try expect(@atomicLoad(Value, &x, .seq_cst) == .c);
    try expect(@atomicLoad(Value, &x, .seq_cst) != .a);
    try expect(@atomicLoad(Value, &x, .seq_cst) != .b);
}

test "atomic store" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try comptime testAtomicStore();
    try testAtomicStore();
}

fn testAtomicStore() !void {
    var x: u32 = 0;
    @atomicStore(u32, &x, 1, .seq_cst);
    try expect(@atomicLoad(u32, &x, .seq_cst) == 1);
    @atomicStore(u32, &x, 12345678, .seq_cst);
    try expect(@atomicLoad(u32, &x, .seq_cst) == 12345678);
}

test "atomicrmw with floats" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testAtomicRmwFloat(f32);
    try comptime testAtomicRmwFloat(f32);
    if (builtin.zig_backend == .stage2_llvm) try testAtomicRmwFloat(f16);
}

fn testAtomicRmwFloat(comptime T: type) !void {
    var x: T = 0;
    try expect(x == 0);
    _ = @atomicRmw(T, &x, .Xchg, 1, .seq_cst);
    try expect(x == 1);
    _ = @atomicRmw(T, &x, .Add, 5, .seq_cst);
    try expect(x == 6);
    _ = @atomicRmw(T, &x, .Sub, 2, .seq_cst);
    try expect(x == 4);
    _ = @atomicRmw(T, &x, .Max, 13, .seq_cst);
    try expect(x == 13);
    _ = @atomicRmw(T, &x, .Min, 42, .seq_cst);
    try expect(x == 13);
}

test "atomicrmw with ints" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testAtomicRmwInts();
    try comptime testAtomicRmwInts();
}

fn testAtomicRmwInts() !void {
    // TODO: Use the max atomic bit size for the target, maybe builtin?
    try testAtomicRmwInt(.unsigned, 8);

    if (builtin.cpu.arch == .x86_64) {
        try testAtomicRmwInt(.unsigned, 16);
        try testAtomicRmwInt(.unsigned, 32);
        try testAtomicRmwInt(.unsigned, 64);
    }
}

fn testAtomicRmwInt(comptime signedness: std.builtin.Signedness, comptime N: usize) !void {
    const int = @Int(signedness, N);

    var x: int = 1;
    var res = @atomicRmw(int, &x, .Xchg, 3, .seq_cst);
    try expect(x == 3 and res == 1);

    res = @atomicRmw(int, &x, .Add, 3, .seq_cst);
    var y: int = 3;
    try expect(res == y);
    y = y + 3;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Sub, 1, .seq_cst);
    try expect(res == y);
    y = y - 1;
    try expect(x == y);

    res = @atomicRmw(int, &x, .And, 4, .seq_cst);
    try expect(res == y);
    y = y & 4;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Nand, 4, .seq_cst);
    try expect(res == y);
    y = ~(y & 4);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Or, 6, .seq_cst);
    try expect(res == y);
    y = y | 6;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Xor, 2, .seq_cst);
    try expect(res == y);
    y = y ^ 2;
    try expect(x == y);

    if (hasWrongAtomicMax(int)) return;

    res = @atomicRmw(int, &x, .Max, 1, .seq_cst);
    try expect(res == y);
    y = @max(y, 1);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Min, 1, .seq_cst);
    try expect(res == y);
    y = @min(y, 1);
    try expect(x == y);
}

test "atomicrmw with 128-bit ints" {
    // TODO: this must appear first
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    try testAtomicRmwInt128(.signed);
    try testAtomicRmwInt128(.unsigned);
    try comptime testAtomicRmwInt128(.signed);
    try comptime testAtomicRmwInt128(.unsigned);
}

fn testAtomicRmwInt128(comptime signedness: std.builtin.Signedness) !void {
    const uint = @Int(.unsigned, 128);
    const int = @Int(signedness, 128);

    const initial: int = @as(int, @bitCast(@as(uint, 0xaaaaaaaa_bbbbbbbb_cccccccc_dddddddd)));
    const replacement: int = 0x00000000_00000005_00000000_00000003;

    var x: int align(16) = initial;
    var res = @atomicRmw(int, &x, .Xchg, replacement, .seq_cst);
    try expect(x == replacement and res == initial);

    var operator: int = 0x00000001_00000000_20000000_00000000;
    res = @atomicRmw(int, &x, .Add, operator, .seq_cst);
    var y: int = replacement;
    try expect(res == y);
    y = y + operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Sub, operator, .seq_cst);
    try expect(res == y);
    y = y - operator;
    try expect(x == y);

    operator = 0x12345678_87654321_12345678_87654321;
    res = @atomicRmw(int, &x, .And, operator, .seq_cst);
    try expect(res == y);
    y = y & operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Nand, operator, .seq_cst);
    try expect(res == y);
    y = ~(y & operator);
    try expect(x == y);

    operator = 0x12340000_56780000_67890000_98760000;
    res = @atomicRmw(int, &x, .Or, operator, .seq_cst);
    try expect(res == y);
    y = y | operator;
    try expect(x == y);

    operator = 0x0a0b0c0d_0e0f0102_03040506_0708090a;
    res = @atomicRmw(int, &x, .Xor, operator, .seq_cst);
    try expect(res == y);
    y = y ^ operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Max, operator, .seq_cst);
    try expect(res == y);
    y = @max(y, operator);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Min, operator, .seq_cst);
    try expect(res == y);
    y = @min(y, operator);
    try expect(x == y);
}

test "atomics with different types" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testAtomicsWithType(bool, true, false);

    try testAtomicsWithType(u1, 0, 1);
    try testAtomicsWithType(i4, 2, 1);
    try testAtomicsWithType(u5, 2, 1);
    try testAtomicsWithType(i15, 2, 1);
    try testAtomicsWithType(u24, 2, 1);

    try testAtomicsWithType(u0, 0, 0);

    try testAtomicsWithType(enum(u32) { x = 1234, y = 5678 }, .x, .y);
    try testAtomicsWithType(enum(u19) { x = 1234, y = 5678 }, .x, .y);

    try testAtomicsWithPackedStruct(
        packed struct { x: u7, y: u24, z: bool },
        .{ .x = 1, .y = 2, .z = true },
        .{ .x = 3, .y = 4, .z = false },
    );
    try testAtomicsWithPackedStruct(
        packed struct { x: u19, y: bool },
        .{ .x = 1, .y = true },
        .{ .x = 3, .y = false },
    );
}

test "atomics with negative integers and with integers that do not fill their bytes" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testAllAtomics(i8, -3, 5);
    try testAllAtomics(i16, 5, -300);
    try testAllAtomics(i32, -3, std.math.minInt(i32));
    try testAllAtomics(i5, 15, 1);
    try testAllAtomics(i5, -3, -16);
    try testAllAtomics(u5, 31, 3);
    try testAllAtomics(i12, -2048, -7);
    try testAllAtomics(u12, 0xfff, 0x123);
    try testAllAtomics(i24, -3, std.math.minInt(i24));
    try testAllAtomics(u24, 0xfffffe, 0x123456);
    if (@sizeOf(usize) >= 8) {
        try testAllAtomics(i64, -3, std.math.minInt(i64));
        try testAllAtomics(i40, -3, std.math.minInt(i40));
        try testAllAtomics(u40, 0xff_ffff_fffe, 0x12_3456_789a);
    }
    if (supports_128_bit_atomics) {
        try testAllAtomics(i100, -3, std.math.minInt(i100));
        try testAllAtomics(u100, std.math.maxInt(u100), 0x123456789abcdef);
        // The high half of the difference is zero, although the high halves can be different.
        try testAllAtomics(u128, 5, 3);
        try testAllAtomics(u128, 1 << 64, (1 << 64) - 1);
        try testAllAtomics(i128, -3, -5);
        try testAllAtomics(i128, 0, -1);
        try testAllAtomics(u65, 1 << 64 | 5, 1 << 64 | 3);
        try testAllAtomics(i127, std.math.minInt(i127) + 5, std.math.minInt(i127) + 3);
    }
}

test "result of a comparison is used after an atomic operation" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        var x: u32 = 0;

        noinline fn add(a: u32, b: u32) u32 {
            const less = a < b;
            const old = @atomicRmw(u32, &x, .Add, 1, .seq_cst);
            return if (less) old else 0;
        }
        noinline fn bitOr(a: u32, b: u32) bool {
            const less = a < b;
            _ = @atomicRmw(u32, &x, .Or, 1, .seq_cst);
            return less;
        }
        noinline fn max(a: u32, b: u32) u32 {
            const less = a < b;
            const old = @atomicRmw(u32, &x, .Max, 1000, .seq_cst);
            return if (less) old else 0;
        }
    };
    S.x = 77;
    try expect(S.add(1, 2) == 77);
    try expect(S.add(2, 1) == 0);
    try expect(S.x == 79);
    S.x = std.math.maxInt(u32);
    try expect(S.add(1, 2) == std.math.maxInt(u32));
    try expect(S.add(2, 1) == 0);
    try expect(S.bitOr(1, 2));
    try expect(!S.bitOr(2, 1));
    S.x = 5;
    try expect(S.max(1, 2) == 5);
    try expect(S.max(2, 1) == 0);
    try expect(S.x == 1000);
}

test "loads do not pass an exchange before them with an unused result" {
    // An emulator can have its own order of loads and stores.
    if (builtin.single_threaded or builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    try expect(!try exchangesAreReordered(.seq_cst));
    try expect(!try exchangesAreReordered(.acq_rel));
}

/// Two threads write a variable each, and then read the one of the other thread. One of them must see the write.
fn exchangesAreReordered(comptime order: std.lang.AtomicOrder) !bool {
    const S = struct {
        const Variable = struct { value: u32 align(128) = 0 };
        var own: [2]Variable = @splat(.{});
        var shared: Variable = .{};
        var steps: [2]Variable = @splat(.{});
        var loaded: [2]u32 = undefined;
        var reordered = false;

        fn waitForOther(me: u1) void {
            const step = @atomicRmw(u32, &steps[me].value, .Add, 1, .seq_cst) + 1;
            var spins: u32 = 0;
            while (@atomicLoad(u32, &steps[~me].value, .seq_cst) < step) {
                spins += 1;
                if (spins % 1000 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }
        fn run(me: u1) void {
            for (0..20_000) |_| {
                own[me].value = 0;
                waitForOther(me);
                if (order == .seq_cst) {
                    _ = @atomicRmw(u32, &own[me].value, .Xchg, 1, order);
                    loaded[me] = @atomicLoad(u32, &own[~me].value, order);
                } else {
                    @atomicStore(u32, &own[me].value, 1, .monotonic);
                    // The second exchange reads the value of the first one, and so sees what is before it.
                    _ = @atomicRmw(u32, &shared.value, .Xchg, me, order);
                    loaded[me] = @atomicLoad(u32, &own[~me].value, .monotonic);
                }
                waitForOther(me);
                if (me == 0 and loaded[0] == 0 and loaded[1] == 0) reordered = true;
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, S.run, .{1});
    S.run(0);
    thread.join();
    return S.reordered;
}

test "atomic store to a pointer which a function returns" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        noinline fn get(p: anytype) @TypeOf(p) {
            return p;
        }
    };
    var x: u32 = 1;
    @atomicStore(u32, S.get(&x), 2, .seq_cst);
    try expect(x == 2);
    if (supports_128_bit_atomics) {
        var y: u128 = 1;
        @atomicStore(u128, S.get(&y), 0x1234_00000000_00000000_00005678, .seq_cst);
        try expect(y == 0x1234_00000000_00000000_00005678);
    }
}

fn testAllAtomics(comptime T: type, a: T, b: T) !void {
    const S = struct {
        // Not inline, so that the function gets the value in a register.
        noinline fn expectEqual(expected: T, actual: T) !void {
            try expect(expected == actual);
            try expect((expected < 0) == (actual < 0));
        }
    };

    var x: T = a;
    try S.expectEqual(a, @atomicLoad(T, &x, .seq_cst));
    @atomicStore(T, &x, b, .seq_cst);
    try S.expectEqual(b, x);
    try S.expectEqual(b, @atomicLoad(T, &x, .seq_cst));

    try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst) == null);
    try S.expectEqual(a, x);
    try S.expectEqual(a, @cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst).?);
    try S.expectEqual(a, x);

    inline for (@typeInfo(std.lang.AtomicRmwOp).@"enum".field_names) |name| {
        const op = @field(std.lang.AtomicRmwOp, name);
        if ((op == .Max or op == .Min) and hasWrongAtomicMax(T)) continue;
        x = a;
        try S.expectEqual(a, @atomicRmw(T, &x, op, b, .seq_cst));
        try S.expectEqual(switch (op) {
            .Xchg => b,
            .Add => a +% b,
            .Sub => a -% b,
            .And => a & b,
            .Nand => ~(a & b),
            .Or => a | b,
            .Xor => a ^ b,
            .Max => @max(a, b),
            .Min => @min(a, b),
        }, x);
    }
}

fn testAtomicsWithType(comptime T: type, a: T, b: T) !void {
    var x: T = b;
    @atomicStore(T, &x, a, .seq_cst);
    try expect(x == a);
    try expect(@atomicLoad(T, &x, .seq_cst) == a);
    try expect(@atomicRmw(T, &x, .Xchg, b, .seq_cst) == a);
    try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst) == null);
    if (@sizeOf(T) != 0)
        try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst).? == a);
}

fn testAtomicsWithPackedStruct(comptime T: type, a: T, b: T) !void {
    const BackingInt = @typeInfo(T).@"struct".backing_integer.?;
    var x: T = b;
    @atomicStore(T, &x, a, .seq_cst);
    try expect(@as(BackingInt, @bitCast(x)) == @as(BackingInt, @bitCast(a)));
    try expect(@as(BackingInt, @bitCast(@atomicLoad(T, &x, .seq_cst))) == @as(BackingInt, @bitCast(a)));
    try expect(@as(BackingInt, @bitCast(@atomicRmw(T, &x, .Xchg, b, .seq_cst))) == @as(BackingInt, @bitCast(a)));
    try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst) == null);
    if (@sizeOf(T) != 0)
        try expect(@as(BackingInt, @bitCast(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst).?)) == @as(BackingInt, @bitCast(a)));
}

test "return @atomicStore, using it as a void value" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const A = struct {
            value: usize,

            pub fn store(self: *A, value: usize) void {
                return @atomicStore(usize, &self.value, value, .unordered);
            }

            pub fn store2(self: *A, value: usize) void {
                return switch (value) {
                    else => @atomicStore(usize, &self.value, value, .unordered),
                };
            }
        };

        fn doTheTest() !void {
            var x: A = .{ .value = 5 };
            x.store(10);
            try expect(x.value == 10);
            x.store(100);
            try expect(x.value == 100);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "atomic load and store of floats" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testAtomicLoadStoreFloat(f16);
    try testAtomicLoadStoreFloat(f32);
    if (@sizeOf(usize) >= 8) try testAtomicLoadStoreFloat(f64);
}

fn testAtomicLoadStoreFloat(comptime T: type) !void {
    var x: T = 1.5;
    try expect(@atomicLoad(T, &x, .unordered) == 1.5);
    @atomicStore(T, &x, -2.25, .monotonic);
    try expect(@atomicLoad(T, &x, .monotonic) == -2.25);
    @atomicStore(T, &x, 3.5, .release);
    try expect(@atomicLoad(T, &x, .acquire) == 3.5);
    @atomicStore(T, &x, 0.125, .seq_cst);
    try expect(@atomicLoad(T, &x, .seq_cst) == 0.125);
    try expect(x == 0.125);
}

test "atomic operations with floats of 80 and 128 bits" {
    if (!supports_128_bit_atomics) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest; // C compilers do not support `f80` here.

    inline for (.{ f80, f128, c_longdouble }) |T| {
        try testAtomicWideFloat(T);
        try comptime testAtomicWideFloat(T);

        // The normal alignment is enough if there is no instruction for it.
        const constant: T = 1.5;
        comptime var x: T = @atomicLoad(T, &constant, .seq_cst);
        try expect(@atomicRmw(T, &x, .Add, 1, .seq_cst) == 1.5);
        try expect(@atomicLoad(T, &x, .seq_cst) == 2.5);
        @atomicStore(T, &x, -4, .seq_cst);
        try expect(x == -4 and @atomicLoad(T, &constant, .seq_cst) == 1.5);
    }
}

test "atomic operations with integers of 65 to 127 bits ignore the padding" {
    if (!supports_128_bit_atomics) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest; // C compilers have no atomics of this size.

    inline for (.{ u65, i65, u80, i80, u96, i96, i100, u127 }) |T| try testAtomicsIgnorePadding(T);
}

test "loops with integers of 65 to 127 bits ignore the padding" {
    if (!supports_128_bit_atomics) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest; // C compilers have no atomics of this size.

    inline for (.{ u65, u95, u96, i96, u97, u127 }) |T| {
        const S = struct {
            const Packed = packed struct(T) { x: T };

            noinline fn max(ptr: *T, operand: T) T {
                var old = @atomicLoad(T, ptr, .monotonic);
                while (@cmpxchgWeak(T, ptr, old, @max(old, operand), .seq_cst, .monotonic)) |actual| old = actual;
                return old;
            }
            // This is also a loop with `@cmpxchgWeak`.
            noinline fn packedMax(ptr: *Packed, operand: Packed) Packed {
                return @atomicRmw(Packed, ptr, .Max, operand, .seq_cst);
            }
        };
        const all_padding = ~@as(u128, std.math.maxInt(@Int(.unsigned, @bitSizeOf(T))));
        for ([_]u128{ 0, all_padding, all_padding & -%all_padding }) |padding| {
            var memory: u128 = 1 | padding;
            const ptr: *T = @ptrCast(&memory);
            try expect(S.max(ptr, 5) == 1);
            try expect(ptr.* == 5);
            memory = 5 | padding;
            try expect(S.max(ptr, 1) == 5);
            try expect(ptr.* == 5);

            memory = 1 | padding;
            const packed_ptr: *S.Packed = @ptrCast(&memory);
            try expect(S.packedMax(packed_ptr, .{ .x = 5 }).x == 1);
            try expect(packed_ptr.x == 5);
        }
    }
}

test "atomic operations with small integers, enums and bool ignore the padding" {
    switch (builtin.zig_backend) {
        .stage2_llvm, .stage2_aarch64, .stage2_wasm, .stage2_x86_64 => {},
        else => return error.SkipZigTest, // TODO
    }

    inline for (.{ u7, i7, u12, i12, u24, i24 }) |T| try testAtomicsIgnorePadding(T);
    if (@bitSizeOf(usize) == 64) inline for (.{ u33, i33, u48, i48 }) |T| try testAtomicsIgnorePadding(T);

    const E = enum(u7) { a, b, c };
    var memory: u8 = 0x80;
    const e: *E = @ptrCast(&memory);
    try expect(@cmpxchgStrong(E, e, .a, .b, .seq_cst, .seq_cst) == null);
    memory |= 0x80;
    try expect(@atomicRmw(E, e, .Xchg, .c, .seq_cst) == .b);
    try expect(e.* == .c);

    const b: *bool = @ptrCast(&memory);
    for ([_]bool{ false, true }) |value| {
        memory = @as(u8, 0xfe) | @intFromBool(value);
        try expect(@atomicLoad(bool, b, .seq_cst) == value);
        try expect(@cmpxchgStrong(bool, b, !value, value, .seq_cst, .seq_cst).? == value);
        try expect(@atomicRmw(bool, b, .Xchg, value, .seq_cst) == value);
        memory |= 0xfe;
        try expect(@cmpxchgStrong(bool, b, value, !value, .seq_cst, .seq_cst) == null);
        try expect(b.* == !value);
    }
}

fn testAtomicsIgnorePadding(comptime T: type) !void {
    const Memory = @Int(.unsigned, 8 * @sizeOf(T));
    const all_padding = ~@as(Memory, std.math.maxInt(@Int(.unsigned, @bitSizeOf(T))));

    // All bits, all without the highest, and only the lowest. An `i80` with the first one could look negative.
    for ([_]Memory{ all_padding, all_padding & std.math.maxInt(Memory) >> 1, all_padding & -%all_padding }) |padding| {
        var memory: Memory = 5 | padding;
        const ptr: *T = @ptrCast(&memory);
        try expect(@atomicLoad(T, ptr, .seq_cst) == 5);
        try expect(@cmpxchgStrong(T, ptr, 5, 6, .seq_cst, .seq_cst) == null);
        memory |= padding;
        const results = [2]?T{ @cmpxchgStrong(T, ptr, 5, 7, .seq_cst, .seq_cst), null };
        try expect(results[0].? == 6 and results[1] == null);
        memory |= padding;
        var old: T = 5;
        while (@cmpxchgWeak(T, ptr, old, 8, .seq_cst, .seq_cst)) |actual| old = actual;
        try expect(old == 6);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Xchg, 7, .seq_cst) == 8);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Add, 1, .seq_cst) == 7);
        // A normal load can use the padding, so the operation must not have changed it.
        try expect(ptr.* == 8);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Max, 9, .seq_cst) == 8);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Max, 3, .seq_cst) == 9);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Min, 10, .seq_cst) == 9);
        try expect(ptr.* == 9);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Sub, 4, .seq_cst) == 9);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Or, 2, .seq_cst) == 5);
        try expect(@atomicRmw(T, ptr, .And, 6, .seq_cst) == 7);
        memory |= padding;
        try expect(@atomicRmw(T, ptr, .Xor, 1, .seq_cst) == 6);
        try expect(@atomicRmw(T, ptr, .Nand, 5, .seq_cst) == 7);
        try expect(ptr.* == ~@as(T, 5));
    }
}

fn testAtomicWideFloat(comptime T: type) !void {
    // An `f80` or `f128` that C does not have on the target can have less alignment than the instructions need.
    var x: T align(16) = 1.5;
    try expect(@atomicLoad(T, &x, .acquire) == 1.5);
    @atomicStore(T, &x, -2.25, .release);
    try expect(@atomicRmw(T, &x, .Xchg, 4, .seq_cst) == -2.25);
    try expect(@atomicRmw(T, &x, .Add, 0.5, .seq_cst) == 4);
    try expect(@atomicRmw(T, &x, .Sub, 6, .acq_rel) == 4.5);
    try expect(@atomicRmw(T, &x, .Max, 3, .monotonic) == -1.5);
    try expect(@atomicRmw(T, &x, .Max, 1, .acquire) == 3);
    try expect(@atomicRmw(T, &x, .Min, -7, .release) == 3);
    try expect(@atomicRmw(T, &x, .Min, 7, .seq_cst) == -7);
    try expect(x == -7);

    if (T != c_longdouble) {
        const Packed = packed struct { x: T };
        var p: Packed = .{ .x = 2 };
        // For some backends, this is a pointer to bits in the 16 bytes of the struct.
        if (@TypeOf(&p.x) != *T) {
            p.x = 3;
        } else try expect(@atomicRmw(T, &p.x, .Add, 1, .seq_cst) == 2);
        try expect(@atomicLoad(Packed, &p, .seq_cst).x == 3);
    }
}

test "atomic operations keep the padding bits of integers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn rmw(comptime T: type, comptime op: std.lang.AtomicRmwOp, ptr: *T, operand: T) void {
            _ = @atomicRmw(T, ptr, op, operand, .seq_cst);
        }
        /// A backend can use the padding bits here.
        noinline fn load(comptime T: type, ptr: *const T) i64 {
            return ptr.*;
        }
        fn check(comptime T: type) !void {
            const values = [_]T{ 0, 1, 2, std.math.maxInt(T), std.math.minInt(T) };
            for (values) |a| for (values) |b| {
                var x: T = a;
                rmw(T, .Add, &x, b);
                try expect(load(T, &x) == a +% b);
                x = a;
                rmw(T, .Sub, &x, b);
                try expect(load(T, &x) == a -% b);
                x = a;
                rmw(T, .Nand, &x, b);
                try expect(load(T, &x) == ~(a & b));
            };
        }
    };
    inline for (.{ u5, i5, u12, i12, u24, i24 }) |T| try S.check(T);
    if (@bitSizeOf(usize) == 64) inline for (.{ u40, i40 }) |T| try S.check(T);
}

test "atomic stores of enums and packed structs with a signed integer" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn store(comptime T: type, ptr: *T, value: T) void {
            @atomicStore(T, ptr, value, .seq_cst);
        }
        noinline fn exchange(comptime T: type, ptr: *T, value: T) T {
            return @atomicRmw(T, ptr, .Xchg, value, .seq_cst);
        }
        noinline fn compareAndSet(comptime T: type, ptr: *T, expected: T, value: T) bool {
            return @cmpxchgStrong(T, ptr, expected, value, .seq_cst, .seq_cst) == null;
        }
        noinline fn load(comptime T: type, ptr: *const T) T {
            return ptr.*;
        }
        noinline fn field(comptime T: type, ptr: *const T) i64 {
            return ptr.n;
        }
        fn check(comptime Int: type) !void {
            const E = enum(Int) { negative = -2, one = 1, _ };
            var e: E = .one;
            store(E, &e, .negative);
            try expect(load(E, &e) == .negative);
            try expect(compareAndSet(E, &e, .negative, .one));
            try expect(load(E, &e) == .one);
            try expect(exchange(E, &e, .negative) == .one);
            try expect(load(E, &e) == .negative);

            const P = packed struct(Int) { n: Int };
            var p: P = .{ .n = 1 };
            store(P, &p, .{ .n = -2 });
            try expect(field(P, &p) == -2);
            try expect(compareAndSet(P, &p, .{ .n = -2 }, .{ .n = -3 }));
            try expect(field(P, &p) == -3);
            try expect(exchange(P, &p, .{ .n = -4 }).n == -3);
            try expect(field(P, &p) == -4);
        }
    };
    inline for (.{ i5, i8, i12, i24 }) |Int| try S.check(Int);
    if (@bitSizeOf(usize) == 64) try S.check(i40);
}
