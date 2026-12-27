var weak_value: i32 = 1;

comptime {
    @export(&weak_value, .{ .name = "wv", .linkage = .weak });
}
