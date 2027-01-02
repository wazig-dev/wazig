//! The adapter for WASI Preview 1, as a module of a component. It implements the functions of
//! `wasi_snapshot_preview1`, which libc uses, with the interfaces of WASI 0.2.
//!
//! `build_component.zig` makes the component. An adapter adds the same to it as with
//! `wasm-tools component new --adapt`:
//!
//!     shim     functions that call the ones in a table, which is still empty
//!     main     the program, which imports `wasi_snapshot_preview1` from `shim`
//!     adapter  imports the memory of `main`, and functions that the component imports
//!     fixup    puts functions of `adapter` and the component into the table of `shim`
//!
//! If the result of a function that the component imports needs memory, `adapter` allocates it. So
//! `adapter` has to be there before such a function is defined, and imports it from `shim`, too.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ctypes = @import("../types.zig");
const wtypes = @import("../core_types.zig");

const decode = @import("decode.zig");
const core_imports = @import("core_imports.zig");
const shim = @import("shim.zig");
const abi = @import("abi.zig");
const gc = @import("gc.zig");
const metadata_decode = @import("../wit/metadata_decode.zig");
const resource_intrinsics = @import("../resource_intrinsics.zig");

/// The parts of an adapter module that a program needs.
pub const Adapter = struct {
    /// The module that the program imports the functions of the adapter from.
    name: []const u8,
    bytes: []const u8,
    core: core_imports.Owned,
    /// The encoded world of the adapter. It also has what the program does not need.
    world: []const u8,

    pub fn init(
        arena: Allocator,
        name: []const u8,
        bytes: []const u8,
        program: core_imports.CoreInterface,
        /// Whether the component starts with `wasi:cli/run` of the adapter, if it has that.
        needs_run: bool,
    ) !Adapter {
        var required_exports: std.ArrayList([]const u8) = .empty;
        for (program.imports) |import| {
            if (import.kind == .func and std.mem.eql(u8, import.module_name, name))
                try required_exports.append(arena, import.field_name);
        }
        // What the component exports, such as `wasi:cli/run@0.2.6#run`.
        for ((try core_imports.extract(arena, bytes)).interface.exports) |item| {
            if (std.mem.findScalar(u8, item.name, '#') == null) continue;
            if (!needs_run and std.mem.find(u8, item.name, "wasi:cli/run@") != null) continue;
            try required_exports.append(arena, item.name);
        }
        const used_bytes = try gc.run(arena, bytes, required_exports.items);
        return .{
            .name = name,
            .bytes = try stripComponentTypeSections(arena, used_bytes),
            .core = try core_imports.extract(arena, used_bytes),
            .world = try decode.extractEncodedWorld(used_bytes) orelse return error.MissingEncodedWorld,
        };
    }
};

/// A component that is being built: some of its lists, and the next index of some kinds of items.
pub const Definitions = struct {
    ar: Allocator,
    core_modules: *std.ArrayList(ctypes.CoreModule),
    core_instances: *std.ArrayList(ctypes.CoreInstanceExpr),
    aliases: *std.ArrayList(ctypes.Alias),
    canons: *std.ArrayList(ctypes.Canon),
    order: *std.ArrayList(ctypes.SectionEntry),
    type_idx: *u32,
    func_idx: *u32,
    core_func_idx: *u32,

    fn added(d: Definitions, kind: ctypes.SectionKind, len: usize) !void {
        try d.order.append(d.ar, .{ .kind = kind, .start = @intCast(len - 1), .count = 1 });
    }

    fn alias(d: Definitions, sort: ctypes.Sort, instance_idx: u32, name: []const u8, next_idx: *u32) !u32 {
        try d.aliases.append(d.ar, .{ .instance_export = .{ .sort = sort, .instance_idx = instance_idx, .name = name } });
        try d.added(.alias, d.aliases.items.len);
        defer next_idx.* += 1;
        return next_idx.*;
    }

    fn coreFunc(d: Definitions, instance_idx: u32, name: []const u8) !u32 {
        return d.alias(.{ .core = .func }, instance_idx, name, d.core_func_idx);
    }

    fn canon(d: Definitions, item: ctypes.Canon) !u32 {
        try d.canons.append(d.ar, item);
        try d.added(.canon, d.canons.items.len);
        defer d.core_func_idx.* += 1;
        return d.core_func_idx.*;
    }

    fn coreInstance(d: Definitions, item: ctypes.CoreInstanceExpr) !u32 {
        try d.core_instances.append(d.ar, item);
        try d.added(.core_instance, d.core_instances.items.len);
        return @intCast(d.core_instances.items.len - 1);
    }

    fn instantiate(d: Definitions, module: []const u8, args: []const ctypes.CoreInstantiateArg) !u32 {
        try d.core_modules.append(d.ar, .{ .data = module });
        try d.added(.core_module, d.core_modules.items.len);
        const module_idx: u32 = @intCast(d.core_modules.items.len - 1);
        return d.coreInstance(.{ .instantiate = .{ .module_idx = module_idx, .args = args } });
    }
};

