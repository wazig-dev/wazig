const assert = std.debug.assert;
const std = @import("std");
const InternPool = @import("../../InternPool.zig");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");

pub const Context = enum { ret, arg };

pub const Class = enum {
    none,
    double_or_float,
    vector,
    simple,
    simple_aggregate,
    pointer,
};

pub fn classifyType(ty: Type, context: Context, zcu: *Zcu) Class {
    tag: switch (ty.zigTypeTag(zcu)) {
        .type,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .error_union,
        .error_set,
        .@"fn",
        .@"opaque",
        .frame,
        .@"anyframe",
        .enum_literal,
        .spirv,
        => unreachable,
        .void, .noreturn => return .none,
        .bool => return .simple,
        .int, .@"enum" => return switch (ty.intInfo(zcu).bits) {
            0 => .none,
            1...64 => .simple,
            else => .pointer,
        },
        .float => switch (ty.floatBits(zcu.getTarget())) {
            else => unreachable,
            16, 32, 64 => return .double_or_float,
            80 => {},
            128 => return .pointer,
        },
        .pointer, .optional => return .simple,
        .array => {},
        .@"struct", .@"union" => |tag| switch (ty.containerLayout(zcu)) {
            .auto => unreachable,
            // A union with a float is not passed like the float.
            .@"extern" => if (tag == .@"struct") switch (context) {
                .ret => {},
                .arg => {
                    const size = ty.abiSize(zcu);
                    if (size > 8) break :tag;
                    var class: Class = .none;
                    var field_size: u64 = 0;
                    for (0..ty.structFieldCount(zcu)) |field_index| {
                        if (ty.structFieldIsComptime(field_index, zcu)) continue;
                        const field_ty = ty.fieldType(field_index, zcu);
                        const field_class = classifyType(field_ty, context, zcu);
                        if (field_class == .none) continue;
                        if (class != .none) break :tag;
                        class = field_class;
                        field_size = field_ty.abiSize(zcu);
                    }
                    // An integer with more alignment than its type is not passed like the integer.
                    if (class == .simple and field_size != size) break :tag;
                    return class;
                },
            },
            .@"packed" => return classifyType(ty.backingIntType(zcu), context, zcu),
        },
        .vector => return if (ty.abiSize(zcu) <= 16) .vector else .pointer,
    }
    return switch (ty.abiSize(zcu)) {
        0 => .none,
        1, 2, 4, 8 => switch (context) {
            .ret => .pointer,
            .arg => .simple_aggregate,
        },
        else => .pointer,
    };
}
