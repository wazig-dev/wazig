const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "passing an optional integer as a parameter" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn entry() bool {
            const x: i32 = 1234;
            return foo(x);
        }

        fn foo(x: ?i32) bool {
            return x.? == 1234;
        }
    };
    try expect(S.entry());
    comptime assert(S.entry());
}

pub const EmptyStruct = struct {};

test "optional pointer to size zero struct" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var e = EmptyStruct{};
    const o: ?*EmptyStruct = &e;
    try expect(o != null);
}

test "equality compare optional pointers" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testNullPtrsEql();
    try comptime testNullPtrsEql();
}

fn testNullPtrsEql() !void {
    var number: i32 = 1234;

    var x: ?*i32 = null;
    var y: ?*i32 = null;
    try expect(x == y);
    y = &number;
    try expect(x != y);
    try expect(x != &number);
    try expect(&number != x);
    x = &number;
    try expect(x == y);
    try expect(x == &number);
    try expect(&number == x);
}

test "optional error equality" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn testEql(comptime T: type, a: ?T, b: ?T, equal: bool) !void {
            try expect((a == b) == equal);
            try expect((a != b) == !equal);
        }

        fn doTheTest() !void {
            try testEql(error{}, null, null, true);

            try testEql(error{ A, B }, null, null, true);
            try testEql(error{ A, B }, error.A, error.A, true);
            try testEql(error{ A, B }, error.A, error.B, false);
            try testEql(error{ A, B }, null, error.A, false);
            try testEql(error{ A, B }, error.A, null, false);

            try testEql(anyerror, null, null, true);
            try testEql(anyerror, error.A, error.A, true);
            try testEql(anyerror, error.A, error.B, false);
            try testEql(anyerror, null, error.A, false);
            try testEql(anyerror, error.A, null, false);

            const Err = error{ Foo, Bar };
            var a: ?Err = error.Foo;
            var b: ?Err = error.Bar;
            var n: ?Err = null;
            _ = .{ &a, &b, &n };
            try expect(a == @as(?Err, error.Foo));
            try expect(@as(?Err, error.Foo) == a);
            try expect(a != @as(?Err, error.Bar));
            try expect(@as(?Err, error.Bar) != a);
            try expect(a != null);
            try expect(null != a);
            try expect(a == a);
            try expect(a != b);
            try expect(a != n);
            try expect(n == null);
            try expect(null == n);
            try expect(n != @as(?Err, error.Foo));
            try expect(@as(?Err, error.Foo) != n);
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "optional with zero-bit type" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(comptime ZeroBit: type, comptime zero_bit: ZeroBit) !void {
            const WithRuntime = struct {
                zero_bit: ZeroBit,
                runtime: u1,
            };
            var with_runtime: WithRuntime = undefined;
            with_runtime = .{ .zero_bit = zero_bit, .runtime = 0 };

            const Opt = struct { opt: ?ZeroBit };
            var opt: Opt = .{ .opt = null };
            try expect(opt.opt == null);
            try expect(opt.opt != zero_bit);
            try expect(opt.opt != with_runtime.zero_bit);
            opt.opt = zero_bit;
            try expect(opt.opt != null);
            try expect(opt.opt == zero_bit);
            try expect(opt.opt == with_runtime.zero_bit);
            opt = .{ .opt = zero_bit };
            try expect(opt.opt != null);
            try expect(opt.opt == zero_bit);
            try expect(opt.opt == with_runtime.zero_bit);
            opt.opt = with_runtime.zero_bit;
            try expect(opt.opt != null);
            try expect(opt.opt == zero_bit);
            try expect(opt.opt == with_runtime.zero_bit);
            opt = .{ .opt = with_runtime.zero_bit };
            try expect(opt.opt != null);
            try expect(opt.opt == zero_bit);
            try expect(opt.opt == with_runtime.zero_bit);

            var two: ?struct { ZeroBit, ZeroBit } = undefined;
            two = .{ with_runtime.zero_bit, with_runtime.zero_bit };
            try expect(two != null);
            try expect(two.?[0] == zero_bit);
            try expect(two.?[0] == with_runtime.zero_bit);
            try expect(two.?[1] == zero_bit);
            try expect(two.?[1] == with_runtime.zero_bit);
        }
    };

    try S.doTheTest(void, {});
    try comptime S.doTheTest(void, {});
    try S.doTheTest(enum { only }, .only);
    try comptime S.doTheTest(enum { only }, .only);
}

