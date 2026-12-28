extern var data: [4]c_uint;
var own: [4]c_uint = undefined;
const distance = 5 << 30;

export fn zig_past() [*]u8 {
    return comptime @as([*]u8, @ptrCast(&data)) + distance;
}
export fn zig_own() [*]u8 {
    return @ptrCast(&own);
}
export fn zig_past_own() [*]u8 {
    return comptime @as([*]u8, @ptrCast(&own)) + distance;
}
export var zig_past_pointer = @as([*]u8, @ptrCast(&data)) + distance;
