//! Compares two worlds that a component gets together. Like `Resolve::merge_worlds` of wit-parser, this wants that
//! what both import, or both export, is the same, and allows one to have functions that the other lacks. It also
//! compares the types, while wit-parser takes those of one of the worlds.
//!
//! The component only imports the newest one of compatible versions of an interface, so these have to be the same, too.

const WorldComparison = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const ctypes = @import("types.zig");
const extern_name = @import("extern_name.zig");
const metadata_decode = @import("wit/metadata_decode.zig");
const DecodedWorld = metadata_decode.DecodedWorld;
const WorldExtern = metadata_decode.WorldExtern;
const root_name = metadata_decode.root_name;

arena: Allocator,
/// From `DecodedWorld.externsWithRoot`.
externs: [2][]const WorldExtern,
/// Pairs of types that are the same, if nothing else differs.
compared: std.AutoHashMapUnmanaged([2]Slot, void) = .empty,

const Slot = struct { ext: usize, slot: u32 };

/// A function or a type of an interface, or of the world itself, whose interface is `root_name`.
pub const Item = struct {
    /// Its name in each of the worlds, which can have different versions.
    interfaces: [2][]const u8,
    name: []const u8,
};

pub const Versions = enum { same, other_compatible };

pub fn init(arena: Allocator, a: DecodedWorld, b: DecodedWorld) Allocator.Error!WorldComparison {
    return .{ .arena = arena, .externs = .{ try a.externsWithRoot(arena), try b.externsWithRoot(arena) } };
}

/// Finds something that both worlds import, or both export, and define differently. With `.other_compatible`, both
/// worlds can be the same one.
pub fn findConflict(c: *WorldComparison, versions: Versions) error{ OutOfMemory, InvalidComponentType }!?Item {
    const a_externs, const b_externs = c.externs;
    for (a_externs, 0..) |a, a_idx| {
        if (versions == .same and isOtherKind(b_externs, a.is_export, a.qualified_name, .interface))
            return .{ .interfaces = @splat(root_name), .name = a.qualified_name };
        for (b_externs, 0..) |b, b_idx| {
            if (a.is_export != b.is_export) continue;
            const has_same_name = std.mem.eql(u8, a.qualified_name, b.qualified_name);
            switch (versions) {
                .same => if (!has_same_name) continue,
                .other_compatible => if (has_same_name or a.is_export or
                    !extern_name.isCompatible(a.qualified_name, b.qualified_name)) continue,
            }
            const interfaces = .{ a.qualified_name, b.qualified_name };
            const is_root = std.mem.eql(u8, a.qualified_name, root_name);
            for (a.funcs) |a_func| {
                const conflict: Item = .{ .interfaces = interfaces, .name = a_func.name };
                if (if (is_root) isOtherKind(b_externs, a.is_export, a_func.name, .func) else hasOtherItem(b, a_func.name, .func)) return conflict;
                const b_func = for (b.funcs) |func| {
                    if (std.mem.eql(u8, func.name, a_func.name)) break func;
                } else continue;
                if (!try c.sameFunc(a_idx, a_func.sig, b_idx, b_func.sig)) return conflict;
            }
            // The types of the world itself are imports.
            if (is_root and a.is_export) continue;
            for (a.type_slots, 0..) |type_slot, slot| {
                const name = typeName(type_slot) orelse continue;
                const conflict: Item = .{ .interfaces = interfaces, .name = name };
                if (if (is_root) isOtherKind(b_externs, a.is_export, name, .type) else hasOtherItem(b, name, .type)) return conflict;
                const b_slot = findType(b, name) orelse continue;
                if (!try c.sameType(a_idx, .{ .type_idx = @intCast(slot) }, b_idx, .{ .type_idx = b_slot })) return conflict;
            }
        }
    }
    return null;
}

const Kind = enum { interface, func, type };

/// Whether the world has something else than `kind` with this name.
fn isOtherKind(externs: []const WorldExtern, is_export: bool, name: []const u8, kind: Kind) bool {
    for (externs) |ext| {
        if (ext.is_export != is_export) continue;
        if (kind != .interface and std.mem.eql(u8, ext.qualified_name, uniqueName(name))) return true;
        if (std.mem.eql(u8, ext.qualified_name, root_name) and hasOtherItem(ext, name, kind)) return true;
    }
    return false;
}

