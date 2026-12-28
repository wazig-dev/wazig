export var counter: i32 = 40;
export var zeros: [100]i32 = @splat(0);
var hidden: i32 = 100;

// The loader defines these.
extern var host_data: i32;
extern fn host_function(x: i32) i32;

// Zig has no constructors, so the loader calls this instead.
export fn initialize() void {
    counter += 1;
}

export fn twice(x: i32) i32 {
    return 2 * x;
}

fn thrice(x: i32) callconv(.c) i32 {
    return 3 * x;
}

// These need addresses that are only known at runtime.
var pointers = [_]*i32{ &counter, &hidden, &host_data };
var functions = [_]*const fn (i32) callconv(.c) i32{ &twice, &thrice, &host_function };

export fn run(x: i32) i32 {
    var sum: i32 = 0;
    // Keeps them in memory.
    const volatile_pointers: *volatile [3]*i32 = &pointers;
    const volatile_functions: *volatile @TypeOf(functions) = &functions;
    var i: usize = 0;
    while (i < 3) : (i += 1) sum += volatile_pointers[i].* + volatile_functions[i](x);
    for (&zeros) |*zero| {
        sum += zero.*;
        zero.* += 1;
    }
    var address: *const fn (i32) callconv(.c) i32 = &twice;
    _ = &address;
    return sum + @as(i32, @intFromBool(address == functions[0])) * 10000;
}
