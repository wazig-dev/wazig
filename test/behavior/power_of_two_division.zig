const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;

fn divide(comptime T: type) !void {
    const S = struct {
        noinline fn div(x: T, comptime d: T) T {
            return x / d;
        }
        noinline fn rem(x: T, comptime d: T) T {
            return x % d;
        }
        noinline fn both(x: T, comptime d: T) T {
            return @divFloor(x, d) ^ @mod(x, d) ^ x;
        }
        noinline fn reference(x: T, d: T) [2]T {
            return .{ x / d, x % d };
        }
    };
    const max = std.math.maxInt(T);
    inline for (0..@bitSizeOf(T)) |shift| {
        const d: T = 1 << shift;
        for ([_]T{ 0, 1, max / 3, max / 2, max - max / 5, max - 1, max, d, d - 1 }) |x| {
            const quotient, const remainder = S.reference(x, d);
            try expectEqual(quotient, S.div(x, d));
            try expectEqual(remainder, S.rem(x, d));
            try expectEqual(quotient ^ remainder ^ x, S.both(x, d));
        }
    }
}

test "unsigned division by powers of two" {
    inline for (.{ u1, u7, u8, u13, u16, u31, u32, u33, u63, u64, usize, u128 }) |T| try divide(T);
}

fn divideSigned(comptime T: type) !void {
    const S = struct {
        noinline fn div(x: T, comptime d: T) T {
            return @divTrunc(x, d);
        }
        noinline fn rem(x: T, comptime d: T) T {
            return @rem(x, d);
        }
        noinline fn exact(x: T, comptime d: T) T {
            // With safety, this is the same as `div`.
            @setRuntimeSafety(false);
            return @divExact(x, d);
        }
    };
    const max = std.math.maxInt(T);
    const min = std.math.minInt(T);
    inline for (.{ 0, 1, 3, @bitSizeOf(T) / 2, @bitSizeOf(T) - 2 }) |shift| {
        inline for (.{ 1 << shift, -(1 << shift) }) |d| {
            for ([_]T{ 0, 1, -1, max / 3, min / 3, max, min + 1, d, d - 1 }) |x| {
                // The compiler does not know this divisor.
                var divisor: T = d;
                _ = &divisor;
                const quotient = @divTrunc(x, divisor);
                try expectEqual(quotient, S.div(x, d));
                try expectEqual(x - quotient * d, S.rem(x, d));
                try expectEqual(quotient, S.exact(quotient * d, d));
            }
        }
    }
}

test "signed division by powers of two" {
    inline for (.{ i8, i13, i32, i33, i64, i65, i96, i128 }) |T| try divideSigned(T);
}

test "functions of compiler_rt with an i128 like LLVM calls them" {
    if (builtin.cpu.arch != .x86 or builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.cpu.has(.x86, .soft_float)) return error.SkipZigTest;

    // For 32-bit x86, LLVM passes an `i128` like an `f128`, which `callconv(.c)` does not do. LLVM 22 only calls
    // `__divti3`, `__modti3` and `__floattitf`, but the others work in the same way.
    const S = struct {
        extern fn __divti3(f128, f128) callconv(.c) i128;
        extern fn __modti3(f128, f128) callconv(.c) i128;
        extern fn __udivti3(f128, f128) callconv(.c) u128;
        extern fn __umodti3(f128, f128) callconv(.c) u128;
        extern fn __udivmodti4(f128, f128, *u128) callconv(.c) u128;
        extern fn __multi3(f128, f128) callconv(.c) i128;
        extern fn __muloti4(f128, f128, *c_int) callconv(.c) i128;
        extern fn __ashlti3(f128, i32) callconv(.c) i128;
        extern fn __negti2(f128) callconv(.c) i128;
        extern fn __floattitf(f128) callconv(.c) f128;

        fn arg(int: i128) f128 {
            return @bitCast(int);
        }
    };
    const a = S.arg(-0x123456789abcdef0123456789abcdef);
    const b = S.arg(0x10000000000000003);
    try expectEqual(-0x123456789abcdee, S.__divti3(a, b));
    try expectEqual(-0xfdb97530eca86425, S.__modti3(a, b));
    try expectEqual(0xfedcba987654320e, S.__udivti3(a, b));
    try expectEqual(0x2468acf13579be7, S.__umodti3(a, b));
    var remainder: u128 = 0;
    try expectEqual(0xfedcba987654320e, S.__udivmodti4(a, b, &remainder));
    try expectEqual(0x2468acf13579be7, remainder);
    try expectEqual(-0x48d159e26af37bc0369d0369d0369cd, S.__multi3(a, b));
    var overflow: c_int = 0;
    try expectEqual(-0x48d159e26af37bc0369d0369d0369cd, S.__muloti4(a, b, &overflow));
    try expectEqual(1, overflow);
    try expectEqual(-0x123456789abcdef00000000000000000, S.__ashlti3(a, 68));
    try expectEqual(0x123456789abcdef0123456789abcdef, S.__negti2(a));
    try expectEqual(-0x123456789abcdef0123456789abce00, S.__floattitf(a));
}