test "address of unwrap optional" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Foo = struct {
            a: i32,
        };

        var global: ?Foo = null;

        pub fn getFoo() anyerror!*Foo {
            return &global.?;
        }
    };
    S.global = S.Foo{ .a = 1234 };
    const foo = S.getFoo() catch unreachable;
    try expect(foo.a == 1234);
}

test "nested optional field in struct" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S2 = struct {
        y: u8,
    };
    const S1 = struct {
        x: ?S2,
    };
    var s = S1{
        .x = S2{ .y = 127 },
    };
    _ = &s;
    try expect(s.x.?.y == 127);
}

test "equality compare optionals and non-optionals" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn doTheTest() !void {
            var five: isize = 5;
            var ten: isize = 10;
            var opt_null: ?isize = null;
            var opt_ten: ?isize = 10;
            _ = .{ &five, &ten, &opt_null, &opt_ten };
            try expect(opt_null != five);
            try expect(opt_null != ten);
            try expect(opt_ten != five);
            try expect(opt_ten == ten);

            var opt_int: ?isize = null;
            try expect(opt_int != five);
            try expect(opt_int != ten);
            try expect(opt_int == opt_null);
            try expect(opt_int != opt_ten);

            opt_int = 10;
            try expect(opt_int != five);
            try expect(opt_int == ten);
            try expect(opt_int != opt_null);
            try expect(opt_int == opt_ten);

            opt_int = five;
            try expect(opt_int == five);
            try expect(opt_int != ten);
            try expect(opt_int != opt_null);
            try expect(opt_int != opt_ten);

            // test evaluation is always lexical
            // ensure that the optional isn't always computed before the non-optional
            var mutable_state: i32 = 0;
            _ = blk1: {
                mutable_state += 1;
                break :blk1 @as(?f64, 10.0);
            } != blk2: {
                try expect(mutable_state == 1);
                break :blk2 @as(f64, 5.0);
            };
            _ = blk1: {
                mutable_state += 1;
                break :blk1 @as(f64, 10.0);
            } != blk2: {
                try expect(mutable_state == 2);
                break :blk2 @as(?f64, 5.0);
            };
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "equality compare optionals of numbers of many sizes" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn eql(comptime T: type, x: ?T, y: ?T) bool {
            return x == y;
        }
        noinline fn differ(comptime T: type, x: ?T, y: ?T) bool {
            return x != y;
        }
        fn check(comptime T: type, x: ?T, y: ?T, equal: bool) !void {
            try expect(eql(T, x, y) == equal);
            try expect(differ(T, x, y) == !equal);
        }
    };
    inline for (.{ u32, i64, u65, u128, i128, u200, i256, u300, f16, f32, f64, f80, f128 }) |T| {
        const x: T = std.math.floatMax(f16);
        try S.check(T, x, x, true);
        try S.check(T, x, x - 32, false);
        try S.check(T, x, null, false);
        try S.check(T, null, 0, false);
        try S.check(T, null, null, true);
    }
}

test "equality compare optionals while many values are live" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        /// Loads `count` values, does the comparison, and then adds the values.
        inline fn sumAround(
            comptime count: comptime_int,
            values: anytype,
            comptime op: std.math.CompareOperator,
            x: anytype,
            y: @TypeOf(x),
            result: *bool,
        ) @TypeOf(values[0]) {
            if (count == 0) {
                result.* = if (op == .eq) x.* == y.* else x.* != y.*;
                return 0;
            }
            const value = values[count - 1];
            return sumAround(count - 1, values, op, x, y, result) + value;
        }
        noinline fn checkOne(
            comptime count: comptime_int,
            values: anytype,
            comptime op: std.math.CompareOperator,
            x: anytype,
            y: @TypeOf(x),
            expected: bool,
        ) !void {
            var result: bool = undefined;
            const sum = sumAround(count, values, op, x, y, &result);
            try expect(sum == (1 << count) - 1);
            try expect(result == expected);
        }
        fn check(comptime T: type) !void {
            const bits: [40]u64 = comptime bits: {
                var bits: [40]u64 = undefined;
                for (&bits, 0..) |*bit, i| bit.* = 1 << i;
                break :bits bits;
            };
            const floats: [40]f64 = comptime floats: {
                var floats: [40]f64 = undefined;
                for (&floats, bits) |*float, bit| float.* = @floatFromInt(bit);
                break :floats floats;
            };
            const optionals: [3]?T = if (T == bool) .{ null, false, true } else .{ null, 1, 2 };
            inline for (.{ 1, 40 }) |count| {
                for (&optionals, 0..) |*x, i| for (&optionals, 0..) |*y, j| {
                    try checkOne(count, &bits, .eq, x, y, i == j);
                    try checkOne(count, &bits, .neq, x, y, i != j);
                    try checkOne(count, &floats, .eq, x, y, i == j);
                    try checkOne(count, &floats, .neq, x, y, i != j);
                };
            }
        }
    };
    inline for (.{ bool, u8, u64, u128, u200, u2000, f32, f64, f80, f128 }) |T| try S.check(T);
}

