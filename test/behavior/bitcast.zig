const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const math = std.math;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;
const native_endian = builtin.target.cpu.arch.endian();

test "@bitCast iX -> uX (32, 64)" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;

    const bit_values = [_]usize{ 32, 64 };

    inline for (bit_values) |bits| {
        try testBitCast(bits);
        try comptime testBitCast(bits);
    }
}

test "@bitCast iX -> uX (8, 16, 128)" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    const bit_values = [_]usize{ 8, 16, 128 };

    inline for (bit_values) |bits| {
        try testBitCast(bits);
        try comptime testBitCast(bits);
    }
}

test "@bitCast iX -> uX exotic integers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const bit_values = [_]usize{ 1, 48, 27, 512, 493, 293, 125, 204, 112 };

    inline for (bit_values) |bits| {
        try testBitCast(bits);
        try comptime testBitCast(bits);
    }
}

fn testBitCast(comptime N: usize) !void {
    const iN = @Int(.signed, N);
    const uN = @Int(.unsigned, N);

    try expect(conv_iN(N, -1) == maxInt(uN));
    try expect(conv_uN(N, maxInt(uN)) == -1);

    try expect(conv_iN(N, maxInt(iN)) == maxInt(iN));
    try expect(conv_uN(N, maxInt(iN)) == maxInt(iN));

    try expect(conv_uN(N, 1 << (N - 1)) == minInt(iN));
    try expect(conv_iN(N, minInt(iN)) == (1 << (N - 1)));

    try expect(conv_uN(N, 0) == 0);
    try expect(conv_iN(N, 0) == 0);

    if (N > 24) {
        try expect(conv_uN(N, 0xf23456) == 0xf23456);
    }
}

fn conv_iN(comptime N: usize, x: @Int(.signed, N)) @Int(.unsigned, N) {
    return @as(@Int(.unsigned, N), @bitCast(x));
}

fn conv_uN(comptime N: usize, x: @Int(.unsigned, N)) @Int(.signed, N) {
    return @as(@Int(.signed, N), @bitCast(x));
}

test "nested bitcast" {
    const S = struct {
        fn moo(x: isize) !void {
            try expect(@as(isize, @intCast(42)) == x);
        }

        fn foo(x: isize) !void {
            try @This().moo(
                @as(isize, @bitCast(if (x != 0) @as(usize, @bitCast(x)) else @as(usize, @bitCast(x)))),
            );
        }
    };

    try S.foo(42);
    try comptime S.foo(42);
}

// issue #3010: compiler segfault
test "bitcast literal [4]u8 param to u32" {
    const ip = @as(u32, @bitCast([_]u8{ 255, 255, 255, 255 }));
    try expect(ip == maxInt(u32));
}

test "bitcast generates a temporary value" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var y: u16 = 0x55AA;
    _ = &y;
    const x: u16 = @bitCast(@as([2]u8, @bitCast(y)));
    try expect(y == x);
}

