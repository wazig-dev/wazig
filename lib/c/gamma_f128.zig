//! `tgammal` and `lgammal_r` for a `long double` with 128 bits.

const std = @import("std");
const math = std.math;
const pow_f128 = @import("pow_f128.zig");
const Pair = pow_f128.Pair;

/// From here on, Stirling's formula is exact enough.
const large = 10;

/// The power series of 1 / gamma(1 + t) starts with 1 + euler * t + (euler^2 / 2 - pi^2 / 12) * t^2.
const reciprocal_start = [_]Pair{
    .{ .hi = 1 },
    .{ .hi = 5.772156649015328606065120900824024706603e-1, .lo = -3.96181796319720895345833471323910148e-35 },
    .{ .hi = -6.558780715202538810770195151453904591671e-1, .lo = -2.21126881624838451347305279351686675e-35 },
};

/// The rest, divided by t^3, for t from -0.5 to 0.5. Multiplied by t^3, the error is less than 2^-118.
const reciprocal_rest = [_]f128{
    -4.20026350340952355290039348754298112e-2,
    1.66538611382291489501700795102105236e-1,
    -4.21977345555443367482083012891974829e-2,
    -9.62197152787697356211492167234830593e-3,
    7.21894324666309954239501034270719335e-3,
    -1.16516759185906511211397108399444423e-3,
    -2.15241674114950972815730162005264713e-4,
    1.28050282388116186153198624223284717e-4,
    -2.01348547807882386556802953060357194e-5,
    -1.25049348214267065734526340613150888e-6,
    1.13302723198169588212666968320011275e-6,
    -2.05633841697760710347622468159710357e-7,
    6.11609510448142013826047984228918554e-9,
    5.00200764446922297541657601311617941e-9,
    -1.18127457048707067765241488743161197e-9,
    1.04342671169109522992243632067953045e-10,
    7.78226344030953300459442475462549271e-12,
    -3.69680561863800716649400641273115956e-12,
    5.10037026523306535370243663333916347e-13,
    -2.05832605585099181668165806503614105e-14,
    -5.34811429689819408837391566911555956e-15,
    1.226778711712498339592497346700957e-15,
    -1.18145662600735977251502228588128918e-16,
    1.18649752701091597669460636283601278e-18,
    1.43993554574465166933547461015688626e-18,
    -2.29616980895610351007011704798520971e-19,
};

/// 1 / gamma(1 + t) for t from -0.5 to 0.5.
fn reciprocal(t: f128) Pair {
    var result: Pair = .{ .hi = pow_f128.polynomial(&reciprocal_rest, t) };
    var i: usize = reciprocal_start.len;
    while (i > 0) {
        i -= 1;
        const product = Pair.mul(result, .{ .hi = t });
        result = Pair.add(reciprocal_start[i].hi, product.hi);
        result.lo += reciprocal_start[i].lo + product.lo;
    }
    return result;
}

const Quotient = struct { numerator: Pair, denominator: Pair };

/// gamma(x) for `x` between `-large` and `large`, but not for 0 and negative integers.
fn small(x: f128) Quotient {
    const n: i32 = @intFromFloat(@round(x));
    const t = x - @round(x);
    var result: Quotient = .{ .numerator = .{ .hi = 1 }, .denominator = reciprocal(t) };
    // gamma(x + 1) = x * gamma(x). All these factors are exact.
    var i: i32 = 1;
    while (i < n) : (i += 1) {
        result.numerator = Pair.mul(result.numerator, .{ .hi = x - @as(f128, @floatFromInt(i)) });
    }
    i = 0;
    while (i >= n) : (i -= 1) {
        result.denominator = Pair.mul(result.denominator, .{ .hi = x - @as(f128, @floatFromInt(i)) });
    }
    return result;
}

/// The correction for Stirling's formula, for 1 / x^2. Its error is less than 2^-119.
const stirling_coefficients = [_]f128{
    8.3333333333333333333333333333333319e-2,
    -2.77777777777777777777777777695008257e-3,
    7.93650793650793650793642830092362429e-4,
    -5.95238095238095238064853084411952329e-4,
    8.41750841750841689700902705469191001e-4,
    -1.91752691752684271936721711922047192e-3,
    6.41025641019589818146577972491770201e-3,
    -2.95506535606362906589886564053927066e-2,
    1.79644358458173054513829758643456955e-1,
    -1.39242802511790342819572905192382261,
    1.34019163942126018514725192452846375e1,
    -1.56686352533137812288571784033927952e2,
    2.17215919185520595589312478834259815e3,
    -3.40664097781434322813211222061892134e4,
    5.42478258544455238759823943465568425e5,
    -7.15972414342318556654238497741817746e6,
    5.34996945554838042977125243208004683e7,
};

