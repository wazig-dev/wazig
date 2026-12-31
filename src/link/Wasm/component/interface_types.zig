//! Types of the interfaces in a WIT world, and the instances that export them.
//!
//! An encoded world lists its interfaces in dependency order, and each
//! interface lists its types before the types and functions that use them.
//! Everything here follows those lists. A type is always identified by its
//! interface and its position in the list, never by its name, because
//! interfaces can share names, and a world can import and export the same
//! interface.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ctypes = @import("types.zig");
const type_walk = @import("type_walk.zig");

pub const Error = error{UnresolvedType} || type_walk.Error;

/// The types of a component that is being built.
pub const TypeSection = struct {
    ar: Allocator,
    types: *std.ArrayList(ctypes.TypeDef),
    aliases: *std.ArrayList(ctypes.Alias),
    order: *std.ArrayList(ctypes.SectionEntry),
    next_idx: *u32,

    fn add(s: TypeSection, td: ctypes.TypeDef) Error!u32 {
        try s.types.append(s.ar, td);
        return s.added(.type, s.types.items.len);
    }

    fn aliasExport(s: TypeSection, instance_idx: u32, name: []const u8) Error!u32 {
        try s.aliases.append(s.ar, .{ .instance_export = .{
            .sort = .type,
            .instance_idx = instance_idx,
            .name = name,
        } });
        return s.added(.alias, s.aliases.items.len);
    }

    fn added(s: TypeSection, kind: @FieldType(ctypes.SectionEntry, "kind"), len: usize) Error!u32 {
        try s.order.append(s.ar, .{ .kind = kind, .start = @intCast(len - 1), .count = 1 });
        defer s.next_idx.* += 1;
        return s.next_idx.*;
    }
};

/// A type in an interface.
const Ref = struct { interface: u32, slot: u32 };

const Slot = union(enum) {
    /// A definition, which can refer to earlier slots.
    def: ctypes.TypeDef,
    /// A type from another interface.
    use: Ref,
    /// Gives an earlier slot a name.
    named: struct { name: []const u8, slot: u32 },
    resource: []const u8,
};

const Interface = struct {
    is_export: bool,
    slots: []const Slot,
    funcs: []const Func,
    /// The instance in the component. An exported interface gets it after
    /// `exportInterface`.
    instance_idx: ?u32 = null,

    const Func = struct { name: []const u8, slot: u32 };
};

