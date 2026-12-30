const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "flags in packed union" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testFlagsInPackedUnion();
    try comptime testFlagsInPackedUnion();
}

fn testFlagsInPackedUnion() !void {
    const FlagBits = packed struct(u8) {
        enable_1: bool = false,
        enable_2: bool = false,
        enable_3: bool = false,
        enable_4: bool = false,
        other_flags: packed union {
            flags: packed struct(u4) {
                enable_1: bool = true,
                enable_2: bool = false,
                enable_3: bool = false,
                enable_4: bool = false,
            },
            bits: u4,
        } = .{ .flags = .{} },
    };
    var test_bits: FlagBits = .{};

    try expectEqual(false, test_bits.enable_1);
    try expectEqual(true, test_bits.other_flags.flags.enable_1);

    test_bits.enable_1 = true;

    try expectEqual(true, test_bits.enable_1);
    try expectEqual(true, test_bits.other_flags.flags.enable_1);

    test_bits.other_flags.flags.enable_1 = false;

    try expectEqual(true, test_bits.enable_1);
    try expectEqual(false, test_bits.other_flags.flags.enable_1);
}

test "flags in packed union at offset" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testFlagsInPackedUnionAtOffset();
    try comptime testFlagsInPackedUnionAtOffset();
}

fn testFlagsInPackedUnionAtOffset() !void {
    const FlagBits = packed union {
        base_flags: packed struct(u12) {
            a: packed union {
                flags: packed struct(u4) {
                    enable_1: bool = true,
                    enable_2: bool = false,
                    enable_3: bool = false,
                    enable_4: bool = false,
                },
                bits: u4,
            },
            pad: u8 = 0,
        },
        adv_flags: packed struct(u12) {
            pad: u8 = 0,
            adv: packed union {
                flags: packed struct(u4) {
                    enable_1: bool = true,
                    enable_2: bool = false,
                    enable_3: bool = false,
                    enable_4: bool = false,
                },
                bits: u4,
            },
        },
    };
    var test_bits: FlagBits = .{ .adv_flags = .{ .adv = .{ .flags = .{} } } };

    try expectEqual(@as(u8, 0), test_bits.adv_flags.pad);
    try expectEqual(true, test_bits.adv_flags.adv.flags.enable_1);
    try expectEqual(false, test_bits.adv_flags.adv.flags.enable_2);

    test_bits.adv_flags.adv.flags.enable_1 = false;
    test_bits.adv_flags.adv.flags.enable_2 = true;
    try expectEqual(@as(u8, 0), test_bits.adv_flags.pad);
    try expectEqual(false, test_bits.adv_flags.adv.flags.enable_1);
    try expectEqual(true, test_bits.adv_flags.adv.flags.enable_2);

    test_bits.adv_flags.adv.bits = 12;
    try expectEqual(@as(u8, 0), test_bits.adv_flags.pad);
    try expectEqual(false, test_bits.adv_flags.adv.flags.enable_1);
    try expectEqual(false, test_bits.adv_flags.adv.flags.enable_2);
}

// Originally reported at https://github.com/ziglang/zig/issues/16581
test "packed union in packed struct" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testPackedUnionInPackedStruct();
    try comptime testPackedUnionInPackedStruct();
}

fn testPackedUnionInPackedStruct() !void {
    const ReadRequest = packed struct { key: i32 };
    const RequestType = enum(u1) {
        read,
        insert,
    };
    const RequestUnion = packed union {
        read: ReadRequest,
    };

    const Request = packed struct {
        active_type: RequestType,
        request: RequestUnion,
        const Self = @This();

        fn init(read: ReadRequest) Self {
            return .{
                .active_type = .read,
                .request = RequestUnion{ .read = read },
            };
        }
    };

    try std.testing.expectEqual(RequestType.read, Request.init(.{ .key = 3 }).active_type);
}

test "packed union initialized with a runtime value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Fields = packed struct {
        timestamp: u50,
        random_bits: u13,
    };
    const ID = packed union {
        value: u63,
        fields: Fields,

        fn getValue() i64 {
            return 1341;
        }
    };

    const timestamp: i64 = ID.getValue();
    const id = ID{ .fields = Fields{
        .timestamp = @as(u50, @intCast(timestamp)),
        .random_bits = 420,
    } };
    try std.testing.expect((ID{ .value = id.value }).fields.timestamp == timestamp);
}

test "assigning to non-active field at comptime" {
    comptime {
        const FlagBits = packed union {
            flags: packed struct {},
            bits: packed struct {},
        };

        var test_bits: FlagBits = .{ .flags = .{} };
        test_bits.bits = .{};
    }
}

test "packed union with explicit backing integer" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const U = packed union(i32) {
        raw: i32,
        unsigned_halves: packed struct { low: u16, high: u16 },

        fn check(val: @This()) !void {
            try expect(@as(i32, @bitCast(val)) == -2);
            try expect(@as(u32, @bitCast(val)) == 0xFFFFFFFE);
            try expect(val.raw == -2);
            try expect(val.unsigned_halves.low == 0xFFFE);
            try expect(val.unsigned_halves.high == 0xFFFF);
        }
    };
    try U.check(.{ .raw = -2 });
    try comptime U.check(.{ .raw = -2 });
}

