const std = @import("std");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
const codegen = @import("../../codegen.zig");

pub const Class = enum {
    ignored,
    gar,
    far,
    /// See `codegen.floatMembers`.
    members,
    memory_gar,
    memory_gar_pair,
    address,
};

pub fn floatRegisterBits(target: *const std.Target) u8 {
    if (target.abi.float() == .soft) return 0;
    if (target.abi == .gnuf32 or target.abi == .muslf32) return 32;
    if (target.cpu.has(.loongarch, .d)) return 64;
    return if (target.cpu.has(.loongarch, .f)) 32 else 0;
}

pub fn classifyType(ty: Type, zcu: *Zcu) Class {
    return Classifier.init(zcu).classifyType(ty);
}

/// For variadic arguments, and if there are not enough FARs.
pub fn classifyTypeForGars(ty: Type, zcu: *Zcu) Class {
    var classifier: Classifier = .init(zcu);
    classifier.frlen = 0;
    return classifier.classifyType(ty);
}

const Classifier = struct {
    zcu: *Zcu,
    target: *const std.Target,
    grlen: u8,
    frlen: u8,

    fn init(zcu: *Zcu) Classifier {
        const target = zcu.getTarget();
        return .{
            .zcu = zcu,
            .target = target,
            .grlen = switch (target.cpu.arch) {
                else => unreachable,
                .loongarch32 => 32,
                .loongarch64 => 64,
            },
            .frlen = floatRegisterBits(target),
        };
    }

    fn classifyType(c: Classifier, ty: Type) Class {
        switch (ty.zigTypeTag(c.zcu)) {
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
            .void, .noreturn => return .ignored,
            .bool => return .gar,
            .int, .@"enum" => {
                const bits = ty.intInfo(c.zcu).bits;
                if (bits == 0) return .ignored;
                if (bits <= c.grlen) return .gar;
                if (bits <= 2 * c.grlen) return .memory_gar_pair;
                return .address;
            },
            .float => {
                const bits = ty.floatBits(c.target);
                if (bits <= c.frlen) return .far;
                if (bits <= c.grlen) return .gar;
                if (bits <= 2 * c.grlen) return .memory_gar_pair;
                return .address;
            },
            .pointer, .optional => return .gar,
            .array, .@"struct" => {
                if (ty.zigTypeTag(c.zcu) == .@"struct" and ty.containerLayout(c.zcu) == .@"packed") {
                    return c.classifyType(ty.backingIntType(c.zcu));
                }
                var members: [2]codegen.FlattenedItem = undefined;
                if (codegen.floatMembers(&members, ty, c.zcu, c.frlen) != null) return .members;
            },
            .@"union" => switch (ty.containerLayout(c.zcu)) {
                .auto => unreachable,
                .@"extern" => {},
                .@"packed" => return c.classifyType(ty.backingIntType(c.zcu)),
            },
            .vector => {},
        }
        const size = ty.abiSize(c.zcu);
        if (size <= @divExact(c.grlen, 8)) return .memory_gar;
        if (size <= @divExact(2 * c.grlen, 8)) return .memory_gar_pair;
        return .address;
    }
};