/// The interfaces of a world, in the same order as `DecodedWorld.externs`.
pub const World = struct {
    ar: Allocator,
    section: TypeSection,
    interfaces: []Interface,
    /// The types of the world itself. The interface index `interfaces.len` stands for them.
    root_slots: []const Slot,
    /// The functions that the world itself imports, and those that it exports. As in
    /// `DecodedWorld.externsWithRoot`, their indices are `interfaces.len` and the one after it.
    root_funcs: [2][]const Interface.Func,
    /// Indices in the component of types that were already added.
    known: std.AutoHashMapUnmanaged(Ref, u32) = .empty,
    /// The same types, seen through the instance that exports them.
    known_exported: std.AutoHashMapUnmanaged(Ref, u32) = .empty,

    pub fn init(ar: Allocator, section: TypeSection, world_decls: []const ctypes.Decl) Error!World {
        var interfaces: std.ArrayList(Interface) = .empty;
        // What each type index in the world refers to.
        var types: std.ArrayList(Slot) = .empty;
        var root_funcs: [2]std.ArrayList(Interface.Func) = @splat(.empty);
        for (world_decls) |decl| switch (decl) {
            .type => |td| try types.append(ar, .{ .def = td }),
            .core_type => {},
            .alias => |alias| switch (alias) {
                .instance_export => |ie| if (ie.sort == .type) {
                    if (ie.instance_idx >= interfaces.items.len) return error.UnresolvedType;
                    const slot = findNamed(interfaces.items[ie.instance_idx].slots, ie.name) orelse
                        return error.UnresolvedType;
                    try types.append(ar, .{ .use = .{ .interface = ie.instance_idx, .slot = slot } });
                },
                .outer => |o| if (o.sort == .type) return error.UnresolvedType,
            },
            inline .import, .@"export" => |ext, tag| switch (ext.desc) {
                .instance => |type_idx| {
                    if (type_idx >= types.items.len or types.items[type_idx] != .def or
                        types.items[type_idx].def != .instance) return error.UnresolvedType;
                    var slots: std.ArrayList(Slot) = .empty;
                    var funcs: std.ArrayList(Interface.Func) = .empty;
                    for (types.items[type_idx].def.instance.decls) |d| switch (d) {
                        .type => |td| try slots.append(ar, .{ .def = td }),
                        .alias => |alias| {
                            const world_idx = switch (alias) {
                                .outer => |o| if (o.sort == .type and o.outer_count == 1) o.idx else return error.UnresolvedType,
                                .instance_export => return error.UnresolvedType,
                            };
                            if (world_idx >= types.items.len or types.items[world_idx] != .use)
                                return error.UnresolvedType;
                            try slots.append(ar, types.items[world_idx]);
                        },
                        .@"export" => |e| switch (e.desc) {
                            .type => |bound| try slots.append(ar, namedSlot(e.name, bound)),
                            .func => |slot| try funcs.append(ar, .{ .name = e.name, .slot = slot }),
                            else => return error.UnresolvedType,
                        },
                        .core_type, .import => return error.UnresolvedType,
                    };
                    try interfaces.append(ar, .{
                        .is_export = tag == .@"export",
                        .slots = slots.items,
                        .funcs = funcs.items,
                    });
                },
                .type => |bound| try types.append(ar, namedSlot(ext.name, bound)),
                .func => |slot| try root_funcs[@intFromBool(tag == .@"export")].append(ar, .{ .name = ext.name, .slot = slot }),
                else => {},
            },
        };
        return .{
            .ar = ar,
            .section = section,
            .interfaces = interfaces.items,
            .root_slots = types.items,
            .root_funcs = .{ root_funcs[0].items, root_funcs[1].items },
        };
    }

    fn namedSlot(name: []const u8, bound: ctypes.TypeBound) Slot {
        return switch (bound) {
            .eq => |slot| .{ .named = .{ .name = name, .slot = slot } },
            .sub_resource => .{ .resource = name },
        };
    }

    fn slotsOf(w: *const World, interface: u32) []const Slot {
        return if (interface == w.interfaces.len) w.root_slots else w.interfaces[interface].slots;
    }

    fn findNamed(slots: []const Slot, name: []const u8) ?u32 {
        for (slots, 0..) |slot, i| switch (slot) {
            .named => |n| if (std.mem.eql(u8, n.name, name)) return @intCast(i),
            .resource => |n| if (std.mem.eql(u8, n, name)) return @intCast(i),
            .def, .use => {},
        };
        return null;
    }

    fn get(w: *const World, ref: Ref) Error!Slot {
        const slots = w.slotsOf(ref.interface);
        if (ref.slot >= slots.len) return error.UnresolvedType;
        return slots[ref.slot];
    }

    /// Import the types of the world itself. The component has to have imported the interfaces.
    pub fn importRootTypes(w: *World, imports: *std.ArrayList(ctypes.ImportDecl)) Error!void {
        for (w.root_slots, 0..) |slot, i| {
            const name, const bound: ctypes.TypeBound = switch (slot) {
                .named => |n| .{ n.name, .{ .eq = try w.typeIdx(w.rootRef(n.slot)) } },
                .resource => |name| .{ name, .sub_resource },
                .def, .use => continue,
            };
            try imports.append(w.ar, .{ .name = name, .desc = .{ .type = bound } });
            try w.known.put(w.ar, w.rootRef(@intCast(i)), try w.section.added(.import, imports.items.len));
        }
    }

    fn rootRef(w: *const World, slot: u32) Ref {
        return .{ .interface = @intCast(w.interfaces.len), .slot = slot };
    }

    /// The component's index of a resource that the world itself imports.
    pub fn rootResource(w: *World, name: []const u8) Error!u32 {
        return w.typeIdx(w.rootRef(findNamed(w.root_slots, name) orelse return error.UnresolvedType));
    }

    /// Set the component's type for a resource that an exported interface
    /// defines.
    pub fn defineResource(w: *World, interface: usize, name: []const u8, type_idx: u32) Error!void {
        const slot = findNamed(w.interfaces[interface].slots, name) orelse return error.UnresolvedType;
        try w.known.put(w.ar, .{ .interface = @intCast(interface), .slot = slot }, type_idx);
    }

    /// The component's index of a type.
    fn typeIdx(w: *World, ref: Ref) Error!u32 {
        if (w.known.get(ref)) |idx| return idx;
        const idx = switch (try w.get(ref)) {
            .def => |td| try w.section.add(try w.mapRefs(td, ref, w, typeIdx)),
            .use => |source| try w.typeIdx(source),
            .named => |n| if (ref.interface < w.interfaces.len and w.interfaces[ref.interface].is_export)
                try w.typeIdx(.{ .interface = ref.interface, .slot = n.slot })
            else
                try w.exportedTypeIdx(ref),
            .resource => try w.exportedTypeIdx(ref),
        };
        try w.known.put(w.ar, ref, idx);
        return idx;
    }

    /// The component's index of a named type or resource, as an export of its
    /// interface's instance. This is how other interfaces have to refer to it
    /// for the component's WIT to say that they use the same type.
    fn exportedTypeIdx(w: *World, ref: Ref) Error!u32 {
        if (w.known_exported.get(ref)) |idx| return idx;
        // `importRootTypes` adds the types of the world itself.
        if (ref.interface == w.interfaces.len) return error.UnresolvedType;
        const instance_idx = w.interfaces[ref.interface].instance_idx orelse return error.UnresolvedType;
        const idx = try w.section.aliasExport(instance_idx, switch (try w.get(ref)) {
            .named => |n| n.name,
            .resource => |name| name,
            .def, .use => return error.UnresolvedType,
        });
        try w.known_exported.put(w.ar, ref, idx);
        return idx;
    }

    /// The component's version of a value type in an interface.
    pub fn valType(w: *World, interface: usize, v: ctypes.ValType) Error!ctypes.ValType {
        const mapped = try w.mapRefs(.{ .val = v }, .{
            .interface = @intCast(@min(interface, w.interfaces.len)),
            .slot = 0,
        }, w, typeIdx);
        return switch (mapped.val) {
            .own, .borrow => .{ .type_idx = try w.section.add(mapped) },
            else => |value| value,
        };
    }

    /// The component's type of an interface's function.
    pub fn funcType(w: *World, interface: usize, func: usize) Error!u32 {
        if (interface >= w.interfaces.len)
            return w.typeIdx(w.rootRef(w.root_funcs[interface - w.interfaces.len][func].slot));
        return w.typeIdx(.{ .interface = @intCast(interface), .slot = w.interfaces[interface].funcs[func].slot });
    }

    /// Copy a type, and change each index with `map`.
    fn mapRefs(
        w: *const World,
        td: ctypes.TypeDef,
        ref: Ref,
        context: anytype,
        comptime map: fn (@TypeOf(context), Ref) Error!u32,
    ) Error!ctypes.TypeDef {
        var refs: std.ArrayList(u32) = .empty;
        try type_walk.collectTypeDefRefs(w.ar, td, &refs, 0);
        if (refs.items.len == 0) return td;
        const slots = w.slotsOf(ref.interface);
        const table = try w.ar.alloc(u32, slots.len);
        for (refs.items) |slot| {
            if (slot >= slots.len) return error.UnresolvedType;
            table[slot] = try map(context, .{ .interface = ref.interface, .slot = slot });
        }
        return type_walk.cloneTypeDef(w.ar, td, table, 0);
    }

    pub const Exported = struct {
        /// Has to be added to the component before the instance.
        nested: ?*ctypes.Component,
        instance: ctypes.InstanceExpr,
    };

    /// Make the instance for an exported interface. `funcs` has the
    /// component's index of each lifted function, `component_idx` is where the
    /// caller puts the nested component, and `instance_idx` where it puts the
    /// instance.
    ///
    /// An instance has to name the types that its functions use. So, like
    /// wit-component, use a component that imports the functions and types,
    /// and exports them again:
    ///
    ///   (component
    ///     (type (record …))
    ///     (import "import-type-p" (type (eq 0)))
    ///     (import "import-func0" (func …))       ; uses import-type-p
    ///     (type (record …))
    ///     (export "p" (type 2))
    ///     (export "f" (func 0) (func …)))        ; uses the exported p
    ///
    /// That gives each name its own type. If one type had two names, tools
    /// could not turn the component back into WIT.
    pub fn exportInterface(
        w: *World,
        interface: usize,
        funcs: []const u32,
        component_idx: u32,
        instance_idx: u32,
    ) Error!Exported {
        const self = &w.interfaces[interface];
        defer self.instance_idx = instance_idx;
        const has_types = for (self.slots) |slot| {
            if (slot != .def) break true;
        } else false;
        if (!has_types) {
            const inline_exports = try w.ar.alloc(ctypes.InlineExport, funcs.len);
            for (inline_exports, self.funcs, funcs) |*out, func, func_idx| out.* = .{
                .name = func.name,
                .sort_idx = .{ .sort = .func, .idx = func_idx },
            };
            return .{ .nested = null, .instance = .{ .exports = inline_exports } };
        }

        var types: std.ArrayList(ctypes.TypeDef) = .empty;
        var aliases: std.ArrayList(ctypes.Alias) = .empty;
        var order: std.ArrayList(ctypes.SectionEntry) = .empty;
        var next_idx: u32 = 0;
        var nested: Nested = .{
            .world = w,
            .interface = @intCast(interface),
            .section = .{ .ar = w.ar, .types = &types, .aliases = &aliases, .order = &order, .next_idx = &next_idx },
        };
        for (self.funcs, funcs, 0..) |func, func_idx, i| {
            const type_idx = try nested.importedType(.{ .interface = nested.interface, .slot = func.slot });
            try nested.import(
                try std.fmt.allocPrint(w.ar, "import-func{d}", .{i}),
                .{ .func = type_idx },
                .{ .sort = .func, .idx = func_idx },
            );
        }
        for (self.slots, 0..) |slot, i| {
            if (slot == .named or slot == .resource) _ = try nested.exportedType(@intCast(i));
        }
        for (self.funcs, 0..) |func, i| {
            const type_idx = try nested.exportedType(func.slot);
            try nested.@"export"(func.name, .{ .func = type_idx }, .{ .sort = .func, .idx = @intCast(i) });
        }

        const component = try w.ar.create(ctypes.Component);
        component.* = .{
            .core_modules = &.{},
            .core_instances = &.{},
            .core_types = &.{},
            .components = &.{},
            .instances = &.{},
            .aliases = aliases.items,
            .types = types.items,
            .canons = &.{},
            .imports = nested.imports.items,
            .exports = nested.exports.items,
            .section_order = order.items,
        };
        return .{ .nested = component, .instance = .{ .instantiate = .{
            .component_idx = component_idx,
            .args = nested.args.items,
        } } };
    }
};

