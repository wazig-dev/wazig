const Item = extern struct { value: c_int, other: c_longlong = 0 };

extern const __start_items: Item;
extern const __stop_items: Item;

export const five: Item linksection("items") = .{ .value = 5 };

const zig_only = struct {
    extern const __start_registry: u32;
    extern const __stop_registry: u32;

    export const first: u32 linksection("registry") = 100;
    export const second: u32 linksection("registry") = 200;
};

export fn sumOfZigSection() u32 {
    var result: u32 = 0;
    var entry: [*]const u32 = @ptrCast(&zig_only.__start_registry);
    while (entry != @as([*]const u32, @ptrCast(&zig_only.__stop_registry))) : (entry += 1) result += entry[0];
    return result;
}

export fn sum() c_int {
    var result: c_int = 0;
    var item: [*]const Item = @ptrCast(&__start_items);
    while (item != @as([*]const Item, @ptrCast(&__stop_items))) : (item += 1) result += item[0].value;
    return result;
}

comptime {
    _ = zig_only;
}