/// Adds an adapter to a component.
pub const Link = struct {
    adapter: *const Adapter,
    /// What the main module imports from the adapter, without duplicates.
    exports: []const core_imports.ImportEntry,
    imports: []Import,
    /// The functions of `shim` for the adapter: one for each of `exports`, and then one for each of
    /// `imports` that allocates memory.
    slots: []const shim.Slot,

    const main_module = "__main_module__";

    const Import = struct {
        module: []const u8,
        /// The interface that the component imports. It can have another version than `module`.
        interface: []const u8,
        name: []const u8,
        kind: union(enum) {
            /// The name of the resource.
            resource_drop: []const u8,
            func: abi.FuncOpts,
        },
        /// The resource or the function in the component. Set by `instantiate`.
        idx: u32 = undefined,

        fn allocates(import: Import) bool {
            return import.kind == .func and import.kind.func.realloc;
        }
    };

    /// `world` is that of the component.
    pub fn init(
        ar: Allocator,
        adapter: *const Adapter,
        main: core_imports.CoreInterface,
        world: metadata_decode.DecodedWorld,
    ) !Link {
        var slots: std.ArrayList(shim.Slot) = .empty;
        var exports: std.ArrayList(core_imports.ImportEntry) = .empty;
        main_imports: for (main.imports) |import| {
            if (import.kind != .func or !std.mem.eql(u8, import.module_name, adapter.name)) continue;
            for (exports.items) |known| {
                if (std.mem.eql(u8, known.field_name, import.field_name)) continue :main_imports;
            }
            const sig = import.sig orelse return error.UnsupportedAdapterShape;
            try exports.append(ar, import);
            try slots.append(ar, .{ .params = sig.params, .results = sig.results });
        }

        var imports: std.ArrayList(Import) = .empty;
        for (adapter.core.interface.imports) |import| {
            if (import.kind != .func or isLocal(import)) continue;
            const sig = import.sig orelse return error.UnsupportedAdapterShape;
            const ext_idx = metadata_decode.findImport(world.externs, import.module_name) orelse
                return error.UnsupportedAdapterShape;
            const ext = world.externs[ext_idx];
            var item: Import = .{
                .module = import.module_name,
                .interface = ext.qualified_name,
                .name = import.field_name,
                .kind = undefined,
            };
            var expected: core_imports.FuncSig = undefined;
            if (resource_intrinsics.classify(import.field_name)) |intrinsic| {
                if (intrinsic.kind != .drop) return error.UnsupportedAdapterShape;
                item.kind = .{ .resource_drop = intrinsic.resource };
                const core_sig = intrinsic.kind.coreSignature();
                expected = .{ .params = core_sig.params, .results = core_sig.results };
            } else {
                const func = findFunc(world, ext, import.field_name) orelse return error.UnsupportedAdapterShape;
                item.kind = .{ .func = abi.classifyFunc(func).opts };
                const core_sig = try abi.lowerCoreSig(ar, func);
                expected = .{ .params = core_sig.params, .results = core_sig.results };
            }
            if (!sigEql(sig, expected)) return error.UnsupportedAdapterShape;
            try imports.append(ar, item);
            if (item.allocates()) try slots.append(ar, .{ .params = sig.params, .results = sig.results });
        }
        return .{ .adapter = adapter, .exports = exports.items, .imports = imports.items, .slots = slots.items };
    }

    /// Whether the main module provides the import, and not the component.
    fn isLocal(import: core_imports.ImportEntry) bool {
        return std.mem.eql(u8, import.module_name, "env") or std.mem.eql(u8, import.module_name, main_module);
    }

    fn findFunc(
        world: metadata_decode.DecodedWorld,
        ext: metadata_decode.WorldExtern,
        name: []const u8,
    ) ?abi.FuncTypeRef {
        return for (ext.funcs) |func| {
            if (!std.mem.eql(u8, func.name, name) or func.sig.is_async) continue;
            break .{ .func = func.sig, .resolver = .{
                .inst_decls = ext.inst_decls,
                .world_decls = world.world_decls,
            } };
        } else null;
    }

    /// What the main module imports from the adapter. `first_slot` is the function of `shim` for the first slot.
    pub fn mainImports(link: Link, ar: Allocator, first_slot: u32) ![]const ctypes.CoreInlineExport {
        const funcs = try ar.alloc(ctypes.CoreInlineExport, link.exports.len);
        for (funcs, link.exports, first_slot..) |*func, import, idx| func.* = .{
            .name = import.field_name,
            .sort_idx = .{ .sort = .func, .idx = @intCast(idx) },
        };
        return funcs;
    }

    /// Instantiates the adapter. `instances` has the interfaces that the component imports.
    pub fn instantiate(
        link: Link,
        defs: Definitions,
        main: core_imports.CoreInterface,
        main_instance: u32,
        memory: u32,
        first_slot: u32,
        instances: *const std.StringHashMapUnmanaged(u32),
    ) !u32 {
        const ar = defs.ar;
        const adapter_imports = link.adapter.core.interface.imports;

        const env = try ar.dupe(ctypes.CoreInlineExport, &.{
            .{ .name = "memory", .sort_idx = .{ .sort = .memory, .idx = memory } },
        });
        const env_arg = try ar.dupe(ctypes.CoreInstantiateArg, &.{
            .{ .name = "env", .instance_idx = try defs.coreInstance(.{ .exports = env }) },
        });
        var args: std.ArrayList(ctypes.CoreInstantiateArg) = .empty;
        try args.appendSlice(ar, env_arg);

        var missing: std.ArrayList(core_imports.ImportEntry) = .empty;
        for (adapter_imports) |import| {
            if (import.kind != .func or !std.mem.eql(u8, import.module_name, main_module)) continue;
            if (main.findExport(import.field_name) == null) try missing.append(ar, import);
        }
        const fallback_instance: u32 = if (missing.items.len == 0) undefined else try defs.instantiate(
            try buildMainModuleFallback(ar, .{ .imports = missing.items, .exports = &.{} }),
            env_arg,
        );
        var main_funcs: std.ArrayList(ctypes.CoreInlineExport) = .empty;
        for (adapter_imports) |import| {
            if (import.kind != .func or !std.mem.eql(u8, import.module_name, main_module)) continue;
            const instance = if (main.findExport(import.field_name) == null) fallback_instance else main_instance;
            try main_funcs.append(ar, .{
                .name = import.field_name,
                .sort_idx = .{ .sort = .func, .idx = try defs.coreFunc(instance, import.field_name) },
            });
        }

        for (link.imports) |*import| {
            const instance = instances.get(import.interface) orelse return error.UnsupportedAdapterShape;
            import.idx = switch (import.kind) {
                .resource_drop => |resource| try defs.alias(.type, instance, resource, defs.type_idx),
                .func => try defs.alias(.func, instance, import.name, defs.func_idx),
            };
        }
        var modules: std.StringArrayHashMapUnmanaged(std.ArrayList(ctypes.CoreInlineExport)) = .empty;
        var next_slot: u32 = first_slot + @as(u32, @intCast(link.exports.len));
        for (link.imports) |import| {
            const core_func = switch (import.kind) {
                .resource_drop => try defs.canon(.{ .resource_drop = import.idx }),
                .func => |opts| if (import.allocates()) slot: {
                    defer next_slot += 1;
                    break :slot next_slot;
                } else try defs.canon(.{ .lower = .{
                    .func_idx = import.idx,
                    .opts = try buildCanonLowerOpts(ar, opts, memory, undefined, .utf8, false),
                } }),
            };
            const module = try modules.getOrPutValue(ar, import.module, .empty);
            try module.value_ptr.append(ar, .{
                .name = import.name,
                .sort_idx = .{ .sort = .func, .idx = core_func },
            });
        }

        if (main_funcs.items.len != 0) try args.append(ar, .{
            .name = main_module,
            .instance_idx = try defs.coreInstance(.{ .exports = main_funcs.items }),
        });
        for (modules.keys(), modules.values()) |name, funcs| try args.append(ar, .{
            .name = name,
            .instance_idx = try defs.coreInstance(.{ .exports = funcs.items }),
        });
        return defs.instantiate(link.adapter.bytes, args.items);
    }

    /// Defines the functions for `slots`, one after the other. Returns the first one.
    pub fn defineSlots(link: Link, defs: Definitions, adapter_instance: u32, memory: u32) !u32 {
        const realloc: u32 = for (link.imports) |import| {
            if (!import.allocates()) continue;
            const func = link.adapter.core.interface.findExport("cabi_import_realloc") orelse
                return error.UnsupportedAdapterShape;
            break try defs.coreFunc(adapter_instance, func.name);
        } else undefined;

        const first = defs.core_func_idx.*;
        for (link.exports) |import| _ = try defs.coreFunc(adapter_instance, import.field_name);
        for (link.imports) |import| {
            if (!import.allocates()) continue;
            _ = try defs.canon(.{ .lower = .{
                .func_idx = import.idx,
                .opts = try buildCanonLowerOpts(defs.ar, import.kind.func, memory, realloc, .utf8, false),
            } });
        }
        return first;
    }
};

/// Build the `CanonOpt[]` slice for a `canon.lower` derived from the
/// canonical-ABI classification of an imported func.
pub fn buildCanonLowerOpts(
    arena: Allocator,
    o: abi.FuncOpts,
    memory_core_idx: u32,
    realloc_core_idx: u32,
    string_encoding: ctypes.StringEncoding,
    is_async: bool,
) error{OutOfMemory}![]const ctypes.CanonOpt {
    var n: usize = 0;
    if (o.memory) n += 1;
    if (o.realloc) n += 1;
    if (o.string_encoding) n += 1;
    if (is_async) n += 1;

    const opts = try arena.alloc(ctypes.CanonOpt, n);
    var i: usize = 0;
    if (o.memory) {
        opts[i] = .{ .memory = memory_core_idx };
        i += 1;
    }
    if (o.realloc) {
        opts[i] = .{ .realloc = realloc_core_idx };
        i += 1;
    }
    if (o.string_encoding) {
        opts[i] = .{ .string_encoding = string_encoding };
        i += 1;
    }
    if (is_async) {
        opts[i] = .async_;
        i += 1;
    }
    return opts;
}

/// Build the `canon lift` option list for an exported func. Mirrors
/// `buildCanonLowerOpts` but uses `abi.LiftOpts` and adds an optional
/// `(post-return <cabi_post_…>)`. Emission order matches
/// `wit-component`: memory, realloc, string-encoding, post-return.
pub fn buildCanonLiftOpts(
    arena: Allocator,
    o: abi.LiftOpts,
    memory_core_idx: u32,
    realloc_core_idx: u32,
    string_encoding: ctypes.StringEncoding,
    post_return_core_idx: ?u32,
) error{OutOfMemory}![]const ctypes.CanonOpt {
    var n: usize = 0;
    if (o.memory) n += 1;
    if (o.realloc) n += 1;
    if (o.string_encoding) n += 1;
    if (post_return_core_idx != null) n += 1;

    const opts = try arena.alloc(ctypes.CanonOpt, n);
    var i: usize = 0;
    if (o.memory) {
        opts[i] = .{ .memory = memory_core_idx };
        i += 1;
    }
    if (o.realloc) {
        opts[i] = .{ .realloc = realloc_core_idx };
        i += 1;
    }
    if (o.string_encoding) {
        opts[i] = .{ .string_encoding = string_encoding };
        i += 1;
    }
    if (post_return_core_idx) |p| {
        opts[i] = .{ .post_return = p };
        i += 1;
    }
    return opts;
}

