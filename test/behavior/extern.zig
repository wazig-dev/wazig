const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;

test "anyopaque extern symbol" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const a = @extern(*anyopaque, .{ .name = "a_mystery_symbol" });
    const b: *i32 = @ptrCast(@alignCast(a));
    try expect(b.* == 1234);
}

export var a_mystery_symbol: i32 = 1234;

test "function extern symbol" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const a = @extern(*const fn () callconv(.c) i32, .{ .name = "a_mystery_function" });
    try expect(a() == 4567);
}

export fn a_mystery_function() i32 {
    return 4567;
}

test "function extern symbol matches extern decl" {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;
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

test "other externs are not null at comptime" {
    const variable: ?*const anyopaque = @extern(*const anyopaque, .{ .name = "a_mystery_symbol" });
    const function = @extern(?*const weak.Function, .{ .name = "a_mystery_function" });
    comptime {
        if (variable == null or function == null) unreachable;
        _ = function.?;
    }
}
