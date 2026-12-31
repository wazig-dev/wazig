//! Operations on vectors for which a backend can use a few instructions instead of one element at a
//! time: shifts, comparisons, `@select` with a constant condition, reading an element at a constant
//! index, vectors made from elements, and loads and stores of elements that don't fill whole bytes.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// NEON treats subnormal `f32` as zero.
const has_neon = builtin.cpu.arch.isArm() and builtin.cpu.has(.arm, .neon);

/// LLVM's instruction selector for code without optimization forgets to swap the elements of a vector that
/// a function returns in a NEON register on big-endian ARM, also for C. Then the next function gets them in
/// the wrong order.
const has_wrong_vector_results = builtin.zig_backend == .stage2_llvm and builtin.mode == .debug and
    builtin.cpu.arch == .armeb and has_neon and builtin.abi.float() == .hard;

fn value(comptime T: type, i: usize) T {
    const n: u128 = @as(u128, i + 1) *% 0x9e3779b97f4a7c15f39cc0605cedc835;
    return switch (@typeInfo(T)) {
        .bool => (n >> 64) & 1 != 0,
        .int => |int| @bitCast(@as(@Int(.unsigned, int.bits), @truncate(n >> (128 - int.bits)))),
        // Not NaN: the top bits of the exponent are never all set.
        .float => |float| @bitCast(@as(@Int(.unsigned, float.bits), @truncate(n >> (128 - float.bits))) & ~(@as(@Int(.unsigned, float.bits), 1) << (float.bits - 3))),
        else => comptime unreachable,
    };
}

fn vector(comptime T: type, comptime len: usize, start: usize) @Vector(len, T) {
    var array: [len]T = undefined;
    for (&array, start..) |*elem, i| elem.* = value(T, i);
    return array;
}

fn testShifts(comptime T: type, comptime len: usize) !void {
    const Amount = std.math.Log2Int(T);
    const S = struct {
        noinline fn shr(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            return v >> @as(@Vector(len, Amount), @splat(n));
        }
        noinline fn shl(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            return v << @as(@Vector(len, Amount), @splat(n));
        }
        /// The operand is in use after the shift, and is itself the result of an operation.
        noinline fn twice(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            const x = v ^ @as(@Vector(len, T), @splat(1));
            return ((x >> amount) ^ (x << amount)) ^ x;
        }
        noinline fn exact(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            return @shlExact(@shrExact(v, amount), amount);
        }
    };
    const v = vector(T, len, 0);
    inline for (.{ 0, 1, @bitSizeOf(T) / 2, @bitSizeOf(T) - 1 }) |n| {
        const right: [len]T = S.shr(n, v);
        const left: [len]T = S.shl(n, v);
        const both: [len]T = S.twice(n, v);
        const cleared: [len]T = S.exact(n, S.shl(n, S.shr(n, v)));
        for (0..len) |i| {
            const x = value(T, i);
            try expect(right[i] == x >> n);
            try expect(left[i] == x << n);
            try expect(both[i] == ((x ^ 1) >> n) ^ ((x ^ 1) << n) ^ (x ^ 1));
            try expect(cleared[i] == (x >> n) << n);
        }
    }
}

test "shift all elements by a constant" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u24, i5 }) |T| {
        inline for (.{ 1, 2, 3, 4, 5, 8, 16, 32 }) |len| try testShifts(T, len);
    }
}

test "rotate all elements" {
    inline for (.{ u16, u32, u64 }) |T| inline for (.{ 1, 2, 3, 4 }) |len| {
        const Amount = std.math.Log2Int(T);
        const S = struct {
            noinline fn all(v: @Vector(len, T), n: usize) @Vector(len, T) {
                return std.math.rotl(@Vector(len, T), v, n);
            }
            noinline fn last(v: @Vector(len, T), n: usize) T {
                return std.math.rotl(@Vector(len, T), v, n)[len - 1];
            }
            noinline fn each(v: @Vector(len, T), n: @Vector(len, T)) @Vector(len, T) {
                const amount: @Vector(len, Amount) = @truncate(n);
                return v << amount | v >> -%amount;
            }
        };
        const v = vector(T, len, 0);
        for (0..2 * @bitSizeOf(T) + 2) |n| {
            const all: [len]T = S.all(v, n);
            for (all, 0..) |x, i| try expect(x == std.math.rotl(T, value(T, i), n % @bitSizeOf(T)));
            try expect(S.last(v, n) == all[len - 1]);
            var amounts: [len]T = undefined;
            for (&amounts, n..) |*amount, i| amount.* = @intCast(i);
            const each: [len]T = S.each(v, amounts);
            for (each, amounts, 0..) |x, amount, i| try expect(x == std.math.rotl(T, value(T, i), amount % @bitSizeOf(T)));
        }
    };
}

test "sign extension of the lower half of each element" {
    inline for (.{ i16, i32, i64 }, .{ i8, i16, i32 }) |T, Half| inline for (.{ 1, 2, 3, 4, 8 }) |len| {
        const S = struct {
            noinline fn extend(v: @Vector(len, T)) @Vector(len, T) {
                return @as(@Vector(len, Half), @truncate(v));
            }
            noinline fn shift(v: @Vector(len, T)) @Vector(len, T) {
                const amount: @Vector(len, std.math.Log2Int(T)) = @splat(@bitSizeOf(Half));
                return (v << amount) >> amount;
            }
        };
        const extended: [len]T = S.extend(vector(T, len, 0));
        const shifted: [len]T = S.shift(vector(T, len, 0));
        for (extended, shifted, 0..) |x, y, i| {
            const low: Half = @truncate(value(T, i));
            try expect(x == low and y == low);
        }
    };
}