/// Whether the interface, or the world itself, has a function or a type that can't be there together with `name`. They
/// share their names, and upper and lower case are the same.
fn hasOtherItem(ext: WorldExtern, name: []const u8, kind: Kind) bool {
    for (ext.funcs) |func| {
        if (kind == .func and std.mem.eql(u8, func.name, name)) continue;
        if (std.ascii.eqlIgnoreCase(uniqueName(func.name), uniqueName(name))) return true;
    }
    // The types of the world itself are imports.
    if (ext.is_export and std.mem.eql(u8, ext.qualified_name, root_name)) return false;
    return for (ext.type_slots) |slot| {
        const type_name = typeName(slot) orelse continue;
        if (kind == .type and std.mem.eql(u8, type_name, name)) continue;
        if (std.ascii.eqlIgnoreCase(type_name, uniqueName(name))) break true;
    } else false;
}

/// A resource can't have a method and a static function with the same name. A getter shares its name only with its setter.
fn uniqueName(name: []const u8) []const u8 {
    const label = std.mem.cutPrefix(u8, name, "[method]") orelse std.mem.cutPrefix(u8, name, "[static]") orelse name;
    return std.mem.cutPrefix(u8, label, "[get]") orelse label;
}

pub fn typeName(slot: metadata_decode.TypeSlot) ?[]const u8 {
    return switch (slot) {
        .export_eq => |named| named.name,
        .sub_resource => |name| name,
        else => null,
    };
}

pub fn findType(ext: WorldExtern, name: []const u8) ?u32 {
    return for (ext.type_slots, 0..) |slot, i| {
        if (std.mem.eql(u8, typeName(slot) orelse continue, name)) break @intCast(i);
    } else null;
}

const Error = error{ OutOfMemory, InvalidComponentType };

fn sameFunc(c: *WorldComparison, a_ext: usize, a: ctypes.FuncType, b_ext: usize, b: ctypes.FuncType) Error!bool {
    if (a.is_async != b.is_async or std.meta.activeTag(a.results) != b.results) return false;
    if (!try c.sameNamed(a_ext, a.params, b_ext, b.params)) return false;
    return switch (a.results) {
        .none => true,
        .unnamed => |result| c.sameType(a_ext, result, b_ext, b.results.unnamed),
        .named => |results| c.sameNamed(a_ext, results, b_ext, b.results.named),
    };
}

/// Parameters, or the fields of a record.
fn sameNamed(c: *WorldComparison, a_ext: usize, a: anytype, b_ext: usize, b: @TypeOf(a)) Error!bool {
    if (a.len != b.len) return false;
    for (a, b) |a_item, b_item| {
        if (!std.mem.eql(u8, a_item.name, b_item.name)) return false;
        if (!try c.sameType(a_ext, a_item.type, b_ext, b_item.type)) return false;
    }
    return true;
}

fn sameOptional(c: *WorldComparison, a_ext: usize, a: ?ctypes.ValType, b_ext: usize, b: ?ctypes.ValType) Error!bool {
    return if (a) |a_type| c.sameType(a_ext, a_type, b_ext, b orelse return false) else b == null;
}

fn sameNames(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    return for (a, b) |a_name, b_name| {
        if (!std.mem.eql(u8, a_name, b_name)) break false;
    } else true;
}

