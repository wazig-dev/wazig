const std = @import("std");
const ctypes = @import("../types.zig");
const decode = @import("decode.zig");
const metadata_decode = @import("../wit/metadata_decode.zig");
const type_walk = @import("../type_walk.zig");
const world_gc = @import("world_gc.zig");

pub fn mergeMissing(
    arena: std.mem.Allocator,
    world: decode.AdapterWorld,
    metadata: ?metadata_decode.DecodedWorld,
) !decode.AdapterWorld {
    const canonical = metadata orelse return world;
    const body = try arena.dupe(ctypes.Decl, world.body_decls);
    var changed = false;
    for (world.imports) |import_entry| {
        const type_decl_index = import_entry.body_decl_idx - 1;
        if (body[type_decl_index] != .type or body[type_decl_index].type != .instance) continue;
        const ext = findExtern(canonical, import_entry.name) orelse continue;
        const merged = try mergeInstance(arena, body[type_decl_index].type.instance.decls, ext.inst_decls);
        if (merged.ptr != body[type_decl_index].type.instance.decls.ptr) {
            body[type_decl_index].type.instance.decls = merged;
            changed = true;
        }
    }
    if (!changed) return world;
    var result = world;
    result.body_decls = body;
    return result;
}

fn findExtern(metadata: metadata_decode.DecodedWorld, name: []const u8) ?metadata_decode.WorldExtern {
    for (metadata.externs) |ext| {
        if (ext.is_export) continue;
        if (std.mem.eql(u8, ext.qualified_name, name) or compatibleInterface(ext.qualified_name, name))
            return ext;
    }
    return null;
}

fn compatibleInterface(a: []const u8, b: []const u8) bool {
    const a_at = std.mem.indexOfScalar(u8, a, '@') orelse return false;
    const b_at = std.mem.indexOfScalar(u8, b, '@') orelse return false;
    if (!std.mem.eql(u8, a[0..a_at], b[0..b_at])) return false;
    return std.mem.eql(u8, majorMinor(a[a_at + 1 ..]), majorMinor(b[b_at + 1 ..]));
}

fn majorMinor(version: []const u8) []const u8 {
    const first_dot = std.mem.indexOfScalar(u8, version, '.') orelse return version;
    const second_rel = std.mem.indexOfScalar(u8, version[first_dot + 1 ..], '.') orelse
        return version;
    return version[0 .. first_dot + 1 + second_rel];
}

test compatibleInterface {
    try std.testing.expect(compatibleInterface(
        "wasi:sockets/tcp@0.2.0",
        "wasi:sockets/tcp@0.2.6",
    ));
    try std.testing.expect(!compatibleInterface(
        "wasi:filesystem/types@0.2.6",
        "wasi:filesystem/types@0.3.0",
    ));
}

fn mergeInstance(
    arena: std.mem.Allocator,
    base: []const ctypes.Decl,
    canonical: []const ctypes.Decl,
) ![]const ctypes.Decl {
    var existing = std.StringHashMapUnmanaged(void).empty;
    for (base) |decl| switch (decl) {
        .@"export" => |item| if (item.desc == .type) try existing.put(arena, item.name, {}),
        else => {},
    };
    var missing = std.ArrayList([]const u8).empty;
    for (canonical) |decl| switch (decl) {
        .@"export" => |item| if (item.desc == .type and !existing.contains(item.name))
            try missing.append(arena, item.name),
        else => {},
    };
    if (missing.items.len == 0) return base;

    const additions = try world_gc.gcInstanceBody(arena, canonical, &.{}, missing.items);
    const base_count = countTypeSlots(base);
    const addition_count = countTypeSlots(additions);
    const remap = try arena.alloc(u32, @max(addition_count, 1));
    for (remap, 0..) |*slot, i| slot.* = base_count + @as(u32, @intCast(i));

    var merged = std.ArrayList(ctypes.Decl).empty;
    try merged.appendSlice(arena, base);
    for (additions) |decl| {
        try merged.append(arena, try type_walk.cloneDecl(arena, decl, remap, &.{}));
    }
    return merged.toOwnedSlice(arena);
}

fn countTypeSlots(decls: []const ctypes.Decl) u32 {
    var count: u32 = 0;
    for (decls) |decl| switch (decl) {
        .type => count += 1,
        .core_type => {},
        .alias => |alias| switch (alias) {
            .instance_export => |item| count += @intFromBool(item.sort == .type),
            .outer => |item| count += @intFromBool(item.sort == .type),
        },
        .import => |item| count += @intFromBool(item.desc == .type),
        .@"export" => |item| count += @intFromBool(item.desc == .type),
    };
    return count;
}
