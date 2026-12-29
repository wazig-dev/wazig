//! Classifies Zig types to follow the C-ABI for Wasm.
//! The convention for Wasm's C-ABI can be found at the tool-conventions repo:
//! https://github.com/WebAssembly/tool-conventions/blob/main/BasicCABI.md
//! When not targeting the C-ABI, Zig is allowed to do derail from this convention.
//! Note: Above mentioned document is not an official specification, therefore called a convention.

const std = @import("std");
const Target = std.Target;
const assert = std.debug.assert;

const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");

/// Describes how the Wasm backend represents a C ABI value.
pub const Class = union(enum) {
    direct: Type,
    double_i64,
    indirect,
    /// A vector of less than 16 bytes, in the low lanes of a `v128`.
    small_vector,
    /// A vector of `bool` as a `v128` with one lane for each element. Only the lowest bit of a lane is defined.
    bool_vector,
    /// Several values of the same type. For `bool`, only the lowest bit of a value is defined. A result with
    /// more than one value is in memory, unless the calling convention is `wasm_multivalue`.
    unrolled: struct {
        elem_type: Type,
        len: u32,
    },
};

pub const LlvmClass = union(enum) {
    direct: Type,
    indirect,
};

pub const max_multivalue_param_fields = 2;
pub const max_multivalue_param_wasm_vals = 32;
pub const max_multivalue_return_fields = 100;
pub const max_multivalue_return_wasm_vals = max_multivalue_return_fields * 2;

pub const MultiValueField = struct {
    offset: u32,
    ty: Type,
};

pub const MultiValueParamClass = union(enum) {
    direct: Type,
    double_i64,
    fields: struct {
        len: u8,
        items: [max_multivalue_param_wasm_vals]MultiValueField,
    },
    indirect,
    small_vector,
    bool_vector,
    unrolled: struct {
        elem_type: Type,
        len: u32,
    },
};

pub const MultiValueReturnClass = union(enum) {
    direct: Type,
    fields: struct {
        len: u8,
        items: [max_multivalue_return_wasm_vals]MultiValueField,
    },
    indirect,
    small_vector,
    bool_vector,
    unrolled: struct {
        elem_type: Type,
        len: u32,
    },
};

fn collectMultiValueStructFields(
    ty: Type,
    zcu: *const Zcu,
    target: *const Target,
    max_scalar_fields: usize,
    items: []MultiValueField,
    wasm_count: *usize,
    scalar_field_count: *usize,
) bool {
    const ip = &zcu.intern_pool;
    const struct_type = zcu.typeToStruct(ty).?;
    if (struct_type.layout != .@"extern") return false;
    for (struct_type.field_types.get(ip), 0..) |field_ty_index, field_index| {
        const field_ty: Type = .fromInterned(field_ty_index);
        if (!field_ty.hasRuntimeBits(zcu)) continue;

        const field_align = struct_type.field_aligns.getOrNone(ip, field_index);
        if (field_align != .none and field_align.compareStrict(.gt, field_ty.abiAlignment(zcu))) {
            return false;
        }
        if (field_ty.zigTypeTag(zcu) == .@"union" and zcu.typeToUnion(field_ty).?.layout != .@"packed") {
            return false;
        }
        const field_off: u32 = @intCast(ty.structFieldOffset(field_index, zcu));
        switch (classifyType(field_ty, zcu, target)) {
            .direct => |scalar_ty| {
                scalar_field_count.* += 1;
                if (scalar_field_count.* > max_scalar_fields) return false;
                if (wasm_count.* >= items.len) return false;
                items[wasm_count.*] = .{ .offset = field_off, .ty = scalar_ty };
                wasm_count.* += 1;
            },
            .double_i64 => {
                scalar_field_count.* += 1;
                if (scalar_field_count.* > max_scalar_fields) return false;
                if (wasm_count.* + 2 > items.len) return false;
                items[wasm_count.*] = .{ .offset = field_off, .ty = .u64 };
                items[wasm_count.* + 1] = .{ .offset = field_off + 8, .ty = .u64 };
                wasm_count.* += 2;
            },
            .unrolled => |vec| {
                scalar_field_count.* += 1;
                if (scalar_field_count.* > max_scalar_fields) return false;
                if (wasm_count.* + vec.len > items.len) return false;
                const elem_size: u32 = @intCast(vec.elem_type.abiSize(zcu));
                for (0..vec.len) |idx| {
                    items[wasm_count.*] = .{
                        .offset = field_off + @as(u32, @intCast(idx)) * elem_size,
                        .ty = vec.elem_type,
                    };
                    wasm_count.* += 1;
                }
            },
            .small_vector, .bool_vector, .indirect => return false,
        }
    }
    return true;
}

