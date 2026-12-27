extern fn g_missing() callconv(.c) c_int;
extern var d_missing: c_int;

export fn use_missing() c_int {
    return g_missing();
}

export fn use_data_missing() c_int {
    return d_missing;
}
