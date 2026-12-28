export var array: [0]u8 = undefined;
const Empty = extern struct {};
const empty: Empty = .{};
comptime {
    @export(&empty, .{ .name = "empty" });
}
var cast: [0]u8 = undefined;
comptime {
    @export(@as(*u8, @ptrCast(&cast)), .{ .name = "cast" });
}
inline fn function() void {}
comptime {
    @export(@as(*const anyopaque, &function), .{ .name = "function" });
}

// error
//
// :1:1: error: unable to export value of type '[0]u8'
// :1:1: note: values of this type do not exist at runtime, and so have no address
// :5:5: error: unable to export value of type 'tmp.Empty'
// :5:5: note: values of this type do not exist at runtime, and so have no address
// :2:22: note: struct declared here
// :9:5: error: unable to export value of type '[0]u8'
// :9:5: note: values of this type do not exist at runtime, and so have no address
// :13:5: error: unable to export value of type 'fn () callconv(.@"inline") void'
// :13:5: note: values of this type do not exist at runtime, and so have no address
