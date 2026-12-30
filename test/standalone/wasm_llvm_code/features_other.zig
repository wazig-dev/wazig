const V = @Vector(4, u32);

pub noinline fn add(a: V, b: V) V {
    return a +% b;
}

pub noinline fn callAdd(f: *const fn (V, V) callconv(.c) V) V {
    return f(.{ 10, 20, 30, 40 }, .{ 1, 2, 3, 4 });
}

pub noinline fn isThree(a: V) @Vector(4, bool) {
    return a == @as(V, @splat(3));
}

// These two return several values if the CPU has the feature `multivalue`.

pub noinline fn unlessZero(x: u32) ?u32 {
    return if (x == 0) null else x;
}

pub noinline fn rest(s: []const u8) []const u8 {
    return s[1..];
}