fn testSingleElement(comptime T: type) !void {
    const V = @Vector(1, T);
    const Amount = @Vector(1, std.math.Log2Int(T));
    const S = struct {
        noinline fn shr(v: V) V {
            return v >> @as(Amount, @splat(1));
        }
        noinline fn shlShr(v: V) V {
            return (v << @as(Amount, @splat(2))) >> @as(Amount, @splat(2));
        }
        noinline fn div(v: V) V {
            return @divTrunc(v, @as(V, @splat(2)));
        }
        noinline fn rem(v: V) V {
            return @rem(v, @as(V, @splat(3)));
        }
        noinline fn saturate(v: V) V {
            return v +| @as(V, @splat(3));
        }
        noinline fn reverse(v: V) V {
            return @bitReverse(v) >> @as(Amount, @splat(1));
        }
        noinline fn load(p: *const V) V {
            return p.* >> @as(Amount, @splat(1));
        }
        /// The results have undefined bits above the integers in registers.
        noinline fn add(a: V, b: V) V {
            return a +% b;
        }
    };
    for (0..8) |i| {
        const x = value(T, i) +% value(T, i + 1);
        const v = S.add(vector(T, 1, i), vector(T, 1, i + 1));
        try expect(S.shr(v)[0] == x >> 1);
        try expect(S.shlShr(v)[0] == (x << 2) >> 2);
        try expect(S.div(v)[0] == @divTrunc(x, 2));
        try expect(S.rem(v)[0] == @rem(x, 3));
        try expect(S.saturate(v)[0] == x +| 3);
        try expect(S.reverse(v)[0] == @bitReverse(x) >> 1);
        try expect(S.load(&v)[0] == x >> 1);
    }
}

test "vectors with one element" {
    inline for (.{ i5, u5, i7, i8, u8, i9, u13, i16, u16, u24, i24, i31, u32, u33, i48, u63, i64 }) |T| try testSingleElement(T);
}

test "convert between vectors with one element, others and scalars" {
    const S = struct {
        noinline fn widen(v: @Vector(1, u5)) @Vector(4, u5) {
            return @shuffle(u5, v, @as(@Vector(1, u5), .{9}), [4]i32{ 0, -1, 0, -1 });
        }
        noinline fn narrow(v: @Vector(4, u5), w: @Vector(4, u5)) @Vector(1, u5) {
            return @shuffle(u5, v, w, [1]i32{-3});
        }
        noinline fn narrowKnown(v: @Vector(4, u5)) @Vector(1, u5) {
            return @shuffle(u5, v, undefined, [1]i32{2});
        }
        noinline fn select(a: @Vector(1, i24), b: @Vector(1, i24)) @Vector(1, i24) {
            return @select(i24, a < b, a, b);
        }
        noinline fn cast(v: @Vector(1, u8)) @Vector(1, i24) {
            return -%@as(@Vector(1, i24), v);
        }
        noinline fn toFloat(v: @Vector(1, i24)) @Vector(1, f32) {
            return @floatFromInt(v);
        }
        noinline fn overflows(v: @Vector(1, u5), w: @Vector(1, u5)) @Vector(1, u1) {
            return @addWithOverflow(v, w)[1];
        }
        noinline fn reduce(v: @Vector(1, i24)) i24 {
            return @reduce(.Max, v) +% @reduce(.Add, v);
        }
        noinline fn setElem(p: *@Vector(1, u5), i: usize, x: u5) void {
            var array: [1]u5 = p.*;
            array[i] = x;
            p.* = array;
            const elem = &p[0];
            elem.* +%= 1;
        }
    };
    const wide: [4]u5 = S.widen(.{3});
    try expect(std.mem.eql(u5, &wide, &.{ 3, 9, 3, 9 }));
    try expect(S.narrow(.{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 })[0] == 7);
    try expect(S.narrowKnown(.{ 1, 2, 3, 4 })[0] == 3);
    try expect(S.select(.{-5}, .{4})[0] == -5);
    try expect(S.select(.{5}, .{-4})[0] == -4);
    try expect(S.cast(.{200})[0] == -200);
    try expect(S.toFloat(.{-7})[0] == -7.0);
    try expect(S.overflows(.{31}, .{1})[0] == 1);
    try expect(S.overflows(.{30}, .{1})[0] == 0);
    try expect(S.reduce(.{-3}) == -6);
    var v: @Vector(1, u5) = .{4};
    S.setElem(&v, 0, 11);
    try expect(v[0] == 12);
}

