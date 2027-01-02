//! Makes one world of several. It imports and exports everything that one of them does, and its interfaces have
//! the types and functions of all worlds, as after `Resolve::merge_worlds` of wit-parser. What several worlds
//! have is taken from the first of them, so `WorldComparison` has to find conflicts before.
//!
//! If they import compatible versions of an interface, the result only imports the newest one, which has everything
//! that one of them has, as after `Resolve::merge_world_imports_based_on_semver`. Newer versions count before older
//! ones. The result keeps all versions that the worlds export.

const WorldUnion = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const ctypes = @import("types.zig");
const extern_name = @import("extern_name.zig");
const type_walk = @import("type_walk.zig");
const WorldComparison = @import("WorldComparison.zig");
const metadata_decode = @import("wit/metadata_decode.zig");
const metadata_encode = @import("wit/metadata_encode.zig");
const DecodedWorld = metadata_decode.DecodedWorld;
const TypeSlot = metadata_decode.TypeSlot;

arena: Allocator,
worlds: []Source,
/// The declarations of the result.
body: Scope = .{},
instance_count: u32 = 0,
/// The instances that the result imports and exports. Null while the types of an interface are added.
imports: std.StringHashMapUnmanaged(?u32) = .empty,
exports: std.StringHashMapUnmanaged(?u32) = .empty,
/// The imports of each interface, also in compatible versions, with the newest one first. The keys are from
/// `extern_name.compatiblePart`.
versions: std.StringHashMapUnmanaged(std.ArrayList(Version)) = .empty,
/// Whether there are imports of several versions of an interface.
has_several_versions: bool = false,
/// An interface that needs itself, if the result is `error.InterfaceCycle`.
cycle: []const u8 = undefined,

pub const Error = error{ InvalidComponentType, InterfaceCycle } || metadata_encode.EncodeError || type_walk.Error;

const Version = struct {
    source: *const Source,
    ext: metadata_decode.WorldExtern,

    fn isNewer(_: void, a: Version, b: Version) bool {
        return extern_name.isNewer(a.ext.qualified_name, b.ext.qualified_name);
    }
};

/// A world of the result, or an interface in it. Each has its own type indices.
const Scope = struct {
    decls: std.ArrayList(ctypes.Decl) = .empty,
    type_count: u32 = 0,
    named_types: std.StringHashMapUnmanaged(u32) = .empty,
};

/// One of the worlds, or an interface in it.
const Source = struct {
    world: *const DecodedWorld,
    /// Null for the world itself.
    parent: ?*const Source,
    decls: []const ctypes.Decl,
    type_slots: []const TypeSlot,
    /// Where the types are in the result.
    result_slots: []u32,

    /// A type that is not in the result.
    const none = std.math.maxInt(u32);

    fn init(
        arena: Allocator,
        world: *const DecodedWorld,
        parent: ?*const Source,
        decls: []const ctypes.Decl,
        type_slots: []const TypeSlot,
    ) Allocator.Error!Source {
        const result_slots = try arena.alloc(u32, type_slots.len);
        @memset(result_slots, none);
        return .{ .world = world, .parent = parent, .decls = decls, .type_slots = type_slots, .result_slots = result_slots };
    }
};

pub fn init(arena: Allocator, worlds: []const DecodedWorld) Allocator.Error!WorldUnion {
    const sources = try arena.alloc(Source, worlds.len);
    for (sources, worlds) |*source, *world| source.* = try .init(arena, world, null, world.world_decls, world.type_slots);
    var u: WorldUnion = .{ .arena = arena, .worlds = sources };
    for (sources) |*source| for (source.world.externs) |ext| {
        if (ext.is_export) continue;
        const gop = try u.versions.getOrPutValue(arena, extern_name.compatiblePart(ext.qualified_name), .empty);
        try gop.value_ptr.append(arena, .{ .source = source, .ext = ext });
    };
    var it = u.versions.valueIterator();
    while (it.next()) |list| {
        const first_name = list.items[0].ext.qualified_name;
        for (list.items[1..]) |version| {
            if (!std.mem.eql(u8, version.ext.qualified_name, first_name)) break;
        } else continue;
        u.has_several_versions = true;
        std.mem.sort(Version, list.items, {}, Version.isNewer);
    }
    return u;
}

/// Returns the versions of an interface that the worlds import.
fn importsOf(u: *const WorldUnion, name: []const u8) []const Version {
    return u.versions.get(extern_name.compatiblePart(name)).?.items;
}

