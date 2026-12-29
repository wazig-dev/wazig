export fn add(a: i32, b: i32) i32 {
    return a + b;
}

/// Needs a function of compiler-rt.
export fn remainder(a: *const u128, b: *const u128) u64 {
    return @truncate(a.* % b.*);
}

export var answer: i32 = 7;
export var zero: i32 = 0;