test "vectors with one element in memory" {
    const S = struct {
        fn check(comptime T: type) !void {
            const Item = struct { before: u8, v: @Vector(1, T), after: u8 };
            const Global = struct {
                const constant: [2]Item = .{ .{ .before = 1, .v = .{value(T, 3)}, .after = 2 }, .{ .before = 3, .v = @splat(value(T, 4)), .after = 4 } };
                var variable: [3]@Vector(1, T) = .{ .{value(T, 5)}, @splat(value(T, 6)), .{value(T, 7)} };
            };
            try checkItems(&Global.constant);
            var copy = Global.constant;
            try checkItems(&copy);
            copy[0].v = copy[1].v;
            try expect(copy[0].v[0] == value(T, 4) and copy[0].after == 2 and copy[1].before == 3);
            const variable: *volatile [3]@Vector(1, T) = &Global.variable;
            variable[1] = variable[2];
            try expect(variable[0][0] == value(T, 5));
            try expect(variable[1][0] == value(T, 7));
            try expect(variable[2][0] == value(T, 7));
        }
        noinline fn checkItems(items: anytype) !void {
            for (items, 3..) |*item, i| {
                const T = @TypeOf(item.v[0]);
                try expect(item.before == 2 * i - 5);
                try expect(item.v[0] == value(T, i));
                try expect(item.after == 2 * i - 4);
            }
        }
    };
    inline for (.{ u5, i5, u8, i24, u33, i65, u100, f32, f64 }) |T| try S.check(T);
}

test "variadic function with vectors with one element" {
    if (builtin.cpu.arch.isAARCH64() and builtin.os.tag == .windows) return error.SkipZigTest; // LLVM also gives a wrong result for C
    if (builtin.cpu.arch.isPowerPC32()) return error.SkipZigTest; // LLVM also gives a wrong result for C
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.arch == .x86 and builtin.abi == .msvc) return error.SkipZigTest; // the same
    if (comptime builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .soft_float)) return error.SkipZigTest; // the same
    if (builtin.cpu.arch.isSPARC()) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718

    const S = struct {
        fn sum(count: c_int, ...) callconv(.c) i64 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            var result: i64 = 0;
            for (0..@intCast(count)) |_| {
                result += @cVaArg(&ap, @Vector(1, i64))[0];
                result += @cVaArg(&ap, c_int);
                result += @trunc(@cVaArg(&ap, @Vector(1, f64))[0]);
                result += @trunc(@cVaArg(&ap, @Vector(1, f32))[0]);
                result += @trunc(@cVaArg(&ap, f64));
                result += @cVaArg(&ap, @Vector(1, u32))[0];
            }
            return result;
        }
    };
    const a: @Vector(1, i64) = .{0x1111_2222_3333_0000};
    const b: @Vector(1, f64) = .{0x100};
    const c: @Vector(1, f32) = .{0x1000};
    const d: @Vector(1, u32) = .{0x8000_0000};
    const result = S.sum(
        2,
        a,
        @as(c_int, 1),
        b,
        c,
        @as(f64, 0x10),
        d,
        a,
        @as(c_int, 2),
        b,
        c,
        @as(f64, 0x20),
        d,
    );
    try expect(result == 0x2222_4444_6666_0000 + 0x1_0000_0000 + 0x2233);
}

test "tail call of a C function that returns a vector with one element" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    const S = struct {
        fn callee(v: @Vector(1, f64), w: @Vector(1, i64)) callconv(.c) @Vector(1, f64) {
            return v + @as(@Vector(1, f64), @floatFromInt(w));
        }
        fn tail(v: @Vector(1, f64), w: @Vector(1, i64)) callconv(.c) @Vector(1, f64) {
            return @call(.always_tail, callee, .{ v, w });
        }
    };
    var tail: *const @TypeOf(S.tail) = &S.tail;
    _ = &tail;
    try expect(tail(.{1.5}, .{4})[0] == 5.5);
}

test "shift elements by different constants" {
    const S = struct {
        noinline fn shr(v: @Vector(4, u32)) @Vector(4, u32) {
            return v >> .{ 1, 2, 3, 31 };
        }
        noinline fn shrRuntime(v: @Vector(4, u32), n: u5) @Vector(4, u32) {
            return v >> @splat(n);
        }
    };
    const v = vector(u32, 4, 0);
    const a: [4]u32 = S.shr(v);
    const b: [4]u32 = S.shrRuntime(v, 7);
    for (a, b, [4]u5{ 1, 2, 3, 31 }, 0..) |x, y, n, i| {
        try expect(x == value(u32, i) >> n);
        try expect(y == value(u32, i) >> 7);
    }
}

fn testVariableShifts(comptime T: type, comptime len: usize) !void {
    const Amount = std.math.Log2Int(T);
    const S = struct {
        noinline fn shr(v: @Vector(len, T), n: @Vector(len, Amount)) @Vector(len, T) {
            return v >> n;
        }
        noinline fn shl(v: @Vector(len, T), n: *const @Vector(len, Amount)) @Vector(len, T) {
            return v << n.*;
        }
        noinline fn splat(v: @Vector(len, T), n: Amount) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            return (v << amount) ^ (v >> amount);
        }
    };
    const v = vector(T, len, 0);
    for (0..@bitSizeOf(T)) |start| {
        var amounts: [len]Amount = undefined;
        for (&amounts, 0..) |*amount, i| amount.* = @intCast((start + 7 * i) % @bitSizeOf(T));
        const amounts_vector: @Vector(len, Amount) = amounts;
        const right: [len]T = S.shr(v, amounts_vector);
        const left: [len]T = S.shl(v, &amounts_vector);
        const both: [len]T = S.splat(v, @intCast(start));
        for (0..len) |i| {
            const x = value(T, i);
            try expect(right[i] == x >> amounts[i]);
            try expect(left[i] == x << amounts[i]);
            try expect(both[i] == (x << @intCast(start)) ^ (x >> @intCast(start)));
        }
    }
}