/// Appends the names of the imports that the result does not have, because it has a newer version.
pub fn appendReplaced(u: *const WorldUnion, list: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (!u.has_several_versions) return;
    for (u.worlds) |source| for (source.world.externs) |ext| {
        if (ext.is_export or std.mem.eql(u8, u.importsOf(ext.qualified_name)[0].ext.qualified_name, ext.qualified_name)) continue;
        try list.append(u.arena, ext.qualified_name);
    };
}

/// Returns the component type. The result has the name of the first world.
pub fn encode(u: *WorldUnion) Error![]const u8 {
    for (u.worlds) |*source| try u.addNamedTypes(&u.body, source);
    // All imports have to be before the exports.
    inline for ([_]std.meta.Tag(ctypes.Decl){ .import, .@"export" }) |kind| {
        const is_export = kind == .@"export";
        for (u.worlds) |source| for (source.world.externs) |ext| {
            if (ext.is_export == is_export) _ = try u.addInstance(is_export, ext.qualified_name);
        };
        try u.addFuncs(&u.body, u.worlds, kind);
    }
    const first = u.worlds[0].world;
    return metadata_encode.encodeWorldBody(u.arena, u.arena, first.name, first.qualified_name, u.body.decls.items, null);
}

/// Returns the instance of an interface. It has what any of the worlds has in this interface.
fn addInstance(u: *WorldUnion, is_export: bool, qualified_name: []const u8) Error!u32 {
    const name = if (is_export) qualified_name else u.importsOf(qualified_name)[0].ext.qualified_name;
    const instances = if (is_export) &u.exports else &u.imports;
    const gop = try instances.getOrPut(u.arena, name);
    if (gop.found_existing) return gop.value_ptr.* orelse {
        u.cycle = name;
        return error.InterfaceCycle;
    };
    gop.value_ptr.* = null;

    var versions: std.ArrayList(Version) = .empty;
    if (is_export) {
        for (u.worlds) |*source| for (source.world.externs) |ext| {
            if (ext.is_export and std.mem.eql(u8, ext.qualified_name, name))
                try versions.append(u.arena, .{ .source = source, .ext = ext });
        };
    } else try versions.appendSlice(u.arena, u.importsOf(name));

    var scope: Scope = .{};
    var parts: std.ArrayList(Source) = .empty;
    var attributes: []const ctypes.ExternNameAttribute = &.{};
    for (versions.items) |version| {
        const ext = version.ext;
        if (attributes.len == 0) attributes = ext.attributes;
        try parts.append(u.arena, try .init(u.arena, version.source.world, version.source, ext.inst_decls, ext.type_slots));
    }
    // First add all interfaces that one of the worlds uses here, also for types that another world defines itself.
    // Otherwise, the order of the worlds decides whether there is a cycle.
    for (parts.items) |part| for (part.type_slots) |slot| if (slot == .alias_outer) {
        _ = try u.addType(&u.body, part.parent.?, slot.alias_outer, part.parent.?.type_slots.len);
    };
    for (parts.items) |*part| try u.addNamedTypes(&scope, part);
    try u.addFuncs(&scope, parts.items, .@"export");

    const desc: ctypes.ExternDesc = .{
        .instance = try u.append(&u.body, .{ .type = .{ .instance = .{ .decls = scope.decls.items } } }),
    };
    try u.body.decls.append(u.arena, if (is_export)
        .{ .@"export" = .{ .name = name, .desc = desc, .attributes = attributes } }
    else
        .{ .import = .{ .name = name, .desc = desc, .attributes = attributes } });
    defer u.instance_count += 1;
    try instances.put(u.arena, name, u.instance_count);
    return u.instance_count;
}

fn addNamedTypes(u: *WorldUnion, scope: *Scope, source: *const Source) Error!void {
    for (source.type_slots, 0..) |slot, i| {
        if (WorldComparison.typeName(slot) != null) _ = try u.addType(scope, source, @intCast(i), source.type_slots.len);
    }
}

fn addFuncs(u: *WorldUnion, scope: *Scope, sources: []const Source, comptime kind: std.meta.Tag(ctypes.Decl)) Error!void {
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (sources) |*source| for (source.decls) |decl| {
        if (decl != kind) continue;
        var func = @field(decl, @tagName(kind));
        if (func.desc != .func or (try known.getOrPut(u.arena, func.name)).found_existing) continue;
        func.desc = .{ .func = try u.addType(scope, source, func.desc.func, source.type_slots.len) };
        try scope.decls.append(u.arena, @unionInit(ctypes.Decl, @tagName(kind), func));
    };
}