test "@bitCast packed structs at runtime and comptime" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const Full = packed struct {
        number: u16,
    };
    const Divided = packed struct {
        half1: u8,
        quarter3: u4,
        quarter4: u4,
    };
    const S = struct {
        fn doTheTest() !void {
            var full = Full{ .number = 0x1234 };
            _ = &full;
            const two_halves: Divided = @bitCast(full);
            try expect(two_halves.half1 == 0x34);
            try expect(two_halves.quarter3 == 0x2);
            try expect(two_halves.quarter4 == 0x1);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "bitcast packed struct to integer and back" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const LevelUpMove = packed struct {
        move_id: u9,
        level: u7,
    };
    const S = struct {
        fn doTheTest() !void {
            var move = LevelUpMove{ .move_id = 1, .level = 2 };
            _ = &move;
            const v: u16 = @bitCast(move);
            const back_to_a_move: LevelUpMove = @bitCast(v);
            try expect(back_to_a_move.move_id == 1);
            try expect(back_to_a_move.level == 2);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "implicit cast to error union by returning" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn entry() !void {
            try expect((func(-1) catch unreachable) == maxInt(u64));
        }
        pub fn func(sz: i64) anyerror!u64 {
            return @as(u64, @bitCast(sz));
        }
    };
    try S.entry();
    try comptime S.entry();
}

test "bitcast packed struct literal to byte" {
    const Foo = packed struct {
        value: u8,
    };
    const casted = @as(u8, @bitCast(Foo{ .value = 0xF }));
    try expect(casted == 0xf);
}

test "comptime bitcast used in expression has the correct type" {
    const Foo = packed struct {
        value: u8,
    };
    try expect(@as(u8, @bitCast(Foo{ .value = 0xF })) == 0xf);
}

test "bitcast passed as tuple element" {
    const S = struct {
        fn foo(args: anytype) !void {
            comptime assert(@TypeOf(args[0]) == f32);
            try expect(args[0] == 12.34);
        }
    };
    try S.foo(.{@as(f32, @bitCast(@as(u32, 0x414570A4)))});
}

test "triple level result location with bitcast sandwich passed as tuple element" {
    const S = struct {
        fn foo(args: anytype) !void {
            comptime assert(@TypeOf(args[0]) == f64);
            try expect(args[0] > 12.33 and args[0] < 12.35);
        }
    };
    try S.foo(.{@as(f64, @as(f32, @bitCast(@as(u32, 0x414570A4))))});
}

test "@bitCast packed struct of floats" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const Foo = packed struct {
        a: f16 = 0,
        b: f32 = 1,
        c: f64 = 2,
        d: f128 = 3,
    };

    const Foo2 = packed struct {
        a: f16 = 0,
        b: f32 = 1,
        c: f64 = 2,
        d: f128 = 3,
    };

    const S = struct {
        fn doTheTest() !void {
            var foo = Foo{};
            _ = &foo;
            const v: Foo2 = @bitCast(foo);
            try expect(v.a == foo.a);
            try expect(v.b == foo.b);
            try expect(v.c == foo.c);
            try expect(v.d == foo.d);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "comptime @bitCast packed struct to int and back" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = packed struct {
        void: void = {},
        uint: u8 = 13,
        uint_bit_aligned: u3 = 2,
        iint_pos: i4 = 1,
        iint_neg4: i3 = -4,
        iint_neg2: i3 = -2,
        float: f32 = 3.14,
        @"enum": enum(u2) { A, B = 1, C, D } = .B,
    };
    const Int = @typeInfo(S).@"struct".backing_integer.?;

    // S -> Int
    var s: S = .{};
    _ = &s;
    try expectEqual(@as(Int, @bitCast(s)), comptime @as(Int, @bitCast(S{})));

    // Int -> S
    var i: Int = 0;
    _ = &i;
    const rt_cast = @as(S, @bitCast(i));
    const ct_cast = comptime @as(S, @bitCast(@as(Int, 0)));
    inline for (@typeInfo(S).@"struct".field_names) |field_name| {
        try expectEqual(@field(rt_cast, field_name), @field(ct_cast, field_name));
    }
}

test "bitcast vector to integer and back" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var vec: @Vector(16, bool) = @splat(true);
    vec[1] = false;

    const int: u16 = @bitCast(vec);
    try expect(int == 0b1111_1111_1111_1101);

    const vec_again: @Vector(16, bool) = @bitCast(int);
    try expect(vec_again[0]);
    try expect(!vec_again[1]);
    try expect(vec_again[2]);
    try expect(vec_again[3]);
    try expect(vec_again[4]);
    try expect(vec_again[5]);
    try expect(vec_again[6]);
    try expect(vec_again[7]);
    try expect(vec_again[8]);
    try expect(vec_again[9]);
    try expect(vec_again[10]);
    try expect(vec_again[11]);
    try expect(vec_again[12]);
    try expect(vec_again[13]);
    try expect(vec_again[14]);
    try expect(vec_again[15]);

    const int_again: u16 = @bitCast(vec_again);
    try expect(int_again == 0b1111_1111_1111_1101);
}

test "bitcast vector elementwise" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(comptime len: comptime_int) !void {
            var floats: @Vector(len, f32) = std.simd.iota(f32, len) + @as(@Vector(len, f32), @splat(0.5));
            _ = &floats;
            const bits: @Vector(len, i32) = @bitCast(floats);
            inline for (0..len) |i| try expect(bits[i] == @as(i32, @bitCast(@as(f32, @floatFromInt(i)) + 0.5)));
            const floats_again: @Vector(len, f32) = @bitCast(bits);
            inline for (0..len) |i| try expect(floats_again[i] == @as(f32, @floatFromInt(i)) + 0.5);

            var unsigned: @Vector(len, u3) = std.simd.iota(u3, len);
            _ = &unsigned;
            const signed: @Vector(len, i3) = @bitCast(unsigned);
            inline for (0..len) |i| try expect(signed[i] == @as(i3, @bitCast(@as(u3, i))));
            const unsigned_again: @Vector(len, u3) = @bitCast(signed);
            inline for (0..len) |i| try expect(unsigned_again[i] == i);
        }
    };

    inline for (.{ 1, 2, 3, 4, 8 }) |len| {
        try S.doTheTest(len);
        try comptime S.doTheTest(len);
    }
}