test "shift each element by its own amount" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16 }) |len| try testVariableShifts(T, len);
    }
}

fn testVariableShiftsOfResults(comptime T: type, comptime len: usize) !void {
    const Vector = @Vector(len, T);
    const Unsigned = @Int(.unsigned, @bitSizeOf(T));
    const Amounts = @Vector(len, std.math.Log2Int(T));
    const S = struct {
        noinline fn shlShr(v: Vector, n: Amounts) Vector {
            return (v << n) >> n;
        }
        noinline fn addShr(v: Vector, w: Vector, n: Amounts) Vector {
            return (v +% w) >> n;
        }
        noinline fn truncateShr(v: @Vector(len, u32), n: Amounts) @Vector(len, Unsigned) {
            return @as(@Vector(len, Unsigned), @truncate(v)) >> n;
        }
        noinline fn insertShr(v: Vector, x: u32, n: Amounts) Vector {
            var w = v;
            w[0] = @bitCast(@as(Unsigned, @truncate(x)));
            return w >> n;
        }
        noinline fn overflow(v: Vector, n: Amounts) @Vector(len, u1) {
            return @shlWithOverflow(v, n)[1];
        }
    };
    var array: [len]std.math.Log2Int(T) = undefined;
    for (&array, 0..) |*n, i| n.* = @intCast((i * 5 + 3) % @bitSizeOf(T));
    const amounts: Amounts = array;
    const v = vector(T, len, 0);
    const w = vector(T, len, 1);
    const wide = vector(u32, len, 2);
    const a: [len]T = S.shlShr(v, amounts);
    const b: [len]T = S.addShr(v, w, amounts);
    const c: [len]Unsigned = S.truncateShr(wide, amounts);
    const d: [len]T = S.insertShr(v, 0xfedc_ba98, amounts);
    const e: [len]u1 = S.overflow(v, amounts);
    for (array, 0..) |n, i| {
        const x = value(T, i);
        try expect(a[i] == (x << n) >> n);
        try expect(b[i] == (x +% value(T, i + 1)) >> n);
        try expect(c[i] == @as(Unsigned, @truncate(value(u32, i + 2))) >> n);
        try expect(d[i] == (if (i == 0) @as(T, @bitCast(@as(Unsigned, @truncate(0xfedc_ba98)))) else x) >> n);
        try expect(e[i] == @shlWithOverflow(x, n)[1]);
    }
}

test "shift each element of the result of an operation" {
    inline for (.{ u8, i8, u16, i16, u32, i12, u5 }) |T| {
        inline for (.{ 2, 4, 7, 8, 16 }) |len| try testVariableShiftsOfResults(T, len);
    }
}

fn testMaskBits(comptime T: type, comptime len: usize) !void {
    const Vector = @Vector(len, T);
    const Bits = @Int(.unsigned, len);
    const S = struct {
        noinline fn equal(a: Vector, b: Vector) Bits {
            return @bitCast(a == b);
        }
        noinline fn less(a: Vector, b: Vector) Bits {
            return @bitCast(a < b);
        }
        noinline fn anyEqual(a: Vector, b: Vector) bool {
            return @reduce(.Or, a == b);
        }
        noinline fn allEqual(a: Vector, b: Vector) bool {
            return @reduce(.And, a == b);
        }
    };
    var array: [len]T = undefined;
    var equal: Bits = 0;
    var less: Bits = 0;
    for (&array, 0..) |*elem, i| {
        // Not symmetrical, to notice a wrong order.
        elem.* = value(T, if (i % 5 == 0 or i == 1) i else i + 1);
        equal |= @as(Bits, @intFromBool(value(T, i) == elem.*)) << @intCast(i);
        less |= @as(Bits, @intFromBool(value(T, i) < elem.*)) << @intCast(i);
    }
    const v = vector(T, len, 0);
    try expect(S.equal(v, array) == equal);
    try expect(S.less(v, array) == less);
    try expect(S.anyEqual(v, array));
    try expect(!S.allEqual(v, array));
    try expect(S.allEqual(v, v));
}

