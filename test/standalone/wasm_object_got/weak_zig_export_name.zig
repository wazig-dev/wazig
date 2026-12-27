fn weakFunction() callconv(.c) i32 {
    return 1;
}

comptime {
    @export(&weakFunction, .{ .name = "zig_wk", .linkage = .weak });
}