fn bitCastWrapper16(x: f16) u16 {
    return @as(u16, @bitCast(x));
}
fn bitCastWrapper32(x: f32) u32 {
    return @as(u32, @bitCast(x));
}
fn bitCastWrapper64(x: f64) u64 {
    return @as(u64, @bitCast(x));
}
fn bitCastWrapper128(x: f128) u128 {
    return @as(u128, @bitCast(x));
}
test "bitcast nan float does not modify signaling bit" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch.isPowerPC()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    const snan_u16: u16 = 0x7D00;
    const snan_u32: u32 = 0x7FA00000;
    const snan_u64: u64 = 0x7FF4000000000000;
    const snan_u128: u128 = 0x7FFF4000000000000000000000000000;

    // 16 bit
    const snan_f16_const = math.snan(f16);
    try expectEqual(snan_u16, @as(u16, @bitCast(snan_f16_const)));
    try expectEqual(snan_u16, bitCastWrapper16(snan_f16_const));

    var snan_f16_var = math.snan(f16);
    _ = &snan_f16_var;
    try expectEqual(snan_u16, @as(u16, @bitCast(snan_f16_var)));
    try expectEqual(snan_u16, bitCastWrapper16(snan_f16_var));

    // 32 bit
    const snan_f32_const = math.snan(f32);
    try expectEqual(snan_u32, @as(u32, @bitCast(snan_f32_const)));
    try expectEqual(snan_u32, bitCastWrapper32(snan_f32_const));

    var snan_f32_var = math.snan(f32);
    _ = &snan_f32_var;
    try expectEqual(snan_u32, @as(u32, @bitCast(snan_f32_var)));
    try expectEqual(snan_u32, bitCastWrapper32(snan_f32_var));

    // 64 bit
    const snan_f64_const = math.snan(f64);
    try expectEqual(snan_u64, @as(u64, @bitCast(snan_f64_const)));
    try expectEqual(snan_u64, bitCastWrapper64(snan_f64_const));

    var snan_f64_var = math.snan(f64);
    _ = &snan_f64_var;
    try expectEqual(snan_u64, @as(u64, @bitCast(snan_f64_var)));
    try expectEqual(snan_u64, bitCastWrapper64(snan_f64_var));

    // 128 bit
    const snan_f128_const = math.snan(f128);
    try expectEqual(snan_u128, @as(u128, @bitCast(snan_f128_const)));
    try expectEqual(snan_u128, bitCastWrapper128(snan_f128_const));

    var snan_f128_var = math.snan(f128);
    _ = &snan_f128_var;
    try expectEqual(snan_u128, @as(u128, @bitCast(snan_f128_var)));
    try expectEqual(snan_u128, bitCastWrapper128(snan_f128_var));
}

fn testNanBits(comptime T: type) !void {
    const Bits = @Int(.unsigned, @bitSizeOf(T));
    const S = struct {
        noinline fn bits(x: T) Bits {
            return @bitCast(x);
        }
        const payload: T = @bitCast(@as(Bits, @bitCast(math.nan(T))) | 5);
        const all = [_]T{ math.nan(T), -math.nan(T), payload, -payload };
    };
    const want: [S.all.len]Bits = comptime @bitCast(S.all);
    // The constants in memory, and in code.
    var all: *const [S.all.len]T = &S.all;
    _ = &all;
    for (all, want) |x, expected| try expectEqual(expected, S.bits(x));
    inline for (S.all, want) |x, expected| try expectEqual(expected, S.bits(x));
}

test "quiet NaNs have the same bits at compile time and at run time" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and (builtin.abi == .msvc or builtin.abi == .itanium)) return error.SkipZigTest; // C has only one NaN there

    inline for (.{ f16, f32, f64, f128 }) |T| try testNanBits(T);
}

test "@bitCast of packed struct of bools all true" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    const P = packed struct {
        b0: bool,
        b1: bool,
        b2: bool,
        b3: bool,
    };
    var p = std.mem.zeroes(P);
    p.b0 = true;
    p.b1 = true;
    p.b2 = true;
    p.b3 = true;
    try expect(@as(u8, @as(u4, @bitCast(p))) == 15);
}