test "comparisons of many elements as integers" {
    if (builtin.cpu.arch.endian() == .big) return error.SkipZigTest; // The order of the bits is different.
    inline for (.{ u8, i16, u32, f32, i64, f64 }) |T| {
        inline for (.{ 8, 16, 32, 64 }) |len| try testMaskBits(T, len);
    }
}
fn testCompare(comptime T: type, comptime len: usize) !void {
    const Vector = @Vector(len, T);
    const S = struct {
        noinline fn compare(comptime op: std.math.CompareOperator, a: Vector, b: Vector) @Vector(len, bool) {
            return switch (op) {
                .lt => a < b,
                .lte => a <= b,
                .eq => a == b,
                .gte => a >= b,
                .gt => a > b,
                .neq => a != b,
            };
        }
        /// The results of two comparisons at once, and the operands in use after them.
        noinline fn all(comptime op: std.math.CompareOperator, a: *const Vector, b: *const Vector) [4]bool {
            const x = a.*;
            const y = b.*;
            const first = compareInline(op, x, y);
            const second = compareInline(op, y, x);
            return .{ @reduce(.And, first), @reduce(.Or, first), @reduce(.And, second), @reduce(.Or, compareInline(op, x, x)) };
        }
        inline fn compareInline(comptime op: std.math.CompareOperator, a: Vector, b: Vector) @Vector(len, bool) {
            return switch (op) {
                .lt => a < b,
                .lte => a <= b,
                .eq => a == b,
                .gte => a >= b,
                .gt => a > b,
                .neq => a != b,
            };
        }
    };
    const specials: []const T = switch (@typeInfo(T)) {
        .int => &.{ 0, 1, 2, std.math.maxInt(T), std.math.maxInt(T) - 1, std.math.minInt(T), std.math.minInt(T) + 1, std.math.maxInt(T) / 2, std.math.maxInt(T) / 2 + 1 },
        .float => &.{ 0.0, -0.0, 1, -1, std.math.inf(T), -std.math.inf(T), std.math.nan(T), std.math.floatMin(T), if (has_neon and T == f32) -std.math.floatMin(T) else -std.math.floatTrueMin(T) },
        else => comptime unreachable,
    };
    for (0..specials.len) |start| {
        for ([_]usize{ 1, 2, 4 }) |step| {
            var a: [len]T = undefined;
            var b: [len]T = undefined;
            for (&a, &b, 0..) |*x, *y, i| {
                x.* = specials[(start + i) % specials.len];
                y.* = specials[(start * 2 + i * step) % specials.len];
            }
            const v: Vector = a;
            const w: Vector = b;
            inline for (.{ .lt, .lte, .eq, .gte, .gt, .neq }) |op| {
                const got: [len]bool = S.compare(op, v, w);
                var want: [4]bool = .{ true, false, true, false };
                for (a, b, got) |x, y, z| {
                    const forward = std.math.compare(x, op, y);
                    try expect(z == forward);
                    want[0] = want[0] and forward;
                    want[1] = want[1] or forward;
                    want[2] = want[2] and std.math.compare(y, op, x);
                    want[3] = want[3] or std.math.compare(x, op, x);
                }
                try expect(std.mem.eql(bool, &S.all(op, &v, &w), &want));
            }
        }
    }
}

test "compare all elements" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u7, i24, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16, 32 }) |len| try testCompare(T, len);
    }
}

test "operations whose result is not used, with undefined operands" {
    const S = struct {
        noinline fn check(v: @Vector(4, u64), w: @Vector(4, f64)) u64 {
            const other: @Vector(4, f64) = undefined;
            const some: @Vector(4, u64) = .{ v[0], undefined, v[2], undefined };
            _ = w < other;
            _ = @select(f64, @Vector(4, bool){ true, false, true, false }, w, other);
            return some[0] ^ some[2];
        }
    };
    try expect(S.check(.{ 1, 2, 4, 8 }, @splat(1)) == 5);
}

fn testSelect(comptime T: type, comptime len: usize, comptime bits: u32) !void {
    const mask: @Vector(len, bool) = comptime mask: {
        var array: [len]bool = undefined;
        for (&array, 0..) |*b, i| b.* = bits >> i & 1 != 0;
        break :mask array;
    };
    const S = struct {
        noinline fn select(a: @Vector(len, T), b: @Vector(len, T)) @Vector(len, T) {
            return @select(T, mask, a, b);
        }
        noinline fn fromMemory(a: *const @Vector(len, T), b: *const @Vector(len, T), again: *@Vector(len, T)) @Vector(len, T) {
            const x = a.*;
            const y = b.*;
            again.* = @select(T, mask, y, x);
            return @select(T, mask, x, y);
        }
    };
    const a = vector(T, len, 0);
    const b = vector(T, len, len);
    var again: @Vector(len, T) = undefined;
    const x: [len]T = S.select(a, b);
    const y: [len]T = S.fromMemory(&a, &b, &again);
    const z: [len]T = again;
    const same: [len]T = S.select(a, a);
    for (0..len) |i| {
        const first = bits >> @intCast(i) & 1 != 0;
        try expect(x[i] == value(T, if (first) i else len + i));
        try expect(y[i] == x[i]);
        try expect(z[i] == value(T, if (first) len + i else i));
        try expect(same[i] == value(T, i));
    }
}

test "select with a constant condition" {
    inline for (.{ u8, u16, u32, i64, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8 }) |len| {
            inline for (.{ 0, 0b10110010, 0b01001101, 0xff }) |bits| try testSelect(T, len, bits);
        }
    }
}

fn testElements(comptime T: type, comptime len: usize) !void {
    const S = struct {
        noinline fn check(v: @Vector(len, T), w: @Vector(len, T)) !void {
            const x = if (@typeInfo(T) == .float) v * @as(@Vector(len, T), @splat(1)) else v ^ w;
            inline for (0..len) |i| {
                const want = if (@typeInfo(T) == .float) value(T, i) else value(T, i) ^ value(T, len + i);
                try expect(x[i] == want);
            }
            // Again, with the vector in use after it.
            const y = if (@typeInfo(T) == .float) x * w else x ^ w;
            inline for (0..len) |i| {
                const want = if (@typeInfo(T) == .float) value(T, i) * value(T, len + i) else value(T, i);
                const may_be_zero = has_neon and T == f32 and !std.math.isNormal(want);
                try expect(y[i] == want or (may_be_zero and y[i] == 0));
            }
        }
        noinline fn first(v: @Vector(len, T)) T {
            return v[0];
        }
        noinline fn last(v: @Vector(len, T)) T {
            return v[len - 1];
        }
    };
    const v = vector(T, len, 0);
    try S.check(v, vector(T, len, len));
    try expect(S.first(v) == value(T, 0));
    try expect(S.last(v) == value(T, len - 1));
}

