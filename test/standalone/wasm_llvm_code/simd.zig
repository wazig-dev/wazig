export fn shift_all(v: *@Vector(16, u8), amount: u8) void {
    v.* >>= @splat(@truncate(amount));
}

export fn mask(a: *const @Vector(32, u8), b: *const @Vector(32, u8)) u32 {
    return @bitCast(a.* == b.*);
}

export fn less(a: *const @Vector(8, f16), b: *const @Vector(8, f16)) u8 {
    return @bitCast(a.* < b.*);
}