test "@bitCast of packed struct of bools all false" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const P = packed struct {
        b0: bool,
        b1: bool,
        b2: bool,
        b3: bool,
    };
    var p = std.mem.zeroes(P);
    p.b0 = false;
    p.b1 = false;
    p.b2 = false;
    p.b3 = false;
    try expect(@as(u8, @as(u4, @bitCast(p))) == 0);
}

test "@bitCast of packed struct with void field to integer" {
    const S = packed struct(u8) {
        v: void,
        x: u8,

        fn doTheTest(x: u8) !void {
            // Intentionally using `@as` to avoid RLS which masks the bug
            const foo = @as(@This(), .{ .v = {}, .x = x });
            const as_int: u8 = @bitCast(foo);
            try expect(as_int == x);
        }
    };
    try S.doTheTest(123);
    try comptime S.doTheTest(123);
}

test "@bitCast of packed struct with void field and multiple integers" {
    const S = packed struct {
        x: u8,
        v: void,
        y: u8,

        fn doTheTest(x: u8, y: u8) !void {
            const foo = @as(@This(), .{ .x = x, .v = {}, .y = y });
            const as_int: u16 = @bitCast(foo);
            try expect(as_int == @as(u16, y) << 8 | x);
        }
    };
    try S.doTheTest(123, 45);
    try comptime S.doTheTest(123, 45);
}

test "@bitCast vector to array with different element size" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const static = struct {
        fn doTheTest(v: @Vector(4, u5)) !void {
            const result: [5]u4 = @bitCast(v);
            // See the definition of `v` in the test proper for these values.
            try expect(result[0] == 0b0010);
            try expect(result[1] == 0b1110);
            try expect(result[2] == 0b0101);
            try expect(result[3] == 0b0110);
            try expect(result[4] == 0b0000);
        }
    };
    // The strange digit groupings here are to indicate how this maps to `expected` above.
    const v: @Vector(4, u5) = .{
        0b0_0010,
        0b01_111,
        0b110_01,
        0b0000_0,
    };
    try static.doTheTest(v);
    try comptime static.doTheTest(v);
}

test "@bitCast packed struct to array of bits" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = packed struct(u16) {
        foo: u5,
        bar: i7,
        baz: u3,
        qux: bool,
        fn doTheTest(val: @This(), comptime Bits: type) !void {
            const bits: Bits = @bitCast(val);

            // foo
            try expect(bits[0] == 1);
            try expect(bits[1] == 0);
            try expect(bits[2] == 0);
            try expect(bits[3] == 1);
            try expect(bits[4] == 0);
            // bar
            try expect(bits[5] == 0);
            try expect(bits[6] == 1);
            try expect(bits[7] == 1);
            try expect(bits[8] == 1);
            try expect(bits[9] == 1);
            try expect(bits[10] == 1);
            try expect(bits[11] == 1);
            // baz
            try expect(bits[12] == 0);
            try expect(bits[13] == 1);
            try expect(bits[14] == 0);
            // qux
            try expect(bits[15] == 1);
        }
    };

    const val: S = .{
        .foo = 0b01001,
        .bar = -2,
        .baz = 0b010,
        .qux = true,
    };

    try val.doTheTest(@Vector(16, u1));
    try val.doTheTest([16]u1);

    try comptime val.doTheTest(@Vector(16, u1));
    try comptime val.doTheTest([16]u1);
}

test "@bitCast nested arrays of vectors" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Src = [2][2]@Vector(4, u5);
    const Dest = [5]@Vector(2, u8);

    // The strange digit groupings here are to indicate how this maps to the output.
    const src: Src = .{ .{
        .{ 0b00011, 0b00_100, 0b11100, 0b0010_1 },
        .{ 0b1_0110, 0b11011, 0b101_10, 0b10101 },
    }, .{
        .{ 0b10101, 0b00_001, 0b01011, 0b0001_0 },
        .{ 0b0_0001, 0b01111, 0b111_10, 0b00001 },
    } };

    const expected: Dest = .{
        .{ 0b10000011, 0b11110000 },
        .{ 0b01100010, 0b10110111 },
        .{ 0b10101101, 0b00110101 },
        .{ 0b00101100, 0b00010001 },
        .{ 0b10011110, 0b00001111 },
    };

    const static = struct {
        fn doTheTest(src_arg: Src) !void {
            const actual: Dest = @bitCast(src_arg);
            for (actual, expected) |actual_vec, expected_vec| {
                try expect(actual_vec[0] == expected_vec[0]);
                try expect(actual_vec[1] == expected_vec[1]);
            }
        }
    };

    try static.doTheTest(src);
    try comptime static.doTheTest(src);
}

