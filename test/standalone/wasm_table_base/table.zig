fn add1(x: i32) callconv(.c) i32 {
    return x + 1;
}

fn add2(x: i32) callconv(.c) i32 {
    return x + 2;
}

export fn check(which: i32) i32 {
    const function: *const fn (i32) callconv(.c) i32 = if (which == 0) add1 else add2;
    return function(40) - 42;
}
