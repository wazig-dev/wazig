const builtin = @import("builtin");
const std = @import("std");
const expectEqual = std.testing.expectEqual;

/// Leaves bytes that are not zero in the stack memory that the next function uses.
noinline fn dirtyStack() void {
    var bytes: [2048]u8 align(16) = @splat(0xaa);
    std.mem.doNotOptimizeAway(&bytes);
}

var zero: u8 = 0;

/// Operations on integers whose storage is larger than their 64-bit limbs. The operands are
/// computed, so that only their limbs are defined when they are stored.
fn Ops(comptime T: type) type {
    return struct {
        inline fn computed(a: T) T {
            return if (@inComptime()) a else a +% @as(T, @intCast(zero));
        }
        noinline fn abs(a: T) @TypeOf(@abs(a)) {
            return @abs(computed(a));
        }
        noinline fn mul(a: T, b: T) T {
            return computed(a) *% computed(b);
        }
        noinline fn mulOverflow(a: T, b: T) struct { T, u1 } {
            return @mulWithOverflow(computed(a), computed(b));
        }
        noinline fn divTrunc(a: T, b: T) T {
            return @divTrunc(computed(a), computed(b));
        }
        noinline fn divFloor(a: T, b: T) T {
            return @divFloor(computed(a), computed(b));
        }
        noinline fn rem(a: T, b: T) T {
            return @rem(computed(a), computed(b));
        }
        noinline fn mod(a: T, b: T) T {
            return @mod(computed(a), computed(b));
        }
        noinline fn shl(a: T, amount: std.math.Log2Int(T)) T {
            return computed(a) << amount;
        }
        noinline fn shr(a: T, amount: std.math.Log2Int(T)) T {
            return computed(a) >> amount;
        }
        noinline fn bitAnd(a: T, b: T) T {
            return computed(a) & computed(b);
        }
        noinline fn bitOr(a: T, b: T) T {
            return computed(a) | computed(b);
        }
        noinline fn bitXor(a: T, b: T) T {
            return computed(a) ^ computed(b);
        }
        noinline fn bitNot(a: T) T {
            return ~computed(a);
        }
        noinline fn less(a: T, b: T) bool {
            return computed(a) < computed(b);
        }
        noinline fn equal(a: T, b: T) bool {
            return computed(a) == computed(b);
        }
        noinline fn smaller(a: T, b: T) T {
            return @min(computed(a), computed(b));
        }
        noinline fn addSaturated(a: T, b: T) T {
            return computed(a) +| computed(b);
        }
        noinline fn clz(a: T) u16 {
            return @clz(computed(a));
        }
        noinline fn ctz(a: T) u16 {
            return @ctz(computed(a));
        }
        noinline fn popCount(a: T) u16 {
            return @popCount(computed(a));
        }
        noinline fn bitReverse(a: T) T {
            return @bitReverse(computed(a));
        }
        noinline fn toFloat(a: T) f64 {
            return @floatFromInt(computed(a));
        }
        noinline fn fromFloat(a: f64) T {
            return @intFromFloat(a);
        }
        noinline fn widen(a: T) i300 {
            return computed(a);
        }
        noinline fn narrow(a: T) i64 {
            return @truncate(@as(@Int(.signed, @bitSizeOf(T)), @bitCast(computed(a))));
        }

        /// Calls `func` on a stack without zeros, and compares with the result at compile time.
        fn check(comptime func: anytype, comptime args: anytype) !void {
            const expected = comptime @call(.auto, func, args);
            dirtyStack();
            const actual = @call(.auto, func, args);
            try expectEqual(expected, actual);
        }
    };
}

test "operations on integers with unused limbs in memory" {
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(100_000);
    inline for (.{ i129, u129, i192, u193, i255, i256 }) |T| {
        const S = Ops(T);
        const signed = @typeInfo(T).int.signedness == .signed;
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        const negative: T = if (signed) -1000 else 1000;
        inline for (.{ 1000, negative, 1 << 127, max, min, min / 2 }) |a| {
            try S.check(S.abs, .{a});
            inline for (.{ S.mul, S.mulOverflow, S.divTrunc, S.divFloor, S.rem, S.mod, S.bitAnd, S.bitOr, S.bitXor, S.less, S.equal, S.smaller, S.addSaturated }) |func| {
                try S.check(func, .{ a, 7 });
                try S.check(func, .{ a, 1 << 100 });
            }
            inline for (.{ S.shl, S.shr }) |func| {
                try S.check(func, .{ a, 1 });
                try S.check(func, .{ a, 128 });
            }
            inline for (.{ S.bitNot, S.clz, S.ctz, S.popCount, S.bitReverse, S.widen, S.narrow }) |func| try S.check(func, .{a});
            try S.check(S.toFloat, .{a});
        }
        try S.check(S.fromFloat, .{0x1.8p100});
        if (signed) try S.check(S.fromFloat, .{-0x1.8p100});
    }
    // `@byteSwap` needs whole bytes.
    inline for (.{ i136, u136, i192, u200, i256 }) |T| {
        const S = struct {
            noinline fn byteSwap(a: T) T {
                return @byteSwap(Ops(T).computed(a));
            }
        };
        inline for (.{ 1000, std.math.maxInt(T), std.math.minInt(T) }) |a| try Ops(T).check(S.byteSwap, .{a});
    }
}

test "conversions between floats and vectors of integers with more than 128 bits" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest; // TODO

    inline for (.{ i129, u200, i256, u256 }) |T| {
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        inline for (.{ f16, f32, f64, f80, f128 }) |F| {
            if (F == f128 and builtin.cpu.arch == .aarch64_be) continue; // TODO: https://github.com/wazig-dev/wazig/issues/215
            const S = struct {
                noinline fn toFloats(ints: @Vector(4, T)) @Vector(4, F) {
                    return @floatFromInt(ints);
                }
                noinline fn fromFloats(floats: @Vector(4, F)) @Vector(4, T) {
                    return @intFromFloat(floats);
                }
                noinline fn toFloat(int: T) F {
                    return @floatFromInt(int);
                }
                noinline fn fromFloat(float: F) T {
                    return @intFromFloat(float);
                }
            };
            const ints: [4]T = .{ 1000, min / 3, max / 3, (1 << 127) + 1 };
            const floats: [4]F = S.toFloats(ints);
            inline for (ints, floats) |int, float| {
                try expectEqual(@as(F, @floatFromInt(int)), float);
                try expectEqual(float, S.toFloat(int));
            }
            const small: [4]F = .{ 0, 0x1.8p14, if (min < 0) -7 else 7, if (F == f16) 1.5 else 0x1.8p100 };
            const converted: [4]T = S.fromFloats(small);
            inline for (small, converted) |float, int| {
                try expectEqual(@as(T, @intFromFloat(float)), int);
                try expectEqual(int, S.fromFloat(float));
            }
        }
    }
}
