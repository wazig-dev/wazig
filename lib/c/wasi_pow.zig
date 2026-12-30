//! `pow` of musl for WASI, which comes from Arm's optimized routines.
//!
//! Copyright (c) 2018, Arm Limited.
//! SPDX-License-Identifier: MIT

const std = @import("std");
const math = std.math;

const log_n = 128;
const ln2_hi = 0x1.62e42fefa38p-1;
const ln2_lo = 0x1.ef35793c7673p-45;

/// Coefficients are scaled to match the scaling during evaluation.
const log_poly = [7]f64{
    -0x1p-1,
    0x1.555555555556p-2 * -2.0,
    -0x1.0000000000006p-2 * -2.0,
    0x1.999999959554ep-3 * 4.0,
    -0x1.555555529a47ap-3 * 4.0,
    0x1.2495b9b4845e9p-3 * -8.0,
    -0x1.0002b8b263fc3p-3 * -8.0,
};

const exp_n = 128;
const inv_ln2_n = 0x1.71547652b82fep0 * exp_n;
const neg_ln2_hi_n = -0x1.62e42fefap-8;
const neg_ln2_lo_n = -0x1.cf79abc9e3b3ap-47;
const exp_shift: f64 = 0x1.8p52;
const exp_poly = [4]f64{ 0x1.ffffffffffdbdp-2, 0x1.555555555543cp-3, 0x1.55555cf172b91p-5, 0x1.1111167a4d017p-7 };

const Log = struct { hi: f64, lo: f64 };

/// The logarithm with about 15 additional bits. `ix` is a number that is normalized with the sign bit as
/// part of the exponent.
inline fn log(ix: u64) Log {
    // x = 2^k * z. The range of z is split into `log_n` intervals, and c is near the center of one.
    const tmp = ix -% 0x3fe6955500000000;
    const entry = &log_table[@as(usize, @intCast((tmp >> (52 - 7)) % log_n))];
    const k: f64 = @floatFromInt(@as(i64, @bitCast(tmp)) >> 52);
    const iz = ix -% (tmp & 0xfff << 52);
    const z: f64 = @bitCast(iz);

    // log(x) = k * ln2 + log(c) + log1p(z / c - 1). r = z / c - 1 is split so that r_hi * r_hi is exact.
    const z_hi: f64 = @bitCast((iz +% (1 << 31)) & ~@as(u64, 0xffffffff));
    const z_lo = z - z_hi;
    const r_hi = z_hi * entry.inv_c - 1;
    const r_lo = z_lo * entry.inv_c;
    const r = r_hi + r_lo;

    const t1 = k * ln2_hi + entry.log_c;
    const t2 = t1 + r;
    const lo1 = k * ln2_lo + entry.log_c_tail;
    const lo2 = t1 - t2 + r;

    const a = &log_poly;
    const ar = a[0] * r;
    const ar2 = r * ar;
    const ar3 = r * ar2;
    const ar_hi = a[0] * r_hi;
    const ar_hi2 = r_hi * ar_hi;
    const hi = t2 + ar_hi2;
    const lo3 = r_lo * (ar + ar_hi);
    const lo4 = t2 - hi + ar_hi2;
    const p = ar3 * (a[1] + r * a[2] + ar2 * (a[3] + r * a[4] + ar2 * (a[5] + r * a[6])));
    const lo = lo1 + lo2 + lo3 + lo4 + p;
    const y = hi + lo;
    return .{ .hi = y, .lo = hi - y + lo };
}

/// scale * (1 + tmp) if it may overflow or underflow.
fn scaleExtreme(tmp: f64, scale_bits: u64, k: u64) f64 {
    if (k & 0x80000000 == 0) {
        const scale: f64 = @bitCast(scale_bits -% (1009 << 52));
        return 0x1p1009 * (scale + scale * tmp);
    }
    const bits = scale_bits +% (1022 << 52);
    const scale: f64 = @bitCast(bits);
    var y = scale + scale * tmp;
    if (@abs(y) < 1) {
        // Round to the precision of the subnormal result first, so that it isn't rounded twice.
        const one = math.copysign(@as(f64, 1), y);
        const lo = scale - y + scale * tmp;
        const hi = one + y;
        y = (hi + (one - hi + y + lo)) - one;
        if (y == 0) y = @bitCast(bits & 1 << 63);
    }
    return 0x1p-1022 * y;
}

/// exp(x + tail) with a sign.
fn exp(x: f64, tail: f64, negative: bool) f64 {
    const abs_x = @abs(x);
    if (!(abs_x >= 0x1p-54 and abs_x < 512)) {
        @branchHint(.unlikely);
        if (abs_x < 0x1p-54) return if (negative) -(1 + x) else 1 + x;
        if (abs_x >= 1024) return overflow(x > 0, negative);
    }

    // exp(x) = 2^(k / N) * exp(r)
    const shifted = inv_ln2_n * x + exp_shift;
    const k: u64 = @bitCast(shifted);
    const kd = shifted - exp_shift;
    const r = x + kd * neg_ln2_hi_n + kd * neg_ln2_lo_n + tail;
    const index: usize = @intCast(2 * (k % exp_n));
    const sign_bias: u64 = if (negative) 0x800 << 7 else 0;
    const scale_bits = exp_table[index + 1] +% ((k +% sign_bias) << (52 - 7));
    const r2 = r * r;
    const c = &exp_poly;
    const tmp = @as(f64, @bitCast(exp_table[index])) + r + r2 * (c[0] + r * c[1]) + r2 * r2 * (c[2] + r * c[3]);
    if (abs_x >= 512) return scaleExtreme(tmp, scale_bits, k);
    const scale: f64 = @bitCast(scale_bits);
    return scale + scale * tmp;
}