pub fn classifyParamMultiValue(ty: Type, zcu: *const Zcu, target: *const Target) MultiValueParamClass {
    switch (classifyType(ty, zcu, target)) {
        .direct => |scalar_ty| return .{ .direct = scalar_ty },
        .double_i64 => return .double_i64,
        .small_vector => return .small_vector,
        .bool_vector => return .bool_vector,
        .unrolled => |vec| return .{ .unrolled = .{ .elem_type = vec.elem_type, .len = vec.len } },
        .indirect => {},
    }

    if (ty.zigTypeTag(zcu) == .@"struct" and zcu.typeToStruct(ty).?.layout == .@"extern") {
        var items: [max_multivalue_param_wasm_vals]MultiValueField = undefined;
        var wasm_count: usize = 0;
        var scalar_field_count: usize = 0;
        if (collectMultiValueStructFields(
            ty,
            zcu,
            target,
            max_multivalue_param_fields,
            &items,
            &wasm_count,
            &scalar_field_count,
        ) and scalar_field_count == max_multivalue_param_fields) {
            if (wasm_count == 2 and items[0].offset == 0 and items[1].offset == 8 and
                items[0].ty.toIntern() == .u64_type and items[1].ty.toIntern() == .u64_type)
            {
                return .double_i64;
            }
            return .{ .fields = .{
                .len = @intCast(wasm_count),
                .items = items,
            } };
        }
    }

    return .indirect;
}

pub fn classifyReturnMultiValue(ty: Type, zcu: *const Zcu, target: *const Target) MultiValueReturnClass {
    switch (classifyType(ty, zcu, target)) {
        .direct => |scalar_ty| return .{ .direct = scalar_ty },
        .double_i64 => {
            var items: [max_multivalue_return_wasm_vals]MultiValueField = undefined;
            items[0] = .{ .offset = 0, .ty = .u64 };
            items[1] = .{ .offset = 8, .ty = .u64 };
            return .{ .fields = .{
                .len = 2,
                .items = items,
            } };
        },
        .small_vector => return .small_vector,
        .bool_vector => return .bool_vector,
        .unrolled => |vec| return .{ .unrolled = .{ .elem_type = vec.elem_type, .len = vec.len } },
        .indirect => {},
    }

    if (ty.zigTypeTag(zcu) == .@"struct" and zcu.typeToStruct(ty).?.layout == .@"extern") {
        var items: [max_multivalue_return_wasm_vals]MultiValueField = undefined;
        var wasm_count: usize = 0;
        var scalar_field_count: usize = 0;
        if (collectMultiValueStructFields(
            ty,
            zcu,
            target,
            max_multivalue_return_fields,
            &items,
            &wasm_count,
            &scalar_field_count,
        ) and scalar_field_count >= 1 and scalar_field_count <= max_multivalue_return_fields and wasm_count > 0) {
            if (wasm_count == 1 and items[0].offset == 0) {
                return .{ .direct = items[0].ty };
            }
            return .{ .fields = .{
                .len = @intCast(wasm_count),
                .items = items,
            } };
        }
    }

    return .indirect;
}

pub fn classifyType(ty: Type, zcu: *const Zcu, target: *const Target) Class {
    if (ty.zigTypeTag(zcu) == .vector) return classifyVector(ty, zcu, target);

    return switch (classifyTypeForLlvm(ty, zcu)) {
        .direct => |scalar_ty| if (scalar_ty.zigTypeTag(zcu) == .vector)
            classifyType(scalar_ty, zcu, target)
        else if (scalar_ty.bitSize(zcu) > 64)
            .double_i64
        else
            .{ .direct = scalar_ty },
        .indirect => .indirect,
    };
}

/// Whether C stores a value of this type with one bit for each element. Zig code from this backend uses one byte.
pub fn isBoolVector(ty: Type, zcu: *const Zcu) bool {
    return ty.zigTypeTag(zcu) == .vector and ty.childType(zcu).toIntern() == .bool_type;
}

