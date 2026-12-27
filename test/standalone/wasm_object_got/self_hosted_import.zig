extern fn host_a() i32;

export fn use_host() i32 {
    return host_a();
}