fn overflow(large: bool, negative: bool) f64 {
    const result: f64 = if (large) math.inf(f64) else 0;
    return if (negative) -result else result;
}

const Parity = enum { fraction, odd, even };

fn parity(y: f64) Parity {
    if (@abs(y) >= 0x1p53) return .even;
    if (y != @trunc(y)) return .fraction;
    return if (@as(i64, @intFromFloat(y)) & 1 != 0) .odd else .even;
}

pub fn pow(x: f64, y: f64) callconv(.c) f64 {
    const ix: u64 = @bitCast(x);
    const iy: u64 = @bitCast(y);
    // Is x negative, subnormal, infinite or NaN, or |y| outside of [0x1p-65, 0x1p63)?
    if ((ix >> 52) -% 1 >= 0x7fe or ((iy >> 52) & 0x7ff) -% (0x3ff - 65) >= 63 + 65) {
        @branchHint(.unlikely);
        return special(x, y);
    }
    return finite(ix, y, false);
}

fn special(x: f64, y: f64) f64 {
    if (y == 0 or x == 1) return 1;
    if (math.isNan(x) or math.isNan(y)) return math.nan(f64);
    if (math.isInf(y)) {
        if (@abs(x) == 1) return 1;
        return if ((@abs(x) < 1) == (y > 0)) 0 else math.inf(f64);
    }
    if (x == 0 or math.isInf(x)) {
        const result: f64 = if ((x == 0) == (y > 0)) 0 else math.inf(f64);
        return if (math.signbit(x) and parity(y) == .odd) -result else result;
    }
    const negative = if (x < 0) switch (parity(y)) {
        .fraction => return math.nan(f64),
        .odd => true,
        .even => false,
    } else false;
    const a = @abs(x);
    if (a == 1) return if (negative) -1 else 1;
    if (@abs(y) < 0x1p-65) return 1;
    if (@abs(y) >= 0x1p63) return overflow((a > 1) == (y > 0), negative);

    var ix: u64 = @bitCast(a);
    if (ix < 1 << 52) ix = @as(u64, @bitCast(a * 0x1p52)) -% (52 << 52);
    return finite(ix, y, negative);
}

/// The product of the logarithm and `y` needs a `y` with an absolute value in [0x1p-65, 0x1p63).
fn finite(ix: u64, y: f64, negative: bool) f64 {
    const l = log(ix);
    const y_hi: f64 = @bitCast(@as(u64, @bitCast(y)) & ~@as(u64, 0x7ffffff));
    const y_lo = y - y_hi;
    const l_hi: f64 = @bitCast(@as(u64, @bitCast(l.hi)) & ~@as(u64, 0x7ffffff));
    const l_lo = l.hi - l_hi + l.lo;
    return exp(y_hi * l_hi, y_lo * l_hi + y * l_lo, negative);
}