/// Clang passes vectors to LLVM as they are, so this follows how LLVM splits or widens them.
fn classifyVector(ty: Type, zcu: *const Zcu, target: *const Target) Class {
    const elem_type = ty.childType(zcu);
    const elem_bits = elem_type.bitSize(zcu);
    const len = ty.vectorLen(zcu);
    if (isBoolVector(ty, zcu) and target.cpu.has(.wasm, .simd128)) switch (len) {
        2, 4, 8, 16 => return .bool_vector,
        else => {},
    };
    switch (elem_bits) {
        8, 16, 32, 64 => if (target.cpu.has(.wasm, .simd128)) {
            const widened_bits = std.math.ceilPowerOfTwoAssert(u64, len) * elem_bits;
            if (std.math.isPowerOfTwo(len) and widened_bits > 128) return .{ .unrolled = .{
                .elem_type = .vector_16_u8,
                .len = @intCast(@divExact(widened_bits, 128)),
            } };
            if (ty.bitSize(zcu) == 128) return .{ .direct = ty };
            // LLVM widens other lengths only once, to the next power of two.
            if (std.math.isPowerOfTwo(len) or widened_bits == 128) return .small_vector;
        },
        // C has only elements of 128 bits here. Others just have to work between functions of this backend.
        else => if (elem_bits > 64) return .{ .unrolled = .{
            .elem_type = .u64,
            .len = len *| @as(u32, @intCast(@divExact(elem_type.abiSize(zcu), 8))),
        } },
    }
    return .{ .unrolled = .{ .elem_type = elem_type, .len = len } };
}

/// Classifies a struct or union with a single field. An array with one element counts as that element.
fn classifySingleField(aggregate_ty: Type, field_ty: Type, zcu: *const Zcu) LlvmClass {
    var ty = field_ty;
    while (ty.zigTypeTag(zcu) == .array and ty.arrayLenIncludingSentinel(zcu) == 1) ty = ty.childType(zcu);
    const class = classifyTypeForLlvm(ty, zcu);
    return switch (class) {
        .direct => |scalar_ty| if (scalar_ty.abiSize(zcu) == aggregate_ty.abiSize(zcu)) class else .indirect,
        .indirect => .indirect,
    };
}

pub fn classifyTypeForLlvm(ty: Type, zcu: *const Zcu) LlvmClass {
    const ip = &zcu.intern_pool;
    assert(ty.hasRuntimeBits(zcu));
    switch (ty.zigTypeTag(zcu)) {
        .int, .@"enum", .error_set => return .{ .direct = ty },
        .float => return switch (ty.floatBits(zcu.getTarget())) {
            else => unreachable,
            16, 32, 64, 128 => .{ .direct = ty },
            80 => .indirect,
        },
        .bool => return .{ .direct = ty },
        .vector => return .{ .direct = ty },
        .array => return .indirect,
        .optional => {
            assert(ty.isPtrLikeOptional(zcu));
            return .{ .direct = ty };
        },
        .pointer => {
            assert(!ty.isSlice(zcu));
            return .{ .direct = ty };
        },
        .@"struct" => {
            const struct_type = zcu.typeToStruct(ty).?;
            switch (struct_type.layout) {
                .auto => unreachable,
                .@"packed" => return .{ .direct = ty },
                .@"extern" => {},
            }
            var opt_single_field_ty: ?Type = null;
            for (struct_type.field_types.get(ip), 0..) |field_ty_index, field_index| {
                const field_ty: Type = .fromInterned(field_ty_index);
                if (!field_ty.hasRuntimeBits(zcu)) continue;

                if (opt_single_field_ty != null) {
                    return .indirect;
                }

                const field_align = struct_type.field_aligns.getOrNone(ip, field_index);
                if (field_align != .none and field_align.compareStrict(.gt, field_ty.abiAlignment(zcu))) {
                    return .indirect;
                }
                opt_single_field_ty = field_ty;
            }
            return classifySingleField(ty, opt_single_field_ty.?, zcu);
        },
        .@"union" => {
            const union_obj = zcu.typeToUnion(ty).?;
            if (union_obj.layout == .@"packed") {
                return .{ .direct = ty };
            }
            const layout = ty.unionGetLayout(zcu);
            assert(layout.tag_size == 0);
            var opt_single_field_ty: ?Type = null;
            for (union_obj.field_types.get(ip)) |field_ty_index| {
                const field_ty: Type = .fromInterned(field_ty_index);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                if (opt_single_field_ty != null) return .indirect;
                opt_single_field_ty = field_ty;
            }
            return classifySingleField(ty, opt_single_field_ty.?, zcu);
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
        => unreachable,
    }
}