test "@bitCast nested arrays of bool to scalar" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const static = struct {
        fn doTheTest(src: [4][4]bool) !void {
            const result: u16 = @bitCast(src);
            try expect(result == 0b1100_0101_1010_0011);
        }
    };
    const src: [4][4]bool = .{
        .{ true, true, false, false }, // 0b0011
        .{ false, true, false, true }, // 0b1010
        .{ true, false, true, false }, // 0b0101
        .{ false, false, true, true }, // 0b1100
    };
    try static.doTheTest(src);
    try comptime static.doTheTest(src);
}

test "@bitCast deeply nested arrays to scalar" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const static = struct {
        fn doTheTest(src: [2][1][3][5]u4) !void {
            const signed: i120 = @bitCast(src);
            try expect(signed < 0); // top nibble is 0x8 so sign bit is 1
            const unsigned: u120 = @bitCast(src);
            try expect(unsigned == 0x8873B_5BF6F_F4020_0E7AC_1EFED_40F51);
            try expect(@as(i120, @bitCast(unsigned)) == signed);
            try expect(@as(u120, @bitCast(signed)) == unsigned);
        }
    };
    const src: [2][1][3][5]u4 = .{ .{.{
        .{ 0x1, 0x5, 0xF, 0x0, 0x4 },
        .{ 0xD, 0xE, 0xF, 0xE, 0x1 },
        .{ 0xC, 0xA, 0x7, 0xE, 0x0 },
    }}, .{.{
        .{ 0x0, 0x2, 0x0, 0x4, 0xF },
        .{ 0xF, 0x6, 0xF, 0xB, 0x5 },
        .{ 0xB, 0x3, 0x7, 0x8, 0x8 },
    }} };
    try static.doTheTest(src);
    try comptime static.doTheTest(src);
}

test "@bitCast between floats and arrays or vectors of integers" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.cpu.arch.endian() != .little) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(comptime F: type, comptime Aggregate: type, value: F) !void {
            var x = value;
            _ = &x;
            const aggregate: Aggregate = @bitCast(x);
            try expectEqual(@as(Aggregate, @bitCast(value)), aggregate);
            var aggregate_var = aggregate;
            _ = &aggregate_var;
            try expectEqual(value, @as(F, @bitCast(aggregate_var)));
        }
    };
    try S.doTheTest(f16, [2]u8, -1.5);
    try S.doTheTest(f32, [4]u8, 3.25);
    try S.doTheTest(f32, @Vector(4, u8), 3.25);
    try S.doTheTest(f64, [2]u32, -1234.5678);
    try S.doTheTest(f64, @Vector(2, u32), -1234.5678);
    try S.doTheTest(f128, [4]u32, 0.1);
    try S.doTheTest(f128, [2]u64, -2.5);
}

test "@bitCast between vectors with padding and integers, floats or arrays" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.endian() != .little) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(comptime T: type, comptime n: usize, comptime Lane: type, comptime value: T) !void {
            const V = @Vector(n, Lane);
            const lanes: [n]Lane = comptime @as(V, @bitCast(value));

            var scalar: T = value;
            const scalar_ptr: *volatile T = &scalar;
            const from_scalar: [n]Lane = @as(V, @bitCast(scalar_ptr.*));
            try expect(std.mem.eql(Lane, &from_scalar, &lanes));

            // The bytes after the lanes are padding and must not reach the result.
            var storage: [@sizeOf(V)]u8 align(@alignOf(V)) = @splat(0xff);
            const vector_ptr: *volatile V = @ptrCast(&storage);
            inline for (lanes, 0..) |lane, i| vector_ptr[i] = lane;
            const from_vector: T = @bitCast(vector_ptr.*);
            try expect(std.meta.eql(from_vector, value));
        }
    };
    try S.doTheTest(u24, 3, u8, 0xabcdef);
    try S.doTheTest(i24, 3, u8, -0x123456);
    try S.doTheTest(u48, 3, u16, 0xabcdef012345);
    try S.doTheTest(i48, 6, u8, -0x123456789abc);
    try S.doTheTest(u80, 5, u16, 0x4000c8f5c28f5c28f5c3);
    try S.doTheTest(i80, 10, u8, -0x1000c8f5c28f5c28f5c3);
    try S.doTheTest(u96, 3, u32, 0xfedcba9876543210_89abcdef);
    try S.doTheTest(u96, 3, f32, 0x40490fdb_c0200000_3fc00000);
    try S.doTheTest(u136, 17, u8, 0xab_fedcba9876543210_0123456789abcdef);
    try S.doTheTest(u160, 5, u32, 0x89abcdef_fedcba9876543210_0123456789abcdef);
    try S.doTheTest(i192, 3, u64, -0x7edcba9876543210_0123456789abcdef_8877665544332211);
    try S.doTheTest(f80, 5, u16, 3.14);
    try S.doTheTest(f80, 10, u8, -2.5);
    try S.doTheTest([3]u8, 3, u8, .{ 1, 0xff, 3 });
    try S.doTheTest([5]u16, 5, u16, .{ 0xf5c3, 0x5c28, 0xc28f, 0xc8f5, 0x4000 });
    try S.doTheTest([3]u32, 3, u32, .{ 0x01234567, 0xffffffff, 0x89abcdef });
    try S.doTheTest([3]f32, 3, f32, .{ 1.5, -2.5, 3.25 });
    try S.doTheTest([3]u64, 3, u64, .{ 0xfedcba9876543210, 1, 0x8877665544332211 });
}