test "equality compare optionals of vectors" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn eql(comptime T: type, x: *const ?T, y: *const ?T) bool {
            return x.* == y.*;
        }
        noinline fn differ(comptime T: type, x: *const ?T, y: *const ?T) bool {
            return x.* != y.*;
        }
        fn check(comptime T: type, comptime x: ?T, comptime y: ?T, comptime equal: bool) !void {
            comptime assert((x == y) == equal and (x != y) == !equal);
            var runtime_x = x;
            var runtime_y = y;
            _ = .{ &runtime_x, &runtime_y };
            try expect(eql(T, &runtime_x, &runtime_y) == equal);
            try expect(differ(T, &runtime_x, &runtime_y) == !equal);
            // One operand is comptime-known.
            try expect((runtime_x == y) == equal and (runtime_x != y) == !equal);
            try expect((x == runtime_y) == equal and (x != runtime_y) == !equal);
        }
        fn checkLen(comptime len: comptime_int, comptime T: type, comptime one: T, comptime two: T) !void {
            const V = @Vector(len, T);
            const x: V = @splat(one);
            comptime var elems: [len]T = @splat(one);
            elems[len - 1] = two;
            const last_differs: V = elems;
            try check(V, x, x, true);
            try check(V, x, last_differs, false);
            try check(V, x, @as(V, @splat(two)), false);
            try check(V, x, null, false);
            try check(V, null, x, false);
            try check(V, null, null, true);
            // `null` and an optional that is null are different.
            try check(?V, x, x, true);
            try check(?V, x, last_differs, false);
            try check(?V, @as(?V, null), null, false);
            try check(?V, @as(?V, null), @as(?V, null), true);
            try check(?V, @as(?V, null), x, false);
        }
    };
    try S.checkLen(1, u32, 1, 2);
    try S.checkLen(2, u32, 1, 2);
    try S.checkLen(3, u8, 1, 2);
    try S.checkLen(4, i64, -1, 2);
    try S.checkLen(5, bool, true, false);
    try S.checkLen(16, u8, 1, 129);
    try S.checkLen(2, u128, 1, 1 << 100);
    try S.checkLen(4, f32, 1.5, 2);
    try S.checkLen(3, f64, 1.5, 2);
    try S.checkLen(2, *const u8, &1, &2);
    try S.checkLen(3, ?*const u8, &1, null);

    const V = @Vector(2, f32);
    const nan = std.math.nan(f32);
    try S.check(V, .{ 0.0, 1 }, .{ -0.0, 1 }, true);
    try S.check(V, .{ nan, 1 }, .{ nan, 1 }, false);
    try S.check(f32, 0.0, -0.0, true);
    try S.check(f32, nan, nan, false);

    const Empty = @Vector(0, u32);
    try S.check(Empty, .{}, .{}, true);
    try S.check(Empty, .{}, null, false);

    // The payload of a null optional does not matter.
    var x: ?@Vector(2, u32) = .{ 1, 2 };
    var y: ?@Vector(2, u32) = .{ 3, 4 };
    const x_payload = &x.?;
    const y_payload = &y.?;
    x = null;
    x_payload.* = .{ 1, 2 };
    try expect(x != y and !(x == y));
    y = null;
    y_payload.* = .{ 3, 4 };
    try expect(x == y and !(x != y));

    var array: [2]?@Vector(2, u32) = .{ null, .{ 1, 2 } };
    var len: usize = 1;
    _ = .{ &array, &len };
    const sentinel: ?@Vector(2, u32) = .{ 1, 2 };
    try expect(array[0..len :sentinel].len == 1);
}

