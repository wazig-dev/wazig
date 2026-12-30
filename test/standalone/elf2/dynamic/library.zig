// Without libc, no symbol has a version.
export fn five() c_int {
    return 5;
}