test "buildCanonLiftOpts emits memory realloc and UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const opts = try buildCanonLiftOpts(
        arena.allocator(),
        .{
            .memory = true,
            .realloc = true,
            .string_encoding = true,
            .needs_post_return = false,
        },
        7,
        11,
        .utf8,
        null,
    );
    try testing.expectEqual(@as(usize, 3), opts.len);
    try testing.expectEqual(@as(u32, 7), opts[0].memory);
    try testing.expectEqual(@as(u32, 11), opts[1].realloc);
    try testing.expectEqual(ctypes.StringEncoding.utf8, opts[2].string_encoding);
}

/// Synthesize a tiny core module that exports trapping versions of
/// every `__main_module__.<name>` import the adapter requires that
/// the embed doesn't already export.
///
/// For embeds that don't export `cabi_realloc` (very common — Zig
/// and Rust wasip1 builds usually don't), the adapter still imports
/// it as a code dependency. We materialise a trap stub: when the
/// adapter actually invokes it (which only happens when call args
/// or results need realloc'd buffers, neither of which is exercised
/// by hello-world style programs), the trap surfaces as a clean
/// runtime error rather than silent miscompilation.
fn buildMainModuleFallback(arena: Allocator, adapter_iface: core_imports.CoreInterface) ![]u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    var unique_sigs = std.ArrayList(core_imports.FuncSig).empty;
    var sig_for_export = std.ArrayList(struct {
        name: []const u8,
        sig_idx: u32,
    }).empty;

    for (adapter_iface.imports) |im| {
        if (im.kind != .func) continue;
        if (!std.mem.eql(u8, im.module_name, "__main_module__")) continue;
        const sig = im.sig orelse continue;

        var found: ?u32 = null;
        for (unique_sigs.items, 0..) |u, i| {
            if (sigEql(u, sig)) {
                found = @intCast(i);
                break;
            }
        }
        const idx = found orelse blk: {
            const i: u32 = @intCast(unique_sigs.items.len);
            try unique_sigs.append(arena, sig);
            break :blk i;
        };
        try sig_for_export.append(arena, .{ .name = im.field_name, .sig_idx = idx });
    }

    if (sig_for_export.items.len == 0) {
        // Nothing to synthesize. Caller shouldn't have asked.
        try writeSection(arena, &out, 0x01, &.{0x00});
        return out.toOwnedSlice(arena);
    }

    // Detect whether any export is `cabi_realloc`. When present we
    // emit a working `realloc_via_memory_grow` body (using an
    // imported `env.memory`) so that adapter code paths which
    // legitimately call `cabi_realloc` (e.g. canon-lifting list-typed
    // returns from wasi:io APIs) get a real allocation instead of
    // trapping. Mirrors `wit-component/src/gc.rs:realloc_via_memory_grow`.
    const cabi_realloc_idx: ?u32 = blk: {
        for (sig_for_export.items, 0..) |se, i| {
            if (std.mem.eql(u8, se.name, "cabi_realloc")) break :blk @intCast(i);
        }
        break :blk null;
    };
    const needs_memory = cabi_realloc_idx != null;

    // type section
    {
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(unique_sigs.items.len));
        for (unique_sigs.items) |s| {
            try body.append(arena, 0x60);
            try writeU32Leb(arena, &body, @intCast(s.params.len));
            for (s.params) |p| try body.append(arena, valTypeByte(p));
            try writeU32Leb(arena, &body, @intCast(s.results.len));
            for (s.results) |r| try body.append(arena, valTypeByte(r));
        }
        try writeSection(arena, &out, 0x01, body.items);
    }

    // import section: env.memory (only when a working cabi_realloc
    // is being emitted).
    if (needs_memory) {
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, 1); // one import
        const mod_name = "env";
        try writeU32Leb(arena, &body, @intCast(mod_name.len));
        try body.appendSlice(arena, mod_name);
        const field_name = "memory";
        try writeU32Leb(arena, &body, @intCast(field_name.len));
        try body.appendSlice(arena, field_name);
        try body.append(arena, 0x02); // memory desc
        try body.append(arena, 0x00); // limits: min only
        try writeU32Leb(arena, &body, 0); // initial pages
        try writeSection(arena, &out, 0x02, body.items);
    }

    // function section: one func per export, all using its sig idx
    {
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(sig_for_export.items.len));
        for (sig_for_export.items) |se| try writeU32Leb(arena, &body, se.sig_idx);
        try writeSection(arena, &out, 0x03, body.items);
    }

    // export section
    {
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(sig_for_export.items.len));
        for (sig_for_export.items, 0..) |se, fi| {
            try writeU32Leb(arena, &body, @intCast(se.name.len));
            try body.appendSlice(arena, se.name);
            try body.append(arena, 0x00); // export desc: func
            try writeU32Leb(arena, &body, @intCast(fi));
        }
        try writeSection(arena, &out, 0x07, body.items);
    }

    // code section: trap stub for everything except cabi_realloc,
    // which gets a working `realloc_via_memory_grow` body.
    {
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(sig_for_export.items.len));
        for (sig_for_export.items, 0..) |_, i| {
            if (cabi_realloc_idx != null and i == cabi_realloc_idx.?) {
                const fb = reallocViaMemoryGrowBody();
                try writeU32Leb(arena, &body, @intCast(fb.len));
                try body.appendSlice(arena, &fb);
            } else {
                // body: locals_count=0 (LEB 0), unreachable (0x00), end (0x0b)
                const fb = [_]u8{ 0x00, 0x00, 0x0b };
                try writeU32Leb(arena, &body, @intCast(fb.len));
                try body.appendSlice(arena, &fb);
            }
        }
        try writeSection(arena, &out, 0x0a, body.items);
    }

    return out.toOwnedSlice(arena);
}

fn sigEql(a: core_imports.FuncSig, b: core_imports.FuncSig) bool {
    return std.mem.eql(wtypes.ValType, a.params, b.params) and
        std.mem.eql(wtypes.ValType, a.results, b.results);
}

/// Body bytes for a `cabi_realloc(i32, i32, i32, i32) -> i32` that
/// only honors fresh page-sized allocations (panics otherwise).
/// Mirrors `wit-component/src/gc.rs::realloc_via_memory_grow`.
///
/// One i32 local is declared to hold the `memory.grow` result before
/// the bounds-check trap branch (params 0-3 are old_ptr, old_len,
/// align, new_len; local 4 is the grow result).
fn reallocViaMemoryGrowBody() [51]u8 {
    return [_]u8{
        // locals: 1 group of 1 i32
        0x01, 0x01, 0x7f,
        // assert old_ptr (local 0) == 0
        0x41, 0x00, 0x20,
        0x00, 0x47, 0x04,
        0x40, 0x00, 0x0b,
        // assert old_len (local 1) == 0
        0x41, 0x00, 0x20,
        0x01, 0x47, 0x04,
        0x40, 0x00, 0x0b,
        // assert new_len (local 3) == 65536
        0x41, 0x80, 0x80,
        0x04, 0x20, 0x03,
        0x47, 0x04, 0x40,
        0x00, 0x0b,
        // memory.grow 0 → local.tee 4
        0x41,
        0x01, 0x40, 0x00,
        0x22, 0x04,
        // check grow result == -1 → unreachable
        0x41,
        0x7f, 0x46, 0x04,
        0x40, 0x00, 0x0b,
        // return local.get 4 << 16
        0x20, 0x04, 0x41,
        0x10, 0x74,
        0x0b, // function end
    };
}

fn valTypeByte(v: wtypes.ValType) u8 {
    return switch (v) {
        .i32 => 0x7f,
        .i64 => 0x7e,
        .f32 => 0x7d,
        .f64 => 0x7c,
        else => 0x7f,
    };
}

fn writeSection(arena: Allocator, out: *std.ArrayList(u8), id: u8, body: []const u8) !void {
    try out.append(arena, id);
    try writeU32Leb(arena, out, @intCast(body.len));
    try out.appendSlice(arena, body);
}

// ── Custom-section stripping ──────────────────────────────────────────────