test "equality compare nested optionals" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn eql(comptime T: type, x: T, y: T) bool {
            return x == y;
        }
        noinline fn differ(comptime T: type, x: T, y: T) bool {
            return x != y;
        }
        fn checkOne(comptime T: type, x: T, y: T, expected: bool) !void {
            try expect(eql(T, x, y) == expected);
            try expect(differ(T, x, y) == !expected);
        }
        noinline fn checkSame(comptime T: type, x: T, expected: bool) !void {
            try expect((x == x) == expected);
            try expect((x != x) == !expected);
        }
        /// All of `values` are different.
        fn check(comptime T: type, comptime values: []const T) !void {
            for (values, 0..) |x, i| {
                try checkSame(T, x, true);
                for (values, 0..) |y, j| try checkOne(T, x, y, i == j);
            }
            inline for (values, 0..) |known, i| {
                comptime for (values, 0..) |x, j| assert((x == known) == (i == j) and (x != known) == (i != j));
                try checkKnown(T, known, values, i);
            }
        }
        /// One operand is comptime-known.
        noinline fn checkKnown(comptime T: type, comptime known: T, values: []const T, index: usize) !void {
            for (values, 0..) |x, i| {
                try expect((x == known) == (i == index) and (x != known) == (i != index));
                try expect((known == x) == (i == index) and (known != x) == (i != index));
            }
        }
        fn checkPadding(comptime T: type, zero: T) !void {
            var x = zero;
            for (std.mem.asBytes(&x)[10..@sizeOf(f80)]) |*byte| byte.* = 0xaa;
            try checkOne(T, x, zero, true);
        }
        const Packed = packed struct { a: u3, b: u4 };
        const Enum = enum { a, b };
        var one: u8 = 1;
        var two: u8 = 2;
    };
    try S.check(??u8, &.{ null, @as(?u8, null), 0, 1 });
    try S.check(??bool, &.{ null, @as(?bool, null), false, true });
    try S.check(??S.Enum, &.{ null, @as(?S.Enum, null), .a, .b });
    try S.check(????i64, &.{ null, @as(???i64, null), @as(???i64, @as(??i64, null)), @as(???i64, @as(??i64, @as(?i64, null))), 0, -1 });
    try S.check(???u32, &.{ null, @as(??u32, null), @as(??u32, @as(?u32, null)), 0, 7 });
    try S.check(??*u8, &.{ null, @as(?*u8, null), &S.one, &S.two });
    try S.check(???*u8, &.{ null, @as(??*u8, null), @as(??*u8, @as(?*u8, null)), &S.one, &S.two });
    try S.check(??*allowzero u8, &.{ null, @as(?*allowzero u8, null), @as(*allowzero u8, @ptrFromInt(0)), &S.one });
    try S.check(??void, &.{ null, @as(?void, null), {} });
    try S.check(???void, &.{ null, @as(??void, null), @as(??void, @as(?void, null)), {} });
    try S.check(??f64, &.{ null, @as(?f64, null), 0, 1.5 });
    try S.check(??u200, &.{ null, @as(?u200, null), 0, 1 << 150 });
    try S.check(??error{ A, B }, &.{ null, @as(?error{ A, B }, null), error.A, error.B });
    try S.check(??S.Packed, &.{ null, @as(?S.Packed, null), .{ .a = 1, .b = 2 }, .{ .a = 1, .b = 3 } });

    const nan = std.math.nan(f64);
    try S.checkOne(??f64, 0.0, -0.0, true);
    try S.checkOne(??f64, nan, nan, false);
    try S.checkSame(??f64, nan, false);
    try S.checkSame(?f64, nan, false);

    // An operand with fewer levels is not null at the ones that it does not have.
    var x: ??u32 = 5;
    var y: ?u32 = 5;
    var five: u32 = 5;
    _ = .{ &x, &y, &five };
    try expect(x == y and y == x and x == five and five == x and x == 5 and x != 6 and x != null);
    y = null;
    try expect(x != y and y != x);
    x = y;
    try expect(x == y and y == x and x != five and x != 5 and x != null);
    x = null;
    try expect(x != y and y != x and x != five and x != 5 and x == null);

    // The payload of a null optional does not matter.
    var z: ??u32 = 1;
    x = 2;
    const x_payload = &x.?;
    const z_payload = &z.?;
    x = null;
    x_payload.* = 1;
    try expect(x != z and !(x == z));
    z = null;
    z_payload.* = 2;
    try expect(x == z and !(x != z));

    var array: [2]??u32 = .{ 5, @as(?u32, null) };
    var len: usize = 1;
    _ = .{ &array, &len };
    const sentinel: ??u32 = @as(?u32, null);
    try expect(array[0..len :sentinel].len == 1);

    // An `f80` only writes the first 10 bytes, so the bytes after a `u80` at the same address can be different.
    if (builtin.zig_backend == .stage2_c and builtin.cpu.arch.isX86()) {
        try S.checkPadding(?u80, 0);
        try S.checkPadding(??i80, 0);
        try S.checkPadding(??i80, -1);
    }
}

