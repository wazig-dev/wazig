fn seven() callconv(.c) i32 {
    return 7;
}

comptime {
    @export(&seven, .{ .name = "one" });
    @export(&seven, .{ .name = "two" });
}