test "elements at constant indices" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u7, i24, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16, 32 }) |len| {
            const bits = len * @bitSizeOf(T);
            if (has_wrong_vector_results and @bitSizeOf(T) < 64 and (bits == 64 or bits == 128)) continue;
            try testElements(T, len);
        }
    }
}

test "splat, select and shuffle vectors of f80" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn splat(comptime len: u32, x: f80) @Vector(len, f80) {
            return @splat(x);
        }
        noinline fn select(comptime len: u32, pred: @Vector(len, bool), a: @Vector(len, f80), b: @Vector(len, f80)) @Vector(len, f80) {
            return @select(f80, pred, a, b);
        }
        noinline fn reverse(a: @Vector(4, f80)) @Vector(4, f80) {
            return @shuffle(f80, a, undefined, [_]i32{ 3, 2, 1, 0 });
        }
        noinline fn withConstants(a: @Vector(2, f80)) @Vector(4, f80) {
            return @shuffle(f80, a, @Vector(2, f80){ 5.5, -6.5 }, [_]i32{ ~@as(i32, 1), 1, 0, ~@as(i32, 0) });
        }
        noinline fn both(a: @Vector(4, f80), b: @Vector(2, f80)) @Vector(3, f80) {
            return @shuffle(f80, a, b, [_]i32{ ~@as(i32, 1), 3, ~@as(i32, 0) });
        }
    };
    const a: [4]f80 = .{ 1.5, -2.5, 3.5, std.math.floatMax(f80) };
    const b: [4]f80 = .{ 10, 20, 30, 40 };
    try expectEqual([_]f80{ -2.5, -2.5, -2.5 }, @as([3]f80, S.splat(3, a[1])));
    try expectEqual([_]f80{-2.5}, @as([1]f80, S.splat(1, a[1])));
    try expectEqual([_]f80{ 1.5, 20, 30, a[3] }, @as([4]f80, S.select(4, .{ true, false, false, true }, a, b)));
    try expectEqual([_]f80{1.5}, @as([1]f80, S.select(1, .{true}, .{1.5}, .{10})));
    try expectEqual([_]f80{ a[3], 3.5, -2.5, 1.5 }, @as([4]f80, S.reverse(a)));
    try expectEqual([_]f80{ -6.5, -2.5, 1.5, 5.5 }, @as([4]f80, S.withConstants(.{ 1.5, -2.5 })));
    try expectEqual([_]f80{ 20, a[3], 10 }, @as([3]f80, S.both(a, .{ 10, 20 })));
}

fn testInit(comptime T: type) !void {
    const S = struct {
        noinline fn two(a: T, b: T) @Vector(2, T) {
            return .{ a, b };
        }
        noinline fn three(a: T, b: T, c: T) @Vector(3, T) {
            return .{ a, b, c };
        }
        noinline fn four(a: T, b: T, c: T, d: T) @Vector(4, T) {
            return .{ a, b, c, d };
        }
        noinline fn repeated(a: T, b: T) @Vector(4, T) {
            return .{ b, a, b, a };
        }
        noinline fn withConstants(p: *const [2]T) @Vector(4, T) {
            return .{ p[1], 0, p[0], 0 };
        }
        noinline fn inUse(a: T, b: T, c: T, d: T) [8]T {
            const v: @Vector(4, T) = .{ d, a, c, b };
            const w: @Vector(4, T) = .{ a, b, c, d };
            const x: [4]T = v;
            const y: [4]T = w;
            return x ++ y;
        }
    };
    const a, const b, const c, const d = .{ value(T, 0), value(T, 1), value(T, 2), value(T, 3) };
    try expect(std.mem.eql(T, &@as([2]T, S.two(a, b)), &.{ a, b }));
    try expect(std.mem.eql(T, &@as([3]T, S.three(a, b, c)), &.{ a, b, c }));
    try expect(std.mem.eql(T, &@as([4]T, S.four(a, b, c, d)), &.{ a, b, c, d }));
    try expect(std.mem.eql(T, &@as([4]T, S.repeated(a, b)), &.{ b, a, b, a }));
    try expect(std.mem.eql(T, &@as([4]T, S.withConstants(&.{ a, b })), &.{ b, 0, a, 0 }));
    try expect(std.mem.eql(T, &S.inUse(a, b, c, d), &.{ d, a, c, b, a, b, c, d }));
}

test "vectors made from elements" {
    inline for (.{ u8, u16, u32, u64, f16, f32, f64 }) |T| try testInit(T);
}