test "compare optionals with modified payloads" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var lhs: ?bool = false;
    const lhs_payload = &lhs.?;
    var rhs: ?bool = true;
    const rhs_payload = &rhs.?;
    try expect(lhs != rhs and !(lhs == rhs));

    lhs = null;
    lhs_payload.* = false;
    rhs = false;
    try expect(lhs != rhs and !(lhs == rhs));

    lhs = true;
    rhs = null;
    rhs_payload.* = true;
    try expect(lhs != rhs and !(lhs == rhs));

    lhs = null;
    lhs_payload.* = false;
    rhs = null;
    rhs_payload.* = true;
    try expect(lhs == rhs and !(lhs != rhs));
}

test "unwrap function call with optional pointer return value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn entry() !void {
            try expect(foo().?.* == 1234);
            try expect(bar() == null);
        }
        const global: i32 = 1234;
        fn foo() ?*const i32 {
            return &global;
        }
        fn bar() ?*i32 {
            return null;
        }
    };
    try S.entry();
    try comptime S.entry();
}

test "nested orelse" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn entry() !void {
            try expect(func() == null);
        }
        fn maybe() ?Foo {
            return null;
        }
        fn func() ?Foo {
            const x = maybe() orelse
                maybe() orelse
                return null;
            _ = x;
            unreachable;
        }
        const Foo = struct {
            field: i32,
        };
    };
    try S.entry();
    try comptime S.entry();
}

test "self-referential struct through a slice of optional" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Node = struct {
            children: []?Node,
            data: ?u8,

            fn new() Node {
                return Node{
                    .children = undefined,
                    .data = null,
                };
            }
        };
    };

    const n = S.Node.new();
    try expect(n.data == null);
}

test "assigning to an unwrapped optional field in an inline loop" {
    comptime var maybe_pos_arg: ?comptime_int = null;
    inline for ("ab") |x| {
        _ = x;
        maybe_pos_arg = 0;
        if (maybe_pos_arg.? != 0) {
            @compileError("bad");
        }
        maybe_pos_arg.? = 10;
    }
}

test "coerce an anon struct literal to optional struct" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const Struct = struct {
            field: u32,
        };
        fn doTheTest() !void {
            var maybe_dims: ?Struct = null;
            maybe_dims = .{ .field = 1 };
            try expect(maybe_dims.?.field == 1);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "0-bit child type coerced to optional return ptr result location" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    const S = struct {
        fn doTheTest() !void {
            var y = Foo{};
            const z = y.thing();
            try expect(z != null);
        }

        const Foo = struct {
            pub const Bar = struct {
                field: *Foo,
            };

            pub fn thing(self: *Foo) ?Bar {
                return Bar{ .field = self };
            }
        };
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "0-bit child type coerced to optional" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    const S = struct {
        fn doTheTest() !void {
            var it: Foo = .{
                .list = undefined,
            };
            try expect(it.foo() != null);
        }

        const Empty = struct {};
        const Foo = struct {
            list: [10]Empty,

            fn foo(self: *Foo) ?*Empty {
                const data = &self.list[0];
                return data;
            }
        };
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "array of optional unaligned types" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const Enum = enum { one, two, three };

    const SomeUnion = union(enum) {
        Num: Enum,
        Other: u32,
    };

    const values = [_]?SomeUnion{
        SomeUnion{ .Num = .one },
        SomeUnion{ .Num = .two },
        SomeUnion{ .Num = .three },
        SomeUnion{ .Num = .one },
        SomeUnion{ .Num = .two },
        SomeUnion{ .Num = .three },
    };

    // The index must be a runtime value
    var i: usize = 0;
    try expect(Enum.one == values[i].?.Num);
    i += 1;
    try expect(Enum.two == values[i].?.Num);
    i += 1;
    try expect(Enum.three == values[i].?.Num);
    i += 1;
    try expect(Enum.one == values[i].?.Num);
    i += 1;
    try expect(Enum.two == values[i].?.Num);
    i += 1;
    try expect(Enum.three == values[i].?.Num);
}

test "optional pointer to zero bit optional payload" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const B = struct {
        fn foo(_: *@This()) void {}
    };
    const A = struct {
        b: ?B = .{},
    };
    var a: A = .{};
    var a_ptr = &a;
    if (a_ptr.b) |*some| {
        some.foo();
    }
}

test "optional pointer to zero bit error union payload" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const B = struct {
        fn foo(_: *@This()) void {}
    };
    const A = struct {
        b: anyerror!B = .{},
    };
    var a: A = .{};
    var a_ptr = &a;
    if (a_ptr.b) |*some| {
        some.foo();
    } else |_| {}
}