/// Strip `component-type:*` custom sections from a core wasm binary.
pub fn stripComponentTypeSections(arena: Allocator, core_bytes: []const u8) ![]u8 {
    if (core_bytes.len < 8) return error.InvalidAdapterCore;
    if (!std.mem.eql(u8, core_bytes[0..4], "\x00asm")) return error.InvalidAdapterCore;

    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, core_bytes[0..8]);

    var i: usize = 8;
    while (i < core_bytes.len) {
        const id = core_bytes[i];
        i += 1;
        const sz = try readU32Leb(core_bytes, i);
        i += sz.bytes_read;
        if (i + sz.value > core_bytes.len) return error.InvalidAdapterCore;
        const body = core_bytes[i .. i + sz.value];
        i += sz.value;

        if (id == 0 and body.len > 0) {
            const n = readU32Leb(body, 0) catch return error.InvalidAdapterCore;
            if (n.bytes_read + n.value <= body.len) {
                const sec_name = body[n.bytes_read .. n.bytes_read + n.value];
                if (std.mem.startsWith(u8, sec_name, "component-type:")) continue;
            }
        }
        try out.append(arena, id);
        try writeU32Leb(arena, &out, sz.value);
        try out.appendSlice(arena, body);
    }
    return out.toOwnedSlice(arena);
}

const LebRead = struct { value: u32, bytes_read: usize };

fn readU32Leb(buf: []const u8, start: usize) !LebRead {
    var result: u32 = 0;
    var shift: u5 = 0;
    var i: usize = start;
    while (i < buf.len) : (i += 1) {
        const b = buf[i];
        result |= @as(u32, b & 0x7f) << shift;
        if ((b & 0x80) == 0) {
            return .{ .value = result, .bytes_read = i + 1 - start };
        }
        if (shift >= 25) return error.LebOverflow;
        shift += 7;
    }
    return error.LebTruncated;
}

fn writeU32Leb(arena: Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var x = v;
    while (true) {
        var byte: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x != 0) byte |= 0x80;
        try out.append(arena, byte);
        if (x == 0) break;
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "stripComponentTypeSections: drops component-type custom, keeps others" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = std.ArrayList(u8).empty;
    try src.appendSlice(arena, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // custom section "component-type:wit-bindgen:0.43.0:foo:encoded world"
    {
        const name = "component-type:wit-bindgen:0.43.0:foo:encoded world";
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(name.len));
        try body.appendSlice(arena, name);
        try body.appendSlice(arena, "payload");
        try writeSection(arena, &src, 0x00, body.items);
    }
    // unrelated custom section "name"
    {
        const name = "name";
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(name.len));
        try body.appendSlice(arena, name);
        try body.appendSlice(arena, "\x00\x00");
        try writeSection(arena, &src, 0x00, body.items);
    }
    // unrelated bare custom "component-type" (intentionally NOT prefixed
    // with "component-type:" — strip should leave it alone).
    {
        const name = "component-type";
        var body = std.ArrayList(u8).empty;
        try writeU32Leb(arena, &body, @intCast(name.len));
        try body.appendSlice(arena, name);
        try body.appendSlice(arena, "embed-payload");
        try writeSection(arena, &src, 0x00, body.items);
    }

    const stripped = try stripComponentTypeSections(arena, src.items);

    // Magic + version preserved.
    try testing.expectEqualSlices(u8, src.items[0..8], stripped[0..8]);
    // The dropped section's payload should not appear.
    try testing.expect(std.mem.indexOf(u8, stripped, "wit-bindgen") == null);
    // The kept sections' payloads should both still appear.
    try testing.expect(std.mem.indexOf(u8, stripped, "name") != null);
    try testing.expect(std.mem.indexOf(u8, stripped, "embed-payload") != null);
}

test "stripComponentTypeSections: rejects non-core bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidAdapterCore, stripComponentTypeSections(arena, "not-wasm"));
}

test "buildMainModuleFallback: synthesizes trapping export per __main_module__ import" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const realloc_params = [_]wtypes.ValType{ .i32, .i32, .i32, .i32 };
    const realloc_results = [_]wtypes.ValType{.i32};
    const start_params = [_]wtypes.ValType{};
    const start_results = [_]wtypes.ValType{};
    const imports = [_]core_imports.ImportEntry{
        .{
            .module_name = "__main_module__",
            .field_name = "cabi_realloc",
            .kind = .func,
            .sig = .{ .params = &realloc_params, .results = &realloc_results },
        },
        .{
            .module_name = "__main_module__",
            .field_name = "_start",
            .kind = .func,
            .sig = .{ .params = &start_params, .results = &start_results },
        },
        // Non-__main_module__ imports must be ignored.
        .{
            .module_name = "wasi:cli/environment@0.2.6",
            .field_name = "get-environment",
            .kind = .func,
            .sig = .{ .params = &start_params, .results = &start_results },
        },
    };
    const iface = core_imports.CoreInterface{
        .imports = &imports,
        .exports = &.{},
    };

    const wasm = try buildMainModuleFallback(arena, iface);

    // The result is a valid core wasm and re-parses through core_imports.
    var owned = try core_imports.extract(testing.allocator, wasm);
    defer owned.deinit();

    // Two exports, one per __main_module__ import; their sigs match.
    try testing.expectEqual(@as(usize, 2), owned.interface.exports.len);

    const realloc_e = owned.interface.findExport("cabi_realloc") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(wtypes.ExternalKind.func, realloc_e.kind);
    try testing.expect(realloc_e.sig != null);
    try testing.expectEqualSlices(wtypes.ValType, &realloc_params, realloc_e.sig.?.params);
    try testing.expectEqualSlices(wtypes.ValType, &realloc_results, realloc_e.sig.?.results);

    const start_e = owned.interface.findExport("_start") orelse return error.TestUnexpectedResult;
    try testing.expect(start_e.sig != null);
    try testing.expectEqual(@as(usize, 0), start_e.sig.?.params.len);
    try testing.expectEqual(@as(usize, 0), start_e.sig.?.results.len);

    // The unrelated wasi import must NOT have been turned into an export.
    try testing.expect(owned.interface.findExport("get-environment") == null);
}

const test_fixtures = @import("test_fixtures.zig");
const loader = @import("../loader.zig");
const leb = @import("../leb128.zig");

/// Makes a component of a module and an adapter.
fn testLink(gpa: Allocator, main: []const u8, adapter: []const u8) ![]u8 {
    return @import("../root.zig").linkComponent(gpa, main, .{ .custom_adapter_bytes = adapter });
}

