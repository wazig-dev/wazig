export fn from_zig(n: i32) i32 {
    return multiply(n) +% 1;
}

noinline fn multiply(n: i32) i32 {
    return n *% 11;
}