const NoReturn = struct {
    var a: u32 = undefined;
    fn someData() bool {
        a -= 1;
        return a == 0;
    }
    fn loop() ?noreturn {
        while (true) {
            if (someData()) return null;
        }
    }
    fn testOrelse() u32 {
        loop() orelse return 123;
        @compileError("bad");
    }
};

test "optional of noreturn used with if" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    NoReturn.a = 64;
    if (NoReturn.loop()) |_| {
        @compileError("bad");
    } else {
        try expect(true);
    }
}

test "optional of noreturn used with orelse" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    NoReturn.a = 64;
    const val = NoReturn.testOrelse();
    try expect(val == 123);
}

test "mutable optional of noreturn" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    var a: ?noreturn = null;
    if (a) |*ptr| {
        _ = ptr;
        @compileError("bad");
    } else {
        // this is what we expect to hit
        return;
    }
    @compileError("bad");
}

test "orelse on C pointer" {
    // TODO https://github.com/ziglang/zig/issues/6597
    const foo: [*c]const u8 = "hey";
    const d = foo orelse @compileError("bad");
    try expectEqual([*c]const u8, @TypeOf(d));
}

test "alignment of wrapping an optional payload" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        const I = extern struct { x: i128 };

        fn foo() ?I {
            var i: I = .{ .x = 1234 };
            _ = &i;
            return i;
        }
    };
    try expect(S.foo().?.x == 1234);
}

test "Optional slice size is optimized" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expect(@sizeOf(?[]u8) == @sizeOf([]u8));
    var a: ?[]const u8 = null;
    try expect(a == null);
    a = "hello";
    try expectEqualStrings(a.?, "hello");
}

test "Optional slice passed to function" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn foo(a: ?[]const u8) !void {
            try std.testing.expectEqualStrings(a.?, "foo");
        }
        fn bar(a: ?[]allowzero const u8) !void {
            try std.testing.expectEqualStrings(@ptrCast(a.?), "bar");
        }
    };
    try S.foo("foo");
    try S.bar("bar");
}

test "peer type resolution in nested if expressions" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;

    const Thing = struct { n: i32 };
    var a = false;
    var b = false;
    _ = .{ &a, &b };

    const result1 = if (a)
        Thing{ .n = 1 }
    else
        null;
    try expect(result1 == null);
    try expect(@TypeOf(result1) == ?Thing);

    const result2 = if (a)
        Thing{ .n = 0 }
    else if (b)
        Thing{ .n = 1 }
    else
        null;
    try expect(result2 == null);
    try expect(@TypeOf(result2) == ?Thing);
}

test "cast slice to const slice nested in error union and optional" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn inner() !?[]u8 {
            return error.Foo;
        }
        fn outer() !?[]const u8 {
            return inner();
        }
    };
    try std.testing.expectError(error.Foo, S.outer());
}

test "variable of optional of noreturn" {
    var null_opv: ?noreturn = null;
    _ = &null_opv;
    try std.testing.expectEqual(@as(?noreturn, null), null_opv);
}

test "copied optional doesn't alias source" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var opt_x: ?[3]f32 = @splat(0.0);

    const x = opt_x.?;
    opt_x.?[0] = 15.0;

    try expect(x[0] == 0.0);
}

