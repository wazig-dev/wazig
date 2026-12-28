export var state: u32 = 0;

fn double(x: u32) u32 {
    return x *% 2;
}

noinline fn add(x: u32) void {
    state +%= double(x);
}

export fn go(x: u32) u32 {
    add(x);
    add(double(x));
    return state;
}
