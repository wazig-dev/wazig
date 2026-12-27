const std = @import("std");
const c = @import("c");

pub fn main() !void {
    var args: c.wasip2_list_string_t = undefined;
    c.environment_get_arguments(&args);
    try std.testing.expectEqual(3, args.len);
    try std.testing.expectEqualStrings("one", args.ptr[1].ptr[0..args.ptr[1].len]);
    try std.testing.expectEqualStrings("two words", args.ptr[2].ptr[0..args.ptr[2].len]);
}