/// The component for one exported interface.
const Nested = struct {
    world: *World,
    interface: u32,
    section: TypeSection,
    imports: std.ArrayList(ctypes.ImportDecl) = .empty,
    exports: std.ArrayList(ctypes.ExportDecl) = .empty,
    args: std.ArrayList(ctypes.InstantiateArg) = .empty,
    imported: std.AutoHashMapUnmanaged(Ref, u32) = .empty,
    /// By slot of the interface.
    exported: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn import(n: *Nested, name: []const u8, desc: ctypes.ExternDesc, arg: ctypes.SortIdx) Error!void {
        const ar = n.world.ar;
        try n.imports.append(ar, .{ .name = name, .desc = desc });
        try n.section.order.append(ar, .{ .kind = .import, .start = @intCast(n.imports.items.len - 1), .count = 1 });
        try n.args.append(ar, .{ .name = name, .sort_idx = arg });
    }

    fn importType(n: *Nested, name: []const u8, bound: ctypes.TypeBound, ref: Ref) Error!u32 {
        const ar = n.world.ar;
        var import_name = try std.fmt.allocPrint(ar, "import-type-{s}", .{name});
        var count: u32 = 1;
        while ((try n.names.getOrPut(ar, import_name)).found_existing) : (count += 1)
            import_name = try std.fmt.allocPrint(ar, "import-type{d}-{s}", .{ count, name });
        const type_idx = if (ref.interface == n.interface)
            try n.world.typeIdx(ref)
        else
            try n.world.exportedTypeIdx(ref);
        try n.import(import_name, .{ .type = bound }, .{ .sort = .type, .idx = type_idx });
        defer n.section.next_idx.* += 1;
        return n.section.next_idx.*;
    }

    fn @"export"(n: *Nested, name: []const u8, desc: ctypes.ExternDesc, item: ctypes.SortIdx) Error!void {
        const ar = n.world.ar;
        try n.exports.append(ar, .{ .name = name, .desc = desc, .sort_idx = item });
        try n.section.order.append(ar, .{ .kind = .@"export", .start = @intCast(n.exports.items.len - 1), .count = 1 });
    }

    /// A type that the lifted functions use.
    fn importedType(n: *Nested, ref: Ref) Error!u32 {
        if (n.imported.get(ref)) |idx| return idx;
        const idx = switch (try n.world.get(ref)) {
            .def => |td| try n.section.add(try n.world.mapRefs(td, ref, n, importedType)),
            .use => |source| try n.importedType(source),
            .resource => |name| try n.importType(name, .sub_resource, ref),
            .named => |named| blk: {
                const target: Ref = .{ .interface = ref.interface, .slot = named.slot };
                const target_idx = try n.importedType(target);
                // The interface's own aliases only matter when it exports them.
                if (ref.interface == n.interface and !needsName(try n.world.get(target)))
                    break :blk target_idx;
                break :blk try n.importType(named.name, .{ .eq = target_idx }, ref);
            },
        };
        try n.imported.put(n.world.ar, ref, idx);
        return idx;
    }

    /// Whether imports and exports can only use a type if it has a name.
    fn needsName(slot: Slot) bool {
        return slot == .def and switch (slot.def) {
            .record, .variant, .enum_, .flags => true,
            else => false,
        };
    }

    /// A type that the exported functions use. This also exports the type if
    /// it has a name.
    fn exportedType(n: *Nested, slot: u32) Error!u32 {
        if (n.exported.get(slot)) |idx| return idx;
        const ref: Ref = .{ .interface = n.interface, .slot = slot };
        const idx = switch (try n.world.get(ref)) {
            .def => |td| try n.section.add(try n.world.mapRefs(td, ref, n, exportedTypeRef)),
            .use => |source| try n.importedType(source),
            .resource => |name| try n.exportType(name, try n.importedType(ref)),
            .named => |named| try n.exportType(named.name, try n.exportedType(named.slot)),
        };
        try n.exported.put(n.world.ar, slot, idx);
        return idx;
    }

    fn exportedTypeRef(n: *Nested, ref: Ref) Error!u32 {
        return n.exportedType(ref.slot);
    }

    fn exportType(n: *Nested, name: []const u8, type_idx: u32) Error!u32 {
        try n.@"export"(name, .{ .type = .{ .eq = type_idx } }, .{ .sort = .type, .idx = type_idx });
        defer n.section.next_idx.* += 1;
        return n.section.next_idx.*;
    }
};