test "@bitCast between float and vector" {
    const static = struct {
        fn doTheTest() !void {
            {
                var v: @Vector(5, u16) = undefined;
                v = .{ 0xf5c3, 0x5c28, 0xc28f, 0xc8f5, 0x4000 };
                const f: f80 = @bitCast(v);
                try expect(f == 3.14);
            }
            {
                var f: f80 = undefined;
                f = 3.14;
                const v: @Vector(5, u16) = @bitCast(f);
                try expect(std.mem.eql(u16, &@as([5]u16, v), &.{ 0xf5c3, 0x5c28, 0xc28f, 0xc8f5, 0x4000 }));
            }
            {
                var v: @Vector(4, u32) = undefined;
                v = .{ 0x51eb851f, 0xeb851eb8, 0x851eb851, 0x400191eb };
                const f: f128 = @bitCast(v);
                try expect(f == 6.28);
            }
            {
                var f: f128 = undefined;
                f = 6.28;
                const v: @Vector(4, u32) = @bitCast(f);
                try expect(std.mem.eql(u32, &@as([4]u32, v), &.{ 0x51eb851f, 0xeb851eb8, 0x851eb851, 0x400191eb }));
            }
        }
    };
    try static.doTheTest();
    try comptime static.doTheTest();
}

test "@bitCast to vectors of f80 and f128" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const static = struct {
        fn doTheTest() !void {
            {
                var x: u160 = undefined;
                x = 0xc000_d000000000000000_3fff_c000000000000000;
                const v: @Vector(2, f80) = @bitCast(x);
                try expect(v[0] == 1.5);
                try expect(v[1] == -3.25);
            }
            {
                var v: @Vector(4, u64) = undefined;
                v = .{ 0x1, 0x3fff000000000000, 0x0, 0xc000400000000000 };
                const f: @Vector(2, f128) = @bitCast(v);
                try expect(f[0] == 1.0 + 0x1p-112);
                try expect(f[1] == -2.5);
            }
        }
    };
    try static.doTheTest();
    try comptime static.doTheTest();
}

test "@bitCast array of bool to vector" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const static = struct {
        noinline fn toVector(array: [4]bool) @Vector(4, bool) {
            return @bitCast(array);
        }
    };
    const array: [4]bool = static.toVector(.{ true, false, true, true });
    try expect(array[0] and !array[1] and array[2] and array[3]);
}

/// The same value, but the optimizer does not know it.
noinline fn runtimeValue(x: anytype) @TypeOf(x) {
    var v = x;
    const p: *volatile @TypeOf(x) = &v;
    return p.*;
}

fn VectorElems(comptime V: type) type {
    return [@typeInfo(V).vector.len]@typeInfo(V).vector.child;
}

