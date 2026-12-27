extern fn g_missing() callconv(.c) c_int;

export fn use_missing() c_int {
    return g_missing();
}