test "command adapter" {
    const a = testing.allocator;

    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticEmbed(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    // The wrapping component lifts exactly one top-level export — the
    // `wasi:cli/run@…` instance — regardless of what the adapter
    // declared internally.
    try testing.expectEqual(@as(usize, 1), comp.exports.len);
    try testing.expect(std.mem.startsWith(u8, comp.exports[0].name, "wasi:cli/run@"));
    try testing.expect(comp.exports[0].desc == .instance);

    // Top-level imports surface every live WASI namespace post-GC.
    // The fixture's adapter imports exactly one
    // (`wasi:cli/stdout@0.1.0`); every other namespace declared by
    // the encoded world should have been pruned because no canon-lower
    // import in the GC'd adapter references it.
    var saw_stdout = false;
    for (comp.imports) |im| {
        if (std.mem.eql(u8, im.name, test_fixtures.STDOUT_NAMESPACE)) {
            saw_stdout = true;
            try testing.expect(im.desc == .instance);
        }
    }
    try testing.expect(saw_stdout);

    // Inner core modules: shim + embed + adapter + fixup. The
    // optional `__main_module__` fallback is only emitted when the
    // adapter imports something from `__main_module__` that the embed
    // does not export. Our synthetic embed exports `_start` (matching
    // the adapter's only `__main_module__` import) so the fallback
    // is omitted.
    try testing.expectEqual(@as(usize, 4), comp.core_modules.len);
}

test "reactor adapter" {
    const a = testing.allocator;

    const adapter_bytes = try test_fixtures.buildSyntheticReactorAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticReactorEmbed(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    // Reactor: one top-level export per embed export interface.
    // Our synthetic embed exports the single `docs:counter/api@…`
    // interface, so exactly one instance export and NO
    // `wasi:cli/run@…` (this is the visible reactor signature).
    try testing.expectEqual(@as(usize, 1), comp.exports.len);
    try testing.expectEqualStrings(test_fixtures.REACTOR_API_NAMESPACE, comp.exports[0].name);
    try testing.expect(comp.exports[0].desc == .instance);
    for (comp.exports) |ex| {
        try testing.expect(!std.mem.startsWith(u8, ex.name, "wasi:cli/run@"));
    }

    // Top-level imports surface live WASI namespaces post-GC. The
    // reactor adapter imports exactly one (`wasi:cli/stdout@…`).
    var saw_stdout = false;
    for (comp.imports) |im| {
        if (std.mem.eql(u8, im.name, test_fixtures.STDOUT_NAMESPACE)) {
            saw_stdout = true;
            try testing.expect(im.desc == .instance);
        }
    }
    try testing.expect(saw_stdout);

    // Inner core modules: shim + embed + adapter + fixup. NO
    // `__main_module__` fallback module — the reactor adapter has
    // zero `__main_module__.<x>` imports.
    try testing.expectEqual(@as(usize, 4), comp.core_modules.len);
}

test "reactor adapter that imports __main_module__" {
    const a = testing.allocator;

    // Hand-roll a "fake reactor" adapter: no `<iface>#name` exports
    // but it imports `__main_module__._start`. The standard wasmtime
    // preview1 adapters (command *and* reactor) import from
    // `__main_module__` (e.g. `cabi_realloc`), so those imports have
    // to come from the embed's exports (or a generated fallback).
    // See cataggar/wabt#327.
    //
    // The fixture is otherwise structurally valid: env.memory +
    // wasi:cli/stdout.flush imports keep the GC happy, fd_write +
    // cabi_import_realloc satisfy the embed's preview1 import.
    var ad = std.ArrayList(u8).empty;
    defer ad.deinit(a);
    try ad.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section: () -> i32, () -> ()
    try ad.appendSlice(a, &.{ 0x01, 0x08, 0x02, 0x60, 0x00, 0x01, 0x7f, 0x60, 0x00, 0x00 });

    // Import section: env.memory, __main_module__._start, wasi:cli/stdout.flush
    {
        var imp = std.ArrayList(u8).empty;
        defer imp.deinit(a);
        try imp.append(a, 0x03);
        // env.memory
        try imp.appendSlice(a, &.{ 3, 'e', 'n', 'v', 6, 'm', 'e', 'm', 'o', 'r', 'y', 0x02, 0x00, 0x00 });
        // __main_module__._start (typeidx 1)
        try imp.appendSlice(a, &.{ 15, '_', '_', 'm', 'a', 'i', 'n', '_', 'm', 'o', 'd', 'u', 'l', 'e', '_', '_', 6, '_', 's', 't', 'a', 'r', 't', 0x00, 0x01 });
        // wasi:cli/stdout@0.1.0.flush (typeidx 0)
        const ns = "wasi:cli/stdout@0.1.0";
        try imp.append(a, @intCast(ns.len));
        try imp.appendSlice(a, ns);
        try imp.appendSlice(a, &.{ 5, 'f', 'l', 'u', 's', 'h', 0x00, 0x00 });
        try ad.append(a, 0x02);
        var len_buf: [5]u8 = undefined;
        const n = leb.writeU32Leb128(&len_buf, @intCast(imp.items.len));
        try ad.appendSlice(a, len_buf[0..n]);
        try ad.appendSlice(a, imp.items);
    }
    // Function section: 2 funcs, type 0
    try ad.appendSlice(a, &.{ 0x03, 0x03, 0x02, 0x00, 0x00 });
    // Export section: fd_write (func 2), cabi_import_realloc (func 3)
    // Imported funcs: _start (idx 0), stdout.flush (idx 1).
    {
        var exp = std.ArrayList(u8).empty;
        defer exp.deinit(a);
        try exp.append(a, 0x02);
        try exp.appendSlice(a, &.{ 8, 'f', 'd', '_', 'w', 'r', 'i', 't', 'e', 0x00, 0x02 });
        try exp.appendSlice(a, &.{ 19, 'c', 'a', 'b', 'i', '_', 'i', 'm', 'p', 'o', 'r', 't', '_', 'r', 'e', 'a', 'l', 'l', 'o', 'c', 0x00, 0x03 });
        try ad.append(a, 0x07);
        var len_buf: [5]u8 = undefined;
        const n = leb.writeU32Leb128(&len_buf, @intCast(exp.items.len));
        try ad.appendSlice(a, len_buf[0..n]);
        try ad.appendSlice(a, exp.items);
    }
    // Code section: 2 bodies
    // body 0 (fd_write): call $0 (_start); call $1 (stdout.flush); drop; i32.const 0; end
    //   — calls both imports so neither gets GC'd.
    // body 1 (cabi_import_realloc): i32.const 0; end
    try ad.appendSlice(a, &.{
        0x0a, 0x10, 0x02,
        0x09, 0x00, 0x10,
        0x00, 0x10, 0x01,
        0x1a, 0x41, 0x00,
        0x0b, 0x04, 0x00,
        0x41, 0x00, 0x0b,
    });

    const metadata_encode = @import("../wit/metadata_encode.zig");
    const ct = try metadata_encode.encodeWorldFromSource(a, "package wasi:cli@0.1.0;\ninterface stdout { flush: func() -> u32; }\nworld reactor { import stdout; }", "reactor");
    defer a.free(ct);

    const sec_name = "component-type:wasi:cli@0.1.0:reactor:encoded world";
    var name_leb_buf: [5]u8 = undefined;
    const name_leb_n = leb.writeU32Leb128(&name_leb_buf, @intCast(sec_name.len));
    const body_len = name_leb_n + sec_name.len + ct.len;

    try ad.append(a, 0x00);
    var size_leb_buf: [5]u8 = undefined;
    const size_leb_n = leb.writeU32Leb128(&size_leb_buf, @intCast(body_len));
    try ad.appendSlice(a, size_leb_buf[0..size_leb_n]);
    try ad.appendSlice(a, name_leb_buf[0..name_leb_n]);
    try ad.appendSlice(a, sec_name);
    try ad.appendSlice(a, ct);

    const embed_bytes = try test_fixtures.buildSyntheticReactorEmbed(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, ad.items);
    defer a.free(out);
    try testing.expect(out.len > 0);
}

test "adapter #228: embed's iface body Defined() decls survive in wrapping component's import body" {
    // Reproducer for cataggar/wabt#228.
    //
    // The embed's `component-type:<world>` custom section declares
    // an import iface `docs:demo/api` whose `compute` func returns
    // a `result<u32, u32>`. Without the supporting
    // `Type(Defined(Result))` typedef the FuncType's `type_idx`
    // operand points at, wasm-tools rejects the component with
    // `unknown type N: type index out of bounds`.
    //
    // This test asserts the three
    // canonical decls survive in the wrapping component's iface
    // body in the right order with consistent local-type-idx refs.
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticEmbedWithExtraDefinedImport(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    // Find the wrapping component's `docs:demo/api@0.1.0` import.
    var maybe_inst_idx: ?u32 = null;
    for (comp.imports) |im| {
        if (std.mem.eql(u8, im.name, test_fixtures.EXTRA_DEFINED_NAMESPACE)) {
            try testing.expect(im.desc == .instance);
            maybe_inst_idx = im.desc.instance;
        }
    }
    try testing.expect(maybe_inst_idx != null);

    const contrib = comp.type_indexspace[maybe_inst_idx.?];
    try testing.expect(contrib == .type_def);
    const td = comp.types[contrib.type_def];
    try testing.expect(td == .instance);

    // The iface body must carry the full canonical shape:
    //   [0] Type(Defined Result)
    //   [1] Type(Func)
    //   [2] Export "compute" desc=.func=<slot pointing at [1]>
    //
    // And the Func's results=Unnamed(Type(0)) must resolve to the
    // Defined Result at slot 0 (NOT dangle past the body's local
    // type-index range).
    const decls = td.instance.decls;
    try testing.expectEqual(@as(usize, 3), decls.len);

    // decl[0]: Defined Result typedef.
    try testing.expect(decls[0] == .type);
    try testing.expect(decls[0].type == .result);

    // decl[1]: Func typedef whose result type is `Unnamed(Type(0))`.
    try testing.expect(decls[1] == .type);
    try testing.expect(decls[1].type == .func);
    const ft = decls[1].type.func;
    try testing.expect(ft.results == .unnamed);
    try testing.expect(ft.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 0), ft.results.unnamed.type_idx);

    // decl[2]: Export "compute" pointing at the Func at slot 1.
    try testing.expect(decls[2] == .@"export");
    const e = decls[2].@"export";
    try testing.expectEqualStrings("compute", e.name);
    try testing.expect(e.desc == .func);
    try testing.expectEqual(@as(u32, 1), e.desc.func);
}

test "adapter #230: embed-extra canon.lower carries memory + string_encoding opts for string-using sigs" {
    // Regression for cataggar/wabt#230.
    //
    // The fixture's `compute: func(s: string) -> singleton`
    // (where `record singleton { a: u32 }`) classifies as needing
    // memory + string_encoding (string param) but not realloc
    // (result is flat). It is called through the shim, because those
    // options need the embed's instance.
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticEmbedWithExtraStringImport(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    // Find the canon.lower for compute. Its opts list must include
    // `memory` and `string_encoding`. (Realloc is NOT expected for
    // this sig — the singleton record flat-returns as i32.)
    var saw_lower_with_opts = false;
    for (comp.canons) |c| switch (c) {
        .lower => |l| {
            var has_memory = false;
            var has_string_encoding = false;
            for (l.opts) |o| switch (o) {
                .memory => has_memory = true,
                .string_encoding => has_string_encoding = true,
                else => {},
            };
            if (has_memory and has_string_encoding) saw_lower_with_opts = true;
        },
        else => {},
    };
    try testing.expect(saw_lower_with_opts);

    // The wrapping component's `docs:opts/api` import body is
    // alias-free + canonical (carries the `record singleton`
    // Defined typedef — also covers the #228 type-closure path
    // for the string-using case).
    var saw_record_decl = false;
    for (comp.imports) |im| {
        if (!std.mem.eql(u8, im.name, test_fixtures.EXTRA_STRING_NAMESPACE)) continue;
        const contrib = comp.type_indexspace[im.desc.instance];
        if (contrib != .type_def) continue;
        const td = comp.types[contrib.type_def];
        if (td != .instance) continue;
        for (td.instance.decls) |d| switch (d) {
            .type => |tt| if (tt == .record) {
                saw_record_decl = true;
            },
            else => {},
        };
    }
    try testing.expect(saw_record_decl);
}

test "adapter #241: resource-bearing embed-extra import keeps own/borrow/option (not flattened to u32)" {
    // Regression for cataggar/wabt#241.
    //
    // A component built from an embed whose WIT imports a resource-
    // bearing interface (the minimal shape of `wasi:http/types` /
    // `wasi:io/poll`) was malformed: the wrapping component's import
    // instance-type body for that namespace lost its resource type
    // definitions and had every method param flattened to bare `u32`
    // — `borrow<R>` self handles, `own<R>` constructor results, and
    // `option<string>` args all collapsed — so `wasm-tools validate`
    // rejected it with `[constructor]… should return (own $T)`.
    //
    // This test links the resource fixture and asserts the
    // wrapping component's `docs:res/api@0.1.0` import body still
    // carries (1) a `(type (sub resource))` export, (2) an `own`
    // handle typedef (the constructor result), (3) a `borrow` handle
    // typedef (the method self), and (4) an `option` typedef (the
    // `option<string>` arg).
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticEmbedWithResourceImport(a);
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    // Locate the wrapping component's `docs:res/api@0.1.0` import.
    var maybe_inst_idx: ?u32 = null;
    for (comp.imports) |im| {
        if (std.mem.eql(u8, im.name, test_fixtures.EXTRA_RESOURCE_NAMESPACE)) {
            try testing.expect(im.desc == .instance);
            maybe_inst_idx = im.desc.instance;
        }
    }
    try testing.expect(maybe_inst_idx != null);

    const contrib = comp.type_indexspace[maybe_inst_idx.?];
    try testing.expect(contrib == .type_def);
    const td = comp.types[contrib.type_def];
    try testing.expect(td == .instance);
    const decls = td.instance.decls;

    // Scan the body for the typed decls the lossy fallback would drop.
    var has_sub_resource = false;
    var has_own = false;
    var has_borrow = false;
    var has_option = false;
    var ctor_func_slot: ?u32 = null;

    // Build the body's local type-slot table (1:1 with type-allocating
    // decls) so we can resolve `[constructor]thing`'s func result.
    var slots = std.ArrayList(?ctypes.TypeDef).empty;
    for (decls) |d| switch (d) {
        .type => |t| {
            switch (t) {
                .val => |v| switch (v) {
                    .own => has_own = true,
                    .borrow => has_borrow = true,
                    else => {},
                },
                .option => has_option = true,
                else => {},
            }
            try slots.append(arena.allocator(), t);
        },
        .alias => |al| {
            const sort: ctypes.Sort = switch (al) {
                .instance_export => |ie| ie.sort,
                .outer => |o| o.sort,
            };
            if (sort == .type) try slots.append(arena.allocator(), null);
        },
        .@"export" => |e| switch (e.desc) {
            .type => |tb| {
                if (tb == .sub_resource) has_sub_resource = true;
                try slots.append(arena.allocator(), null);
            },
            .func => |fidx| {
                if (std.mem.eql(u8, e.name, test_fixtures.EXTRA_RESOURCE_CTOR)) ctor_func_slot = fidx;
            },
            else => {},
        },
        else => {},
    };

    // (1) Resource type definition survives.
    try testing.expect(has_sub_resource);
    // (2)+(3) own + borrow handle typedefs survive (constructor result +
    // method self), proving params were NOT flattened to bare u32.
    try testing.expect(has_own);
    try testing.expect(has_borrow);
    // (4) the `option<string>` arg survives as an option typedef.
    try testing.expect(has_option);

    // Precise check for defect #2: `[constructor]thing`'s func result
    // resolves to an `own<thing>` handle, not a plain scalar.
    try testing.expect(ctor_func_slot != null);
    const ctor_td = slots.items[ctor_func_slot.?] orelse unreachable;
    try testing.expect(ctor_td == .func);
    const res = ctor_td.func.results;
    try testing.expect(res == .unnamed);
    const res_vt: ctypes.ValType = switch (res.unnamed) {
        .type_idx => |k| blk: {
            const slot_td = slots.items[k] orelse break :blk res.unnamed;
            break :blk if (slot_td == .val) slot_td.val else res.unnamed;
        },
        else => res.unnamed,
    };
    try testing.expect(res_vt == .own);
}

fn testImportInstanceBody(
    comp: *const ctypes.Component,
    name: []const u8,
) ?[]const ctypes.Decl {
    for (comp.imports) |im| {
        if (!std.mem.eql(u8, im.name, name) or im.desc != .instance) continue;
        if (im.desc.instance >= comp.type_indexspace.len) return null;
        const contributor = comp.type_indexspace[im.desc.instance];
        if (contributor != .type_def or contributor.type_def >= comp.types.len) return null;
        const td = comp.types[contributor.type_def];
        if (td != .instance) return null;
        return td.instance.decls;
    }
    return null;
}

fn testCoreBundleContaining(
    comp: *const ctypes.Component,
    field: []const u8,
) ?[]const ctypes.CoreInlineExport {
    for (comp.core_instances) |instance| switch (instance) {
        .exports => |exports| {
            for (exports) |e| {
                if (std.mem.eql(u8, e.name, field)) return exports;
            }
        },
        else => {},
    };
    return null;
}

fn testImportedInstanceIndex(
    comp: *const ctypes.Component,
    import_idx: u32,
) ?u32 {
    for (comp.comp_instance_indexspace, 0..) |contributor, idx| switch (contributor) {
        .import => |candidate| if (candidate == import_idx) return @intCast(idx),
        else => {},
    };
    return null;
}

fn testExpectImportedResourceAlias(
    comp: *const ctypes.Component,
    type_idx: u32,
    instance_idx: u32,
    resource_name: []const u8,
) !void {
    if (type_idx >= comp.type_indexspace.len) return error.TestUnexpectedResult;
    const contributor = comp.type_indexspace[type_idx];
    if (contributor != .alias or contributor.alias >= comp.aliases.len)
        return error.TestUnexpectedResult;
    const alias = comp.aliases[contributor.alias];
    if (alias != .instance_export) return error.TestUnexpectedResult;
    try testing.expect(alias.instance_export.sort == .type);
    try testing.expectEqual(instance_idx, alias.instance_export.instance_idx);
    try testing.expectEqualStrings(resource_name, alias.instance_export.name);
}

fn testInstanceBodyTypeSlots(
    allocator: Allocator,
    decls: []const ctypes.Decl,
) ![]const ?ctypes.TypeDef {
    var slots = std.ArrayList(?ctypes.TypeDef).empty;
    for (decls) |decl| switch (decl) {
        .type => |ty| try slots.append(allocator, ty),
        .alias => |alias| {
            const sort: ctypes.Sort = switch (alias) {
                .instance_export => |ie| ie.sort,
                .outer => |outer| outer.sort,
            };
            if (sort == .type) try slots.append(allocator, null);
        },
        .import => |im| if (im.desc == .type) {
            try slots.append(allocator, null);
        },
        .@"export" => |ex| if (ex.desc == .type) {
            try slots.append(allocator, null);
        },
        .core_type => {},
    };
    return slots.toOwnedSlice(allocator);
}

test "adapter #328: resource-only metadata import prunes unused methods" {
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes = try test_fixtures.buildSyntheticEmbedWithDirectResourceImportsVariant(
        a,
        .resource_only,
    );
    defer a.free(embed_bytes);

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comp = try loader.load(out, arena.allocator());

    const body = testImportInstanceBody(&comp, test_fixtures.DIRECT_RESOURCE_NAMESPACE) orelse
        return error.TestUnexpectedResult;
    var has_method = false;
    var has_resource = false;
    for (body) |decl| switch (decl) {
        .@"export" => |e| {
            if (std.mem.eql(
                u8,
                e.name,
                test_fixtures.DIRECT_RESOURCE_METHOD,
            )) {
                has_method = true;
            }
            if (std.mem.eql(
                u8,
                e.name,
                test_fixtures.DIRECT_RESOURCE_NAME,
            )) {
                has_resource = true;
            }
        },
        else => {},
    };
    try testing.expect(!has_method);
    try testing.expect(has_resource);

    const bundle = testCoreBundleContaining(&comp, test_fixtures.DIRECT_RESOURCE_DROP) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), bundle.len);
    const contributor = comp.core_func_indexspace[bundle[0].sort_idx.idx];
    try testing.expect(contributor == .canon);
    try testing.expect(comp.canons[contributor.canon] == .resource_drop);
}

test "adapter #328: cross-interface imported resource identity survives direct-import wiring" {
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticReactorAdapter(a);
    defer a.free(adapter_bytes);
    const embed_bytes =
        try test_fixtures.buildSyntheticReactorEmbedWithCrossInterfaceImports(a);
    defer a.free(embed_bytes);

    var embed_owned = try core_imports.extract(a, embed_bytes);
    defer embed_owned.deinit();
    var core_provider_pos: ?usize = null;
    var core_consumer_pos: ?usize = null;
    for (embed_owned.interface.imports, 0..) |im, idx| {
        if (std.mem.eql(
            u8,
            im.module_name,
            test_fixtures.CROSS_INTERFACE_PROVIDER_NAMESPACE,
        ) and core_provider_pos == null) {
            core_provider_pos = idx;
        }
        if (std.mem.eql(
            u8,
            im.module_name,
            test_fixtures.CROSS_INTERFACE_CONSUMER_NAMESPACE,
        ) and core_consumer_pos == null) {
            core_consumer_pos = idx;
        }
    }
    try testing.expect(
        (core_consumer_pos orelse return error.TestUnexpectedResult) <
            (core_provider_pos orelse return error.TestUnexpectedResult),
    );

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const payload = (try decode.extractEncodedWorld(embed_bytes)) orelse
        return error.TestUnexpectedResult;
    const md = try metadata_decode.decode(ar, payload);
    var metadata_provider_pos: ?usize = null;
    var metadata_consumer_pos: ?usize = null;
    for (md.externs, 0..) |ext, idx| {
        if (std.mem.eql(
            u8,
            ext.qualified_name,
            test_fixtures.CROSS_INTERFACE_PROVIDER_NAMESPACE,
        )) metadata_provider_pos = idx;
        if (std.mem.eql(
            u8,
            ext.qualified_name,
            test_fixtures.CROSS_INTERFACE_CONSUMER_NAMESPACE,
        )) metadata_consumer_pos = idx;
    }
    try testing.expect(
        (metadata_provider_pos orelse return error.TestUnexpectedResult) <
            (metadata_consumer_pos orelse return error.TestUnexpectedResult),
    );

    const out = try testLink(a, embed_bytes, adapter_bytes);
    defer a.free(out);
    const comp = try loader.load(out, ar);

    // The reactor path exports only the fixture's guest interface.
    try testing.expectEqual(@as(usize, 1), comp.exports.len);
    try testing.expectEqualStrings(
        test_fixtures.CROSS_INTERFACE_GUEST_NAMESPACE,
        comp.exports[0].name,
    );
    try testing.expect(comp.exports[0].desc == .instance);

    var provider_count: usize = 0;
    var consumer_count: usize = 0;
    var provider_import_pos: ?usize = null;
    var consumer_import_pos: ?usize = null;
    var provider_import_idx: ?u32 = null;
    for (comp.imports, 0..) |im, idx| {
        if (std.mem.eql(u8, im.name, test_fixtures.CROSS_INTERFACE_PROVIDER_NAMESPACE)) {
            try testing.expect(im.desc == .instance);
            provider_count += 1;
            provider_import_pos = idx;
            provider_import_idx = @intCast(idx);
        }
        if (std.mem.eql(u8, im.name, test_fixtures.CROSS_INTERFACE_CONSUMER_NAMESPACE)) {
            try testing.expect(im.desc == .instance);
            consumer_count += 1;
            consumer_import_pos = idx;
        }
    }
    try testing.expectEqual(@as(usize, 1), provider_count);
    try testing.expectEqual(@as(usize, 1), consumer_count);
    try testing.expect(
        (provider_import_pos orelse return error.TestUnexpectedResult) <
            (consumer_import_pos orelse return error.TestUnexpectedResult),
    );
    const provider_instance_idx = testImportedInstanceIndex(
        &comp,
        provider_import_idx orelse return error.TestUnexpectedResult,
    ) orelse return error.TestUnexpectedResult;

    const provider_body = testImportInstanceBody(
        &comp,
        test_fixtures.CROSS_INTERFACE_PROVIDER_NAMESPACE,
    ) orelse return error.TestUnexpectedResult;
    const consumer_body = testImportInstanceBody(
        &comp,
        test_fixtures.CROSS_INTERFACE_CONSUMER_NAMESPACE,
    ) orelse return error.TestUnexpectedResult;

    var provider_ctor_slot: ?u32 = null;
    var provider_method_slot: ?u32 = null;
    var provider_has_sub_resource = false;
    for (provider_body) |decl| switch (decl) {
        .@"export" => |ex| {
            try testing.expect(!std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            ));
            if (std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_RESOURCE,
            )) {
                try testing.expect(ex.desc == .type);
                try testing.expect(ex.desc.type == .sub_resource);
                provider_has_sub_resource = true;
            } else if (std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_CTOR,
            )) {
                try testing.expect(ex.desc == .func);
                provider_ctor_slot = ex.desc.func;
            } else if (std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_METHOD,
            )) {
                try testing.expect(ex.desc == .func);
                provider_method_slot = ex.desc.func;
            }
        },
        else => {},
    };
    try testing.expect(provider_has_sub_resource);

    const provider_slots = try testInstanceBodyTypeSlots(ar, provider_body);
    try testing.expectEqual(@as(usize, 7), provider_slots.len);
    const provider_own = provider_slots[1] orelse return error.TestUnexpectedResult;
    try testing.expect(provider_own == .val and provider_own.val == .own);
    try testing.expectEqual(@as(u32, 0), provider_own.val.own);
    const provider_borrow = provider_slots[3] orelse return error.TestUnexpectedResult;
    try testing.expect(provider_borrow == .val and provider_borrow.val == .borrow);
    try testing.expectEqual(@as(u32, 0), provider_borrow.val.borrow);
    const provider_list = provider_slots[4] orelse return error.TestUnexpectedResult;
    try testing.expect(provider_list == .list);
    try testing.expect(provider_list.list.element == .u8);
    const provider_result = provider_slots[5] orelse return error.TestUnexpectedResult;
    try testing.expect(provider_result == .result);
    try testing.expect(provider_result.result.ok.? == .string);
    try testing.expect(provider_result.result.err.? == .u32);

    const provider_ctor =
        provider_slots[provider_ctor_slot orelse return error.TestUnexpectedResult] orelse
        return error.TestUnexpectedResult;
    try testing.expect(provider_ctor == .func);
    try testing.expectEqual(@as(usize, 1), provider_ctor.func.params.len);
    try testing.expect(provider_ctor.func.params[0].type == .string);
    try testing.expect(provider_ctor.func.results == .unnamed);
    try testing.expect(provider_ctor.func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 1), provider_ctor.func.results.unnamed.type_idx);

    const provider_method =
        provider_slots[provider_method_slot orelse return error.TestUnexpectedResult] orelse
        return error.TestUnexpectedResult;
    try testing.expect(provider_method == .func);
    try testing.expectEqual(@as(usize, 2), provider_method.func.params.len);
    try testing.expect(provider_method.func.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 3), provider_method.func.params[0].type.type_idx);
    try testing.expect(provider_method.func.params[1].type == .type_idx);
    try testing.expectEqual(@as(u32, 4), provider_method.func.params[1].type.type_idx);
    try testing.expect(provider_method.func.results == .unnamed);
    try testing.expect(provider_method.func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 5), provider_method.func.results.unnamed.type_idx);

    var consumer_outer: ?ctypes.Alias = null;
    var consumer_func_slot: ?u32 = null;
    var consumer_resource_eq = false;
    for (consumer_body) |decl| switch (decl) {
        .alias => |alias| consumer_outer = alias,
        .@"export" => |ex| {
            try testing.expect(!std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            ));
            if (std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_RESOURCE,
            )) {
                try testing.expect(ex.desc == .type);
                try testing.expect(ex.desc.type == .eq);
                try testing.expectEqual(@as(u32, 0), ex.desc.type.eq);
                consumer_resource_eq = true;
            } else if (std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_FUNC,
            )) {
                try testing.expect(ex.desc == .func);
                consumer_func_slot = ex.desc.func;
            }
        },
        else => {},
    };
    try testing.expect(consumer_resource_eq);
    const outer_alias = consumer_outer orelse return error.TestUnexpectedResult;
    try testing.expect(outer_alias == .outer);
    try testing.expect(outer_alias.outer.sort == .type);
    try testing.expectEqual(@as(u32, 1), outer_alias.outer.outer_count);
    try testExpectImportedResourceAlias(
        &comp,
        outer_alias.outer.idx,
        provider_instance_idx,
        test_fixtures.CROSS_INTERFACE_RESOURCE,
    );

    const consumer_slots = try testInstanceBodyTypeSlots(ar, consumer_body);
    try testing.expectEqual(@as(usize, 6), consumer_slots.len);
    const consumer_borrow = consumer_slots[2] orelse return error.TestUnexpectedResult;
    try testing.expect(consumer_borrow == .val and consumer_borrow.val == .borrow);
    try testing.expectEqual(@as(u32, 1), consumer_borrow.val.borrow);
    const consumer_list = consumer_slots[3] orelse return error.TestUnexpectedResult;
    try testing.expect(consumer_list == .list);
    try testing.expect(consumer_list.list.element == .u8);
    const consumer_result = consumer_slots[4] orelse return error.TestUnexpectedResult;
    try testing.expect(consumer_result == .result);
    try testing.expect(consumer_result.result.ok.? == .type_idx);
    try testing.expectEqual(@as(u32, 3), consumer_result.result.ok.?.type_idx);
    try testing.expect(consumer_result.result.err.? == .string);
    const consumer_func =
        consumer_slots[consumer_func_slot orelse return error.TestUnexpectedResult] orelse
        return error.TestUnexpectedResult;
    try testing.expect(consumer_func == .func);
    try testing.expectEqual(@as(usize, 2), consumer_func.func.params.len);
    try testing.expect(consumer_func.func.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 2), consumer_func.func.params[0].type.type_idx);
    try testing.expect(consumer_func.func.params[1].type == .string);
    try testing.expect(consumer_func.func.results == .unnamed);
    try testing.expect(consumer_func.func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 4), consumer_func.func.results.unnamed.type_idx);

    // Resource drops are core glue only: no component instance type,
    // component inline instance, top-level export, or component-func
    // alias advertises the synthetic field.
    for (comp.types) |ty| if (ty == .instance) {
        for (ty.instance.decls) |decl| switch (decl) {
            .@"export" => |ex| try testing.expect(!std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            )),
            else => {},
        };
    };
    for (comp.instances) |instance| switch (instance) {
        .exports => |exports| for (exports) |ex| {
            try testing.expect(!std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            ));
        },
        else => {},
    };
    for (comp.exports) |ex| {
        try testing.expect(!std.mem.eql(
            u8,
            ex.name,
            test_fixtures.CROSS_INTERFACE_DROP,
        ));
    }
    for (comp.aliases) |alias| switch (alias) {
        .instance_export => |ie| if (ie.sort == .func) {
            try testing.expect(!std.mem.eql(
                u8,
                ie.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            ));
        },
        else => {},
    };

    var lower_count: usize = 0;
    var resource_drop_count: usize = 0;
    var resource_new_count: usize = 0;
    var resource_rep_count: usize = 0;
    var drop_type_idx: ?u32 = null;
    for (comp.canons) |canon| switch (canon) {
        .lower => lower_count += 1,
        .resource_drop => |idx| {
            resource_drop_count += 1;
            drop_type_idx = idx;
        },
        .resource_new => resource_new_count += 1,
        .resource_rep => resource_rep_count += 1,
        else => {},
    };
    // One adapter lower plus the three ordinary direct imports. The
    // resource drop consumes neither a fourth direct-import lower nor
    // a fifth shim slot.
    try testing.expectEqual(@as(usize, 4), lower_count);
    try testing.expectEqual(@as(usize, 1), resource_drop_count);
    try testing.expectEqual(@as(usize, 0), resource_new_count);
    try testing.expectEqual(@as(usize, 0), resource_rep_count);
    try testExpectImportedResourceAlias(
        &comp,
        drop_type_idx orelse return error.TestUnexpectedResult,
        provider_instance_idx,
        test_fixtures.CROSS_INTERFACE_RESOURCE,
    );

    var drop_core_export_count: usize = 0;
    for (comp.core_instances) |instance| switch (instance) {
        .exports => |exports| for (exports) |ex| {
            if (!std.mem.eql(
                u8,
                ex.name,
                test_fixtures.CROSS_INTERFACE_DROP,
            )) continue;
            drop_core_export_count += 1;
            try testing.expect(ex.sort_idx.sort == .func);
            const contributor = comp.core_func_indexspace[ex.sort_idx.idx];
            try testing.expect(contributor == .canon);
            const canon = comp.canons[contributor.canon];
            try testing.expect(canon == .resource_drop);
            try testing.expectEqual(drop_type_idx.?, canon.resource_drop);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), drop_core_export_count);

    var shim_module_count: usize = 0;
    var shim_func_slot_count: usize = 0;
    for (comp.core_modules) |module| {
        var owned = try core_imports.extract(a, module.data);
        defer owned.deinit();
        const table_export = owned.interface.findExport("$imports") orelse continue;
        try testing.expect(table_export.kind == .table);
        shim_module_count += 1;
        for (owned.interface.exports) |ex| {
            if (ex.kind != .func) continue;
            _ = std.fmt.parseUnsigned(u32, ex.name, 10) catch continue;
            shim_func_slot_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), shim_module_count);
    try testing.expectEqual(@as(usize, 4), shim_func_slot_count);
}

test "adapter #328: imports that the world does not have" {
    const a = testing.allocator;
    const adapter_bytes = try test_fixtures.buildSyntheticAdapter(a);
    defer a.free(adapter_bytes);
    for ([_]struct { test_fixtures.DirectResourceEmbedVariant, anyerror }{
        // This has `[resource-rep]` and `[resource-new]` of an imported resource.
        .{ .full, error.IncompleteWit },
        .{ .version_mismatch, error.IncompleteWit },
        .{ .unknown_resource, error.IncompleteWit },
        .{ .unknown_function, error.IncompleteWit },
        .{ .malformed_intrinsic_signature, error.CoreImportSignatureMismatch },
        .{ .metadata_free_primitive, error.IncompleteWit },
    }) |case| {
        const variant, const expected = case;
        const embed_bytes = try test_fixtures.buildSyntheticEmbedWithDirectResourceImportsVariant(a, variant);
        defer a.free(embed_bytes);
        try testing.expectError(expected, testLink(a, embed_bytes, adapter_bytes));
    }
}