test "@bitCast between vectors if no element size is a multiple of the other one" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        const Elems = VectorElems;
        fn cast(comptime Dest: type, v: anytype) Elems(Dest) {
            return @as(Dest, @bitCast(v));
        }
        /// The same with an integer. LLVM can make a cast between vectors of that, too.
        fn castParts(comptime Dest: type, v: anytype) Elems(Dest) {
            const int: @Int(.unsigned, @bitSizeOf(@TypeOf(v))) = @bitCast(v);
            const bits = @bitSizeOf(Dest) / @typeInfo(Dest).vector.len;
            var result: Elems(Dest) = undefined;
            inline for (&result, 0..) |*elem, i| elem.* = @bitCast(@as(@Int(.unsigned, bits), @truncate(int >> i * bits)));
            return result;
        }
        noinline fn castElems(comptime Dest: type, comptime Src: type, comptime parts: bool, elems: *const Elems(Src)) Elems(Dest) {
            var v: Src = undefined;
            inline for (0..elems.len) |i| v[i] = elems[i];
            return if (parts) castParts(Dest, v) else cast(Dest, v);
        }
        noinline fn castLoaded(comptime Dest: type, comptime Src: type, v: *const Src) Elems(Dest) {
            return @as(Dest, @bitCast(v.*));
        }
        /// All elements but one are constants.
        noinline fn castMixed(comptime Dest: type, comptime Src: type, comptime src: Elems(Src), elem: @typeInfo(Src).vector.child) Elems(Dest) {
            var v: Src = src;
            v[1] = elem;
            return cast(Dest, v);
        }
        noinline fn castTwice(comptime Dest: type, comptime Middle: type, comptime Src: type, elems: *const Elems(Src)) Elems(Dest) {
            var v: Src = undefined;
            inline for (0..elems.len) |i| v[i] = elems[i];
            const middle: Middle = @bitCast(v);
            return @as(Dest, @bitCast(middle));
        }
        fn doTheTest(comptime Src: type, comptime Dest: type, comptime src: Elems(Src)) !void {
            const v: Src = src;
            const dest = comptime cast(Dest, v);
            const elems = runtimeValue(src);
            try expectEqual(dest, castElems(Dest, Src, false, &elems));
            try expectEqual(dest, castElems(Dest, Src, true, &elems));
            const loaded: Src = elems;
            try expectEqual(dest, castLoaded(Dest, Src, &loaded));
            try expectEqual(dest, castMixed(Dest, Src, src, elems[1]));
            try expectEqual(dest, castMixed(Dest, Src, src, src[1]));
            // LLVM can calculate these.
            try expectEqual(dest, cast(Dest, v));
            try expectEqual(dest, castParts(Dest, v));
        }
        fn testTwice(comptime Src: type, comptime Middle: type, comptime Dest: type, comptime src: Elems(Src)) !void {
            const elems = runtimeValue(src);
            try expectEqual(comptime cast(Dest, @as(Src, src)), castTwice(Dest, Middle, Src, &elems));
        }
        noinline fn shuffleBefore(v: *const @Vector(4, u24)) [3]u32 {
            return cast(@Vector(3, u32), @shuffle(u24, v.*, undefined, [4]i32{ 1, 2, 3, 0 }));
        }
        noinline fn shuffleAfter(v: *const @Vector(4, u24)) [3]u32 {
            const w: @Vector(3, u32) = @bitCast(v.*);
            return @shuffle(u32, w, undefined, [3]i32{ 1, 2, 0 });
        }
    };
    try comptime expectEqual(
        [3]u32{ 0x22111111, 0x33332222, 0x44444433 },
        S.cast(@Vector(3, u32), @Vector(4, u24){ 0x111111, 0x222222, 0x333333, 0x444444 }),
    );

    try S.doTheTest(@Vector(4, u24), @Vector(3, u32), .{ 0x111111, 0x222222, 0x333333, 0x444444 });
    try S.doTheTest(@Vector(3, u32), @Vector(4, u24), .{ 0x01234567, 0x89abcdef, 0xfedcba98 });
    try S.doTheTest(@Vector(3, i32), @Vector(2, i48), .{ -0x01234567, -0x6fedcba9, 0x76543210 });
    try S.doTheTest(@Vector(2, u48), @Vector(3, f32), .{ 0x89ab_40490fdb, 0xc0200000_3fc0 });
    try S.doTheTest(@Vector(3, u8), @Vector(4, u6), .{ 0x12, 0xab, 0xf0 });
    try S.doTheTest(@Vector(4, u6), @Vector(3, u8), .{ 63, 63, 0, 0 });
    try S.doTheTest(@Vector(8, u5), @Vector(5, u8), .{ 1, 30, 3, 28, 5, 26, 7, 24 });
    // In memory, the first vector has the bits of the second one.
    try S.doTheTest(@Vector(9, u8), @Vector(6, u12), .{ 0x12, 0xab, 0xf0, 0x34, 0xcd, 0x56, 0xef, 0x78, 0x9a });
    try S.doTheTest(@Vector(15, u8), @Vector(10, u12), .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 });
    if (builtin.zig_backend != .stage2_aarch64) // TODO
        try S.doTheTest(@Vector(2, u160), @Vector(5, u64), .{
            0x11111111_2222222233333333_4444444455555555,
            0x66666666_7777777788888888_99999999aaaaaaaa,
        });
    try S.doTheTest(@Vector(5, u64), @Vector(4, f80), .{
        0xc000000000000000, 0xa000000000003fff, 0xe000000000000000, 0x900000000000c000, 0x4001a00000000000,
    });
    try S.doTheTest(@Vector(4, f80), @Vector(5, i64), .{ 1.5, -2.5, 3.14, 1e100 });

    try S.testTwice(@Vector(2, u48), @Vector(6, u16), @Vector(3, u32), .{ 0x222211111111, 0x333333332222 });
    try S.testTwice(@Vector(4, u48), @Vector(12, u16), @Vector(8, u24), .{
        0x222222111111, 0x444444333333, 0x666666555555, 0x888888777777,
    });

    const v = runtimeValue(@Vector(4, u24){ 0x111111, 0x222222, 0x333333, 0x444444 });
    try expectEqual([3]u32{ 0x33222222, 0x44443333, 0x11111144 }, S.shuffleBefore(&v));
    try expectEqual([3]u32{ 0x33332222, 0x44444433, 0x22111111 }, S.shuffleAfter(&v));
}