/// Returns where a type of `source` is in `scope`. Types can only refer to earlier ones, so `slot` has to be
/// less than `end`.
fn addType(u: *WorldUnion, scope: *Scope, source: *const Source, slot: u32, end: usize) Error!u32 {
    if (slot >= end) return error.InvalidComponentType;
    if (source.result_slots[slot] == Source.none) source.result_slots[slot] = try u.addNewType(scope, source, slot);
    return source.result_slots[slot];
}

fn addNewType(u: *WorldUnion, scope: *Scope, source: *const Source, slot: u32) Error!u32 {
    const type_slot = source.type_slots[slot];
    if (WorldComparison.typeName(type_slot)) |name| {
        if (scope.named_types.get(name)) |known| return known;
        const desc: ctypes.ExternDesc = .{ .type = switch (type_slot) {
            .sub_resource => .sub_resource,
            .export_eq => |named| .{ .eq = try u.addType(scope, source, named.target, slot) },
            else => unreachable,
        } };
        try scope.named_types.put(u.arena, name, scope.type_count);
        return u.append(scope, if (source.parent == null)
            .{ .import = .{ .name = name, .desc = desc } }
        else
            .{ .@"export" = .{ .name = name, .desc = desc } });
    }
    return u.append(scope, switch (type_slot) {
        .sub_resource, .export_eq => unreachable,
        .alias_outer => |outer_slot| alias: {
            const parent = source.parent orelse return error.InvalidComponentType;
            break :alias .{ .alias = .{ .outer = .{
                .sort = .type,
                .outer_count = 1,
                .idx = try u.addType(&u.body, parent, outer_slot, parent.type_slots.len),
            } } };
        },
        .alias_instance_export => |alias| alias: {
            const externs = source.world.externs;
            if (source.parent != null or alias.instance_idx >= externs.len) return error.InvalidComponentType;
            // The interface can lack the type. `checkWorld` has an error if the program needs it.
            const ext = externs[alias.instance_idx];
            break :alias .{ .alias = .{ .instance_export = .{
                .sort = .type,
                .instance_idx = try u.addInstance(ext.is_export, ext.qualified_name),
                .name = alias.name,
            } } };
        },
        .val => |val| .{ .type = try u.addReferences(scope, source, slot, .{ .val = val }) },
        .typedef => |def| .{ .type = try u.addReferences(scope, source, slot, def) },
    });
}

/// Returns the definition of a type for the result, after adding the types that it needs.
fn addReferences(u: *WorldUnion, scope: *Scope, source: *const Source, slot: u32, def: ctypes.TypeDef) Error!ctypes.TypeDef {
    if (def == .instance) return error.InvalidComponentType;
    var references: std.ArrayList(u32) = .empty;
    try type_walk.collectTypeDefRefs(u.arena, def, &references, 0);
    for (references.items) |reference| _ = try u.addType(scope, source, reference, slot);
    return type_walk.cloneTypeDef(u.arena, def, source.result_slots, 0);
}

fn append(u: *WorldUnion, scope: *Scope, decl: ctypes.Decl) Allocator.Error!u32 {
    try scope.decls.append(u.arena, decl);
    defer scope.type_count += 1;
    return scope.type_count;
}