test "packed union equality" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Foo = packed union {
        a: u4,
        b: i4,
    };

    const S = struct {
        fn doTest(x: Foo, y: Foo) !void {
            try expect(x == y);
            try expect(!(x != y));
        }
    };

    const x: Foo = .{ .a = 3 };
    const y: Foo = .{ .b = 3 };

    try S.doTest(x, y);
    comptime try S.doTest(x, y);
}

test "initialize packed union field to undefined at comptime" {
    const U = packed union(u8) { x: u8 };
    const val: U = .{ .x = undefined };
    _ = val;
}

test "convert from/to backing int" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const U = packed union(u10) {
        a: i10,
        b: enum(u10) { x, y, z },
        fn doTheTest(u: @This()) !void {
            const backing_int = @backingInt(u);
            const reconstructed: @This() = @fromBackingInt(backing_int);
            try expect(reconstructed == u);
        }
    };
    try U.doTheTest(.{ .a = 123 });
    try comptime U.doTheTest(.{ .a = 123 });
}

test "equality with wide backing integer" {
    if (builtin.zig_backend == .stage2_x86_64) return error.SkipZigTest; // https://codeberg.org/ziglang/zig/issues/35982
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const U = packed union(i200) {
        x: u200,
        fn doTheTest(s: @This(), int: i200) !void {
            try expect(s == @as(@This(), @bitCast(int)));
        }
    };
    try U.doTheTest(.{ .x = (1 << 200) - 1 }, -1);
    try comptime U.doTheTest(.{ .x = (1 << 200) - 1 }, -1);
}

test "integer in the same packed union as an f80" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.cpu.arch.endian() == .big) return error.SkipZigTest; // https://github.com/wazig-dev/wazig/issues/308

    const S = struct {
        noinline fn fillStack(byte: u8) void {
            var buffer: [4096]u8 = @splat(byte);
            std.mem.doNotOptimizeAway(&buffer);
        }
        fn Test(comptime Int: type) type {
            return struct {
                const Union = packed union { float: f80, int: Int };
                const Struct = struct { int: Int, other: u8 };

                noinline fn multiply(a: f80, b: f80) Union {
                    return .{ .float = a * b };
                }
                noinline fn extend(a: f80, b: f80) @Int(@typeInfo(Int).int.signedness, 128) {
                    return multiply(a, b).int;
                }
                noinline fn load(ptr: *align(16) const f80) Int {
                    return @as(*const Int, @ptrCast(ptr)).*;
                }
                noinline fn getField(s: Struct) Int {
                    return s.int;
                }
                noinline fn getElement(array: [2]Int, index: usize) Int {
                    return array[index];
                }
                noinline fn getPayload(optional: ?Int) Int {
                    return optional.?;
                }
                fn write(int: *align(1) Int, padding: u8, value: f80) void {
                    @memset(std.mem.asBytes(int), padding);
                    @as(*align(1) f80, @ptrCast(int)).* = value;
                }
                fn check() !void {
                    for ([_]f80{ -2.5, 2.5 }, [_]f80{ -7.5, 7.5 }) |float, product| {
                        const expected: Int = @bitCast(product);
                        for ([_]u8{ 0, 0xff }) |padding| {
                            fillStack(padding);
                            try expect(multiply(float, 3).int == expected);
                            fillStack(padding);
                            try expect(extend(float, 3) == expected);

                            var int: Int align(16) = undefined;
                            write(&int, padding, product);
                            try expect(load(@ptrCast(&int)) == expected);

                            var s: Struct = .{ .int = 1, .other = 2 };
                            write(&s.int, padding, product);
                            try expect(getField(s) == expected);

                            var array: [2]Int = undefined;
                            write(&array[1], padding, product);
                            try expect(getElement(array, 1) == expected);

                            var optional: ?Int = 1;
                            write(&optional.?, padding, product);
                            try expect(getPayload(optional) == expected);
                        }
                    }
                }
            };
        }
    };
    try S.Test(u80).check();
    try S.Test(i80).check();
}

test "undefined bits above the fields are ignored" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(comptime U: type, comptime Int: type, comptime int: Int) !void {
            // Only the low bits belong to the value.
            var bytes: [2]u8 = .{ @as(u8, @as(@Int(.unsigned, @bitSizeOf(Int)), @bitCast(int))) | 0xf8, 0 };
            _ = &bytes;
            const items: [2]U = @as(*const [2]U, @ptrCast(&bytes)).*;
            try expect(toInt(U, Int, items, 0) == int);
            try expect(eql(U, items, 0, .{ .int = int }));
            try expect(!eql(U, items, 1, .{ .int = int }));
        }
        noinline fn toInt(comptime U: type, comptime Int: type, items: [2]U, index: usize) i32 {
            return @as(Int, @bitCast(items[index]));
        }
        noinline fn eql(comptime U: type, items: [2]U, index: usize, other: U) bool {
            return items[index] == other;
        }
    };
    try S.doTheTest(packed union(u3) { int: u3 }, u3, 5);
    try S.doTheTest(packed union(i3) { int: i3 }, i3, -3);
    try S.doTheTest(packed union(i3) { int: i3 }, i3, 3);
}