fn testMemory(comptime T: type, comptime len: usize) !void {
    const Vector = @Vector(len, T);
    const S = struct {
        noinline fn store(p: *Vector, a: *const [len]T) void {
            p.* = a.*;
        }
        noinline fn load(p: *const Vector) [len]T {
            return p.*;
        }
        noinline fn result(a: *const [len]T) Vector {
            return a.*;
        }
        noinline fn param(before: u32, v: Vector, after: u32) [len]T {
            std.mem.doNotOptimizeAway(before + after);
            return v;
        }
        noinline fn cResult(before: u32, v: Vector, after: u32) callconv(.c) Vector {
            std.mem.doNotOptimizeAway(before + after);
            return v;
        }
        noinline fn lastElement(v: Vector) Vector {
            comptime var mask: [len]i32 = @splat(undefined);
            mask[len - 1] = 0;
            return @shuffle(T, v, undefined, mask);
        }
        noinline fn storeFirstAndLast(p: *Vector, v: Vector, w: Vector) void {
            comptime var mask: [len]i32 = @splat(undefined);
            mask[0] = 0;
            mask[len - 1] = -1;
            p.* = @shuffle(T, v, w, mask);
        }
    };
    var array: [len]T = undefined;
    for (&array, 0..) |*elem, i| elem.* = value(T, i);

    // Checks that the bytes around the vector don't change.
    const size = @sizeOf(Vector);
    var bytes: [3 * size]u8 align(@alignOf(Vector)) = @splat(0xa5);
    const p: *Vector = @ptrCast(@alignCast(bytes[size..][0..size]));
    S.store(p, &array);
    for (bytes[0..size]) |byte| try expect(byte == 0xa5);
    for (bytes[2 * size ..]) |byte| try expect(byte == 0xa5);
    try expect(std.mem.eql(T, &S.load(p), &array));

    // Here the compiler decides how the elements are in memory.
    const constant: Vector = comptime vector(T, len, 0);
    try expect(std.mem.eql(T, &S.load(&constant), &array));

    const returned: [len]T = S.result(&array);
    try expect(std.mem.eql(T, &returned, &array));
    try expect(std.mem.eql(T, &S.param(1, p.*, 2), &array));
    // The self-hosted aarch64 backend does not support all of these with the C ABI.
    if (builtin.zig_backend == .stage2_llvm) {
        const c_returned: [len]T = S.cResult(1, p.*, 2);
        try expect(std.mem.eql(T, &c_returned, &array));
    }

    // The other elements are undefined.
    const last: [len]T = S.lastElement(p.*);
    try expect(last[len - 1] == value(T, 0));
    S.storeFirstAndLast(p, constant, vector(T, len, 5));
    try expect(S.load(p)[len - 1] == value(T, 5));
    if (len > 1) try expect(S.load(p)[0] == value(T, 0));
}

test "vectors in memory whose elements don't fill whole bytes" {
    inline for (.{ u1, i2, u4, u5, i6, u7, i10, u12, u14, u100 }) |T| {
        inline for (.{ 1, 2, 3, 6, 8, 10, 12, 14, 24 }) |len| try testMemory(T, len);
    }
    inline for (.{ 2, 7, 12, 17, 24, 72, 96 }) |len| {
        if (builtin.zig_backend == .stage2_x86_64 and len > 64) continue; // TODO
        try testMemory(bool, len);
    }
}

test "call functions with vectors of large integers" {
    // The two instruction selectors of LLVM for aarch64 use different registers for some of these.
    const S = struct {
        fn Functions(comptime T: type, comptime len: usize) type {
            return struct {
                noinline fn result(a: *const [len]T) @Vector(len, T) {
                    return a.*;
                }
                noinline fn params(before: u32, v: @Vector(len, T), between: u32, w: @Vector(len, T), after: u32, out: *[2][len]T) u32 {
                    out.* = .{ v, w };
                    return before * 100 + between * 10 + after;
                }
            };
        }
        fn check(comptime T: type, comptime len: usize) !void {
            // Each part of 32 bits is different.
            var arrays: [2][len]T = undefined;
            var part: u32 = 0x12345678;
            for (&arrays) |*array| for (array) |*elem| {
                elem.* = 0;
                for (0..@divCeil(@bitSizeOf(T), 32)) |_| {
                    elem.* = elem.* << 32 | part;
                    part +%= 0x9e3779b9;
                }
            };
            const F = Functions(T, len);
            const result: [len]T = F.result(&arrays[0]);
            try expect(std.mem.eql(T, &result, &arrays[0]));
            var out: [2][len]T = undefined;
            try expect(F.params(1, arrays[0], 2, arrays[1], 3, &out) == 123);
            try expect(std.mem.eql(T, &out[0], &arrays[0]));
            try expect(std.mem.eql(T, &out[1], &arrays[1]));
        }
    };
    inline for (.{ u128, u129, u160, u192, u256, u320, i384, u448 }) |T| {
        inline for (.{ 1, 2, 3, 4 }) |len| try S.check(T, len);
    }
}

test "undefined elements of a shuffle don't change the others" {
    const S = struct {
        noinline fn truncate(p: *@Vector(2, u5), v: @Vector(2, u8)) void {
            p.* = @truncate(@shuffle(u8, v, undefined, [2]i32{ 1, undefined }));
        }
        noinline fn widen(p: *@Vector(6, u12), v: @Vector(2, u8)) void {
            const w: @Vector(6, u8) = @shuffle(u8, v, @as(@Vector(2, u8), .{ 77, 88 }), [6]i32{ undefined, 1, undefined, 0, -2, undefined });
            p.* = w;
        }
        noinline fn merge(p: *@Vector(3, u7), v: @Vector(2, u8), w: @Vector(4, u8)) void {
            p.* = @truncate(@shuffle(u8, v, w, [3]i32{ undefined, -4, 1 }));
        }
    };
    var a: @Vector(2, u5) = undefined;
    S.truncate(&a, .{ 3, 9 });
    try expect(a[0] == 9);
    var b: @Vector(6, u12) = undefined;
    S.widen(&b, .{ 200, 100 });
    try expect(b[1] == 100 and b[3] == 200 and b[4] == 88);
    var c: @Vector(3, u7) = undefined;
    S.merge(&c, .{ 1, 2 }, .{ 3, 4, 5, 6 });
    try expect(c[1] == 6 and c[2] == 2);
}

