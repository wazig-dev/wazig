int defined_in_c(int x) {
    return x;
}

long long defined_in_zig(long long x);

void call_zig(int call) {
    if (call) defined_in_zig(1);
}
