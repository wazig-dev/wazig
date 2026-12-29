const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;

test "exporting enum value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const E = enum(c_int) { one, two };
        const e: E = .two;
        comptime {
            @export(&e, .{ .name = "e" });
        }
    };
    try expect(S.e == .two);
}

test "exporting using namespace access" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Inner = struct {
            const x: u32 = 5;
        };
        comptime {
            @export(&Inner.x, .{ .name = "foo", .linkage = .strong });
        }
    };

    _ = S.Inner.x;
}

test "exporting comptime-known value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const x: u32 = 10;
    @export(&x, .{ .name = "exporting_comptime_known_value_foo" });
    const S = struct {
        extern const exporting_comptime_known_value_foo: u32;
    };
    try expect(S.exporting_comptime_known_value_foo == 10);
}

test "exporting many comptime-known values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    // Enough to make the linker enlarge its lists of symbols while it adds the exports, at least if this
    // file is compiled on its own.
    const count = 1000;
    const S = struct {
        const exported: [count]*const u32 = pointers: {
            @setEvalBranchQuota(1_000_000);
            var pointers: [count]*const u32 = undefined;
            for (&pointers, 0..) |*pointer, i| {
                const name = "exporting_many_" ++ .{ '0' + i / 100, '0' + i / 10 % 10, '0' + i % 10 };
                const x: u32 = 5000 + i;
                @export(&x, .{ .name = name });
                pointer.* = @extern(*const u32, .{ .name = name });
            }
            break :pointers pointers;
        };
    };
    for (&S.exported, 5000..) |pointer, expected| try expect(pointer.* == expected);
}

const NameOfLocal = struct {
    const exported: u32 = 1;
    var local: u32 = 2;
    const name = @typeName(NameOfLocal) ++ ".local";
    comptime {
        @export(&exported, .{ .name = name });
    }
};

test "exporting with the name of a declaration that is not exported" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    NameOfLocal.local += 1;
    try expect(NameOfLocal.local == 3);
    const exported = @extern(*const u32, .{ .name = NameOfLocal.name });
    try expect(exported.* == 1);
}

test "exporting a function with a section" {
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    if (builtin.object_format != .elf) return error.SkipZigTest;

    const S = struct {
        fn function() callconv(.c) u32 {
            return 1234;
        }
        comptime {
            @export(&function, .{ .name = "exported_function_with_section", .section = "exported_functions" });
            // Ignored, because the other one is strong.
            @export(&function, .{ .name = "exported_function_with_section", .section = "other_functions", .linkage = .weak });
        }
        extern fn exported_function_with_section() u32;
        extern const __start_exported_functions: u8;
        extern const __stop_exported_functions: u8;
    };
    try expect(S.exported_function_with_section() == 1234);
    try expect(@intFromPtr(&S.function) >= @intFromPtr(&S.__start_exported_functions));
    try expect(@intFromPtr(&S.function) < @intFromPtr(&S.__stop_exported_functions));
}
