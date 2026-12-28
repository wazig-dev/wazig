var shared: i32 = 10;
var shared_pointer: *i32 = &shared;
var zeros: [100]i32 = @splat(0);
threadlocal var value: i32 = 3;
threadlocal var zero: i32 = 0;
threadlocal var pointer: *i32 = &shared;

export fn next() i32 {
    pointer.* += 1;
    zeros[50] += 1;
    zero += 1;
    value += 1;
    return value * 1000 + @as(*volatile *i32, &shared_pointer).*.* * 10 + zero + zeros[50] * 100000;
}