/// c, log(c) rounded so that k * ln2_hi + log_c is exact, and the rest of log(c).
const log_table = [log_n]struct { inv_c: f64, log_c: f64, log_c_tail: f64 }{
    .{ .inv_c = 0x1.6ap+0, .log_c = -0x1.62c82f2b9c8p-2, .log_c_tail = 0x1.ab4242837568p-48 },
    .{ .inv_c = 0x1.68p+0, .log_c = -0x1.5d1bdbf5808p-2, .log_c_tail = -0x1.ca508d8e0f72p-46 },
    .{ .inv_c = 0x1.66p+0, .log_c = -0x1.57677174558p-2, .log_c_tail = -0x1.362a4d5b6506dp-45 },
    .{ .inv_c = 0x1.64p+0, .log_c = -0x1.51aad872df8p-2, .log_c_tail = -0x1.684e49eb067d5p-49 },
    .{ .inv_c = 0x1.62p+0, .log_c = -0x1.4be5f957778p-2, .log_c_tail = -0x1.41b6993293eep-47 },
    .{ .inv_c = 0x1.6p+0, .log_c = -0x1.4618bc21c6p-2, .log_c_tail = 0x1.3d82f484c84ccp-46 },
    .{ .inv_c = 0x1.5ep+0, .log_c = -0x1.404308686a8p-2, .log_c_tail = 0x1.c42f3ed820b3ap-50 },
    .{ .inv_c = 0x1.5cp+0, .log_c = -0x1.3a64c556948p-2, .log_c_tail = 0x1.0b1c68651946p-45 },
    .{ .inv_c = 0x1.5ap+0, .log_c = -0x1.347dd9a988p-2, .log_c_tail = 0x1.5594dd4c58092p-45 },
    .{ .inv_c = 0x1.58p+0, .log_c = -0x1.2e8e2bae12p-2, .log_c_tail = 0x1.67b1e99b72bd8p-45 },
    .{ .inv_c = 0x1.56p+0, .log_c = -0x1.2895a13de88p-2, .log_c_tail = 0x1.5ca14b6cfb03fp-46 },
    .{ .inv_c = 0x1.56p+0, .log_c = -0x1.2895a13de88p-2, .log_c_tail = 0x1.5ca14b6cfb03fp-46 },
    .{ .inv_c = 0x1.54p+0, .log_c = -0x1.22941fbcf78p-2, .log_c_tail = -0x1.65a242853da76p-46 },
    .{ .inv_c = 0x1.52p+0, .log_c = -0x1.1c898c16998p-2, .log_c_tail = -0x1.fafbc68e75404p-46 },
    .{ .inv_c = 0x1.5p+0, .log_c = -0x1.1675cababa8p-2, .log_c_tail = 0x1.f1fc63382a8fp-46 },
    .{ .inv_c = 0x1.4ep+0, .log_c = -0x1.1058bf9ae48p-2, .log_c_tail = -0x1.6a8c4fd055a66p-45 },
    .{ .inv_c = 0x1.4cp+0, .log_c = -0x1.0a324e2739p-2, .log_c_tail = -0x1.c6bee7ef4030ep-47 },
    .{ .inv_c = 0x1.4ap+0, .log_c = -0x1.0402594b4dp-2, .log_c_tail = -0x1.036b89ef42d7fp-48 },
    .{ .inv_c = 0x1.4ap+0, .log_c = -0x1.0402594b4dp-2, .log_c_tail = -0x1.036b89ef42d7fp-48 },
    .{ .inv_c = 0x1.48p+0, .log_c = -0x1.fb9186d5e4p-3, .log_c_tail = 0x1.d572aab993c87p-47 },
    .{ .inv_c = 0x1.46p+0, .log_c = -0x1.ef0adcbdc6p-3, .log_c_tail = 0x1.b26b79c86af24p-45 },
    .{ .inv_c = 0x1.44p+0, .log_c = -0x1.e27076e2afp-3, .log_c_tail = -0x1.72f4f543fff1p-46 },
    .{ .inv_c = 0x1.42p+0, .log_c = -0x1.d5c216b4fcp-3, .log_c_tail = 0x1.1ba91bbca681bp-45 },
    .{ .inv_c = 0x1.4p+0, .log_c = -0x1.c8ff7c79aap-3, .log_c_tail = 0x1.7794f689f8434p-45 },
    .{ .inv_c = 0x1.4p+0, .log_c = -0x1.c8ff7c79aap-3, .log_c_tail = 0x1.7794f689f8434p-45 },
    .{ .inv_c = 0x1.3ep+0, .log_c = -0x1.bc286742d9p-3, .log_c_tail = 0x1.94eb0318bb78fp-46 },
    .{ .inv_c = 0x1.3cp+0, .log_c = -0x1.af3c94e80cp-3, .log_c_tail = 0x1.a4e633fcd9066p-52 },
    .{ .inv_c = 0x1.3ap+0, .log_c = -0x1.a23bc1fe2bp-3, .log_c_tail = -0x1.58c64dc46c1eap-45 },
    .{ .inv_c = 0x1.3ap+0, .log_c = -0x1.a23bc1fe2bp-3, .log_c_tail = -0x1.58c64dc46c1eap-45 },
    .{ .inv_c = 0x1.38p+0, .log_c = -0x1.9525a9cf45p-3, .log_c_tail = -0x1.ad1d904c1d4e3p-45 },
    .{ .inv_c = 0x1.36p+0, .log_c = -0x1.87fa06520dp-3, .log_c_tail = 0x1.bbdbf7fdbfa09p-45 },
    .{ .inv_c = 0x1.34p+0, .log_c = -0x1.7ab890210ep-3, .log_c_tail = 0x1.bdb9072534a58p-45 },
    .{ .inv_c = 0x1.34p+0, .log_c = -0x1.7ab890210ep-3, .log_c_tail = 0x1.bdb9072534a58p-45 },
    .{ .inv_c = 0x1.32p+0, .log_c = -0x1.6d60fe719dp-3, .log_c_tail = -0x1.0e46aa3b2e266p-46 },
    .{ .inv_c = 0x1.3p+0, .log_c = -0x1.5ff3070a79p-3, .log_c_tail = -0x1.e9e439f105039p-46 },
    .{ .inv_c = 0x1.3p+0, .log_c = -0x1.5ff3070a79p-3, .log_c_tail = -0x1.e9e439f105039p-46 },
    .{ .inv_c = 0x1.2ep+0, .log_c = -0x1.526e5e3a1bp-3, .log_c_tail = -0x1.0de8b90075b8fp-45 },
    .{ .inv_c = 0x1.2cp+0, .log_c = -0x1.44d2b6ccb8p-3, .log_c_tail = 0x1.70cc16135783cp-46 },
    .{ .inv_c = 0x1.2cp+0, .log_c = -0x1.44d2b6ccb8p-3, .log_c_tail = 0x1.70cc16135783cp-46 },
    .{ .inv_c = 0x1.2ap+0, .log_c = -0x1.371fc201e9p-3, .log_c_tail = 0x1.178864d27543ap-48 },
    .{ .inv_c = 0x1.28p+0, .log_c = -0x1.29552f81ffp-3, .log_c_tail = -0x1.48d301771c408p-45 },
    .{ .inv_c = 0x1.26p+0, .log_c = -0x1.1b72ad52f6p-3, .log_c_tail = -0x1.e80a41811a396p-45 },
    .{ .inv_c = 0x1.26p+0, .log_c = -0x1.1b72ad52f6p-3, .log_c_tail = -0x1.e80a41811a396p-45 },
    .{ .inv_c = 0x1.24p+0, .log_c = -0x1.0d77e7cd09p-3, .log_c_tail = 0x1.a699688e85bf4p-47 },
    .{ .inv_c = 0x1.24p+0, .log_c = -0x1.0d77e7cd09p-3, .log_c_tail = 0x1.a699688e85bf4p-47 },
    .{ .inv_c = 0x1.22p+0, .log_c = -0x1.fec9131dbep-4, .log_c_tail = -0x1.575545ca333f2p-45 },
    .{ .inv_c = 0x1.2p+0, .log_c = -0x1.e27076e2bp-4, .log_c_tail = 0x1.a342c2af0003cp-45 },
    .{ .inv_c = 0x1.2p+0, .log_c = -0x1.e27076e2bp-4, .log_c_tail = 0x1.a342c2af0003cp-45 },
    .{ .inv_c = 0x1.1ep+0, .log_c = -0x1.c5e548f5bcp-4, .log_c_tail = -0x1.d0c57585fbe06p-46 },
    .{ .inv_c = 0x1.1cp+0, .log_c = -0x1.a926d3a4aep-4, .log_c_tail = 0x1.53935e85baac8p-45 },
    .{ .inv_c = 0x1.1cp+0, .log_c = -0x1.a926d3a4aep-4, .log_c_tail = 0x1.53935e85baac8p-45 },
    .{ .inv_c = 0x1.1ap+0, .log_c = -0x1.8c345d631ap-4, .log_c_tail = 0x1.37c294d2f5668p-46 },
    .{ .inv_c = 0x1.1ap+0, .log_c = -0x1.8c345d631ap-4, .log_c_tail = 0x1.37c294d2f5668p-46 },
    .{ .inv_c = 0x1.18p+0, .log_c = -0x1.6f0d28ae56p-4, .log_c_tail = -0x1.69737c93373dap-45 },
    .{ .inv_c = 0x1.16p+0, .log_c = -0x1.51b073f062p-4, .log_c_tail = 0x1.f025b61c65e57p-46 },
    .{ .inv_c = 0x1.16p+0, .log_c = -0x1.51b073f062p-4, .log_c_tail = 0x1.f025b61c65e57p-46 },
    .{ .inv_c = 0x1.14p+0, .log_c = -0x1.341d7961bep-4, .log_c_tail = 0x1.c5edaccf913dfp-45 },
    .{ .inv_c = 0x1.14p+0, .log_c = -0x1.341d7961bep-4, .log_c_tail = 0x1.c5edaccf913dfp-45 },
    .{ .inv_c = 0x1.12p+0, .log_c = -0x1.16536eea38p-4, .log_c_tail = 0x1.47c5e768fa309p-46 },
    .{ .inv_c = 0x1.1p+0, .log_c = -0x1.f0a30c0118p-5, .log_c_tail = 0x1.d599e83368e91p-45 },
    .{ .inv_c = 0x1.1p+0, .log_c = -0x1.f0a30c0118p-5, .log_c_tail = 0x1.d599e83368e91p-45 },
    .{ .inv_c = 0x1.0ep+0, .log_c = -0x1.b42dd71198p-5, .log_c_tail = 0x1.c827ae5d6704cp-46 },
    .{ .inv_c = 0x1.0ep+0, .log_c = -0x1.b42dd71198p-5, .log_c_tail = 0x1.c827ae5d6704cp-46 },
    .{ .inv_c = 0x1.0cp+0, .log_c = -0x1.77458f632cp-5, .log_c_tail = -0x1.cfc4634f2a1eep-45 },
    .{ .inv_c = 0x1.0cp+0, .log_c = -0x1.77458f632cp-5, .log_c_tail = -0x1.cfc4634f2a1eep-45 },
    .{ .inv_c = 0x1.0ap+0, .log_c = -0x1.39e87b9fecp-5, .log_c_tail = 0x1.502b7f526feaap-48 },
    .{ .inv_c = 0x1.0ap+0, .log_c = -0x1.39e87b9fecp-5, .log_c_tail = 0x1.502b7f526feaap-48 },
    .{ .inv_c = 0x1.08p+0, .log_c = -0x1.f829b0e78p-6, .log_c_tail = -0x1.980267c7e09e4p-45 },
    .{ .inv_c = 0x1.08p+0, .log_c = -0x1.f829b0e78p-6, .log_c_tail = -0x1.980267c7e09e4p-45 },
    .{ .inv_c = 0x1.06p+0, .log_c = -0x1.7b91b07d58p-6, .log_c_tail = -0x1.88d5493faa639p-45 },
    .{ .inv_c = 0x1.04p+0, .log_c = -0x1.fc0a8b0fcp-7, .log_c_tail = -0x1.f1e7cf6d3a69cp-50 },
    .{ .inv_c = 0x1.04p+0, .log_c = -0x1.fc0a8b0fcp-7, .log_c_tail = -0x1.f1e7cf6d3a69cp-50 },
    .{ .inv_c = 0x1.02p+0, .log_c = -0x1.fe02a6b1p-8, .log_c_tail = -0x1.9e23f0dda40e4p-46 },
    .{ .inv_c = 0x1.02p+0, .log_c = -0x1.fe02a6b1p-8, .log_c_tail = -0x1.9e23f0dda40e4p-46 },
    .{ .inv_c = 0x1p+0, .log_c = 0x0p+0, .log_c_tail = 0x0p+0 },
    .{ .inv_c = 0x1p+0, .log_c = 0x0p+0, .log_c_tail = 0x0p+0 },
    .{ .inv_c = 0x1.fcp-1, .log_c = 0x1.010157589p-7, .log_c_tail = -0x1.0c76b999d2be8p-46 },
    .{ .inv_c = 0x1.f8p-1, .log_c = 0x1.0205658938p-6, .log_c_tail = -0x1.3dc5b06e2f7d2p-45 },
    .{ .inv_c = 0x1.f4p-1, .log_c = 0x1.8492528c9p-6, .log_c_tail = -0x1.aa0ba325a0c34p-45 },
    .{ .inv_c = 0x1.fp-1, .log_c = 0x1.0415d89e74p-5, .log_c_tail = 0x1.111c05cf1d753p-47 },
    .{ .inv_c = 0x1.ecp-1, .log_c = 0x1.466aed42ep-5, .log_c_tail = -0x1.c167375bdfd28p-45 },
    .{ .inv_c = 0x1.e8p-1, .log_c = 0x1.894aa149fcp-5, .log_c_tail = -0x1.97995d05a267dp-46 },
    .{ .inv_c = 0x1.e4p-1, .log_c = 0x1.ccb73cdddcp-5, .log_c_tail = -0x1.a68f247d82807p-46 },
    .{ .inv_c = 0x1.e2p-1, .log_c = 0x1.eea31c006cp-5, .log_c_tail = -0x1.e113e4fc93b7bp-47 },
    .{ .inv_c = 0x1.dep-1, .log_c = 0x1.1973bd1466p-4, .log_c_tail = -0x1.5325d560d9e9bp-45 },
    .{ .inv_c = 0x1.dap-1, .log_c = 0x1.3bdf5a7d1ep-4, .log_c_tail = 0x1.cc85ea5db4ed7p-45 },
    .{ .inv_c = 0x1.d6p-1, .log_c = 0x1.5e95a4d97ap-4, .log_c_tail = -0x1.c69063c5d1d1ep-45 },
    .{ .inv_c = 0x1.d4p-1, .log_c = 0x1.700d30aeacp-4, .log_c_tail = 0x1.c1e8da99ded32p-49 },
    .{ .inv_c = 0x1.dp-1, .log_c = 0x1.9335e5d594p-4, .log_c_tail = 0x1.3115c3abd47dap-45 },
    .{ .inv_c = 0x1.ccp-1, .log_c = 0x1.b6ac88dad6p-4, .log_c_tail = -0x1.390802bf768e5p-46 },
    .{ .inv_c = 0x1.cap-1, .log_c = 0x1.c885801bc4p-4, .log_c_tail = 0x1.646d1c65aacd3p-45 },
    .{ .inv_c = 0x1.c6p-1, .log_c = 0x1.ec739830a2p-4, .log_c_tail = -0x1.dc068afe645ep-45 },
    .{ .inv_c = 0x1.c4p-1, .log_c = 0x1.fe89139dbep-4, .log_c_tail = -0x1.534d64fa10afdp-45 },
    .{ .inv_c = 0x1.cp-1, .log_c = 0x1.1178e8227ep-3, .log_c_tail = 0x1.1ef78ce2d07f2p-45 },
    .{ .inv_c = 0x1.bep-1, .log_c = 0x1.1aa2b7e23fp-3, .log_c_tail = 0x1.ca78e44389934p-45 },
    .{ .inv_c = 0x1.bap-1, .log_c = 0x1.2d1610c868p-3, .log_c_tail = 0x1.39d6ccb81b4a1p-47 },
    .{ .inv_c = 0x1.b8p-1, .log_c = 0x1.365fcb0159p-3, .log_c_tail = 0x1.62fa8234b7289p-51 },
    .{ .inv_c = 0x1.b4p-1, .log_c = 0x1.4913d8333bp-3, .log_c_tail = 0x1.5837954fdb678p-45 },
    .{ .inv_c = 0x1.b2p-1, .log_c = 0x1.527e5e4a1bp-3, .log_c_tail = 0x1.633e8e5697dc7p-45 },
    .{ .inv_c = 0x1.aep-1, .log_c = 0x1.6574ebe8c1p-3, .log_c_tail = 0x1.9cf8b2c3c2e78p-46 },
    .{ .inv_c = 0x1.acp-1, .log_c = 0x1.6f0128b757p-3, .log_c_tail = -0x1.5118de59c21e1p-45 },
    .{ .inv_c = 0x1.aap-1, .log_c = 0x1.7898d85445p-3, .log_c_tail = -0x1.c661070914305p-46 },
    .{ .inv_c = 0x1.a6p-1, .log_c = 0x1.8beafeb39p-3, .log_c_tail = -0x1.73d54aae92cd1p-47 },
    .{ .inv_c = 0x1.a4p-1, .log_c = 0x1.95a5adcf7p-3, .log_c_tail = 0x1.7f22858a0ff6fp-47 },
    .{ .inv_c = 0x1.ap-1, .log_c = 0x1.a93ed3c8aep-3, .log_c_tail = -0x1.8724350562169p-45 },
    .{ .inv_c = 0x1.9ep-1, .log_c = 0x1.b31d8575bdp-3, .log_c_tail = -0x1.c358d4eace1aap-47 },
    .{ .inv_c = 0x1.9cp-1, .log_c = 0x1.bd087383bep-3, .log_c_tail = -0x1.d4bc4595412b6p-45 },
    .{ .inv_c = 0x1.9ap-1, .log_c = 0x1.c6ffbc6f01p-3, .log_c_tail = -0x1.1ec72c5962bd2p-48 },
    .{ .inv_c = 0x1.96p-1, .log_c = 0x1.db13db0d49p-3, .log_c_tail = -0x1.aff2af715b035p-45 },
    .{ .inv_c = 0x1.94p-1, .log_c = 0x1.e530effe71p-3, .log_c_tail = 0x1.212276041f43p-51 },
    .{ .inv_c = 0x1.92p-1, .log_c = 0x1.ef5ade4ddp-3, .log_c_tail = -0x1.a211565bb8e11p-51 },
    .{ .inv_c = 0x1.9p-1, .log_c = 0x1.f991c6cb3bp-3, .log_c_tail = 0x1.bcbecca0cdf3p-46 },
    .{ .inv_c = 0x1.8cp-1, .log_c = 0x1.07138604d58p-2, .log_c_tail = 0x1.89cdb16ed4e91p-48 },
    .{ .inv_c = 0x1.8ap-1, .log_c = 0x1.0c42d67616p-2, .log_c_tail = 0x1.7188b163ceae9p-45 },
    .{ .inv_c = 0x1.88p-1, .log_c = 0x1.1178e8227e8p-2, .log_c_tail = -0x1.c210e63a5f01cp-45 },
    .{ .inv_c = 0x1.86p-1, .log_c = 0x1.16b5ccbacf8p-2, .log_c_tail = 0x1.b9acdf7a51681p-45 },
    .{ .inv_c = 0x1.84p-1, .log_c = 0x1.1bf99635a68p-2, .log_c_tail = 0x1.ca6ed5147bdb7p-45 },
    .{ .inv_c = 0x1.82p-1, .log_c = 0x1.214456d0eb8p-2, .log_c_tail = 0x1.a87deba46baeap-47 },
    .{ .inv_c = 0x1.7ep-1, .log_c = 0x1.2bef07cdc9p-2, .log_c_tail = 0x1.a9cfa4a5004f4p-45 },
    .{ .inv_c = 0x1.7cp-1, .log_c = 0x1.314f1e1d36p-2, .log_c_tail = -0x1.8e27ad3213cb8p-45 },
    .{ .inv_c = 0x1.7ap-1, .log_c = 0x1.36b6776be1p-2, .log_c_tail = 0x1.16ecdb0f177c8p-46 },
    .{ .inv_c = 0x1.78p-1, .log_c = 0x1.3c25277333p-2, .log_c_tail = 0x1.83b54b606bd5cp-46 },
    .{ .inv_c = 0x1.76p-1, .log_c = 0x1.419b423d5e8p-2, .log_c_tail = 0x1.8e436ec90e09dp-47 },
    .{ .inv_c = 0x1.74p-1, .log_c = 0x1.4718dc271c8p-2, .log_c_tail = -0x1.f27ce0967d675p-45 },
    .{ .inv_c = 0x1.72p-1, .log_c = 0x1.4c9e09e173p-2, .log_c_tail = -0x1.e20891b0ad8a4p-45 },
    .{ .inv_c = 0x1.7p-1, .log_c = 0x1.522ae0738ap-2, .log_c_tail = 0x1.ebe708164c759p-45 },
    .{ .inv_c = 0x1.6ep-1, .log_c = 0x1.57bf753c8dp-2, .log_c_tail = 0x1.fadedee5d40efp-46 },
    .{ .inv_c = 0x1.6cp-1, .log_c = 0x1.5d5bddf596p-2, .log_c_tail = -0x1.a0b2a08a465dcp-47 },
};