/// The binary logarithm of gamma(x) for `x` from `large` to 2^1000.
fn log2Large(x: f128) Pair {
    // log(gamma(x)) = (x - 0.5) * (log(x) - 1) + log(2 * pi) / 2 - 0.5 + 1 / (12 * x) - ...
    const z = 1 / x;
    const correction = 4.1893853320467274178032973640561763986e-1 +
        z * pow_f128.polynomial(&stirling_coefficients, z * z);
    const log2e = pow_f128.log2e;
    const logarithm = pow_f128.log2(x);
    var factor = Pair.add(logarithm.hi, -log2e.hi);
    factor.lo += logarithm.lo - log2e.lo;
    var result = Pair.mul(factor, .{ .hi = x - 0.5 });
    result.lo += correction * log2e.hi;
    return result;
}

/// The absolute value of 1 / (gamma(x) * gamma(-x)), which is x * sin(pi * x) / pi, for positive `x`.
fn reflection(x: f128) Pair {
    const t = x - @round(x);
    return reciprocal(t).mul(reciprocal(-t)).mul(.mul(.{ .hi = x }, .{ .hi = @abs(t) }));
}

/// The gamma function is negative if the next smaller integer is negative and odd.
fn isNegative(x: f128) bool {
    const floor = @floor(x);
    return x < 0 and @trunc(floor / 2) != floor / 2;
}

pub fn gamma(x: f128) f128 {
    if (math.isNan(x) or x == math.inf(f128)) return x + x;
    const a = @abs(x);
    if (a < 0x1p-120) {
        const result = 1 / x;
        if (x == 0) math.raiseDivByZero() else if (math.isInf(result)) math.raiseOverflow();
        return result;
    }
    if (x < 0 and @trunc(x) == x) {
        math.raiseInvalid();
        return math.nan(f128);
    }
    if (a < large) {
        const quotient = small(x);
        return quotient.numerator.div(quotient.denominator).round();
    }

    const sign: f128 = if (isNegative(x)) -1 else 1;
    if (a > 1800) return if (x > 0) pow_f128.overflow(sign) else pow_f128.underflow(sign);
    const power = pow_f128.exp2(log2Large(a));
    if (x > 0) return pow_f128.scale(power.significand.hi, power.exponent);
    const quotient = Pair.div(.{ .hi = sign }, power.significand.mul(reflection(a)));
    return pow_f128.scale(quotient.round(), -power.exponent);
}

/// log(gamma(x)) for `x` from `large` to infinity.
fn logLarge(x: f128) f128 {
    if (x > 0x1p120) return x * (logf128(x) - 1);
    const ln2: Pair = .{
        .hi = 6.931471805599453094172321214581765750836e-1,
        .lo = -7.00813947454958516341266200877162567e-36,
    };
    return log2Large(x).mul(ln2).round();
}

extern fn logf128(x: f128) callconv(.c) f128;

/// The logarithm of the absolute value of the gamma function, and its sign.
pub fn logGamma(x: f128, sign: *c_int) f128 {
    sign.* = 1;
    if (math.isNan(x) or math.isInf(x)) return x * x;
    const a = @abs(x);
    if (a < 0x1p-120) {
        if (math.signbit(x)) sign.* = -1;
        if (x == 0) {
            math.raiseDivByZero();
            return math.inf(f128);
        }
        return -logf128(a);
    }
    if (x < 0 and @trunc(x) == x) {
        math.raiseDivByZero();
        return math.inf(f128);
    }
    if (isNegative(x)) sign.* = -1;

    if (a < large) {
        const quotient = small(x);
        const denominator = quotient.denominator;
        // Only the denominator can be negative.
        const numerator = quotient.numerator.mul(.{ .hi = math.copysign(@as(f128, 1), denominator.hi) });
        // Without the 1, small results are exact too. They are near 1 and 2, and near some negative numbers.
        const minus_1 = Pair.add(numerator.hi - denominator.hi, numerator.lo - denominator.lo).div(denominator);
        if (@abs(minus_1.hi) < 0.5) return log1p(minus_1.hi) + minus_1.lo / (1 + minus_1.hi);
        return logf128(numerator.div(denominator).round());
    }
    const result = logLarge(a);
    if (x < 0) return -(result + logf128(reflection(a).hi));
    if (math.isInf(result)) math.raiseOverflow();
    return result;
}

const log1p = @import("math_f128.zig").log1pl;