test "part of an element after @bitCast to larger elements, and another vector type in memory" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        noinline fn part(elems: *const [4]u24) u16 {
            const v: @Vector(4, u24) = elems.*;
            const w: @Vector(2, u48) = @bitCast(v);
            return @truncate(w[0] >> 16);
        }
        noinline fn pointer(elems: *const [2]u48) [3]u32 {
            var v: @Vector(2, u48) = elems.*;
            const w: *@Vector(3, u32) = @ptrCast(&v);
            return w.*;
        }
    };
    const a = runtimeValue([4]u24{ 0x111111, 0x222222, 0x333333, 0x444444 });
    try expect(S.part(&a) == 0x2211);
    // Other backends have another layout for the elements in memory.
    if (builtin.zig_backend == .stage2_llvm and native_endian == .little) {
        const b = runtimeValue([2]u48{ 0x222211111111, 0x333333332222 });
        try expectEqual([3]u32{ 0x11111111, 0x22222222, 0x33333333 }, S.pointer(&b));
    }
}

test "@bitCast to an integer of a vector of bool with one element that is not constant" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        noinline fn mask(comptime Int: type, comptime int: Int, x: bool) Int {
            var v: @Vector(@bitSizeOf(Int), bool) = @bitCast(int);
            v[0] = x;
            return @bitCast(v);
        }
    };
    const bits = 0xb5a3_96c7_d2e1_4b87_f00d_43f0d;
    inline for (.{ u9, u17, u19, u31, u53, u67, u81, u97 }) |Int| {
        const int: Int = @truncate(@as(u120, bits));
        try expect(S.mask(Int, int, runtimeValue(true)) == int);
        try expect(S.mask(Int, int, runtimeValue(false)) == int - 1);
    }
}

test "@bitCast from an integer to a vector of bool, and then to elements of other types" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        noinline fn select(comptime T: type, comptime len: u16, int: *const @Int(.unsigned, len)) [len]T {
            const v: @Vector(len, bool) = @bitCast(int.*);
            return @select(T, v, @as(@Vector(len, T), @splat(1)), @as(@Vector(len, T), @splat(0)));
        }
    };
    inline for (.{ 3, 9, 12, 15, 16, 17, 20, 24, 30, 33, 48, 64, 128 }) |len| inline for (.{ u8, u16, u32 }) |T| {
        const Int = @Int(.unsigned, len);
        const int = runtimeValue(@as(Int, @truncate(@as(u128, 0x4b87_f00d_43f0_d965_0f3c_96c7_d2e1_b5a3))));
        for (S.select(T, len, &int), 0..) |elem, i| {
            try expect(elem == @as(u1, @truncate(int >> @intCast(i))));
        }
    };
}

test "some elements of a vector that is an integer in memory" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        noinline fn nibbles(int: *const u64) u8 {
            const v: @Vector(16, u4) = @bitCast(int.*);
            return @bitCast(@shuffle(u4, v, undefined, [2]i32{ 2, 0 }));
        }
        noinline fn bools(int: *const u64) u3 {
            const v: @Vector(64, bool) = @bitCast(int.*);
            return @bitCast(@shuffle(bool, v, undefined, [3]i32{ 19, 57, 55 }));
        }
    };
    const int = runtimeValue(@as(u64, 0xf0ff_ffff_fff7_f5f4));
    try expect(S.nibbles(&int) == 0x45);
    try expect(S.bools(&int) == 0b100);
}
