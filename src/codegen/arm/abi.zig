const std = @import("std");
const assert = std.debug.assert;
const RegisterManagerFn = @import("../../register_manager.zig").RegisterManager;
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
const codegen = @import("../../codegen.zig");

pub const Class = union(enum) {
    memory,
    byval,
    i32_array: u8,
    i64_array: u8,

    fn arrSize(total_size: u64, arr_size: u64) Class {
        const count = @as(u8, @intCast(std.mem.alignForward(u64, total_size, arr_size) / arr_size));
        if (arr_size == 32) {
            return .{ .i32_array = count };
        } else {
            return .{ .i64_array = count };
        }
    }
};

pub const Context = enum { ret, arg };

/// The number of floats in a struct or union that `.arm_aapcs_vfp` passes in registers for floats.
pub fn floatCount(ty: Type, zcu: *Zcu) ?u8 {
    switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union" => {},
        else => return null,
    }
    const floats = codegen.homogeneousFloats(ty, zcu) orelse return null;
    if (floats.count == 0 or floats.count > 4) return null;
    return switch (floats.ty.floatBits(zcu.getTarget())) {
        32, 64 => @intCast(floats.count),
        else => null,
    };
}

/// `.arm_aapcs_vfp` passes some structs in registers for floats, see `floatCount`.
pub fn classifyType(ty: Type, zcu: *Zcu, ctx: Context) Class {
    assert(ty.hasRuntimeBits(zcu));

    const max_byval_size = 512;
    switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union" => {
            if (ty.containerLayout(zcu) == .@"packed") {
                if (ty.bitSize(zcu) > 64) return .memory;
                return .byval;
            }
            const bit_size = ty.abiSize(zcu) * 8;
            if (bit_size > max_byval_size) return .memory;
            return Class.arrSize(bit_size, if (ty.abiAlignment(zcu).compare(.gt, .@"4")) 64 else 32);
        },
        .bool => return .byval,
        .int => {
            if (ctx == .ret and ty.intInfo(zcu).bits > 64) return .memory;
            return .byval;
        },
        .float => return switch (ty.floatBits(zcu.getTarget())) {
            else => unreachable,
            16, 32, 64 => .byval,
            80, 128 => .{ .i64_array = 2 },
        },
        .@"enum", .error_set => {
            const bit_size = ty.bitSize(zcu);
            if (bit_size > 64) return .memory;
            return .byval;
        },
        .vector => {
            const bit_size = ty.bitSize(zcu);
            // TODO is this controlled by a cpu feature?
            if (ctx == .ret and bit_size > 128) return .memory;
            if (bit_size > 512) return .memory;
            return .byval;
        },
        .optional => {
            assert(ty.isPtrLikeOptional(zcu));
            return .byval;
        },
        .pointer => {
            assert(!ty.isSlice(zcu));
            return .byval;
        },
        .error_union,
        .frame,
        .@"anyframe",
        .noreturn,
        .void,
        .type,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .@"fn",
        .@"opaque",
        .spirv,
        .enum_literal,
        .array,
        => unreachable,
    }
}