const testing = std.testing;
const metadata_encode = @import("wit/metadata_encode.zig");
const metadata_decode = @import("wit/metadata_decode.zig");

/// Export the interfaces of world `w`, and describe the component for each.
/// Each line is a type with the types it uses, an import, or an export. The
/// types have the same numbers as in the component.
fn describeExports(arena: Allocator, wit: []const u8) ![]const u8 {
    const source = try std.fmt.allocPrint(arena, "package t:t;\n{s}", .{wit});
    const decoded = try metadata_decode.decode(arena, try metadata_encode.encodeWorldFromSource(arena, source, "w"));
    var types: std.ArrayList(ctypes.TypeDef) = .empty;
    var aliases: std.ArrayList(ctypes.Alias) = .empty;
    var order: std.ArrayList(ctypes.SectionEntry) = .empty;
    var next_idx: u32 = 0;
    var world: World = try .init(arena, .{
        .ar = arena,
        .types = &types,
        .aliases = &aliases,
        .order = &order,
        .next_idx = &next_idx,
    }, decoded.world_decls);
    for (decoded.externs, world.interfaces, 0..) |ext, *interface, i| {
        if (!ext.is_export) interface.instance_idx = @intCast(i);
        if (ext.is_export) for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| {
                try types.append(arena, .{ .resource = .{ .destructor = null } });
                try world.defineResource(i, name, try world.section.added(.type, types.items.len));
            },
            else => {},
        };
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (decoded.externs, 0..) |ext, i| {
        if (!ext.is_export) continue;
        const funcs = try arena.alloc(u32, ext.funcs.len);
        for (funcs, 0..) |*f, j| {
            _ = try world.funcType(i, j);
            f.* = @intCast(j);
        }
        try w.print("{s}\n", .{ext.qualified_name["t:t/".len..]});
        const exported = try world.exportInterface(i, funcs, 0, @intCast(i));
        const nested = exported.nested orelse continue;
        const args = exported.instance.instantiate.args;
        var known: u32 = 0;
        for (nested.section_order.?) |entry| switch (entry.kind) {
            .type => {
                const td = nested.types[entry.start];
                var refs: std.ArrayList(u32) = .empty;
                try type_walk.collectTypeDefRefs(arena, td, &refs, 0);
                for (refs.items) |ref| try testing.expect(ref < known);
                const kind = switch (td) {
                    .val => |v| @tagName(v),
                    else => @tagName(td),
                };
                try w.print("  {d} {s} {any}\n", .{ known, kind, refs.items });
                known += 1;
            },
            .import => {
                const import = nested.imports[entry.start];
                try testing.expectEqualStrings(import.name, args[entry.start].name);
                switch (import.desc) {
                    .func => |ty| try w.print("  import {s} {d}\n", .{ import.name, ty }),
                    .type => |bound| {
                        try w.print("  {d} import {s}", .{ known, import.name });
                        if (bound == .eq) try w.print(" {d}", .{bound.eq});
                        // Where the type comes from.
                        var type_idx: u32 = 0;
                        for (order.items) |o| {
                            if (type_idx == args[entry.start].sort_idx.idx and o.kind == .alias) {
                                const alias = aliases.items[o.start].instance_export;
                                const from = decoded.externs[alias.instance_idx];
                                try w.print(" = {s} {s}.{s}", .{
                                    if (from.is_export) "export" else "import",
                                    from.qualified_name["t:t/".len..],
                                    alias.name,
                                });
                            }
                            type_idx += 1;
                        }
                        try w.writeAll("\n");
                        known += 1;
                    },
                    else => unreachable,
                }
            },
            .@"export" => {
                const e = nested.exports[entry.start];
                if (e.desc == .type) {
                    try w.print("  {d} export {s} {d}\n", .{ known, e.name, e.desc.type.eq });
                    known += 1;
                } else try w.print("  export {s} {d}\n", .{ e.name, e.desc.func });
            },
            else => unreachable,
        };
    }
    return out.written();
}

