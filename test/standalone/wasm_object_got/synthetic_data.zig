extern const __data_end: u8;
extern const __dso_handle: u8;
extern const __global_base: u8;
extern const __heap_base: u8;
extern const __stack_high: u8;
extern const __stack_low: u8;

var data: u32 = 5;
var zero: [100]u32 = @splat(0);

fn inside(address: *const volatile anyopaque, low: *const u8, high: *const u8) bool {
    return @intFromPtr(address) >= @intFromPtr(low) and @intFromPtr(address) < @intFromPtr(high);
}

export fn check() u32 {
    var local: u32 = 1;
    if (!inside(&local, &__stack_low, &__stack_high)) return 1;
    if (!inside(&data, &__global_base, &__data_end)) return 2;
    if (!inside(&zero[99], &__global_base, &__data_end)) return 3;
    if (!inside(&__dso_handle, &__global_base, &__data_end)) return 4;
    if (!inside(&__data_end, &__data_end, &__heap_base) and &__data_end != &__heap_base) return 5;
    return 0;
}
