//! `powl` for a `long double` with 128 bits, and what `exp10l`, `erfcl` and `tgammal` need of it: logarithms
//! and powers of 2 with more digits than a `f128` has.
//!
//! The method and the coefficients are those of e_powl.c in the libm of OpenBSD and FreeBSD, with these
//! notices:
//!
//! ====================================================
//! Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
//!
//! Developed at SunPro, a Sun Microsystems, Inc. business.
//! Permission to use, copy, modify, and distribute this
//! software is freely granted, provided that this notice
//! is preserved.
//! ====================================================
//!
//! Copyright (c) 2008 Stephen L. Moshier <steve@moshier.net>
//!
//! Permission to use, copy, modify, and distribute this software for any
//! purpose with or without fee is hereby granted, provided that the above
//! copyright notice and this permission notice appear in all copies.
//!
//! THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
//! WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
//! MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
//! ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
//! WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
//! ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
//! OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

const std = @import("std");
const math = std.math;

/// The sum of two numbers, for more digits. `lo` is much smaller than `hi`.
pub const Pair = struct {
    hi: f128,
    lo: f128 = 0,

    /// Exact if `a` isn't smaller than `b`, both without their signs.
    pub fn add(a: f128, b: f128) Pair {
        const hi = a + b;
        return .{ .hi = hi, .lo = b - (hi - a) };
    }

    pub fn mul(a: Pair, b: Pair) Pair {
        const a_head = head(a.hi);
        const b_head = head(b.hi);
        const a_tail = a.hi - a_head;
        const b_tail = b.hi - b_head;
        const hi = a.hi * b.hi;
        const lo = a_head * b_head - hi + (a_head * b_tail + a_tail * b_head) + a_tail * b_tail;
        return .{ .hi = hi, .lo = lo + (a.hi * b.lo + a.lo * b.hi) };
    }

    pub fn div(a: Pair, b: Pair) Pair {
        const quotient = a.hi / b.hi;
        const product = mul(.{ .hi = quotient }, b);
        return .{ .hi = quotient, .lo = (a.hi - product.hi - product.lo + a.lo) / b.hi };
    }

    pub fn round(a: Pair) f128 {
        return a.hi + a.lo;
    }
};

/// Without the lower half of the digits, so that the product of two results is exact.
fn head(x: f128) f128 {
    const bits: u128 = @bitCast(x);
    return @bitCast(bits >> 57 << 57);
}

pub fn polynomial(coefficients: []const f128, x: f128) f128 {
    var i = coefficients.len - 1;
    var result = coefficients[i];
    while (i > 0) {
        i -= 1;
        result = result * x + coefficients[i];
    }
    return result;
}

/// log2(e)
pub const log2e: Pair = .{
    .hi = 1.442695040888963407359924681001892043335,
    .lo = 9.40919710206157107351618288093065505e-35,
};

/// 3/2 log x = 3 z + z^3 + z^5 P(z^2) with z = (x - 1) / (x + 1). The coefficients are nearly those of the
/// power series, 3/5, 3/7 and so on. In e_powl.c, this has a larger error, which is visible in large results.
const log_coefficients = [_]f128{
    6.0e-1,
    4.2857142857142857142857142857143229e-1,
    3.33333333333333333333333333309662164e-1,
    2.72727272727272727272727332070043646e-1,
    2.30769230769230769230691616987918872e-1,
    2.00000000000000000060789197201638101e-1,
    1.76470588235294086812933897774300367e-1,
    1.57894736842115874384261783616931984e-1,
    1.42857142854599414474044565081740588e-1,
    1.30434783037862773392875582799042823e-1,
    1.19999949233204270765641558700368479e-1,
    1.11115229288281668805539836708381872e-1,
    1.0323038368228846460957385124177115e-1,
    1.03520100978650714340567051224958535e-1,
};

/// The binary logarithm of a positive number. `hi` only has the upper half of the digits.
pub fn log2(x: f128) Pair {
    // x = 2^n * m, and m is between sqrt(3/4) and sqrt(3).
    const parts = math.frexp(x);
    var n = parts.exponent - 1;
    var m = parts.significand * 2;
    const three_halves = m > 0x1.3988p0 and m < 0x1.bb67p0;
    if (m >= 0x1.bb67p0) {
        n += 1;
        m = parts.significand;
    }
    const base: f128 = if (three_halves) 1.5 else 1;
    // log2(base)
    const base_hi: f128 = if (three_halves) 5.8496250072115607565592654282227158546448e-1 else 0;
    const base_lo: f128 = if (three_halves) 1.0579781240112554492329533686862998106046e-16 else 0;

    // s = (m - base) / (m + base)
    const difference = m - base;
    const reciprocal = 1 / (m + base);
    const s = difference * reciprocal;
    const s_hi = head(s);
    const sum_hi = head(m + base);
    const sum_lo = m - (sum_hi - base);
    const s_lo = reciprocal * ((difference - s_hi * sum_hi) - s_hi * sum_lo);

    const s2 = s * s;
    const r = s2 * s2 * polynomial(&log_coefficients, s2) + s_lo * (s_hi + s);
    const s_hi2 = s_hi * s_hi;
    const t_hi = head(3 + s_hi2 + r);
    const t_lo = r - ((t_hi - 3) - s_hi2);
    // p = s * t
    const u = s_hi * t_hi;
    const v = s_lo * t_hi + t_lo * s;
    const p_hi = head(u + v);
    const p_lo = v - (p_hi - u);
    // 2 / (3 * log(2))
    const factor = 9.6179669392597560490661645400126142495110e-1;
    const factor_hi = 9.6179669392597555432899980587535537779331e-1;
    const factor_lo = 5.0577616648125906047157785230014751039424e-17;
    const z_hi = factor_hi * p_hi;
    const z_lo = factor_lo * p_hi + p_lo * factor + base_lo;

    const exponent: f128 = @floatFromInt(n);
    const hi = head(((z_hi + z_lo) + base_hi) + exponent);
    return .{ .hi = hi, .lo = z_lo - (((hi - exponent) - base_hi) - z_hi) };
}