test "result location initialization of optional with OPV payload" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    const S = struct {
        x: u0,
    };

    const a: ?S = .{ .x = 0 };
    comptime assert(a.?.x == 0);

    comptime {
        var b: ?S = .{ .x = 0 };
        _ = &b;
        assert(b.?.x == 0);
    }

    var c: ?S = .{ .x = 0 };
    _ = &c;
    try expectEqual(0, (c orelse return error.TestFailed).x);
}

test "global comptime only optional" {
    const S = struct {
        const @"null": ?*type = null;
        const @"void": ?*const type = &void;
    };
    comptime {
        assert(S.null == null);
        assert(S.void.?.* == void);
    }
}

test "optional ptr payload alignment" {
    const S = struct {
        fn doTheTest(p: *align(1) ?u32) !void {
            comptime assert(@TypeOf(&p.*.?) == *align(1) u32);
            try expect(p.*.? == 10);
        }
    };
    var x: ?u32 = 10;
    try S.doTheTest(&x);
}

test "optional elements loaded from a slice in a loop define payload and flag" {
    const Index = enum(u32) { none = std.math.maxInt(u32), _ };
    const S = struct {
        noinline fn sumEnum(s: []const ?Index) u64 {
            var total: u64 = 0;
            for (s, 0..) |temp, i| {
                const t = temp orelse continue;
                total += @backingInt(t) * (i + 1);
            }
            return total;
        }
        noinline fn sumByte(s: []const ?u8) u64 {
            var total: u64 = 0;
            for (s, 0..) |temp, i| {
                const t = temp orelse continue;
                total += @as(u64, t) * (i + 1);
            }
            return total;
        }
    };
    var e: [4]?Index = @splat(null);
    e[1] = @fromBackingInt(@intCast(101));
    e[3] = @fromBackingInt(@intCast(5));
    try expectEqual(@as(u64, 222), S.sumEnum(&e));
    var b: [3]?u8 = @splat(null);
    b[2] = 11;
    try expectEqual(@as(u64, 33), S.sumByte(&b));
}

test "optional struct containing an optional field" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Item = struct { node: u32, report: ?u32 };
        noinline fn lookup(input: *const ?Item) ?Item {
            return input.*;
        }
        noinline fn read(input: *const ?Item) u64 {
            const value = lookup(input) orelse return 0;
            return (@as(u64, value.node) << 32) | (value.report orelse 0x76543210);
        }
    };
    var input: ?S.Item = .{ .node = 0x12345678, .report = 0x89abcdef };
    try expect(S.read(&input) == 0x1234567889abcdef);
    input = .{ .node = 0xabcdef01, .report = null };
    try expect(S.read(&input) == 0xabcdef0176543210);
    input = null;
    try expect(S.read(&input) == 0);
}

test "optional of a twelve-byte struct" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Triple = struct { a: u32, b: u32, c: u32 };
        noinline fn lookup(input: *const ?Triple) ?Triple {
            return input.*;
        }
        noinline fn sum(input: *const ?Triple) u64 {
            const value = lookup(input) orelse return 0;
            return @as(u64, value.a) + value.b + value.c;
        }
    };
    var input: ?S.Triple = .{ .a = 0x12345678, .b = 0x89abcdef, .c = 0x13579bdf };
    try expect(S.sum(&input) == @as(u64, 0x12345678) + 0x89abcdef + 0x13579bdf);
    input = null;
    try expect(S.sum(&input) == 0);
}

test "assign a zero-bit payload to an optional through a pointer" {
    const S = struct {
        const Empty = struct { value: void };
        noinline fn setVoid(ptr: *?void) void {
            ptr.* = {};
        }
        noinline fn setStruct(ptr: *?Empty) void {
            ptr.* = .{ .value = {} };
        }
    };
    var empty_void: ?void = null;
    S.setVoid(&empty_void);
    try expect(empty_void != null);
    var empty_struct: ?S.Empty = null;
    S.setStruct(&empty_struct);
    try expect(empty_struct != null);
}