test "tail call of a function that does not return the vector itself" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    inline for (.{ [2]u5, [4]bool, [24]u7, [3]f32 }) |Array| {
        const Vector = @Vector(@typeInfo(Array).array.len, @typeInfo(Array).array.child);
        const S = struct {
            fn callee(a: *const Array, b: *const Array, swap: bool) Vector {
                return if (swap) b.* else a.*;
            }
            fn tail(a: *const Array, b: *const Array, swap: bool) Vector {
                return @call(.always_tail, callee, .{ b, a, swap });
            }
        };
        const a: Array = @splat(if (Array == [4]bool) false else 1);
        const b: Array = @splat(if (Array == [4]bool) true else 2);
        var tail: *const @TypeOf(S.tail) = &S.tail;
        _ = &tail;
        const x: Array = tail(&a, &b, false);
        const y: Array = tail(&a, &b, true);
        for (x, y, b, a) |elem_x, elem_y, elem_b, elem_a| try expect(elem_x == elem_b and elem_y == elem_a);
    }
}

test "tail call of a function whose result does not fit in registers" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    switch (builtin.cpu.arch) {
        .x86, .x86_64, .aarch64, .arm, .thumb => {},
        else => return error.SkipZigTest,
    }

    const S = struct {
        fn Functions(comptime T: type, comptime cc: std.lang.CallingConvention) type {
            return struct {
                fn callee(a: *const T, b: *const T, swap: bool) callconv(cc) T {
                    return if (swap) b.* else a.*;
                }
                fn tail(a: *const T, b: *const T, swap: bool) callconv(cc) T {
                    return @call(.always_tail, callee, .{ b, a, swap });
                }
                fn countDown(a: *const T, b: *const T, n: u32) callconv(cc) T {
                    if (n == 0) return a.*;
                    return @call(.always_tail, countDown, .{ b, a, n - 1 });
                }
            };
        }
        fn scalar(comptime T: type, x: u32) T {
            if (T == bool) return x % 3 == 0;
            if (@typeInfo(T) == .float) return @floatFromInt(x);
            return @truncate(@as(u256, x) << 200 | @as(u256, x) << 90 | x);
        }
        fn make(comptime T: type, x: u32) T {
            if (@typeInfo(T) != .vector) return scalar(T, x);
            var array: [@typeInfo(T).vector.len]@typeInfo(T).vector.child = undefined;
            for (&array, 0..) |*elem, i| elem.* = scalar(@TypeOf(elem.*), x + @as(u32, @intCast(i)));
            return array;
        }
        fn check(comptime T: type, comptime cc: std.lang.CallingConvention) !void {
            const a = make(T, 5);
            const b = make(T, 7);
            var tail: *const @TypeOf(Functions(T, cc).tail) = &Functions(T, cc).tail;
            _ = &tail;
            for ([_]bool{ false, true }) |swap| {
                const result = tail(&a, &b, swap);
                const expected = if (swap) a else b;
                try expect(if (@typeInfo(T) == .vector) @reduce(.And, result == expected) else result == expected);
            }
            // More calls than frames fit on the stack.
            const result = Functions(T, cc).countDown(&a, &b, 1_000_001);
            try expect(if (@typeInfo(T) == .vector) @reduce(.And, result == b) else result == b);
        }
    };
    inline for (.{ u128, u256, f80 }) |T| try S.check(T, .auto);
    inline for (.{
        @Vector(2, u128), @Vector(16, f64), @Vector(32, u32), @Vector(9, f32), @Vector(12, u1),  @Vector(9, u24), @Vector(65, bool),
        // These do not fit in registers of 32 bits.
        @Vector(3, u64),  @Vector(5, u32),  @Vector(5, u8),   @Vector(9, u12), @Vector(5, bool),
    }) |T| {
        try S.check(T, .auto);
        try S.check(T, .c);
    }
}

test "tail call with vectors of large integers as arguments" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const V = @Vector(2, u192);
    const S = struct {
        fn subtract(a: V, b: V, swap: bool) V {
            return if (swap) b -% a else a -% b;
        }
        fn tail(a: V, b: V, swap: bool) V {
            return @call(.always_tail, subtract, .{ b, a, swap });
        }
    };
    var tail: *const @TypeOf(S.tail) = &S.tail;
    _ = &tail;
    const a: V = .{ 7 << 128 | 5 << 64 | 3, 6 << 128 | 4 << 64 | 2 };
    const b: V = .{ 1 << 128 | 2 << 64 | 3, 3 << 128 | 2 << 64 | 1 };
    try expect(@reduce(.And, tail(a, b, false) == b -% a));
    try expect(@reduce(.And, tail(a, b, true) == a -% b));
}

test "tail call of a function that returns a struct" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const S = struct {
        a: [5]usize,
        b: u8,

        fn callee(a: usize, b: u8) @This() {
            return .{ .a = @splat(a), .b = b };
        }
        fn tail(a: usize, b: u8) @This() {
            return @call(.always_tail, callee, .{ a + 1, b * 2 });
        }
    };
    var tail: *const @TypeOf(S.tail) = &S.tail;
    _ = &tail;
    const result = tail(41, 3);
    for (result.a) |elem| try expect(elem == 42);
    try expect(result.b == 6);
}