test "exportInterface: imports the types that a used type needs first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\convert
        \\  0 enum_ {  }
        \\  1 import import-type-unit 0 = import units.unit
        \\  2 record { 1 }
        \\  3 import import-type-length 2 = import units.length
        \\  4 func { 3, 3 }
        \\  import import-func0 4
        \\  5 export length 3
        \\  6 func { 5, 5 }
        \\  export double 6
        \\
    , try describeExports(arena.allocator(),
        \\interface units {
        \\  enum unit { meter, foot }
        \\  record length { value: f64, unit: unit }
        \\}
        \\interface convert { use units.{length}; double: func(d: length) -> length; }
        \\world w { export convert; }
    ));
}

test "exportInterface: an interface that is imported and exported has two sets of types" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\s
        \\  0 record {  }
        \\  1 import import-type-p 0
        \\  2 func { 1 }
        \\  import import-func0 2
        \\  3 record {  }
        \\  4 export p 3
        \\  5 func { 4 }
        \\  export f 5
        \\e
        \\  0 record {  }
        \\  1 import import-type-p 0 = export s.p
        \\  2 func { 1, 1 }
        \\  import import-func0 2
        \\  3 export q 1
        \\  4 export r 3
        \\  5 func { 3, 4 }
        \\  export g 5
        \\
    , try describeExports(arena.allocator(),
        \\interface s { record p { x: s32 } f: func(a: p); }
        \\interface e { use s.{p as q}; type r = q; g: func(a: q) -> r; }
        \\world w { import s; import e; export e; export s; }
    ));
}

test "exportInterface: used, local, and aliased resources" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\e
        \\  0 import import-type-dir
        \\  1 borrow { 0 }
        \\  2 import import-type-file = import s.file
        \\  3 own { 2 }
        \\  4 func { 1, 3 }
        \\  import import-func0 4
        \\  5 export file 2
        \\  6 export dir 0
        \\  7 own { 5 }
        \\  8 export taken 7
        \\  9 export folder 6
        \\  10 borrow { 9 }
        \\  11 func { 10, 8 }
        \\  export open 11
        \\
    , try describeExports(arena.allocator(),
        \\interface s { resource file; }
        \\interface e {
        \\  use s.{file};
        \\  resource dir;
        \\  type folder = dir;
        \\  type taken = own<file>;
        \\  open: func(d: borrow<folder>) -> taken;
        \\}
        \\world w { export e; }
    ));
}