test "check optionals of several representations through pointers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn present(comptime T: type, ptr: *?T) bool {
            if (ptr.*) |*payload| {
                std.mem.doNotOptimizeAway(payload);
                return true;
            }
            return false;
        }
    };
    var number: ?u64 = null;
    try expect(!S.present(u64, &number));
    number = 71;
    try expect(S.present(u64, &number));
    var zero: ?void = null;
    try expect(!S.present(void, &zero));
    zero = {};
    try expect(S.present(void, &zero));
    var byte: u8 = 19;
    var pointer: ?*u8 = null;
    try expect(!S.present(*u8, &pointer));
    pointer = &byte;
    try expect(S.present(*u8, &pointer));
    var slice: ?[]const u8 = null;
    try expect(!S.present([]const u8, &slice));
    slice = "";
    try expect(S.present([]const u8, &slice));
}

test "optional negative small integers returned from a call" {
    const E = enum(i8) { a, _ };
    const S = struct {
        fn optionalI8() ?i8 {
            return -128;
        }
        fn optionalI16() ?i16 {
            return -30000;
        }
        fn optionalEnum() ?E {
            return @fromBackingInt(-128);
        }
    };
    try expect(S.optionalI8().? == -128);
    try expect(S.optionalI16().? == -30000);
    try expect(S.optionalEnum().? == @as(E, @fromBackingInt(-128)));
    try expect(@backingInt(S.optionalEnum().?) == -128);
}

test "optional float returned from a call while general registers hold other values" {
    const S = struct {
        var present = true;
        var ints: [10]u64 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
        noinline fn maybe(x: f32) ?f32 {
            return if (present) x else null;
        }
        noinline fn other() void {}
        // Ten values live across both calls take the callee-saved general
        // registers, so splitting the result into its parts runs out of them.
        noinline fn read(out: *f32) u64 {
            const a = ints[0];
            const b = ints[1];
            const c = ints[2];
            const d = ints[3];
            const e = ints[4];
            const f = ints[5];
            const g = ints[6];
            const h = ints[7];
            const i = ints[8];
            const j = ints[9];
            if (maybe(9000)) |v| out.* = v;
            other();
            return a +% b +% c +% d +% e +% f +% g +% h +% i +% j;
        }
    };
    var out: f32 = 0;
    try expect(S.read(&out) == 55);
    try expect(out == 9000);
    S.present = false;
    out = 0;
    try expect(S.read(&out) == 55);
    try expect(out == 0);
}

test "optional enum merged across branches with whole and part uses" {
    const Index = enum(u32) {
        none = std.math.maxInt(u32),
        _,
    };
    const S = struct {
        noinline fn fromOptional(opt: ?Index) u32 {
            return if (opt) |i| @backingInt(i) else @backingInt(Index.none);
        }
        noinline fn makeVal(v: u32) !Index {
            if (v == 0) return error.Zero;
            return @fromBackingInt(@intCast(v));
        }
        noinline fn checkSplit(has_colon: bool, is_slice: bool, raw: u32) !u32 {
            const sentinel: ?Index = if (has_colon) try makeVal(raw) else null;
            if (is_slice) {
                const packed_opt = fromOptional(sentinel);
                if (sentinel != null) return packed_opt + 100;
                return packed_opt;
            } else {
                if (sentinel == null) return 0;
                return @backingInt(sentinel.?);
            }
        }
        noinline fn checkMergeToWhole(has_colon: bool, is_slice: bool, raw: u32) !u32 {
            const sentinel: ?Index = if (has_colon) try makeVal(raw) else null;
            if (is_slice) {
                if (sentinel == null) return 0;
                return @backingInt(sentinel.?);
            } else {
                const packed_opt = fromOptional(sentinel);
                if (sentinel != null) return packed_opt + 100;
                return packed_opt;
            }
        }
    };
    try expectEqual(@as(u32, 142), try S.checkSplit(true, true, 42));
    try expectEqual(@as(u32, std.math.maxInt(u32)), try S.checkSplit(false, true, 42));
    try expectEqual(@as(u32, 42), try S.checkSplit(true, false, 42));
    try expectEqual(@as(u32, 0), try S.checkSplit(false, false, 42));
    try expectEqual(@as(u32, 42), try S.checkMergeToWhole(true, true, 42));
    try expectEqual(@as(u32, 0), try S.checkMergeToWhole(false, true, 42));
    try expectEqual(@as(u32, 142), try S.checkMergeToWhole(true, false, 42));
    try expectEqual(@as(u32, std.math.maxInt(u32)), try S.checkMergeToWhole(false, false, 42));
}