/// Names of types don't count, except for resources.
fn sameType(c: *WorldComparison, a_ext: usize, a: ctypes.ValType, b_ext: usize, b: ctypes.ValType) Error!bool {
    const a_def, const b_def = .{ try resolve(c.externs[0], a_ext, a), try resolve(c.externs[1], b_ext, b) };
    if (a_def == .missing or b_def == .missing) return true;
    if (std.meta.activeTag(a_def) != b_def) return false;
    switch (a_def) {
        .primitive => |primitive| return std.meta.activeTag(primitive) == b_def.primitive,
        .resource => |resource| return resource.is_export == b_def.resource.is_export and
            (if (resource.is_export)
                std.mem.eql(u8, resource.interface, b_def.resource.interface)
            else
                extern_name.isCompatible(resource.interface, b_def.resource.interface)) and
            std.mem.eql(u8, resource.name, b_def.resource.name),
        .handle => |handle| return handle.is_own == b_def.handle.is_own and
            try c.sameType(handle.slot.ext, .{ .type_idx = handle.slot.slot }, b_def.handle.slot.ext, .{ .type_idx = b_def.handle.slot.slot }),
        .typedef => {},
        .missing => unreachable,
    }
    const x, const y = .{ a_def.typedef, b_def.typedef };
    if ((try c.compared.getOrPut(c.arena, .{ x.slot, y.slot })).found_existing) return true;
    const ax, const bx = .{ x.slot.ext, y.slot.ext };
    if (std.meta.activeTag(x.def) != y.def) return false;
    return switch (x.def) {
        .record => |record| c.sameNamed(ax, record.fields, bx, y.def.record.fields),
        .variant => |variant| {
            if (variant.cases.len != y.def.variant.cases.len) return false;
            for (variant.cases, y.def.variant.cases) |a_case, b_case| {
                if (!std.mem.eql(u8, a_case.name, b_case.name)) return false;
                if (!try c.sameOptional(ax, a_case.type, bx, b_case.type)) return false;
            }
            return true;
        },
        .list => |list| c.sameType(ax, list.element, bx, y.def.list.element),
        .fixed_list => |list| list.len == y.def.fixed_list.len and try c.sameType(ax, list.element, bx, y.def.fixed_list.element),
        .map => |map| try c.sameType(ax, map.key, bx, y.def.map.key) and try c.sameType(ax, map.value, bx, y.def.map.value),
        .tuple => |tuple| {
            if (tuple.fields.len != y.def.tuple.fields.len) return false;
            for (tuple.fields, y.def.tuple.fields) |a_field, b_field| {
                if (!try c.sameType(ax, a_field, bx, b_field)) return false;
            }
            return true;
        },
        .flags => |flags| sameNames(flags.names, y.def.flags.names),
        .enum_ => |e| sameNames(e.names, y.def.enum_.names),
        .option => |option| c.sameType(ax, option.inner, bx, y.def.option.inner),
        .result => |result| try c.sameOptional(ax, result.ok, bx, y.def.result.ok) and
            try c.sameOptional(ax, result.err, bx, y.def.result.err),
        inline .future, .stream => |channel, tag| c.sameOptional(ax, channel.element, bx, @field(y.def, @tagName(tag)).element),
        .val, .resource, .func, .component, .instance => error.InvalidComponentType,
    };
}

const Definition = union(enum) {
    primitive: ctypes.ValType,
    /// The slot is that of the resource.
    handle: struct { is_own: bool, slot: Slot },
    resource: struct { interface: []const u8, is_export: bool, name: []const u8 },
    typedef: struct { slot: Slot, def: ctypes.TypeDef },
    /// An interface uses a type of another one that does not have it.
    missing,
};

/// Follows names and `use`, also to other interfaces. `start` belongs to the types of `externs[ext_start]`.
fn resolve(externs: []const WorldExtern, ext_start: usize, start: ctypes.ValType) error{InvalidComponentType}!Definition {
    var ext_idx = ext_start;
    var val_type = start;
    // A type can only refer to earlier ones, so this ends, but the metadata was not validated.
    for (0..1000) |_| {
        const slot = switch (val_type) {
            .type_idx, .record, .variant, .list, .tuple, .flags, .enum_, .option, .result => |slot| slot,
            .own, .borrow => |slot| return .{ .handle = .{ .is_own = val_type == .own, .slot = .{ .ext = ext_idx, .slot = slot } } },
            else => return .{ .primitive = val_type },
        };
        const ext = externs[ext_idx];
        if (slot >= ext.type_slots.len) return error.InvalidComponentType;
        switch (ext.type_slots[slot]) {
            .val => |inner| val_type = inner,
            .export_eq => |named| val_type = .{ .type_idx = named.target },
            .alias_outer => |world_slot| {
                // The world itself comes last.
                ext_idx = externs.len - 1;
                val_type = .{ .type_idx = world_slot };
            },
            .alias_instance_export => |alias| {
                if (alias.instance_idx >= externs.len) return error.InvalidComponentType;
                ext_idx = alias.instance_idx;
                val_type = .{ .type_idx = findType(externs[ext_idx], alias.name) orelse return .missing };
            },
            .sub_resource => |name| return .{ .resource = .{
                .interface = ext.qualified_name,
                .is_export = ext.is_export and !std.mem.eql(u8, ext.qualified_name, root_name),
                .name = name,
            } },
            .typedef => |def| return .{ .typedef = .{ .slot = .{ .ext = ext_idx, .slot = slot }, .def = def } },
        }
    }
    return error.InvalidComponentType;
}
