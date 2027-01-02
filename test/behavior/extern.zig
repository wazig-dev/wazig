const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;

test "anyopaque extern symbol" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const a = @extern(*anyopaque, .{ .name = "a_mystery_symbol" });
    const b: *i32 = @ptrCast(@alignCast(a));
    try expect(b.* == 1234);
}

export var a_mystery_symbol: i32 = 1234;

test "function extern symbol" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const a = @extern(*const fn () callconv(.c) i32, .{ .name = "a_mystery_function" });
    try expect(a() == 4567);
}

export fn a_mystery_function() i32 {
    return 4567;
}

test "function extern symbol matches extern decl" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        extern fn another_mystery_function() u32;
        const same_thing = @extern(*const fn () callconv(.c) u32, .{ .name = "another_mystery_function" });
    };
    try expect(S.another_mystery_function() == 12345);
    try expect(S.same_thing() == 12345);
}

export fn another_mystery_function() u32 {
    return 12345;
}

extern fn c_extern_function() [*c]u32;

test "coerce extern function types" {
    const S = struct {
        export fn c_extern_function() [*c]u32 {
            return null;
        }
    };
    _ = S;

    _ = @as(fn () callconv(.c) ?*u32, c_extern_function);
}

fn a_function(func: fn () callconv(.c) void) void {
    _ = func;
}

test "pass extern function to function" {
    a_function(struct {
        extern fn an_extern_function() void;
    }.an_extern_function);
    a_function(@extern(*const fn () callconv(.c) void, .{ .name = "an_extern_function" }).*);
}

export fn an_extern_function() void {}

test "@extern binds to strong @export over weak @export" {
    const sym_name = "extern_binds_to_strong_export_over_weak_export";

    const weak_0: u8 = 42;
    const strong: u8 = 123;
    const weak_1: u8 = 255;

    @export(&weak_0, .{ .name = sym_name, .linkage = .weak });
    @export(&strong, .{ .name = sym_name, .linkage = .strong });
    @export(&weak_1, .{ .name = sym_name, .linkage = .weak });

    const extern_ptr = @extern(*const u8, .{ .name = sym_name });
    try expect(extern_ptr.* == strong);
}

const Aggregate = extern struct { a: u8, b: u16, c: u32, d: [3]u64, e: [3]u8 };
export var a_mystery_aggregate: Aggregate = .{ .a = 1, .b = 2, .c = 3, .d = .{ 4, 5, 6 }, .e = .{ 7, 8, 9 } };
export var a_mystery_array: [5000]u8 = @splat(0);

test "elements and fields of extern variables" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const aggregate = @extern(*Aggregate, .{ .name = "a_mystery_aggregate" });
        const array = @extern(*[5000]u8, .{ .name = "a_mystery_array" });
        const middle: [*]u8 = array[4096..].ptr;
        const pointers = [_]*u8{ &aggregate.a, &aggregate.e[2], &array[9], &middle[1], &(middle - 1)[0] };
        var slice: []u8 = array[4093..4096];

        noinline fn sum(values: [3]u64) u64 {
            return values[0] + values[1] * 10 + values[2] * 100;
        }
    };
    try expect(S.aggregate.a == 1);
    try expect(S.aggregate.b == 2);
    try expect(S.aggregate.c == 3);
    try expect(S.aggregate.d[1] == 5);
    try expect(S.sum(S.aggregate.d) == 654);
    try expect(S.aggregate.e[2] == 9);

    S.aggregate.b = 20;
    S.aggregate.c += 27;
    S.aggregate.d[2] = 60;
    S.aggregate.e[1] = 80;
    try expect(a_mystery_aggregate.a == 1 and a_mystery_aggregate.b == 20 and a_mystery_aggregate.c == 30);
    try expect(a_mystery_aggregate.d[1] == 5 and a_mystery_aggregate.d[2] == 60);
    try expect(a_mystery_aggregate.e[0] == 7 and a_mystery_aggregate.e[1] == 80);

    for (&a_mystery_array, 0..) |*elem, i| elem.* = @truncate(i);
    try expect(S.array[1] == 1 and S.array[8] == 8 and S.array[4095] == 0xff and S.array[4097] == 1);
    try expect(S.middle[3] == 3 and (S.middle - 3)[0] == 0xfd);
    @memcpy(S.array[100..103], S.array[4200..4203]);
    try expect(std.mem.eql(u8, a_mystery_array[100..103], &.{ 104, 105, 106 }));
    for (S.pointers, [_]u8{ 1, 9, 9, 1, 0xff }) |pointer, value| try expect(pointer.* == value);
    try expect(std.mem.eql(u8, S.slice, &.{ 0xfd, 0xfe, 0xff }));
}

const weak = struct {
    const Function = fn () callconv(.c) i32;
    const defined = @extern(?*const Function, .{ .name = "a_mystery_function", .linkage = .weak });
    const missing = @extern(?*const Function, .{ .name = "a_missing_function", .linkage = .weak });
    const missing_variable = @extern(?*const i32, .{ .name = "a_missing_variable", .linkage = .weak });
    const other_missing_variable = @extern([*c]const i32, .{ .name = "another_missing_variable", .linkage = .weak });
};

test "weak externs in constants can be null" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    // Not all linkers for these formats accept weak symbols that nothing defines.
    if (builtin.object_format == .macho) return error.SkipZigTest;
    if (builtin.object_format == .elf and builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c and builtin.abi == .msvc) return error.SkipZigTest;

    try expect(weak.defined != null);
    try expect(weak.defined.?() == 4567);
    try expect((weak.defined orelse return error.Undefined)() == 4567);

    try expect(weak.missing == null);
    try expect((if (weak.missing) |function| function() else 1) == 1);
    try expect(weak.missing_variable == null);
    try expect(weak.other_missing_variable == null);
    try expect(weak.missing_variable == weak.other_missing_variable);
    try expect(switch (weak.other_missing_variable) {
        null => true,
        else => false,
    });
    try expect(switch (@as([*c]const i32, null)) {
        weak.other_missing_variable => true,
        else => false,
    });

    const Pointer = ?*const i32;
    const nested: ??*const i32 = @as(Pointer, weak.missing_variable);
    try expect(nested != null);
    try expect(nested == @as(??*const i32, @as(Pointer, weak.other_missing_variable)));

    const vector: @Vector(2, Pointer) = .{ weak.missing_variable, &a_constant };
    const nulls: @Vector(2, Pointer) = @splat(null);
    try expect((vector == nulls)[0] and !(vector == nulls)[1]);
}

const a_constant: i32 = 1;

test "hidden weak externs with an address relative to the code can be null" {
    if (builtin.zig_backend != .stage2_aarch64 or builtin.object_format != .elf) return error.SkipZigTest;

    const S = struct {
        noinline fn variable() ?*const i32 {
            return @extern(?*const i32, .{
                .name = "a_missing_hidden_variable",
                .linkage = .weak,
                .visibility = .hidden,
                .relocation = .pcrel,
            });
        }
        noinline fn function() ?*const weak.Function {
            return @extern(?*const weak.Function, .{
                .name = "a_missing_hidden_function",
                .linkage = .weak,
                .visibility = .hidden,
                .relocation = .pcrel,
            });
        }
    };
    try expect(S.variable() == null);
    try expect(S.function() == null);
}

test "other externs are not null at comptime" {
    const variable: ?*const anyopaque = @extern(*const anyopaque, .{ .name = "a_mystery_symbol" });
    const function = @extern(?*const weak.Function, .{ .name = "a_mystery_function" });
    comptime {
        if (variable == null or function == null) unreachable;
        _ = function.?;
    }
}
