const std = @import("std");
const expect = std.testing.expect;

const Pair = struct { e: error{ A, B }!u8, n: u8, o: ?anyerror };

var errors = [_]anyerror{ error.A, error.B };
var optionals = [_]?anyerror{ error.A, null, error.B };
var pairs = [_]Pair{ .{ .e = 5, .n = 1, .o = null }, .{ .e = error.B, .n = 2, .o = error.A } };
var wide = [_]anyerror!u64{ 7, error.A };
var none = [_]anyerror!void{ {}, error.B };

noinline fn fail(x: u8) anyerror!u8 {
    return switch (x) {
        0 => error.A,
        1 => error.B,
        else => x,
    };
}

noinline fn last(x: u8) ?anyerror {
    var result: ?anyerror = undefined;
    result = if (fail(x)) |_| null else |err| err;
    return result;
}

const Value = union(enum) { int: u32, wide: [4]u64 };

const Stack = struct {
    values: []const Value,
    len: usize,

    inline fn pop(stack: *Stack) !Value {
        if (stack.len == 0) return error.B;
        stack.len -= 1;
        return stack.values[stack.len];
    }
};

/// An error union with a payload that stays in memory.
noinline fn sum(stack: *Stack, n: usize) error{ A, B }!u64 {
    var total: u64 = 0;
    for (0..n) |_| {
        const value = try stack.pop();
        total += switch (value) {
            .int => |x| x,
            .wide => |x| x[0] + x[3],
        };
    }
    return total;
}

pub fn main() !void {
    // The size of an error depends on `--error-limit`.
    try expect(errors[0] == error.A);
    try expect(errors[1] == error.B);
    try expect(optionals[0].? == error.A);
    try expect(optionals[1] == null);
    try expect(optionals[2].? == error.B);

    try expect(try pairs[0].e == 5);
    try expect(pairs[0].n == 1);
    try expect(pairs[0].o == null);
    try std.testing.expectError(error.B, pairs[1].e);
    try expect(pairs[1].n == 2);
    try expect(pairs[1].o.? == error.A);

    try expect(try wide[0] == 7);
    try std.testing.expectError(error.A, wide[1]);
    try none[0];
    try std.testing.expectError(error.B, none[1]);

    try std.testing.expectError(error.A, fail(0));
    try std.testing.expectError(error.B, fail(1));
    try expect(try fail(2) == 2);
    try expect(last(0).? == error.A);
    try expect(last(2) == null);
    try expect(@errorFromInt(@intFromError(errors[1])) == error.B);

    var stack: Stack = .{ .values = &.{ .{ .int = 5 }, .{ .wide = .{ 1, 2, 3, 4 } } }, .len = 2 };
    try expect(try sum(&stack, 2) == 10);
    try std.testing.expectError(error.B, sum(&stack, 1));
}
