//! musl's versions of these functions only have the precision of `double` if `long double` has 128
//! bits, and `remquol` is wrong. `expl`, `exp2l`, `logl`, `log2l` and `log10l` come from compiler_rt
//! in that case.
//!
//! Operations with `f128` in software don't raise floating-point exceptions, so that is explicit.

const std = @import("std");
const math = std.math;
const symbol = @import("../c.zig").symbol;

comptime {
    symbol(&expm1l, "expm1l");
    symbol(&log1pl, "log1pl");
    symbol(&sinhl, "sinhl");
    symbol(&coshl, "coshl");
    symbol(&tanhl, "tanhl");
    symbol(&asinhl, "asinhl");
    symbol(&acoshl, "acoshl");
    symbol(&atanhl, "atanhl");
    symbol(&remquol, "remquol");
}

extern fn expf128(x: f128) callconv(.c) f128;
extern fn logf128(x: f128) callconv(.c) f128;

const ln2: f128 = 0.6931471805599453094172321214581765680755001343602552541206800094;

/// If the square of a number is smaller, adding it to 1 changes nothing.
const tiny: f128 = 0x1p-57;

/// `expf128` is finite up to here.
const exp_limit: f128 = 11356;

fn expm1l(x: f128) callconv(.c) f128 {
    if (x == -math.inf(f128)) return -1;
    if (x < -80) {
        math.raiseInexact();
        // The sum depends on the rounding mode.
        return @max(x, -1000) * -0x1p-130 - 1;
    }
    if (!(@abs(x) < 0.5)) return expf128(x) - 1;

    // The Taylor series x + x^2 / 2! + x^3 / 3! + ...
    var sum: f128 = 1;
    comptime var n = 28;
    inline while (n > 1) : (n -= 1) sum = 1 + sum * (x * (1.0 / @as(f128, n)));
    return x * sum;
}

fn log1pl(x: f128) callconv(.c) f128 {
    if (!(x >= -0.3 and x <= 0.5)) return logf128(1 + x);
    if (@abs(x) < tiny * tiny) return x;

    // log(1 + x) = 2 * atanh(s) = 2 * s * (1 + s^2 / 3 + s^4 / 5 + ...). `s * s` is less than 0.041.
    const s = x / (x + 2);
    const terms = 25;
    var sum: f128 = 1.0 / @as(f128, 2 * terms + 1);
    comptime var i = terms;
    inline while (i > 0) : (i -= 1) sum = sum * (s * s) + 1.0 / @as(f128, 2 * i - 1);
    return 2 * s * sum;
}

/// exp(a) * factor for `a` larger than `exp_limit`.
fn largeExp(a: f128, factor: f128) f128 {
    const t = expf128(a / 2);
    const result = factor * t * t;
    if (math.isInf(result) and math.isFinite(a)) math.raiseOverflow();
    return result;
}

fn sinhl(x: f128) callconv(.c) f128 {
    const a = @abs(x);
    if (a < tiny) return x;
    const half = math.copysign(@as(f128, 0.5), x);
    if (a > exp_limit) return largeExp(a, half);
    const t = expm1l(a);
    return half * if (a < 1) 2 * t - t * t / (t + 1) else t + t / (t + 1);
}

fn coshl(x: f128) callconv(.c) f128 {
    const a = @abs(x);
    if (a < ln2) {
        const t = expm1l(a);
        return 1 + t * t / (2 * (1 + t));
    }
    if (a > exp_limit) return largeExp(a, 0.5);
    const t = expf128(a);
    return 0.5 * (t + 1 / t);
}

fn tanhl(x: f128) callconv(.c) f128 {
    const a = @abs(x);
    if (a < tiny) return x;
    const result = if (a > 40)
        1
    else if (a > 0.55)
        1 - 2 / (expm1l(2 * a) + 2)
    else blk: {
        const t = expm1l(-2 * a);
        break :blk -t / (t + 2);
    };
    return math.copysign(result, x);
}

fn asinhl(x: f128) callconv(.c) f128 {
    const a = @abs(x);
    if (a < tiny) return x;
    const result = if (a > 1 / tiny)
        logf128(a) + ln2
    else if (a > 2)
        logf128(2 * a + 1 / (@sqrt(a * a + 1) + a))
    else
        log1pl(a + a * a / (@sqrt(a * a + 1) + 1));
    return math.copysign(result, x);
}

fn acoshl(x: f128) callconv(.c) f128 {
    if (x < 1) {
        math.raiseInvalid();
        return math.nan(f128);
    }
    if (x < 2) {
        const y = x - 1;
        return log1pl(y + @sqrt(y * y + 2 * y));
    }
    if (x < 1 / tiny) return logf128(2 * x - 1 / (x + @sqrt(x * x - 1)));
    return logf128(x) + ln2;
}

fn atanhl(x: f128) callconv(.c) f128 {
    const a = @abs(x);
    if (a < tiny) return x;
    if (a == 1) {
        math.raiseDivByZero();
        return math.copysign(math.inf(f128), x);
    }
    if (a > 1) {
        math.raiseInvalid();
        return math.nan(f128);
    }
    const y = if (a < 0.5) 2 * a + 2 * a * a / (1 - a) else 2 * (a / (1 - a));
    return math.copysign(0.5 * log1pl(y), x);
}

/// The remainder of the division with a rounded quotient, and the last bits of that quotient.
fn remquol(x: f128, y: f128, quotient: *c_int) callconv(.c) f128 {
    quotient.* = 0;
    if (math.isNan(x) or math.isNan(y)) return x + y;
    if (y == 0 or math.isInf(x)) {
        math.raiseInvalid();
        return math.nan(f128);
    }
    if (x == 0 or math.isInf(y)) return x;

    // Both are an integer times 2^exponent.
    const fx = math.frexp(@abs(x));
    const fy = math.frexp(@abs(y));
    var rest: u128 = @intFromFloat(fx.significand * 0x1p113);
    const divisor: u128 = @intFromFloat(fy.significand * 0x1p113);

    // Long division, one bit after the other. `rest` stays smaller than twice the divisor.
    var q: u32 = 0;
    var exponent = fx.exponent;
    while (exponent >= fy.exponent) : (exponent -= 1) {
        q <<= 1;
        if (rest >= divisor) {
            rest -= divisor;
            q |= 1;
        }
        if (exponent > fy.exponent) rest <<= 1;
    }

    // Now `rest` belongs to the smaller exponent. Round the quotient to the nearest even number.
    const scale = @min(fx.exponent, fy.exponent) - 113;
    var result = math.ldexp(@as(f128, @floatFromInt(rest)), scale);
    const twice = math.order(2 * result, @abs(y));
    if (twice == .gt or (twice == .eq and q & 1 != 0)) {
        result -= @abs(y);
        q +%= 1;
    }
    const low: c_int = @intCast(q & math.maxInt(c_int));
    quotient.* = if (math.signbit(x) != math.signbit(y)) -low else low;
    return if (math.signbit(x)) -result else result;
}
