export var d_missing: c_int = 7;

export fn g_missing() callconv(.c) c_int {
    return 77;
}

extern fn weak_values() callconv(.c) c_int;

pub fn main() u8 {
    return if (weak_values() == 84) 0 else 1;
}