test encode {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct {
        /// Each one is a package with a world `w`.
        worlds: []const []const u8,
        /// The same world in one piece. Null if the worlds can't be joined.
        joined: ?[]const u8,
    };
    for ([_]Case{
        // Each world has another part of an interface, and one of them can have all of it.
        .{
            .worlds = &.{
                "interface i { resource r { a: func(); } type s = u16; f: func() -> s; } world w { import i; }",
                "interface i { type n = string; resource r { b: func(x: n); } } world w { import i; }",
                "interface i { type n = string; type s = u16; resource r { a: func(); b: func(x: n); } f: func() -> s; } world w { import i; }",
            },
            .joined = "interface i { type n = string; type s = u16; resource r { a: func(); b: func(x: n); } f: func() -> s; } world w { import i; }",
        },
        // The first and the second one have a type that the types of the third one need.
        .{
            .worlds = &.{
                "interface i { type a = u32; record b { x: a } } world w { export i; }",
                "interface i { type a = u32; enum c { d } f: func(x: option<c>) -> a; } world w { export i; }",
                "interface i { type a = u32; record b { x: a } enum c { d } record e { b: b, c: list<c> } g: async func(x: stream<e>); } world w { export i; }",
            },
            .joined = "interface i { type a = u32; record b { x: a } enum c { d } record e { b: b, c: list<c> } " ++
                "f: func(x: option<c>) -> a; g: async func(x: stream<e>); } world w { export i; }",
        },
        // `use` with several names, and of an interface that other worlds don't have.
        .{
            .worlds = &.{
                "interface j { resource t; } interface i { use j.{t as x}; f: func(x: x); } world w { import i; }",
                "interface j { resource t; } interface i { use j.{t as y}; f: func(x: y); g: func() -> y; } world w { import i; }",
                "interface k { type u = u8; } interface i { use k.{u}; h: func(x: u); } world w { import i; }",
            },
            .joined = "interface j { resource t; } interface k { type u = u8; } interface i { use j.{t as x, t as y}; use k.{u}; " ++
                "f: func(x: x); g: func() -> y; h: func(x: u); } world w { import i; }",
        },
        // The interface that the worlds use has other parts, too.
        .{
            .worlds = &.{
                "interface j { type t = u8; } interface i { use j.{t}; f: func(x: t); } world w { export i; }",
                "interface j { type u = u16; } interface i { use j.{u}; g: func(x: u); } world w { export i; }",
                "interface j { type t = u8; f: func() -> t; } world w { import j; }",
            },
            .joined = "interface j { type t = u8; type u = u16; f: func() -> t; } " ++
                "interface i { use j.{t, u}; f: func(x: t); g: func(x: u); } world w { import j; export i; }",
        },
        // Functions and types of the world itself, and an interface that is an import and an export.
        .{
            .worlds = &.{
                "interface i { resource r; f: func() -> r; } world w { use i.{r}; import a: func(x: r); export i; export b: func(); }",
                "interface i { resource r; f: func() -> r; } interface k { use i.{r}; g: func(x: r); } world w { import k; type t = u32; import c: func() -> t; export b: func(); }",
                "world w { resource s { m: func(); } export d: func() -> s; import n: interface { f: func(); } }",
            },
            .joined = "interface i { resource r; f: func() -> r; } interface k { use i.{r}; g: func(x: r); } " ++
                "world w { import k; use i.{r}; type t = u32; resource s { m: func(); } import n: interface { f: func(); } " ++
                "import a: func(x: r); import c: func() -> t; export i; export b: func(); export d: func() -> s; }",
        },
        // Compatible versions become the newest one, also where exports and other interfaces use them.
        .{
            .worlds = &.{
                "world w { import a:b/i@1.0.0; export e; } interface e { use a:b/i@1.0.0.{r}; f: func(x: r); } " ++
                    "package a:b@1.0.0 { interface t { type old = u8; } interface i { use t.{old}; resource r { a: func() -> old; } } }",
                "world w { import k; use a:b/i@1.10.0.{r}; import f: func(x: r); } interface k { use a:b/i@1.10.0.{r}; f: func(x: r); } " ++
                    "package a:b@1.10.0 { interface t { type new = u8; } interface i { use t.{new}; resource r { b: func() -> new; } } }",
                "world w { import a:b/i@1.9.0; import a:b/i@2.0.0; export a:b/i@1.9.0; } " ++
                    "package a:b@1.9.0 { interface i { resource r; f: func(x: borrow<r>); } } package a:b@2.0.0 { interface i { resource r; } }",
            },
            .joined = "world w { import k; import a:b/i@2.0.0; use a:b/i@1.10.0.{r}; import f: func(x: r); export a:b/i@1.9.0; export e; } " ++
                "interface e { use a:b/i@1.10.0.{r}; f: func(x: r); } interface k { use a:b/i@1.10.0.{r}; f: func(x: r); } " ++
                "package a:b@1.9.0 { interface i { resource r; f: func(x: borrow<r>); } } package a:b@2.0.0 { interface i { resource r; } } " ++
                "package a:b@1.10.0 { interface t { type old = u8; type new = u8; } " ++
                "interface i { use t.{old, new}; resource r { a: func() -> old; b: func() -> new; } f: func(x: borrow<r>); } }",
        },
        // For what the newest version lacks, the one before it counts, and not the order of the worlds.
        .{
            .worlds = &.{
                "world w { import a:b/i@1.0.0; } package a:b@1.0.0 { interface i { use c:d/t.{r}; f: func(x: r); } } " ++
                    "package c:d { interface t { record r { x: u32 } } }",
                "world w { import a:b/i@1.1.0; } package a:b@1.1.0 { interface i { record r { x: u32 } f: func(x: r); } }",
                "world w { import a:b/i@1.2.0; } package a:b@1.2.0 { interface i { g: func(); } }",
            },
            .joined = "world w { import c:d/t; import a:b/i@1.2.0; } package c:d { interface t { record r { x: u32 } } } " ++
                "package a:b@1.2.0 { interface i { record r { x: u32 } f: func(x: r); g: func(); } }",
        },
        // Another world defines what `j` uses, but the interfaces still need each other.
        .{
            .worlds = &.{
                "interface i { type t = u32; } interface j { use i.{t}; f: func(x: t); } world w { import j; }",
                "interface j { type t = u32; type s = u32; } interface i { use j.{s}; g: func(x: s); } world w { import i; }",
            },
            .joined = null,
        },
        // Each of the interfaces would need the other one.
        .{
            .worlds = &.{
                "interface j { type t = u8; } interface i { use j.{t}; type u = u8; } world w { import i; }",
                "interface i { type u = u8; } interface j { use i.{u}; type t = u8; } world w { import j; }",
            },
            .joined = null,
        },
    }) |case| for (0..case.worlds.len) |rotation| for ([_]bool{ false, true }) |is_reversed| for ([_]bool{ false, true }) |is_canonical| {
        errdefer std.debug.print("{?s}, rotated by {d}, reversed: {}, canonical names: {}\n", .{
            case.joined, rotation, is_reversed, is_canonical,
        });
        const worlds = try arena.alloc(DecodedWorld, case.worlds.len);
        for (worlds, case.worlds) |*world, source| world.* = try decodeSource(arena, source);
        std.mem.rotate(DecodedWorld, worlds, rotation);
        if (is_reversed) std.mem.reverse(DecodedWorld, worlds);
        if (is_canonical) worlds[0] = try withCanonicalNames(arena, worlds[0]);

        var joined: WorldUnion = try .init(arena, worlds);
        const result = joined.encode() catch |err| {
            if (case.joined != null or err != error.InterfaceCycle) return err;
            try std.testing.expect(std.mem.startsWith(u8, joined.cycle, "t:t/"));
            continue;
        };
        const actual = try metadata_decode.decode(arena, result);
        const expected = try decodeSource(arena, case.joined orelse return error.TestUnexpectedResult);
        var comparison: WorldComparison = try .init(arena, actual, expected);
        try std.testing.expectEqual(null, try comparison.findConflict(.same));
        try expectSameNames(arena, actual, expected);
    };
}