/// 2^(k / N) is about H * (1 + T) with T and H from here, as bits. k << 45 is subtracted from H.
const exp_table = [2 * exp_n]u64{
    0x0,                0x3ff0000000000000, 0x3c9b3b4f1a88bf6e, 0x3feff63da9fb3335,
    0xbc7160139cd8dc5d, 0x3fefec9a3e778061, 0xbc905e7a108766d1, 0x3fefe315e86e7f85,
    0x3c8cd2523567f613, 0x3fefd9b0d3158574, 0xbc8bce8023f98efa, 0x3fefd06b29ddf6de,
    0x3c60f74e61e6c861, 0x3fefc74518759bc8, 0x3c90a3e45b33d399, 0x3fefbe3ecac6f383,
    0x3c979aa65d837b6d, 0x3fefb5586cf9890f, 0x3c8eb51a92fdeffc, 0x3fefac922b7247f7,
    0x3c3ebe3d702f9cd1, 0x3fefa3ec32d3d1a2, 0xbc6a033489906e0b, 0x3fef9b66affed31b,
    0xbc9556522a2fbd0e, 0x3fef9301d0125b51, 0xbc5080ef8c4eea55, 0x3fef8abdc06c31cc,
    0xbc91c923b9d5f416, 0x3fef829aaea92de0, 0x3c80d3e3e95c55af, 0x3fef7a98c8a58e51,
    0xbc801b15eaa59348, 0x3fef72b83c7d517b, 0xbc8f1ff055de323d, 0x3fef6af9388c8dea,
    0x3c8b898c3f1353bf, 0x3fef635beb6fcb75, 0xbc96d99c7611eb26, 0x3fef5be084045cd4,
    0x3c9aecf73e3a2f60, 0x3fef54873168b9aa, 0xbc8fe782cb86389d, 0x3fef4d5022fcd91d,
    0x3c8a6f4144a6c38d, 0x3fef463b88628cd6, 0x3c807a05b0e4047d, 0x3fef3f49917ddc96,
    0x3c968efde3a8a894, 0x3fef387a6e756238, 0x3c875e18f274487d, 0x3fef31ce4fb2a63f,
    0x3c80472b981fe7f2, 0x3fef2b4565e27cdd, 0xbc96b87b3f71085e, 0x3fef24dfe1f56381,
    0x3c82f7e16d09ab31, 0x3fef1e9df51fdee1, 0xbc3d219b1a6fbffa, 0x3fef187fd0dad990,
    0x3c8b3782720c0ab4, 0x3fef1285a6e4030b, 0x3c6e149289cecb8f, 0x3fef0cafa93e2f56,
    0x3c834d754db0abb6, 0x3fef06fe0a31b715, 0x3c864201e2ac744c, 0x3fef0170fc4cd831,
    0x3c8fdd395dd3f84a, 0x3feefc08b26416ff, 0xbc86a3803b8e5b04, 0x3feef6c55f929ff1,
    0xbc924aedcc4b5068, 0x3feef1a7373aa9cb, 0xbc9907f81b512d8e, 0x3feeecae6d05d866,
    0xbc71d1e83e9436d2, 0x3feee7db34e59ff7, 0xbc991919b3ce1b15, 0x3feee32dc313a8e5,
    0x3c859f48a72a4c6d, 0x3feedea64c123422, 0xbc9312607a28698a, 0x3feeda4504ac801c,
    0xbc58a78f4817895b, 0x3feed60a21f72e2a, 0xbc7c2c9b67499a1b, 0x3feed1f5d950a897,
    0x3c4363ed60c2ac11, 0x3feece086061892d, 0x3c9666093b0664ef, 0x3feeca41ed1d0057,
    0x3c6ecce1daa10379, 0x3feec6a2b5c13cd0, 0x3c93ff8e3f0f1230, 0x3feec32af0d7d3de,
    0x3c7690cebb7aafb0, 0x3feebfdad5362a27, 0x3c931dbdeb54e077, 0x3feebcb299fddd0d,
    0xbc8f94340071a38e, 0x3feeb9b2769d2ca7, 0xbc87deccdc93a349, 0x3feeb6daa2cf6642,
    0xbc78dec6bd0f385f, 0x3feeb42b569d4f82, 0xbc861246ec7b5cf6, 0x3feeb1a4ca5d920f,
    0x3c93350518fdd78e, 0x3feeaf4736b527da, 0x3c7b98b72f8a9b05, 0x3feead12d497c7fd,
    0x3c9063e1e21c5409, 0x3feeab07dd485429, 0x3c34c7855019c6ea, 0x3feea9268a5946b7,
    0x3c9432e62b64c035, 0x3feea76f15ad2148, 0xbc8ce44a6199769f, 0x3feea5e1b976dc09,
    0xbc8c33c53bef4da8, 0x3feea47eb03a5585, 0xbc845378892be9ae, 0x3feea34634ccc320,
    0xbc93cedd78565858, 0x3feea23882552225, 0x3c5710aa807e1964, 0x3feea155d44ca973,
    0xbc93b3efbf5e2228, 0x3feea09e667f3bcd, 0xbc6a12ad8734b982, 0x3feea012750bdabf,
    0xbc6367efb86da9ee, 0x3fee9fb23c651a2f, 0xbc80dc3d54e08851, 0x3fee9f7df9519484,
    0xbc781f647e5a3ecf, 0x3fee9f75e8ec5f74, 0xbc86ee4ac08b7db0, 0x3fee9f9a48a58174,
    0xbc8619321e55e68a, 0x3fee9feb564267c9, 0x3c909ccb5e09d4d3, 0x3feea0694fde5d3f,
    0xbc7b32dcb94da51d, 0x3feea11473eb0187, 0x3c94ecfd5467c06b, 0x3feea1ed0130c132,
    0x3c65ebe1abd66c55, 0x3feea2f336cf4e62, 0xbc88a1c52fb3cf42, 0x3feea427543e1a12,
    0xbc9369b6f13b3734, 0x3feea589994cce13, 0xbc805e843a19ff1e, 0x3feea71a4623c7ad,
    0xbc94d450d872576e, 0x3feea8d99b4492ed, 0x3c90ad675b0e8a00, 0x3feeaac7d98a6699,
    0x3c8db72fc1f0eab4, 0x3feeace5422aa0db, 0xbc65b6609cc5e7ff, 0x3feeaf3216b5448c,
    0x3c7bf68359f35f44, 0x3feeb1ae99157736, 0xbc93091fa71e3d83, 0x3feeb45b0b91ffc6,
    0xbc5da9b88b6c1e29, 0x3feeb737b0cdc5e5, 0xbc6c23f97c90b959, 0x3feeba44cbc8520f,
    0xbc92434322f4f9aa, 0x3feebd829fde4e50, 0xbc85ca6cd7668e4b, 0x3feec0f170ca07ba,
    0x3c71affc2b91ce27, 0x3feec49182a3f090, 0x3c6dd235e10a73bb, 0x3feec86319e32323,
    0xbc87c50422622263, 0x3feecc667b5de565, 0x3c8b1c86e3e231d5, 0x3feed09bec4a2d33,
    0xbc91bbd1d3bcbb15, 0x3feed503b23e255d, 0x3c90cc319cee31d2, 0x3feed99e1330b358,
    0x3c8469846e735ab3, 0x3feede6b5579fdbf, 0xbc82dfcd978e9db4, 0x3feee36bbfd3f37a,
    0x3c8c1a7792cb3387, 0x3feee89f995ad3ad, 0xbc907b8f4ad1d9fa, 0x3feeee07298db666,
    0xbc55c3d956dcaeba, 0x3feef3a2b84f15fb, 0xbc90a40e3da6f640, 0x3feef9728de5593a,
    0xbc68d6f438ad9334, 0x3feeff76f2fb5e47, 0xbc91eee26b588a35, 0x3fef05b030a1064a,
    0x3c74ffd70a5fddcd, 0x3fef0c1e904bc1d2, 0xbc91bdfbfa9298ac, 0x3fef12c25bd71e09,
    0x3c736eae30af0cb3, 0x3fef199bdd85529c, 0x3c8ee3325c9ffd94, 0x3fef20ab5fffd07a,
    0x3c84e08fd10959ac, 0x3fef27f12e57d14b, 0x3c63cdaf384e1a67, 0x3fef2f6d9406e7b5,
    0x3c676b2c6c921968, 0x3fef3720dcef9069, 0xbc808a1883ccb5d2, 0x3fef3f0b555dc3fa,
    0xbc8fad5d3ffffa6f, 0x3fef472d4a07897c, 0xbc900dae3875a949, 0x3fef4f87080d89f2,
    0x3c74a385a63d07a7, 0x3fef5818dcfba487, 0xbc82919e2040220f, 0x3fef60e316c98398,
    0x3c8e5a50d5c192ac, 0x3fef69e603db3285, 0x3c843a59ac016b4b, 0x3fef7321f301b460,
    0xbc82d52107b43e1f, 0x3fef7c97337b9b5f, 0xbc892ab93b470dc9, 0x3fef864614f5a129,
    0x3c74b604603a88d3, 0x3fef902ee78b3ff6, 0x3c83c5ec519d7271, 0x3fef9a51fbc74c83,
    0xbc8ff7128fd391f0, 0x3fefa4afa2a490da, 0xbc8dae98e223747d, 0x3fefaf482d8e67f1,
    0x3c8ec3bc41aa2008, 0x3fefba1bee615a27, 0x3c842b94c3a9eb32, 0x3fefc52b376bba97,
    0x3c8a64a931d185ee, 0x3fefd0765b6e4540, 0xbc8e37bae43be3ed, 0x3fefdbfdad9cbe14,
    0x3c77893b4d91cd9d, 0x3fefe7c1819e90d8, 0x3c5305c14160cc89, 0x3feff3c22b8f71f1,
};
