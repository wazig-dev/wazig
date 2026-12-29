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
    const target = zcu.getTarget();
    const is_soft_float = target.abi.float() == .soft or target.cpu.has(.s390x, .soft_float);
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
        .float => switch (ty.floatBits(target)) {
            else => unreachable,
            16, 32, 64 => return if (is_soft_float) .simple else .double_or_float,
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
                    var single_field_ty: ?Type = null;
                    for (0..ty.structFieldCount(zcu)) |field_index| {
                        if (ty.structFieldIsComptime(field_index, zcu)) continue;
                        const field_ty = ty.fieldType(field_index, zcu);
                        if (field_ty.zigTypeTag(zcu) == .void) continue; // C has no such fields.
                        // Clang also counts an empty struct or array.
                        if (single_field_ty != null) break :tag;
                        single_field_ty = field_ty;
                    }
                    const class = classifyType(single_field_ty orelse return .none, context, zcu);
                    // With padding, only a float is passed like the field.
                    return switch (class) {
                        .none, .pointer => class,
                        .double_or_float => if (ty.abiSize(zcu) <= 8) class else .pointer,
                        .vector, .simple, .simple_aggregate => break :tag,
                    };
                },
            },
            .@"packed" => return classifyType(ty.backingIntType(zcu), context, zcu),
        },
        .vector => return if (ty.abiSize(zcu) <= 16 and !is_soft_float and target.cpu.has(.s390x, .vector)) .vector else .pointer,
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
