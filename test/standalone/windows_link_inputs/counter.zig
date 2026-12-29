extern fn count() i32;

export fn next() i32 {
    return count();
}
