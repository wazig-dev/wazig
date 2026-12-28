fn notMemory() callconv(.c) i32 {
    return 1;
}

comptime {
    @export(&notMemory, .{ .name = "memory" });
}
