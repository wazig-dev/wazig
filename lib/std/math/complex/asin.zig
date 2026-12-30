const std = @import("../../std.zig");
const testing = std.testing;
const math = std.math;
const cmath = math.complex;
const Complex = cmath.Complex;

// Returns the arc-sine of z.
pub fn asin(z: anytype) Complex(@TypeOf(z.re, z.im)) {
    const T = @TypeOf(z.re, z.im);
    const x = z.re;
    const y = z.im;

    // Without an overflow or underflow of `-2 * x` if possible.
    const Wide = if (@typeInfo(T).float.bits < 64) f64 else T;
    const p_im: T = @floatCast(@as(Wide, -2) * x * y);
    const p = Complex(T).init(1.0 - (x - y) * (x + y), p_im);
    const q = Complex(T).init(-y, x);
    const r = cmath.log(q.add(cmath.sqrt(p)));

    return Complex(T).init(r.im, -r.re);
}

test asin {
    const epsilon = math.floatEps(f32);
    const a = Complex(f32).init(5, 3);
    const c = asin(a);

    try testing.expectApproxEqAbs(1.0238227, c.re, epsilon);
    try testing.expectApproxEqAbs(2.4529128, c.im, epsilon);

    const large = asin(Complex(f32).init(math.floatMax(f32), 0));
    try testing.expect(!math.isNan(large.re) and !math.isNan(large.im));
}
