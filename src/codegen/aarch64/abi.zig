const assert = std.debug.assert;
const std = @import("std");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
const codegen = @import("../../codegen.zig");

pub const Class = union(enum) {
    memory,
    byval,
    integer,
    double_integer,
    float_array: u8,
};

/// Without `float_array`.
pub fn classifyTypeForIntRegisters(ty: Type, zcu: *Zcu) Class {
    const class = classifyType(ty, zcu);
    if (class != .float_array) return class;
    const size = ty.abiSize(zcu);
    if (size > 16) return .memory;
    return if (size > 8) .double_integer else .integer;
}

/// For `float_array` the second element will be the amount of floats.
pub fn classifyType(ty: Type, zcu: *Zcu) Class {
    assert(ty.hasRuntimeBits(zcu));

    switch (ty.zigTypeTag(zcu)) {
        .@"struct" => {
            if (ty.containerLayout(zcu) == .@"packed") return .byval;
            if (codegen.homogeneousFloats(ty, zcu)) |floats| {
                if (floats.count <= 4) return .{ .float_array = @intCast(floats.count) };
            }

            const bit_size = ty.abiSize(zcu) * 8;
            if (bit_size > 128) return .memory;
            if (bit_size > 64) return .double_integer;
            return .integer;
        },
        .@"union" => {
            if (ty.containerLayout(zcu) == .@"packed") return .byval;
            if (codegen.homogeneousFloats(ty, zcu)) |floats| {
                if (floats.count <= 4) return .{ .float_array = @intCast(floats.count) };
            }

            const bit_size = ty.abiSize(zcu) * 8;
            if (bit_size > 128) return .memory;
            if (bit_size > 64) return .double_integer;
            return .integer;
        },
        .int, .@"enum", .error_set, .bool => return .byval,
        .float => return switch (ty.floatBits(zcu.getTarget())) {
            else => unreachable,
            16, 32, 64, 128 => .byval,
            80 => .double_integer,
        },
        .vector => {
            const bit_size = ty.bitSize(zcu);
            // TODO is this controlled by a cpu feature?
            if (bit_size > 128) return .memory;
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