/// exp(x) = 1 + x - x / (1 - 2 / (x - x^2 R(x^2)))
const exp_numerator = [_]f128{
    5.081801691915377692446852383385968225675e8,
    9.360895299872484512023336636427675327355e6,
    4.213701282274196030811629773097579432957e4,
    5.201006511142748908655720086041570288182e1,
    9.088368420359444263703202925095675982530e-3,
};
const exp_denominator = [_]f128{
    3.049081015149226615468111430031590411682e9,
    1.069833887183886839966085436512368982758e8,
    8.259257717868875207333991924545445705394e5,
    1.872583833284143212651746812884298360922e3,
    1,
};

/// `significand * 2^exponent`. The significand is between 0.7 and 1.5.
pub const Power = struct { significand: Pair, exponent: i32 };

/// 2^x. `x` is between -2^30 and 2^30.
pub fn exp2(x: Pair) Power {
    const n = @floor(x.hi + x.lo + 0.5);
    const rest = Pair.add(x.hi - n, x.lo);

    // z + w = rest * log(2)
    const ln2 = 6.9314718055994530941723212145817656807550e-1;
    const ln2_hi = 6.9314718055994528622676398299518041312695e-1;
    const ln2_lo = 2.3190468138462996154948554638754786504121e-17;
    const t = head(rest.hi);
    const u = t * ln2_hi;
    const v = (rest.hi - t + rest.lo) * ln2 + t * ln2_lo;
    const z = u + v;
    const w = v - (z - u);

    const z2 = z * z;
    const t1 = z - z2 * polynomial(&exp_numerator, z2) / polynomial(&exp_denominator, z2);
    const r = z * t1 / (t1 - 2) - (w + z * w);
    const difference = Pair.add(z, -r);
    var significand = Pair.add(1, difference.hi);
    significand.lo += difference.lo;
    return .{ .significand = significand, .exponent = @intFromFloat(n) };
}

/// `significand * 2^exponent`. Raises the exceptions if that is too large or too small.
pub fn scale(significand: f128, exponent: i32) f128 {
    const result = math.ldexp(significand, exponent);
    if (math.isInf(result)) {
        math.raiseOverflow();
    } else if (@abs(result) < math.floatMin(f128) and math.ldexp(result, -exponent) != significand) {
        math.raiseUnderflow();
    }
    return result;
}

/// Every larger power of 2 is infinity, and every smaller one than its reciprocal is 0.
const exponent_limit = 16500;

pub fn overflow(sign: f128) f128 {
    math.raiseOverflow();
    return math.copysign(math.inf(f128), sign);
}

pub fn underflow(sign: f128) f128 {
    math.raiseUnderflow();
    return math.copysign(@as(f128, 0), sign);
}

/// Only with integers, because `y / 2` raises an exception on s390x if `y` is very small.
fn parity(y: f128) enum { fraction, odd, even } {
    const bits: u128 = @bitCast(y);
    const exponent = @as(i32, @intCast(bits >> 112 & 0x7fff)) - 0x3fff;
    if (exponent < 0) return .fraction;
    if (exponent > 112) return .even;
    const significand = bits | 1 << 112;
    const fraction_bits: u7 = @intCast(112 - exponent);
    if (@ctz(significand) < fraction_bits) return .fraction;
    return if (significand >> fraction_bits & 1 != 0) .odd else .even;
}

pub fn pow(x: f128, y: f128) f128 {
    if (y == 0 or x == 1) return 1;
    if (math.isNan(x) or math.isNan(y)) return x + y;

    const a = @abs(x);
    if (math.isInf(y)) {
        if (a == 1) return 1;
        return if ((a > 1) == (y > 0)) math.inf(f128) else 0;
    }

    const sign: f128 = if (math.signbit(x) and parity(y) == .odd) -1 else 1;
    if (a == 0 or math.isInf(a)) {
        if ((a == 0) != (y < 0)) return sign * 0.0;
        if (a == 0) math.raiseDivByZero();
        return sign * math.inf(f128);
    }
    if (x < 0 and parity(y) == .fraction) {
        math.raiseInvalid();
        return math.nan(f128);
    }
    if (a == 1 or @abs(y) < 0x1p-130) return sign;

    const is_large = (a > 1) == (y > 0);
    // If `a` is the number next to 1, this is much more than enough.
    if (@abs(y) > 0x1p130) return if (is_large) overflow(sign) else underflow(sign);
    const logarithm = log2(a);
    const y_hi = head(y);
    const hi = y_hi * logarithm.hi;
    const lo = (y - y_hi) * logarithm.hi + y * logarithm.lo;
    if (@abs(hi) > exponent_limit) return if (is_large) overflow(sign) else underflow(sign);
    const result = exp2(.{ .hi = hi, .lo = lo });
    return scale(sign * result.significand.hi, result.exponent);
}

pub fn exp10(x: f128) f128 {
    if (math.isNan(x)) return x + x;
    if (math.isInf(x)) return if (x > 0) x else 0;
    if (@abs(x) < 0x1p-116) return 1 + x;
    if (x > 5000) return overflow(1);
    if (x < -5000) return underflow(1);
    const log2_10: Pair = .{
        .hi = 3.321928094887362347870319429489390286304,
        .lo = -1.10439465620128065720279137286442667e-34,
    };
    const result = exp2(Pair.mul(.{ .hi = x }, log2_10));
    return scale(result.significand.hi, result.exponent);
}