fn decodeSource(arena: Allocator, source: []const u8) !DecodedWorld {
    const wit = try std.mem.concat(arena, u8, &.{ "package t:t; ", source });
    return metadata_decode.decode(arena, try metadata_encode.encodeWorldFromSource(arena, wit, "w"));
}

/// Encodes a world like `wasm-tools component embed --emit-canonical-names`, and decodes it again.
fn withCanonicalNames(arena: Allocator, world: DecodedWorld) !DecodedWorld {
    const decls = try arena.dupe(ctypes.Decl, world.world_decls);
    for (decls) |*decl| switch (decl.*) {
        inline .import, .@"export" => |*ext| {
            const name = extern_name.compatiblePart(ext.name);
            if (name.len == ext.name.len) continue;
            ext.attributes = try arena.dupe(ctypes.ExternNameAttribute, &.{.{ .version_suffix = ext.name[name.len..] }});
            ext.name = name;
        },
        else => {},
    };
    return metadata_decode.decode(arena, try metadata_encode.encodeWorldBody(arena, arena, world.name, world.qualified_name, decls, null));
}

fn expectSameNames(arena: Allocator, actual: DecodedWorld, expected: DecodedWorld) !void {
    var names: [2]std.ArrayList([]const u8) = @splat(.empty);
    for (&names, [_]DecodedWorld{ actual, expected }) |*list, world| {
        for (try world.externsWithRoot(arena)) |ext| {
            const kind = if (ext.is_export) "export" else "import";
            try list.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ kind, ext.qualified_name }));
            for (ext.funcs) |func| {
                try list.append(arena, try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ kind, ext.qualified_name, func.name }));
            }
            for (ext.type_slots) |slot| {
                const name = WorldComparison.typeName(slot) orelse continue;
                try list.append(arena, try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ kind, ext.qualified_name, name }));
            }
        }
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
    }
    try std.testing.expectEqualStrings(
        try std.mem.join(arena, "\n", names[1].items),
        try std.mem.join(arena, "\n", names[0].items),
    );
}
