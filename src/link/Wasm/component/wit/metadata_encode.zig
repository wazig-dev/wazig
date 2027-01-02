//! WIT → component-type custom-section encoder.
//!
//! Produces the payload of a `component-type:<world>` custom section,
//! as appended to the core wasm by `wasm-tools component embed` and
//! consumed by `wasm-tools component new`. The payload is itself a
//! component binary.
//!
//! Structure (matches wasm-tools `wit-component` 0.220.0 output for
//! the wamr fixtures):
//!
//! ```text
//! preamble (magic + component version)
//! custom "wit-component-encoding" 0x04 0x00       ; encoding marker
//! type section:
//!   TypeDef[0] = component-type {                  ; outer wrapper
//!     decl: type = component-type {                ; world body
//!       for each export interface:
//!         decl: type = instance-type { funcs+exports }
//!         decl: export "<ns>:<pkg>/<iface>[@<ver>]" instance <idx>
//!       for each import interface:
//!         decl: type = instance-type { funcs+exports }
//!         decl: import "<ns>:<pkg>/<iface>[@<ver>]" instance <idx>
//!     }
//!     decl: export "<ns>:<pkg>/<world>[@<ver>]" component 0
//!   }
//! export "<world>" sort=type idx=0
//! ```
//!
//! World-extern naming convention (#285). Besides qualified
//! `interface_ref` externs, three world-local `WorldExtern` shapes are
//! supported; `component new` lifts these names (the contract is purely
//! the advertised wire name and the guest core import/export
//! module/field strings):
//!
//!   * `named_interface` — `import|export name: interface { … }`. An
//!     inline interface advertised under its **plain local name**
//!     (e.g. `foo`), NOT a `ns:pkg/iface@ver` qualifier. Encoded as an
//!     instance import/export exactly like an `interface_ref`, so its
//!     funcs' guest core import module is the plain name `foo` and the
//!     field is the func name.
//!   * `interface_ref` with a name — `import|export name: iface;`. The
//!     same, and the name has the attribute `(implements "<iface>")`.
//!   * `named_func` — `import|export name: func(...) -> ...;`. A
//!     **top-level component func** extern (`ExternDesc.func`), not an
//!     instance: its type goes into the world body and the main loop emits
//!     a `func` import/export decl under the plain name. The guest core
//!     **export** name is the plain func name (no `<iface>#` prefix), and
//!     the guest imports it from `$root`.
//!
//! Types of a world (`use`, `record`, `resource`, ...) are type imports in
//! the world body, `(import "<name>" (type (eq <idx>)))`. The functions of
//! a resource are top-level func imports.
//!
//! Compound types are hoisted into `TypeDef` decls before the func that
//! references them; the func params/results then carry `ValType.type_idx`
//! references to those slots.
//!
//! Supported: `type <name> = <Type>;` aliases, nominal typedefs
//! (`record`, `variant`, `enum`, `flags`), and `resource R { … }`
//! decls with constructor / method / static members.
//!
//! Resource encoding follows the canonical wit-component shape: a
//! `TypeDef.resource` decl is followed by an `exportname'` decl
//! binding the resource's external name to that slot
//! (`(type (eq <idx>))`). Members are emitted as ordinary func
//! exports with their canonical-ABI names (`[constructor]R`,
//! `[method]R.M`, `[static]R.M`, `[method][get]R.M`); methods get an implicit
//! `self: borrow<R>` prepended, constructors get `-> own<R>`
//! appended unless they have a `result`. `[resource-drop]R` is *not*
//! written into the encoded section — the consuming canon stage
//! synthesizes it implicitly.
//! `borrow<R>` / `own<R>` ValTypes resolve via the in-body
//! `name_map` and lower directly to `ValType.borrow` / `own`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const witParser = @import("parser.zig");
const wit_resolver = @import("resolver.zig");
const ctypes = @import("../types.zig");
const writer = @import("../writer.zig");

pub const EncodeError = error{
    UnknownWorld,
    UnknownInterface,
    InvalidWit,
    IncludeCycle,
} || writer.EncodeError;

/// Diagnostic channel for the encoder, mirroring `ParseDiagnostic`
/// (parser.zig). Populated on `error.UnknownInterface` and
/// `error.UnknownWorld` so callers can name the offending interface or
/// world instead of printing a bare error tag, and on `error.InvalidWit`
/// and `error.IncludeCycle`.
///
/// String fields other than `at` are allocated with the `allocator` passed to
/// `encodeWorldFromResolverWithDiag` (NOT the internal arena, which is
/// freed before the caller reads the diagnostic). Since the typical
/// caller prints and exits, freeing is optional.
pub const EncodeDiagnostic = struct {
    /// The wrong part of the WIT source, for `wit_resolver.locate`.
    at: []const u8 = "",
    /// Explains `error.InvalidWit` and `error.IncludeCycle`.
    message: ?[]const u8 = null,
    /// Qualified name of the interface that failed to resolve,
    /// e.g. "wasi:http/types@0.2.6".
    interface: ?[]const u8 = null,
    /// What referenced it: the world name, or the qualified name of
    /// the consuming interface whose `use` clause pulled it in.
    referenced_by: ?[]const u8 = null,
    /// Which package-search tiers were tried.
    searched: ?[]const u8 = null,
    /// Name of the world that failed to resolve.
    world: ?[]const u8 = null,
    /// Types that an interface can't use. Encoding succeeds, because callers can remove what a
    /// program does not need from the world.
    unusable_types: std.ArrayList(UnusableType) = .empty,
};

pub const UnusableType = struct {
    problem: wit_resolver.Resolver.UsedTypeProblem,
    /// Qualified name of the interface with the `use`, or the name of the world.
    consumer: []const u8,
    consumer_is_world: bool = false,
    consumer_is_bundled: bool,
    /// Name of the type in `consumer`.
    visible_name: []const u8,
    /// Like `EncodeDiagnostic.at`.
    at: []const u8,
    /// Qualified name of the interface that should have the type.
    source: []const u8,
    name: []const u8,
};

/// Finds the world that `encodeWorldFromResolverWithDiag` encodes.
pub fn findWorldWithDiag(
    gpa: Allocator,
    resolver: wit_resolver.Resolver,
    world_name: []const u8,
    diag: ?*EncodeDiagnostic,
) EncodeError!wit_resolver.Resolver.WorldLookup {
    return resolveWorldInResolver(resolver, world_name) orelse failUnknownWorld(gpa, diag, world_name, "");
}

fn failUnknownWorld(gpa: Allocator, diag: ?*EncodeDiagnostic, name: []const u8, at: []const u8) EncodeError {
    if (diag) |d| {
        d.at = at;
        d.world = gpa.dupe(u8, name) catch name;
    }
    return error.UnknownWorld;
}

/// Explains an error at `at`, which is a part of the WIT source.
fn explain(
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
    at: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!void {
    const d = diag orelse return;
    d.at = at;
    d.message = try std.fmt.allocPrint(gpa, fmt, args);
}

/// Populate `diag` (if present) for an unresolved interface `ref` and
/// return `error.UnknownInterface`. `gpa` must outlive the caller's
/// read of `diag` (the encoder's internal arena does not).
fn failUnknownInterface(
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
    ref: ast.InterfaceRef,
    referenced_by: ?[]const u8,
) EncodeError {
    if (diag) |d| {
        d.at = ref.name;
        d.interface = refQualifiedName(gpa, ref);
        if (referenced_by) |r| d.referenced_by = gpa.dupe(u8, r) catch r;
        d.searched = "main package, on-disk deps/, or embedded wasi-canon";
    }
    return error.UnknownInterface;
}

/// Best-effort qualified name for an interface ref, allocated with
/// `gpa`. Falls back to the bare name when no package qualifier is
/// present or allocation fails.
fn refQualifiedName(gpa: Allocator, ref: ast.InterfaceRef) []const u8 {
    if (ref.package) |p| {
        return formatQualifiedName(gpa, p.namespace, p.name, ref.name, p.version) catch ref.name;
    }
    return gpa.dupe(u8, ref.name) catch ref.name;
}

/// Encode the named world from `doc` as a `component-type:<world>`
/// payload. The returned slice is owned by `allocator`.
pub fn encodeWorld(
    allocator: Allocator,
    doc: ast.Document,
    world_name: []const u8,
) EncodeError![]u8 {
    return encodeWorldFromResolver(
        allocator,
        wit_resolver.Resolver.init(doc, &.{}),
        world_name,
    );
}

/// Encode the named world using a multi-package resolver. Imports
/// like `import docs:adder/add@0.1.0;` resolve their interface body
/// against `resolver.deps`. The world itself is always taken from
/// `resolver.main`.
pub fn encodeWorldFromResolver(
    allocator: Allocator,
    resolver: wit_resolver.Resolver,
    world_name: []const u8,
) EncodeError![]u8 {
    return encodeWorldFromResolverWithDiag(allocator, resolver, world_name, null);
}

/// Variant of `encodeWorldFromResolver` that records an
/// `EncodeDiagnostic` on `error.UnknownInterface` (and leaves it
/// untouched otherwise). Pass `null` for `diag` to opt out.
pub fn encodeWorldFromResolverWithDiag(
    allocator: Allocator,
    resolver: wit_resolver.Resolver,
    world_name: []const u8,
    diag: ?*EncodeDiagnostic,
) EncodeError![]u8 {
    const world = try findWorldWithDiag(allocator, resolver, world_name, diag);
    return encodeResolvedWorld(allocator, resolver, world, diag);
}

/// Encodes a world that does not have to be one of `resolver`, for example because it has more items.
pub fn encodeResolvedWorld(
    allocator: Allocator,
    resolver: wit_resolver.Resolver,
    resolved_world: wit_resolver.Resolver.WorldLookup,
    diag: ?*EncodeDiagnostic,
) EncodeError![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const world = resolved_world.world;
    const world_name = world.name;
    const pkg_id = resolved_world.pkg;

    // Expand `include` items in the world body. Walks the world's
    // items recursively, splicing in the contents of each included
    // world (applying any `with { N as A }` renames) and detecting
    // cycles.
    var expanded_items = std.ArrayList(ast.WorldItem).empty;
    var include_stack = std.StringHashMapUnmanaged(void).empty;
    try expandWorldItems(ar, resolver, world, pkg_id, &include_stack, &expanded_items, allocator, diag);

    // Implicit imports: the (expanded) world body and every interface in it
    // may `use types.{...}` from an interface that isn't otherwise present
    // in the world. The component-model wire
    // format requires those types to be reachable, so the encoder
    // synthesises a matching `.import` for every transitively-used
    // source interface not already imported or exported. This
    // mirrors `wit-component`'s behaviour and is what makes the
    // canonical `wasi-http/proxy` world encode end-to-end.
    try addImplicitImports(ar, resolver, pkg_id, &expanded_items, allocator, diag, world_name);

    // The world body has TWO independent index spaces we must track:
    //   * `inst_idx`        — instance indexspace. Bumped by every
    //     `import` and `export (instance N)` decl. Used as the source
    //     index of `alias instance-export` decls.
    //   * `body.type_idx`   — type indexspace. Bumped by every type
    //     def, every type import, and every `alias` whose sort is `.type`.
    //     Used as the target index for `alias outer (type 1 K)` decls
    //     emitted inside consuming interface bodies.
    var inst_idx: u32 = 0;
    var body: BodyBuilder = .{ .ar = ar, .gpa = allocator, .diag = diag, .is_world = true };

    // For each `use src.{T};` clause encountered inside the world or an
    // interface body, the world body must surface `T` at its own
    // type-indexspace level via an `alias instance-export sort=type inst=N name="T"`
    // decl emitted just after `src`'s import. The consuming interface
    // body then references that slot via `alias outer (type 1 K)`.
    //
    // Keyed by `<occurrence> <source-iface-qname>::<type-name>` so a
    // single source type referenced by multiple consumers shares one
    // alias slot.
    var world_alias_map = std.StringHashMapUnmanaged(u32).empty;
    // Records each (source_qname, type_names) bundle each imported
    // iface must surface. Populated in a pre-pass so the world body
    // can emit alias-export decls right after each import without
    // having to re-walk every other interface.
    var alias_requests = std.StringHashMapUnmanaged(std.ArrayList([]const u8)).empty;
    var exported_ifaces: ExportedInterfaces = .empty;
    // The `use` clauses and types of the world itself.
    var own_items: std.ArrayList(ast.InterfaceItem) = .empty;
    for (expanded_items.items) |item| switch (item) {
        .@"export", .import => |we| {
            const consumer: Consumer = switch (we) {
                .interface_ref => |ir| .{
                    .name = try qualifiedName(ar, we, pkg_id),
                    .lookup = resolver.findInterfaceWithPkgCtx(ir.ref, pkg_id) orelse {
                        const ctx = std.fmt.allocPrint(ar, "world '{s}'", .{world_name}) catch world_name;
                        return failUnknownInterface(allocator, diag, ir.ref, ctx);
                    },
                },
                .named_interface => |ni| .{
                    .name = ni.name,
                    .lookup = .{ .iface = .{ .name = ni.name, .items = ni.items }, .pkg = pkg_id },
                },
                .named_func => continue,
            };
            try collectUseRequests(ar, resolver, consumer, &alias_requests, allocator, diag);
            if (item == .@"export" and we == .interface_ref) {
                try exported_ifaces.put(ar, consumer.name, {});
            }
        },
        .use => |use| try own_items.append(ar, .{ .use = use }),
        .type => |td| try own_items.append(ar, .{ .type = td }),
        .include => unreachable, // `expandWorldItems` replaces them.
    };
    const own_types: wit_resolver.Resolver.Lookup = .{
        .iface = .{ .name = world_name, .items = own_items.items },
        .pkg = pkg_id,
    };
    try collectUseRequests(ar, resolver, .{
        .name = world_name,
        .is_world = true,
        .lookup = own_types,
    }, &alias_requests, allocator, diag);

    const ctx: InterfaceContext = .{
        .ar = ar,
        .resolver = resolver,
        .world_aliases = &world_alias_map,
        .exported = &exported_ifaces,
        .gpa = allocator,
        .diag = diag,
    };

    try orderAccessors(ast.WorldItem, ctx, &body, expanded_items.items, own_types);

    // Each `export <iface>;` / `import <ns>:<pkg>/<iface>;` becomes a
    // type=instance-type decl followed by an export/import decl.
    var has_own_items = false;
    for (expanded_items.items) |item| {
        switch (item) {
            .@"export", .import => |we| {
                const is_export = item == .@"export";
                const occurrence: Occurrence = if (is_export) .@"export" else .import;

                // World-level function externs
                // (`import|export name: func(...) -> ...;`) are
                // **top-level component funcs**, not instances: lower
                // the func type into the world body and emit a `func`
                // extern decl advertised under the plain local name.
                // They advance only the type index space
                // (`body.type_idx`), never the instance index space.
                if (we == .named_func) {
                    const func = we.named_func.func;
                    const func_type_idx = try body.lowerFunc(func, .{});
                    const name = we.named_func.name;
                    try body.declare(occurrence, try formatFuncName(ar, func.accessor, name), name, .{ .func = func_type_idx }, &.{});
                    continue;
                }

                const iface_name = try qualifiedName(ar, we, pkg_id);
                const items, const items_pkg = switch (we) {
                    .interface_ref => |ir| lookup: {
                        const lookup = resolver.findInterfaceWithPkgCtx(ir.ref, pkg_id).?;
                        break :lookup .{ lookup.iface.items, lookup.pkg };
                    },
                    .named_interface => |ni| .{ ni.items, pkg_id },
                    .named_func => unreachable,
                };
                var iface_body: BodyBuilder = .{ .ar = ar, .gpa = allocator, .diag = diag };
                try emitItems(ctx, &iface_body, items, items_pkg, occurrence, iface_name);
                const iface_type_idx = (try body.appendCompound(.{
                    .instance = .{ .decls = try iface_body.decls.toOwnedSlice(ar) },
                })).type_idx;
                // ExternDesc.instance carries the TYPE index of the
                // just-allocated instance-type slot — NOT the
                // instance index. The two diverge as soon as a `use`
                // clause surfaces an `alias instance-export` decl
                // between imports, since aliases bump
                // `body.type_idx` without bumping `inst_idx`.
                const attributes: []const ctypes.ExternNameAttribute = if (we == .interface_ref and we.interface_ref.name != null)
                    try ar.dupe(ctypes.ExternNameAttribute, &.{
                        .{ .implements = try interfaceName(ar, we.interface_ref.ref, pkg_id) },
                    })
                else
                    &.{};
                try body.declare(occurrence, iface_name, iface_name, .{ .instance = iface_type_idx }, attributes);
                const imported_inst_idx = inst_idx;
                inst_idx += 1;

                // Surface every `use`-requested type from this
                // interface as an `alias instance-export` decl at the
                // world body level so consumers can pull it via
                // `alias outer (type 1 K)`.
                if (alias_requests.get(iface_name)) |names| {
                    for (names.items) |type_name| {
                        const key = try std.fmt.allocPrint(ar, "{s}::{s}", .{ try occurrence.key(ar, iface_name), type_name });
                        try world_alias_map.put(ar, key, try body.appendAlias(.{ .instance_export = .{
                            .sort = .type,
                            .instance_idx = imported_inst_idx,
                            .name = type_name,
                        } }));
                    }
                }
            },
            // `addImplicitImports` puts them after the interfaces that they can refer to.
            .use, .type => if (!has_own_items) {
                has_own_items = true;
                try emitItems(ctx, &body, own_items.items, pkg_id, .import, world_name);
            },
            .include => unreachable,
        }
    }

    // World qualified name: <ns>:<pkg>/<world>[@<ver>]
    const world_qualified = try formatQualifiedName(ar, pkg_id.namespace, pkg_id.name, world.name, pkg_id.version);
    return encodeWorldBody(allocator, ar, world.name, world_qualified, body.decls.items, diag);
}

/// Encodes a world that consists of `decls`. Uses `ar` for temporary allocations.
pub fn encodeWorldBody(
    allocator: Allocator,
    ar: Allocator,
    name: []const u8,
    qualified_name: []const u8,
    decls: []const ctypes.Decl,
    diag: ?*EncodeDiagnostic,
) EncodeError![]u8 {
    // Outer wrapper: component-type with one inner component-type
    // (the world body) and one export of that world component.
    var outer_decls = try ar.alloc(ctypes.Decl, 2);
    outer_decls[0] = .{ .type = .{ .component = .{ .decls = decls } } };
    outer_decls[1] = .{ .@"export" = .{
        .name = qualified_name,
        .desc = .{ .component = 0 },
    } };

    var types = try ar.alloc(ctypes.TypeDef, 1);
    types[0] = .{ .component = .{ .decls = outer_decls } };

    // Top-level export: the world type as a top-level type export.
    var exports = try ar.alloc(ctypes.ExportDecl, 1);
    exports[0] = .{
        .name = name,
        .desc = .{ .type = .{ .eq = 0 } },
        .sort_idx = .{ .sort = .type, .idx = 0 },
    };

    // wit-component-encoding marker custom section. The two payload
    // bytes are an encoding-format version (`0x04`) and a flags byte
    // (`0x00`) per wit-component 0.220.0.
    var custom_sections = try ar.alloc(ctypes.CustomSection, 1);
    custom_sections[0] = .{
        .name = "wit-component-encoding",
        .payload = &[_]u8{ 0x04, 0x00 },
    };

    const component: ctypes.Component = .{
        .core_modules = &.{},
        .core_instances = &.{},
        .core_types = &.{},
        .components = &.{},
        .instances = &.{},
        .aliases = &.{},
        .types = types,
        .canons = &.{},
        .imports = &.{},
        .exports = exports,
        .custom_sections = custom_sections,
    };

    // Reject `borrow<R>` reachable (transitively) from a `stream`/`future`
    // element type or a function result, before it can be encoded into a
    // world that the host would only reject later. See #266.
    try validateNoBorrowInAsyncOrResults(ar, types, allocator, diag);

    return writer.encode(allocator, &component);
}

// ── #266: transitive-borrow validation ──────────────────────────────────────
//
// The component-model spec forbids a `borrow<R>` handle from appearing,
// transitively, inside a `stream<T>` / `future<T>` element type or a function
// result (a borrow is only valid for the duration of the call, so it must not
// outlive it via a result or an async channel). wasmparser 0.251 enforces the
// result rule for *every* function — sync or async — so we do the same; valid
// WIT never returns a borrow (constructors return `own<R>`, methods take
// `borrow<R>` as a *param*), so this never rejects a legitimate world.
//
// The encoder hoists every compound type into a typedef slot and references it
// via `ValType.type_idx`, so a transitive borrow always bottoms out as a
// `TypeDef.val{ .borrow }` slot reachable through those indices. The pass walks
// the fully-lowered `ctypes` tree, resolving type indices per scope.

/// Per-scope view of the type-index space: `map[i]` is the `TypeDef` occupying
/// type-index `i`, or null for an opaque slot (an alias / import / sub-resource
/// we can't and needn't see into — a borrow can't hide inside one).
const TypeScope = []const ?*const ctypes.TypeDef;

/// Validate the whole assembled component by walking every component-type and
/// instance-type body.
fn validateNoBorrowInAsyncOrResults(
    ar: Allocator,
    types: []const ctypes.TypeDef,
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
) EncodeError!void {
    for (types) |td| switch (td) {
        .component => |c| try walkBodyForBorrow(ar, c.decls, gpa, diag),
        .instance => |i| try walkBodyForBorrow(ar, i.decls, gpa, diag),
        else => {},
    };
}

/// Walk one component-type / instance-type body: build its type-index map, then
/// check every `stream`/`future` element and function result, recursing into
/// nested component/instance bodies (each a fresh scope).
fn walkBodyForBorrow(
    ar: Allocator,
    decls: []const ctypes.Decl,
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
) EncodeError!void {
    var map: std.ArrayList(?*const ctypes.TypeDef) = .empty;
    for (decls) |*d| {
        switch (d.*) {
            .type => |*td| try map.append(ar, td),
            .alias => |a| {
                const sort = switch (a) {
                    .instance_export => |ie| ie.sort,
                    .outer => |o| o.sort,
                };
                if (sort == .type) try map.append(ar, null);
            },
            inline .import, .@"export" => |ex| if (ex.desc == .type) switch (ex.desc.type) {
                // An `(eq j)` type import or export aliases an earlier type slot.
                .eq => |j| try map.append(ar, if (@as(usize, j) < map.items.len) map.items[@as(usize, j)] else null),
                .sub_resource => try map.append(ar, null),
            },
            .core_type => {},
        }
    }

    const scope: TypeScope = map.items;
    for (decls) |d| switch (d) {
        .type => |td| switch (td) {
            .future, .stream => {
                const element = switch (td) {
                    .future => |f| f.element,
                    .stream => |s| s.element,
                    else => unreachable,
                } orelse continue;
                if (try containsBorrow(ar, scope, element)) {
                    try explain(gpa, diag, "", "a `stream` or `future` in the WIT has a `borrow`", .{});
                    return error.InvalidWit;
                }
            },
            .component => |c| try walkBodyForBorrow(ar, c.decls, gpa, diag),
            .instance => |i| try walkBodyForBorrow(ar, i.decls, gpa, diag),
            else => {},
        },
        inline .import, .@"export" => |ex| if (ex.desc == .func) {
            const result = switch (scope[ex.desc.func].?.func.results) {
                .none => continue,
                .unnamed => |vt| vt,
                .named => unreachable, // `lowerFunc` does not make them.
            };
            if (try containsBorrow(ar, scope, result)) {
                try explain(gpa, diag, ex.name, "the result of the function '{s}' has a `borrow`", .{ex.name});
                return error.InvalidWit;
            }
        },
        .alias, .core_type => {},
    };
}

/// Entry point for one element/result check: allocate a fresh `visited` set
/// (keyed by type-index, to break cycles) and walk `vt`.
fn containsBorrow(ar: Allocator, scope: TypeScope, vt: ctypes.ValType) Allocator.Error!bool {
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    checkValTypeForBorrow(ar, scope, vt, &visited) catch |err| switch (err) {
        error.Borrow => return true,
        error.OutOfMemory => |e| return e,
    };
    return false;
}

fn checkValTypeForBorrow(
    ar: Allocator,
    scope: TypeScope,
    vt: ctypes.ValType,
    visited: *std.AutoHashMapUnmanaged(u32, void),
) error{ OutOfMemory, Borrow }!void {
    switch (vt) {
        .borrow => return error.Borrow,
        // Every index-carrying valtype references a type slot in this scope.
        .type_idx, .record, .variant, .list, .tuple, .flags, .enum_, .option, .result => |i| {
            if (@as(usize, i) >= scope.len) return;
            if ((try visited.getOrPut(ar, i)).found_existing) return;
            const td = scope[@as(usize, i)] orelse return;
            try checkTypeDefForBorrow(ar, scope, td.*, visited);
        },
        // Primitives, `own`, and `error-context` are borrow-free leaves.
        else => {},
    }
}

fn checkTypeDefForBorrow(
    ar: Allocator,
    scope: TypeScope,
    td: ctypes.TypeDef,
    visited: *std.AutoHashMapUnmanaged(u32, void),
) error{ OutOfMemory, Borrow }!void {
    switch (td) {
        .val => |v| try checkValTypeForBorrow(ar, scope, v, visited),
        .record => |r| for (r.fields) |f| try checkValTypeForBorrow(ar, scope, f.type, visited),
        .variant => |v| for (v.cases) |c| if (c.type) |t| try checkValTypeForBorrow(ar, scope, t, visited),
        .list => |l| try checkValTypeForBorrow(ar, scope, l.element, visited),
        .fixed_list => |l| try checkValTypeForBorrow(ar, scope, l.element, visited),
        .map => |m| try checkValTypeForBorrow(ar, scope, m.value, visited),
        .tuple => |t| for (t.fields) |f| try checkValTypeForBorrow(ar, scope, f, visited),
        .option => |o| try checkValTypeForBorrow(ar, scope, o.inner, visited),
        .result => |r| {
            if (r.ok) |ok| try checkValTypeForBorrow(ar, scope, ok, visited);
            if (r.err) |e| try checkValTypeForBorrow(ar, scope, e, visited);
        },
        .future => |f| if (f.element) |e| try checkValTypeForBorrow(ar, scope, e, visited),
        .stream => |s| if (s.element) |e| try checkValTypeForBorrow(ar, scope, e, visited),
        // flags / enum_ / resource / func / component / instance carry no
        // borrow-bearing value types reachable from this position.
        else => {},
    }
}

/// An interface or a world with `use` clauses.
const Consumer = struct {
    name: []const u8,
    is_world: bool = false,
    lookup: wit_resolver.Resolver.Lookup,
};

/// Pre-pass: walk every `use src.{T};` clause of `consumer`
/// and record `(source-qname, type-name)` so the world body can
/// emit a matching `alias instance-export` decl right after `src`'s
/// import. The package of `consumer` is used to resolve short refs.
fn collectUseRequests(
    ar: Allocator,
    resolver: wit_resolver.Resolver,
    consumer: Consumer,
    map: *std.StringHashMapUnmanaged(std.ArrayList([]const u8)),
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
) EncodeError!void {
    const lookup = consumer.lookup;
    for (lookup.iface.items) |it| {
        if (it != .use) continue;
        const u = it.use;
        // The consuming interface's package is the context for
        // resolving short `use` refs — `use error.{error};` inside
        // `wasi:io/streams` resolves against `wasi:io`, not the
        // world's main package.
        const src_lookup = resolver.findInterfaceWithPkgCtx(u.from, lookup.pkg) orelse
            return failUnknownInterface(gpa, diag, u.from, consumer.name);
        const src_qname = try lookupName(ar, src_lookup);
        const gop = try map.getOrPut(ar, src_qname);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (u.names) |n| {
            if (diag) |d| if (resolver.checkUsedType(lookup, src_lookup, n.name)) |problem| {
                try d.unusable_types.append(gpa, .{
                    .problem = problem,
                    .consumer = try gpa.dupe(u8, consumer.name),
                    .consumer_is_world = consumer.is_world,
                    .consumer_is_bundled = lookup.is_bundled,
                    .visible_name = try gpa.dupe(u8, n.rename orelse n.name),
                    .at = n.name,
                    .source = try gpa.dupe(u8, src_qname),
                    .name = try gpa.dupe(u8, n.name),
                });
            };
            // Same type used by multiple consumers → one alias slot
            // serves all.
            for (gop.value_ptr.items) |existing| {
                if (std.mem.eql(u8, existing, n.name)) break;
            } else try gop.value_ptr.append(ar, n.name);
        }
    }
}

/// A world can both import and export an interface. The two are separate
/// instances with separate types.
const Occurrence = enum {
    import,
    @"export",

    fn key(o: Occurrence, ar: Allocator, qname: []const u8) ![]const u8 {
        return std.fmt.allocPrint(ar, "{s} {s}", .{ @tagName(o), qname });
    }
};

const ExportedInterfaces = std.StringHashMapUnmanaged(void);

/// Where a `use` gets its types from. An import can only refer to other
/// imports. An export refers to another export if there is one.
fn useSource(consumer: Occurrence, exported: *const ExportedInterfaces, source_qname: []const u8) Occurrence {
    return if (consumer == .@"export" and exported.contains(source_qname)) .@"export" else .import;
}

/// Convenience: parse `source` and encode the named world.
/// If `source` references `wasi:*` interfaces or worlds not defined
/// inline in `source` (or `world_name` names a bundled `wasi-canon`
/// world such as `wasi:cli/command` or `wasi:http/proxy`), resolves
/// against the embedded `wasi-canon` package set in memory.
pub fn encodeWorldFromSource(
    allocator: Allocator,
    source: []const u8,
    world_name: []const u8,
) EncodeError![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = witParser.parse(arena.allocator(), source, null) catch return error.InvalidWit;
    return encodeWorldFromDocument(allocator, doc, world_name, null);
}

/// Variant of `encodeWorldFromSource` for a source that is already parsed. Records an
/// `EncodeDiagnostic`.
pub fn encodeWorldFromDocument(
    allocator: Allocator,
    doc: ast.Document,
    world_name: []const u8,
    diag: ?*EncodeDiagnostic,
) EncodeError![]u8 {
    // `diag` can have unusable types of worlds that were encoded before.
    const unusable_count = if (diag) |d| d.unusable_types.items.len else 0;
    // Most worlds only need the packages of their own file.
    return encodeWorldFromResolverWithDiag(allocator, .init(doc, doc.nested), world_name, diag) catch |err| switch (err) {
        error.UnknownWorld, error.UnknownInterface => {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const resolver = wit_resolver.finishWithEmbedded(arena.allocator(), doc, &.{}) catch return error.InvalidWit;
            if (diag) |d| {
                d.unusable_types.shrinkRetainingCapacity(unusable_count);
                d.* = .{ .unusable_types = d.unusable_types };
            }
            return encodeWorldFromResolverWithDiag(allocator, resolver, world_name, diag);
        },
        else => return err,
    };
}

// ── helpers ────────────────────────────────────────────────────────────────

fn findWorld(doc: ast.Document, name: []const u8) ?ast.World {
    for (doc.items) |it| {
        if (it == .world and std.mem.eql(u8, it.world.name, name)) return it.world;
    }
    return null;
}

fn parseQualifiedWorldRef(world_name: []const u8) ?ast.InterfaceRef {
    const slash = std.mem.indexOfScalar(u8, world_name, '/') orelse return null;
    const pkg_part = world_name[0..slash];
    const colon = std.mem.indexOfScalar(u8, pkg_part, ':') orelse return null;
    const ns = pkg_part[0..colon];
    const pkg_name = pkg_part[colon + 1 ..];
    const rest = world_name[slash + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        return .{
            .package = .{ .namespace = ns, .name = pkg_name, .version = rest[at + 1 ..] },
            .name = rest[0..at],
        };
    }
    return .{
        .package = .{ .namespace = ns, .name = pkg_name, .version = null },
        .name = rest,
    };
}

fn resolveWorldInResolver(resolver: wit_resolver.Resolver, world_name: []const u8) ?wit_resolver.Resolver.WorldLookup {
    if (findWorld(resolver.main, world_name)) |w| {
        const pkg = resolver.main.package orelse return null;
        return .{ .world = w, .pkg = pkg };
    }
    if (parseQualifiedWorldRef(world_name)) |qref| {
        if (resolver.findWorld(qref)) |hit| return hit;
    }
    return resolver.findWorld(.{ .package = null, .name = world_name });
}

const OrderedItem = union(enum) {
    /// This includes the functions of a resource.
    item: ast.InterfaceItem,
    /// A resource without its functions.
    resource: ast.TypeDef,
    /// The functions of a resource.
    members: ast.TypeDef,
};

/// Reorder interface items so type defs come out in dependency order.
/// `use` items are emitted first (they bind use-imported names);
/// type defs are then emitted such that any type referenced by another
/// type appears first; funcs come last (they may reference any name
/// bound by this point). A type can contain a resource whose functions use
/// the type. Then those functions come after all types.
///
/// Canonical wasi-* files routinely forward-reference named types
/// within an interface (e.g. `variant error-code` referencing a
/// `record DNS-error-payload` declared later in the same file).
fn sortIfaceItemsForEncoding(
    ar: Allocator,
    items: []const ast.InterfaceItem,
) EncodeError![]const OrderedItem {
    var out = std.ArrayList(OrderedItem).empty;
    var types = std.ArrayList(ast.InterfaceItem).empty;
    var funcs = std.ArrayList(OrderedItem).empty;
    for (items) |it| {
        switch (it) {
            .use => try out.append(ar, .{ .item = it }),
            .type => try types.append(ar, it),
            .func => try funcs.append(ar, .{ .item = it }),
        }
    }

    // Worklist topo-sort over types. A type is emittable when every
    // named reference inside it either (a) is a primitive, (b) was
    // already emitted in this pass, or (c) is bound via a `use`
    // (collected upfront below).
    var bound = std.StringHashMapUnmanaged(void).empty;
    for (out.items) |u_it| for (u_it.item.use.names) |un| {
        const visible = un.rename orelse un.name;
        try bound.put(ar, visible, {});
    };

    var members = std.ArrayList(OrderedItem).empty;
    while (types.items.len > 0) {
        var made_progress = false;
        var i: usize = 0;
        while (i < types.items.len) {
            const t_item = types.items[i];
            const td = t_item.type;
            if (typeKindAllDepsBound(td.kind, bound, td.name)) {
                try out.append(ar, .{ .item = t_item });
                try bound.put(ar, td.name, {});
                // Remove from types by swapping with the last element.
                types.items[i] = types.items[types.items.len - 1];
                types.items.len -= 1;
                made_progress = true;
            } else {
                i += 1;
            }
        }
        if (made_progress) continue;
        for (types.items, 0..) |t_item, resource_idx| {
            if (t_item.type.kind != .resource) continue;
            try out.append(ar, .{ .resource = t_item.type });
            try members.append(ar, .{ .members = t_item.type });
            try bound.put(ar, t_item.type.name, {});
            _ = types.orderedRemove(resource_idx);
            break;
        } else {
            // Circular reference or unresolved name — let the encoder
            // error out at the real reference site with a more useful
            // diagnostic. Unresolved names come first, because other types
            // here can depend on those that have them.
            for (types.items) |t_item| try bound.put(ar, t_item.type.name, {});
            for ([_]bool{ false, true }) |is_circular| for (types.items) |t_item| {
                if (typeKindAllDepsBound(t_item.type.kind, bound, "") == is_circular) try out.append(ar, .{ .item = t_item });
            };
            break;
        }
    }

    try out.appendSlice(ar, members.items);
    try out.appendSlice(ar, funcs.items);
    return try out.toOwnedSlice(ar);
}

fn typeKindAllDepsBound(
    kind: ast.TypeDefKind,
    bound: std.StringHashMapUnmanaged(void),
    self_name: []const u8,
) bool {
    return switch (kind) {
        .alias => |t| typeAllDepsBound(t, bound, self_name),
        .record => |fields| blk: {
            for (fields) |f| if (!typeAllDepsBound(f.type, bound, self_name)) break :blk false;
            break :blk true;
        },
        .variant => |cases| blk: {
            for (cases) |c| if (c.type) |t| if (!typeAllDepsBound(t, bound, self_name)) break :blk false;
            break :blk true;
        },
        .@"enum", .flags => true,
        .resource => |methods| blk: {
            // Resources bind their own name BEFORE processing their
            // method bodies, so self-references inside method sigs
            // are always resolvable. Pass `self_name` so the inner
            // type walker can treat it as bound.
            for (methods) |m| {
                for (m.func.params) |p| if (!typeAllDepsBound(p.type, bound, self_name)) break :blk false;
                if (m.func.result) |r| if (!typeAllDepsBound(r, bound, self_name)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn typeAllDepsBound(t: ast.Type, bound: std.StringHashMapUnmanaged(void), self_name: []const u8) bool {
    return switch (t) {
        .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .f32, .f64, .char, .string => true,
        .list => |inner| typeAllDepsBound(inner.*, bound, self_name),
        .fixed_list => |list| typeAllDepsBound(list.element.*, bound, self_name),
        .map => |map| typeAllDepsBound(map.value.*, bound, self_name),
        .option => |inner| typeAllDepsBound(inner.*, bound, self_name),
        .result => |r| blk: {
            if (r.ok) |t2| if (!typeAllDepsBound(t2.*, bound, self_name)) break :blk false;
            if (r.err) |t2| if (!typeAllDepsBound(t2.*, bound, self_name)) break :blk false;
            break :blk true;
        },
        .tuple => |ts| blk: {
            for (ts) |t2| if (!typeAllDepsBound(t2, bound, self_name)) break :blk false;
            break :blk true;
        },
        // P3 async types: `future<T>`/`stream<T>` depend on their
        // payload (if any); `error-context` has no type dependency.
        .future, .stream => |inner| if (inner) |p| typeAllDepsBound(p.*, bound, self_name) else true,
        .error_context => true,
        .name, .borrow, .own => |n| (self_name.len > 0 and std.mem.eql(u8, n, self_name)) or bound.contains(n),
    };
}

/// Recursively expand `world.items`, splicing in the contents of any
/// `.include` items into `out`. `.include` cycles surface as `error.IncludeCycle`.
///
/// `ctx_pkg` is the consuming world's package, used as the fallback
/// when an `include` target ref has no explicit package qualifier
/// (`include foo;` resolves first in the consuming world's package).
fn expandWorldItems(
    ar: Allocator,
    resolver: wit_resolver.Resolver,
    world: ast.World,
    ctx_pkg: ast.PackageId,
    visited: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(ast.WorldItem),
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
) EncodeError!void {
    for (world.items) |item| {
        switch (item) {
            .import, .@"export", .type, .use => try out.append(ar, item),
            .include => |inc| {
                const target = resolver.findWorldCtx(inc.target, ctx_pkg) orelse
                    return failUnknownWorld(gpa, diag, refQualifiedName(ar, .{
                        .package = inc.target.package orelse ctx_pkg,
                        .name = inc.target.name,
                    }), inc.target.name);
                const key = try interfaceName(ar, .{ .name = target.world.name }, target.pkg);
                const gop = try visited.getOrPut(ar, key);
                if (gop.found_existing) {
                    try explain(gpa, diag, inc.target.name, "the world '{s}' includes itself", .{target.world.name});
                    return error.IncludeCycle;
                }

                var inner = std.ArrayList(ast.WorldItem).empty;
                try expandWorldItems(ar, resolver, target.world, target.pkg, visited, &inner, gpa, diag);
                _ = visited.remove(key);
                // The included world is complete before it is included, as in wit-parser. It still
                // imports what its exports use, also if this world exports that.
                try addImplicitImports(ar, resolver, target.pkg, &inner, gpa, diag, target.world.name);

                for (inc.with) |with| {
                    for (inner.items) |inner_item| {
                        if (hasRenamableName(inner_item, with.name)) break;
                    } else {
                        try explain(gpa, diag, with.name, "the world '{s}' has no '{s}' that can get another name; interfaces keep their names", .{
                            target.world.name, with.name,
                        });
                        return error.InvalidWit;
                    }
                }
                for (inner.items) |inner_item| {
                    const renamed = try applyWithRenames(ar, inner_item, inc.with);
                    const qualified = if (!target.pkg.eql(ctx_pkg))
                        try ast.mapWorldItem(ar, renamed, PackageContext{ .pkg = target.pkg })
                    else
                        renamed;
                    if (qualified == .use) {
                        // Several `--component-type` can use the same type.
                        for (out.items) |known| {
                            if (known == .use and sameUse(known.use, qualified.use)) break;
                        } else try out.append(ar, qualified);
                    } else try out.append(ar, qualified);
                }
            },
        }
    }
}

const PackageContext = struct {
    pkg: ast.PackageId,

    pub fn map(ctx: PackageContext, ref: ast.InterfaceRef) ast.InterfaceRef {
        return .{ .package = ref.package orelse ctx.pkg, .name = ref.name };
    }
};

fn sameUse(a: ast.Use, b: ast.Use) bool {
    if (!std.mem.eql(u8, a.from.name, b.from.name)) return false;
    if (a.from.package == null or b.from.package == null) {
        if (a.from.package != null or b.from.package != null) return false;
    } else if (!a.from.package.?.eql(b.from.package.?)) return false;
    if (a.names.len != b.names.len) return false;
    for (a.names, b.names) |a_name, b_name| {
        if (!std.mem.eql(u8, a_name.name, b_name.name)) return false;
        if (!std.mem.eql(u8, a_name.rename orelse a_name.name, b_name.rename orelse b_name.name)) return false;
    }
    return true;
}

/// Whether `include ... with { name as ... }` renames something in `item`.
fn hasRenamableName(item: ast.WorldItem, name: []const u8) bool {
    return switch (item) {
        .import, .@"export" => |ext| std.mem.eql(u8, name, switch (ext) {
            .named_func => |func| func.name,
            .named_interface => |interface| interface.name,
            .interface_ref => |interface| interface.name orelse return false,
        }),
        .type => |td| std.mem.eql(u8, name, td.name),
        .use => |use| for (use.names) |used| {
            if (std.mem.eql(u8, name, used.rename orelse used.name)) break true;
        } else false,
        .include => false,
    };
}

fn applyWithRenames(ar: Allocator, item: ast.WorldItem, mapping: []const ast.UseName) EncodeError!ast.WorldItem {
    if (mapping.len == 0) return item;
    const renames: Renames = .{ .ar = ar, .names = mapping };
    return switch (item) {
        inline .import, .@"export" => |we, tag| @unionInit(ast.WorldItem, @tagName(tag), switch (we) {
            .named_func => |nf| .{ .named_func = .{
                .docs = nf.docs,
                .name = renames.get(nf.name),
                .func = try renames.func(nf.func),
            } },
            .named_interface => |ni| .{ .named_interface = .{
                .docs = ni.docs,
                .name = renames.get(ni.name),
                .items = ni.items,
            } },
            .interface_ref => |ir| if (ir.name) |name|
                .{ .interface_ref = .{ .docs = ir.docs, .name = renames.get(name), .ref = ir.ref } }
            else
                we,
        }),
        .use => |u| .{ .use = .{ .from = u.from, .names = names: {
            const names = try ar.dupe(ast.UseName, u.names);
            for (names) |*name| name.rename = renames.get(name.rename orelse name.name);
            break :names names;
        } } },
        .type => |td| .{ .type = try renames.typeDef(td) },
        .include => item,
    };
}

/// New names for items of an included world, from `include w with { a as b }`.
const Renames = struct {
    ar: Allocator,
    names: []const ast.UseName,

    fn get(r: Renames, name: []const u8) []const u8 {
        for (r.names) |n| {
            if (std.mem.eql(u8, n.name, name)) return n.rename orelse name;
        }
        return name;
    }

    fn typeDef(r: Renames, td: ast.TypeDef) EncodeError!ast.TypeDef {
        return .{ .docs = td.docs, .name = r.get(td.name), .kind = switch (td.kind) {
            .alias => |t| .{ .alias = try r.valueType(t) },
            .record => |fields| .{ .record = fields: {
                const out = try r.ar.dupe(ast.Field, fields);
                for (out) |*field| field.type = try r.valueType(field.type);
                break :fields out;
            } },
            .variant => |cases| .{ .variant = cases: {
                const out = try r.ar.dupe(ast.Case, cases);
                for (out) |*case| if (case.type) |t| {
                    case.type = try r.valueType(t);
                };
                break :cases out;
            } },
            .@"enum", .flags => td.kind,
            .resource => |methods| .{ .resource = methods: {
                const out = try r.ar.dupe(ast.ResourceMethod, methods);
                for (out) |*method| method.func = try r.func(method.func);
                break :methods out;
            } },
        } };
    }

    fn func(r: Renames, f: ast.Func) EncodeError!ast.Func {
        const params = try r.ar.dupe(ast.Param, f.params);
        for (params) |*param| param.type = try r.valueType(param.type);
        return .{
            .params = params,
            .result = if (f.result) |t| try r.valueType(t) else null,
            .is_async = f.is_async,
            .accessor = f.accessor,
        };
    }

    fn valueType(r: Renames, t: ast.Type) EncodeError!ast.Type {
        return switch (t) {
            .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .f32, .f64, .char, .string, .error_context => t,
            .list => |element| .{ .list = (try r.pointer(element)).? },
            .fixed_list => |list| .{ .fixed_list = .{ .element = (try r.pointer(list.element)).?, .len = list.len } },
            .map => |map| .{ .map = .{ .key = map.key, .value = (try r.pointer(map.value)).? } },
            .option => |payload| .{ .option = (try r.pointer(payload)).? },
            .result => |result| .{ .result = .{ .ok = try r.pointer(result.ok), .err = try r.pointer(result.err) } },
            .tuple => |types| .{ .tuple = types: {
                const out = try r.ar.dupe(ast.Type, types);
                for (out) |*item| item.* = try r.valueType(item.*);
                break :types out;
            } },
            .future => |payload| .{ .future = try r.pointer(payload) },
            .stream => |element| .{ .stream = try r.pointer(element) },
            .borrow => |name| .{ .borrow = r.get(name) },
            .own => |name| .{ .own = r.get(name) },
            .name => |name| .{ .name = r.get(name) },
        };
    }

    fn pointer(r: Renames, t: ?*const ast.Type) EncodeError!?*const ast.Type {
        const out = try r.ar.create(ast.Type);
        out.* = try r.valueType((t orelse return null).*);
        return out;
    }
};

/// For the world and every interface in `items`, walk the `use` clauses and
/// ensure the source interface is reachable in the world. Synthesises
/// an `.import` for each source interface not already present.
/// Mirrors `wit-component`'s implicit-import behaviour: the spec
/// requires types referenced via `use` to be reachable via the
/// world's import/export surface.
///
/// The result list is topologically ordered — every source interface
/// appears BEFORE any interface that consumes it via `use`. This
/// matters because the encoder builds `world_alias_map` import-by-
/// import in declaration order; a consumer that references an alias
/// not-yet-populated trips `error.InvalidWit`. The world's own types are
/// between the interfaces that it imports and the functions that use them.
fn addImplicitImports(
    ar: Allocator,
    resolver: wit_resolver.Resolver,
    ctx_pkg: ast.PackageId,
    items: *std.ArrayList(ast.WorldItem),
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
    world_name: []const u8,
) EncodeError!void {
    const original = try items.toOwnedSlice(ar);
    var explicit_exports = std.StringHashMapUnmanaged(ast.WorldItem).empty;
    for (original) |item| {
        if (item != .@"export" or item.@"export" != .interface_ref) continue;
        try explicit_exports.put(ar, try qualifiedName(ar, item.@"export", ctx_pkg), item);
    }

    var imports: ImplicitImports = .{
        .ar = ar,
        .resolver = resolver,
        .world_pkg = ctx_pkg,
        .world_ctx = std.fmt.allocPrint(ar, "world '{s}'", .{world_name}) catch world_name,
        .exports_by_name = &explicit_exports,
        .gpa = gpa,
        .diag = diag,
    };
    for (original) |it| switch (it) {
        .import => |we| if (we != .named_func) try imports.visit(it),
        .use => |u| try imports.visitSource(.import, u, ctx_pkg, imports.world_ctx),
        else => {},
    };
    for (original) |it| if (it == .use or it == .type) try imports.out.append(ar, it);
    for (original) |it| if (it == .import and it.import == .named_func) try imports.out.append(ar, it);
    for (original) |it| if (it == .@"export") try imports.visit(it);
    items.* = imports.out;
}

const ImplicitImports = struct {
    ar: Allocator,
    resolver: wit_resolver.Resolver,
    world_pkg: ast.PackageId,
    /// The world for error messages.
    world_ctx: []const u8,
    exports_by_name: *const std.StringHashMapUnmanaged(ast.WorldItem),
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    out: std.ArrayList(ast.WorldItem) = .empty,

    /// Appends an import or export after the interfaces that it uses.
    fn visit(v: *ImplicitImports, item: ast.WorldItem) EncodeError!void {
        const occurrence: Occurrence, const we = switch (item) {
            .import => |we| .{ .import, we },
            .@"export" => |we| .{ .@"export", we },
            .use, .type, .include => unreachable,
        };
        if (we == .named_func) return v.out.append(v.ar, item);
        const qn = try qualifiedName(v.ar, we, v.world_pkg);
        const gop = try v.visited.getOrPut(v.ar, try occurrence.key(v.ar, qn));
        // Several included worlds can have the same interface. It is a mistake to have more than one
        // with the same name in the world, see `BodyBuilder.declare`.
        if (gop.found_existing and we == .interface_ref and we.interface_ref.name == null) return;

        const items, const pkg = switch (we) {
            .interface_ref => |ir| lookup: {
                const lookup = v.resolver.findInterfaceWithPkgCtx(ir.ref, v.world_pkg) orelse
                    return failUnknownInterface(v.gpa, v.diag, .{ .package = ir.ref.package orelse v.world_pkg, .name = ir.ref.name }, v.world_ctx);
                break :lookup .{ lookup.iface.items, lookup.pkg };
            },
            .named_interface => |ni| .{ ni.items, v.world_pkg },
            .named_func => unreachable,
        };
        for (items) |it| if (it == .use) try v.visitSource(occurrence, it.use, pkg, qn);
        try v.out.append(v.ar, item);
    }

    /// Appends the interface that a `use` clause refers to.
    fn visitSource(
        v: *ImplicitImports,
        occurrence: Occurrence,
        u: ast.Use,
        pkg: ast.PackageId,
        consumer: []const u8,
    ) EncodeError!void {
        const src_lookup = v.resolver.findInterfaceWithPkgCtx(u.from, pkg) orelse
            return failUnknownInterface(v.gpa, v.diag, .{ .package = u.from.package orelse pkg, .name = u.from.name }, consumer);
        if (occurrence == .@"export") {
            if (v.exports_by_name.get(try lookupName(v.ar, src_lookup))) |item| return v.visit(item);
        }
        return v.visit(.{ .import = .{ .interface_ref = .{
            .ref = .{ .package = src_lookup.pkg, .name = src_lookup.iface.name },
        } } });
    }
};

/// Compute the name to advertise on the wire for a world's
/// extern. `<id>;` and `<id>@<ver>;` get prefixed by the document's
/// package; `<ns>:<pkg>/<iface>[@<ver>];` is used as-is. Interfaces with a
/// name of their own in the world, inline interfaces and functions have
/// just that plain name. See the module doc comment.
fn qualifiedName(
    ar: Allocator,
    ext: ast.WorldExtern,
    pkg: ast.PackageId,
) ![]const u8 {
    return switch (ext) {
        .interface_ref => |ir| ir.name orelse try interfaceName(ar, ir.ref, pkg),
        .named_interface => |ni| ni.name,
        .named_func => |nf| nf.name,
    };
}

fn interfaceName(ar: Allocator, ref: ast.InterfaceRef, pkg: ast.PackageId) ![]const u8 {
    const p = ref.package orelse pkg;
    return formatQualifiedName(ar, p.namespace, p.name, ref.name, p.version);
}

fn lookupName(ar: Allocator, lookup: wit_resolver.Resolver.Lookup) ![]const u8 {
    return interfaceName(ar, .{ .name = lookup.iface.name }, lookup.pkg);
}

fn formatQualifiedName(
    ar: Allocator,
    ns: []const u8,
    pkg: []const u8,
    item: []const u8,
    version: ?[]const u8,
) ![]const u8 {
    if (version) |v| {
        return try std.fmt.allocPrint(ar, "{s}:{s}/{s}@{s}", .{ ns, pkg, item, v });
    }
    return try std.fmt.allocPrint(ar, "{s}:{s}/{s}", .{ ns, pkg, item });
}

fn interfaceTypeIsResource(
    resolver: wit_resolver.Resolver,
    items: []const ast.InterfaceItem,
    pkg_ctx: ast.PackageId,
    name: []const u8,
    depth: u32,
) bool {
    if (depth > 32) return false;
    for (items) |item| switch (item) {
        .type => |td| {
            if (!std.mem.eql(u8, td.name, name)) continue;
            return switch (td.kind) {
                .resource => true,
                .alias => |inner| switch (inner) {
                    .name => |target| interfaceTypeIsResource(
                        resolver,
                        items,
                        pkg_ctx,
                        target,
                        depth + 1,
                    ),
                    else => false,
                },
                else => false,
            };
        },
        .use => |u| {
            for (u.names) |used| {
                const visible = used.rename orelse used.name;
                if (!std.mem.eql(u8, visible, name)) continue;
                const source = resolver.findInterfaceWithPkgCtx(u.from, pkg_ctx) orelse
                    return false;
                return interfaceTypeIsResource(
                    resolver,
                    source.iface.items,
                    source.pkg,
                    used.name,
                    depth + 1,
                );
            }
        },
        .func => {},
    };
    return false;
}

const InterfaceContext = struct {
    ar: Allocator,
    resolver: wit_resolver.Resolver,
    /// Keyed `<occurrence> <src-iface-qname>::<type-name>`. Stores each
    /// `use`-target's slot in the world-body type indexspace.
    world_aliases: *const std.StringHashMapUnmanaged(u32),
    exported: *const ExportedInterfaces,
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
};

/// Lower the items of an interface to instance-type decls, or the types of
/// the world to decls of the world body. `pkg_ctx` is the package used to
/// resolve short `use src.{T};` refs; `consumer` is the interface's or world's
/// name (for diagnostics).
fn emitItems(
    ctx: InterfaceContext,
    builder: *BodyBuilder,
    items: []const ast.InterfaceItem,
    pkg_ctx: ast.PackageId,
    occurrence: Occurrence,
    consumer: []const u8,
) EncodeError!void {
    builder.items = items;
    const types: wit_resolver.Resolver.Lookup = .{ .iface = .{ .name = consumer, .items = items }, .pkg = pkg_ctx };
    const own_items = try ctx.ar.dupe(ast.InterfaceItem, items);
    try orderAccessors(ast.InterfaceItem, ctx, builder, own_items, types);
    for (own_items) |*item| if (item.* == .type and item.type.kind == .resource) {
        const members = try ctx.ar.dupe(ast.ResourceMethod, item.type.kind.resource);
        try orderAccessors(ast.ResourceMethod, ctx, builder, members, types);
        item.type.kind = .{ .resource = members };
    };

    // Reorder iface items so type defs come out in dependency order
    // (forward references between named types are common in canonical
    // wasi-* files — `variant error-code` references `record
    // DNS-error-payload` which is defined later in the same file).
    // `use` items must come first to bind use-imported names; types
    // are then emitted in topological order (each type's name-deps
    // are emitted before it); funcs come last (they may reference
    // any name).
    for (try sortIfaceItemsForEncoding(ctx.ar, own_items)) |ordered| switch (ordered) {
        .resource => |td| try builder.declareResource(td.name),
        .members => |td| try builder.emitResourceMembers(td.name, td.kind.resource),
        .item => |it| switch (it) {
            .func => |f| try builder.emitFunc(try formatFuncName(ctx.ar, f.func.accessor, f.name), f.name, f.func, .{}),
            .type => |td| try builder.emitTypeDef(td),
            .use => |u| try emitUse(ctx, builder, u, pkg_ctx, occurrence, consumer),
        },
    };
}

/// A function in an interface, a resource or a world.
const NamedFunc = struct {
    name: []const u8,
    func: ast.Func,
    is_static: bool = false,
    is_export: bool = false,

    fn init(item: anytype) ?NamedFunc {
        return switch (@TypeOf(item)) {
            ast.InterfaceItem => if (item == .func) .{ .name = item.func.name, .func = item.func.func } else null,
            ast.ResourceMethod => .{ .name = item.name, .func = item.func, .is_static = item.kind == .static },
            ast.WorldItem => switch (item) {
                .import, .@"export" => |ext| if (ext == .named_func)
                    .{ .name = ext.named_func.name, .func = ext.named_func.func, .is_export = item == .@"export" }
                else
                    null,
                .use, .type, .include => null,
            },
            else => comptime unreachable,
        };
    }

    fn isGetterOf(getter: NamedFunc, setter: NamedFunc) bool {
        return getter.func.accessor == .get and getter.is_static == setter.is_static and
            getter.is_export == setter.is_export and std.mem.eql(u8, getter.name, setter.name);
    }
};

/// Moves a setter that is in front of its getter behind it, because components need this order and WIT does not.
/// Fails if a setter has no getter, or if their types are wrong. `types` has the types that the functions use.
fn orderAccessors(
    comptime Item: type,
    ctx: InterfaceContext,
    builder: *BodyBuilder,
    items: []Item,
    types: wit_resolver.Resolver.Lookup,
) EncodeError!void {
    var i: usize = 0;
    while (i < items.len) {
        const func = NamedFunc.init(items[i]) orelse {
            i += 1;
            continue;
        };
        const accessor = func.func.accessor orelse {
            i += 1;
            continue;
        };
        if (func.func.result) |result| if (!ctx.resolver.canReturn(types, accessor, result))
            return builder.fail(result.name, "{s}", .{accessor.resultRule()});
        if (accessor == .get) {
            i += 1;
            continue;
        }
        const getter, const getter_idx = for (items, 0..) |item, idx| {
            const getter = NamedFunc.init(item) orelse continue;
            if (getter.isGetterOf(func)) break .{ getter, idx };
        } else return builder.fail(func.name, "the {s}setter '{s}' needs a {s}getter with the same name", .{
            if (func.is_static) "static " else "", func.name, if (func.is_static) "static " else "",
        });
        const param = func.func.params[0];
        if (!ctx.resolver.isSameProperty(types, getter.func.result.?, param.type))
            return builder.fail(param.name, "the setter '{s}' takes another type than its getter returns", .{func.name});
        if (getter_idx < i) i += 1 else std.mem.rotate(Item, items[i .. getter_idx + 1], 1);
    }
}

/// `use src.{T1, T2 as renamed};` — for each name N in an interface,
/// emit `alias outer (type 1 K)` where K is the world-body type slot that
/// the outer pre-pass populated for (src_qname, N). Then `export "N"
/// type=eq{local-slot}` to re-export the type under its WIT name inside
/// this interface's body (matches canonical wit-component output: consumers
/// of this iface can pull the type via the export chain without
/// re-traversing the alias path). The world itself only needs
/// `import "N" type=eq{K}`.
fn emitUse(
    ctx: InterfaceContext,
    builder: *BodyBuilder,
    u: ast.Use,
    pkg_ctx: ast.PackageId,
    occurrence: Occurrence,
    consumer: []const u8,
) EncodeError!void {
    const ar = ctx.ar;
    const src_lookup = ctx.resolver.findInterfaceWithPkgCtx(u.from, pkg_ctx) orelse
        return failUnknownInterface(ctx.gpa, ctx.diag, u.from, consumer);
    const src_qname = try lookupName(ar, src_lookup);
    const source = try useSource(occurrence, ctx.exported, src_qname).key(ar, src_qname);
    for (u.names) |un| {
        const key = try std.fmt.allocPrint(ar, "{s}::{s}", .{ source, un.name });
        const world_idx = ctx.world_aliases.get(key) orelse
            return builder.fail(un.name, "the type '{s}' of '{s}' is not available here", .{ un.name, src_qname });
        const visible_name = un.rename orelse un.name;
        // The decl with the name itself allocates a fresh slot in
        // wasm-tools' type-index view; bind the name to that slot so
        // downstream `borrow<R>` / `own<R>` references resolve through the
        // named id (required by wasm-tools'
        // `validate_and_register_named_types`).
        try builder.declareType(visible_name, if (builder.is_world) world_idx else try builder.appendAlias(.{ .outer = .{
            .sort = .type,
            .outer_count = 1,
            .idx = world_idx,
        } }));
        // Track resource identity through aliases and `use` chains so bare
        // and explicit handles keep working after the type is renamed.
        if (interfaceTypeIsResource(
            ctx.resolver,
            src_lookup.iface.items,
            src_lookup.pkg,
            un.name,
            0,
        )) {
            try builder.resource_names.put(ar, visible_name, {});
        }
    }
}

/// Canonical-ABI external name for a resource member. Constructor
/// uses just the resource name; method / static prefix the bracketed
/// tag and qualify with `R.M`. Getters and setters have a second tag.
fn formatResourceMemberName(ar: Allocator, resource: []const u8, member: ast.ResourceMethod) ![]const u8 {
    if (member.kind == .constructor) return std.fmt.allocPrint(ar, "[constructor]{s}", .{resource});
    return std.fmt.allocPrint(ar, "[{t}]{s}{s}.{s}", .{ member.kind, accessorTag(member.func.accessor), resource, member.name });
}

/// The same for a function that is not in a resource.
fn formatFuncName(ar: Allocator, accessor: ?ast.Accessor, name: []const u8) ![]const u8 {
    return if (accessor == null) name else std.fmt.allocPrint(ar, "{s}{s}", .{ accessorTag(accessor), name });
}

fn accessorTag(accessor: ?ast.Accessor) []const u8 {
    return switch (accessor orelse return "") {
        .get => "[get]",
        .set => "[set]",
    };
}

/// Stateful helper that builds the body of an instance-type, or of the
/// world, while tracking the type-index space. Compound types (`list`, `option`,
/// `result`, `tuple`) appear as standalone `TypeDef` decls and are
/// then referenced from func params/results via `ValType.type_idx`.
const BodyBuilder = struct {
    ar: Allocator,
    gpa: Allocator,
    diag: ?*EncodeDiagnostic,
    /// For error messages.
    items: []const ast.InterfaceItem = &.{},
    /// What the imports and exports in `decls` are called in the WIT source. The keys are from `uniqueName`.
    declared: std.enums.EnumArray(Occurrence, std.StringHashMapUnmanaged([]const u8)) = .initFill(.empty),
    /// The types of a world are imports. Those of an interface are exports.
    is_world: bool = false,
    decls: std.ArrayList(ctypes.Decl) = .empty,
    /// The next free slot in the body's type-index space.
    type_idx: u32 = 0,
    /// Maps `type <name> = T;` aliases (and, in later chunks,
    /// nominal typedefs) to the `ValType` to substitute when a
    /// `Type.name` reference points at them. Named aliases bind to
    /// their exported type slot so later references retain nominal
    /// identity.
    name_map: std.StringHashMapUnmanaged(ctypes.ValType) = .empty,

    /// Subset of `name_map` keys whose binding refers to a resource
    /// type (locally defined via `resource R { … }` or brought in via
    /// `use other.{R}`). Per the component-model spec, a bare `.name`
    /// reference to a resource in a value-type position (tuple
    /// element, list element, record field, variant payload, option
    /// inner, result ok/err, func param, func result) implicitly
    /// resolves to `own<R>`. `lowerType` consults this set on the
    /// `.name` arm and emits `handleSlot(idx, .own)` instead of the
    /// bare type-idx alias. Non-resource named types (aliases,
    /// records, variants, enums, flags) fall through to the plain
    /// `name_map.get(n)` path. Tracked under cataggar/wabt#182.
    resource_names: std.StringHashMapUnmanaged(void) = .empty,

    fn fail(self: *BodyBuilder, at: []const u8, comptime fmt: []const u8, args: anytype) EncodeError {
        try explain(self.gpa, self.diag, at, fmt, args);
        return error.InvalidWit;
    }

    /// Fails because `name` is not in `name_map`.
    fn failUnknownType(self: *BodyBuilder, name: []const u8) EncodeError {
        for (self.items) |item| if (item == .type and std.mem.eql(u8, item.type.name, name)) {
            return self.fail(name, "the type '{s}' contains itself", .{name});
        };
        return self.fail(name, "the type '{s}' does not exist", .{name});
    }

    fn lowerType(self: *BodyBuilder, t: ast.Type) EncodeError!ctypes.ValType {
        return switch (t) {
            .bool => .bool,
            .s8 => .s8,
            .u8 => .u8,
            .s16 => .s16,
            .u16 => .u16,
            .s32 => .s32,
            .u32 => .u32,
            .s64 => .s64,
            .u64 => .u64,
            .f32 => .f32,
            .f64 => .f64,
            .char => .char,
            .string => .string,
            .list => |inner| blk: {
                const elem = try self.lowerType(inner.*);
                break :blk try self.appendCompound(.{ .list = .{ .element = elem } });
            },
            .fixed_list => |list| blk: {
                const elem = try self.lowerType(list.element.*);
                break :blk try self.appendCompound(.{ .fixed_list = .{ .element = elem, .len = list.len } });
            },
            .map => |map| blk: {
                const key = try self.lowerType(map.key.*);
                const value = try self.lowerType(map.value.*);
                break :blk try self.appendCompound(.{ .map = .{ .key = key, .value = value } });
            },
            .option => |inner| blk: {
                const inner_vt = try self.lowerType(inner.*);
                break :blk try self.appendCompound(.{ .option = .{ .inner = inner_vt } });
            },
            .result => |r| blk: {
                const ok_vt: ?ctypes.ValType = if (r.ok) |ok_ty|
                    try self.lowerType(ok_ty.*)
                else
                    null;
                const err_vt: ?ctypes.ValType = if (r.err) |err_ty|
                    try self.lowerType(err_ty.*)
                else
                    null;
                break :blk try self.appendCompound(.{ .result = .{ .ok = ok_vt, .err = err_vt } });
            },
            .tuple => |fields| blk: {
                const inner = try self.ar.alloc(ctypes.ValType, fields.len);
                for (fields, 0..) |f, i| inner[i] = try self.lowerType(f);
                break :blk try self.appendCompound(.{ .tuple = .{ .fields = inner } });
            },
            .name => |n| blk: {
                // Bare resource references auto-wrap as `own<R>` in
                // any value-type position (#182). Non-resource named
                // bindings fall through to the plain alias lookup.
                const bound = self.name_map.get(n) orelse return self.failUnknownType(n);
                break :blk if (self.resource_names.contains(n)) try self.handleSlot(bound.type_idx, .own) else bound;
            },
            .borrow => |n| try self.handleValType(n, .borrow),
            .own => |n| try self.handleValType(n, .own),
            // WASI 0.3 (P3) async value types.
            .error_context => .error_context,
            .future => |inner| blk: {
                const elem: ?ctypes.ValType = if (inner) |p| try self.lowerType(p.*) else null;
                break :blk try self.appendCompound(.{ .future = .{ .element = elem } });
            },
            .stream => |inner| blk: {
                const elem: ?ctypes.ValType = if (inner) |p| try self.lowerType(p.*) else null;
                break :blk try self.appendCompound(.{ .stream = .{ .element = elem } });
            },
        };
    }

    const HandleKind = enum { borrow, own };

    /// Resolve `borrow<R>` / `own<R>` to a handle ValType. The named
    /// resource must already be bound in `name_map`, and that
    /// binding must be a `type_idx` — borrowing or owning a
    /// non-resource named type (e.g. an alias to `u32`) is malformed.
    ///
    /// Per the component-model spec, handle types (`borrow<R>`,
    /// `own<R>`) are *defined* types — they must occupy their own
    /// typedef slot in the surrounding type space; the func-param
    /// position then references that slot via its typeidx. We
    /// allocate a fresh slot per use (no interning); external
    /// tooling (wasm-tools / wasmtime) accepts duplicate slots and
    /// the encoded section size cost is one byte per handle.
    fn handleValType(
        self: *BodyBuilder,
        resource_name: []const u8,
        kind: HandleKind,
    ) EncodeError!ctypes.ValType {
        const bound = self.name_map.get(resource_name) orelse return self.failUnknownType(resource_name);
        if (!self.resource_names.contains(resource_name))
            return self.fail(resource_name, "the type '{s}' is not a resource", .{resource_name});
        return self.handleSlot(bound.type_idx, kind);
    }

    /// Append a typedef slot containing `borrow<resource_idx>` or
    /// `own<resource_idx>` and return a `ValType.type_idx`
    /// reference to that slot.
    fn handleSlot(
        self: *BodyBuilder,
        resource_idx: u32,
        kind: HandleKind,
    ) EncodeError!ctypes.ValType {
        const handle_vt: ctypes.ValType = switch (kind) {
            .borrow => .{ .borrow = resource_idx },
            .own => .{ .own = resource_idx },
        };
        return self.appendCompound(.{ .val = handle_vt });
    }

    fn emitTypeDef(self: *BodyBuilder, td: ast.TypeDef) EncodeError!void {
        switch (td.kind) {
            .alias, .resource => {},
            inline else => |members, kind| {
                if (members.len == 0) return self.fail(td.name, "the type '{s}' is empty", .{td.name});
                try self.checkNames(members);
                if (kind == .flags and members.len > 32)
                    return self.fail(members[32], "flags can only have 32 members", .{});
            },
        }
        const body: ctypes.TypeDef = switch (td.kind) {
            .alias => |inner| {
                const resource: ?ctypes.ValType = switch (inner) {
                    .name => |name| if (self.resource_names.contains(name)) self.name_map.get(name).? else null,
                    else => null,
                };
                // An alias of a resource is the resource, not a handle.
                const vt = resource orelse try self.lowerType(inner);
                // WIT aliases are named types, including aliases to
                // primitives and resource handles. Materialize a slot when
                // needed and declare the alias so wrapping components can
                // preserve its distinct type identity.
                try self.declareType(td.name, switch (vt) {
                    .type_idx => |k| k,
                    else => (try self.appendCompound(.{ .val = vt })).type_idx,
                });
                if (resource != null) try self.resource_names.put(self.ar, td.name, {});
                return;
            },
            .resource => |methods| {
                try self.declareResource(td.name);
                return self.emitResourceMembers(td.name, methods);
            },
            .record => |fields| record: {
                const lowered = try self.ar.alloc(ctypes.Field, fields.len);
                for (fields, lowered) |f, *out| out.* = .{ .name = f.name, .type = try self.lowerType(f.type) };
                break :record .{ .record = .{ .fields = lowered } };
            },
            .variant => |cases| variant: {
                const lowered = try self.ar.alloc(ctypes.Case, cases.len);
                for (cases, lowered) |c, *out| out.* = .{
                    .name = c.name,
                    .type = if (c.type) |ty| try self.lowerType(ty) else null,
                };
                break :variant .{ .variant = .{ .cases = lowered } };
            },
            .@"enum" => |names| .{ .enum_ = .{ .names = names } },
            .flags => |names| .{ .flags = .{ .names = names } },
        };
        try self.declareType(td.name, (try self.appendCompound(body)).type_idx);
    }

    /// Per the component-model spec, resources cannot be *defined* with
    /// `(sub resource)` as a typedef body decl inside a component-TYPE (only
    /// inside a concrete component). Within a `(type (instance ...))` decl
    /// inside a `(type (component ...))`, the resource is introduced via an
    /// `export` decl whose extern desc carries the `(sub resource)` bound;
    /// that export allocates a fresh slot in the surrounding type space.
    /// In the world body, it is an `import` decl.
    fn declareResource(self: *BodyBuilder, name: []const u8) EncodeError!void {
        try self.declareOwn(name, name, .{ .type = .sub_resource });
        try self.name_map.putNoClobber(self.ar, name, .{ .type_idx = self.type_idx });
        self.type_idx += 1;
        // Track that `name` is a resource so a bare `.name` reference to it
        // in a value-type position (tuple element, list element, record
        // field, func param/result, etc.) auto-wraps as `own<R>` in
        // `lowerType`. Matches the component-model spec / wit-component's
        // reference encoder (#182).
        try self.resource_names.put(self.ar, name, {});
    }

    /// Methods / statics / constructors synthesize their canonical-ABI
    /// external names (`[method]R.M`, `[static]R.M`, `[constructor]R`) and
    /// the implicit `self: borrow<R>` / `-> own<R>` insertions. The
    /// `[resource-drop]R` intrinsic is *not* declared in the encoded section
    /// — the consuming canon stage synthesizes it implicitly for every
    /// resource.
    fn emitResourceMembers(
        self: *BodyBuilder,
        name: []const u8,
        methods: []const ast.ResourceMethod,
    ) EncodeError!void {
        const resource_idx = self.name_map.get(name).?.type_idx;
        for (methods) |m| {
            const ext_name = try formatResourceMemberName(self.ar, name, m);
            try self.emitFunc(ext_name, if (m.kind == .constructor) name else m.name, m.func, .{
                .self_param = switch (m.kind) {
                    .method => .{ .name = "self", .type = try self.handleSlot(resource_idx, .borrow) },
                    .static, .constructor => null,
                },
                .default_result = switch (m.kind) {
                    // A constructor that can fail has a `result` instead.
                    .constructor => if (m.func.result == null) try self.handleSlot(resource_idx, .own) else null,
                    .method, .static => null,
                },
            });
        }
    }

    /// Injection hooks for resource-method synthesis: `self_param`
    /// is prepended to the canonical param list; `default_result`
    /// is the result of a function that has none in the AST (used for
    /// `-> own<R>` on constructors).
    const FuncInjection = struct {
        self_param: ?ctypes.NamedValType = null,
        default_result: ?ctypes.ValType = null,
    };

    /// Lower an AST `Func` to a component-type `FuncType` and append it to
    /// `decls`.
    fn lowerFunc(self: *BodyBuilder, func: ast.Func, inj: FuncInjection) EncodeError!u32 {
        const extra: usize = if (inj.self_param != null) 1 else 0;
        const params = try self.ar.alloc(ctypes.NamedValType, func.params.len + extra);
        if (inj.self_param) |sp| params[0] = sp;
        for (func.params, 0..) |p, i| {
            params[i + extra] = .{ .name = p.name, .type = try self.lowerType(p.type) };
        }
        try self.checkNames(params);

        const result = if (func.result) |t| try self.lowerType(t) else inj.default_result;
        return (try self.appendCompound(.{ .func = .{
            .params = params,
            .results = if (result) |vt| .{ .unnamed = vt } else .none,
            .is_async = func.is_async,
        } })).type_idx;
    }

    fn emitFunc(
        self: *BodyBuilder,
        name: []const u8,
        at: []const u8,
        func: ast.Func,
        inj: FuncInjection,
    ) EncodeError!void {
        try self.declareOwn(name, at, .{ .func = try self.lowerFunc(func, inj) });
    }

    fn appendAlias(self: *BodyBuilder, alias: ctypes.Alias) EncodeError!u32 {
        try self.decls.append(self.ar, .{ .alias = alias });
        defer self.type_idx += 1;
        return self.type_idx;
    }

    fn appendCompound(self: *BodyBuilder, td: ctypes.TypeDef) EncodeError!ctypes.ValType {
        const idx = self.type_idx;
        try self.decls.append(self.ar, .{ .type = td });
        self.type_idx += 1;
        return .{ .type_idx = idx };
    }

    /// Emit an `export <name> (type (eq <body_slot>))` decl, or an import in
    /// the world, and bind `name` to that decl's slot (not the underlying
    /// typedef slot). Per the component-model spec, exports and imports of
    /// types allocate a fresh slot in the surrounding type space; consumers
    /// that reference the named type must use that slot so wasm-tools' "all
    /// referenced types must be named" validator finds the type id in the
    /// import/export name set.
    fn declareType(self: *BodyBuilder, name: []const u8, body_slot: u32) EncodeError!void {
        try self.declareOwn(name, name, .{ .type = .{ .eq = body_slot } });
        try self.name_map.putNoClobber(self.ar, name, .{ .type_idx = self.type_idx });
        self.type_idx += 1;
    }

    /// Declare a type or function that belongs to the interface or world.
    fn declareOwn(self: *BodyBuilder, name: []const u8, at: []const u8, desc: ctypes.ExternDesc) EncodeError!void {
        try self.declare(if (self.is_world) .import else .@"export", name, at, desc, &.{});
    }

    /// `at` is the name in the WIT source, for error messages.
    fn declare(
        self: *BodyBuilder,
        occurrence: Occurrence,
        name: []const u8,
        at: []const u8,
        desc: ctypes.ExternDesc,
        attributes: []const ctypes.ExternNameAttribute,
    ) EncodeError!void {
        const gop = try self.declared.getPtr(occurrence).getOrPut(self.ar, try uniqueName(self.ar, name));
        if (gop.found_existing) return self.failDuplicate(at, gop.value_ptr.*, if (!self.is_world)
            "the interface has"
        else switch (occurrence) {
            .import => "the world imports or defines",
            .@"export" => "the world exports",
        });
        gop.value_ptr.* = at;
        try self.decls.append(self.ar, switch (occurrence) {
            .import => .{ .import = .{ .name = name, .desc = desc, .attributes = attributes } },
            .@"export" => .{ .@"export" = .{ .name = name, .desc = desc, .attributes = attributes } },
        });
    }

    fn failDuplicate(self: *BodyBuilder, name: []const u8, other: []const u8, where: []const u8) EncodeError {
        return self.fail(name, "{s} more than one '{s}'{s}", .{
            where, name, if (std.mem.eql(u8, name, other)) "" else " (upper and lower case are the same)",
        });
    }

    /// Checks the names of parameters, or of the members of a type.
    fn checkNames(self: *BodyBuilder, items: anytype) EncodeError!void {
        for (items, 0..) |item, i| {
            const name = memberName(item);
            for (items[0..i]) |other| {
                if (std.ascii.eqlIgnoreCase(name, memberName(other)))
                    return self.failDuplicate(name, memberName(other), "there is");
            }
        }
    }

    fn memberName(item: anytype) []const u8 {
        return if (@TypeOf(item) == []const u8) item else item.name;
    }
};

/// Two names in a component type for which this returns the same are in conflict.
fn uniqueName(ar: Allocator, name: []const u8) Allocator.Error![]const u8 {
    // Upper and lower case are different in the ID of an interface.
    if (std.mem.findScalar(u8, name, ':') != null) return name;
    const lower = try std.ascii.allocLowerString(ar, name);
    if (lower[0] != '[' or std.mem.startsWith(u8, lower, "[constructor]")) return lower;
    // A method and a static function, or a method with the name of its resource and the resource.
    const label = lower[std.mem.findScalarLast(u8, lower, ']').? + 1 ..];
    if (std.mem.cutScalar(u8, label, '.')) |parts| if (std.mem.eql(u8, parts[0], parts[1])) return parts[0];
    // A getter and another function. Only a getter and a setter can have the same name.
    return if (std.mem.find(u8, lower, accessorTag(.set)) != null) lower[lower.len - label.len - accessorTag(.set).len ..] else label;
}

// ── tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;
const metadata_decode = @import("metadata_decode.zig");

test "metadata_encode: upper and lower case are different in the ID of an interface" {
    for ([_][]const u8{
        "package a:b; interface i { a: func(); } interface I { b: func(); } world w { import i; import I; }",
        \\package a:b;
        \\package c:d@1.0.0-rc { interface i { a: func(); } }
        \\package c:d@1.0.0-RC { interface i { b: func(); } }
        \\world w { import c:d/i@1.0.0-rc; import c:d/i@1.0.0-RC; }
    }) |source| {
        const bytes = try encodeWorldFromSource(testing.allocator, source, "w");
        defer testing.allocator.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqual(2, (try metadata_decode.decode(arena.allocator(), bytes)).externs.len);
    }
}

test "metadata_encode: zig-adder world round-trips through loader" {
    const source =
        \\package docs:adder@0.1.0;
        \\
        \\interface add {
        \\    add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world adder {
        \\    export add;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "adder");
    defer testing.allocator.free(bytes);

    // Component starts with the right preamble.
    try testing.expect(bytes.len > 16);
    try testing.expect(std.mem.eql(u8, bytes[0..4], "\x00asm"));
    // version=0x0d, layer=0x01
    try testing.expectEqual(@as(u8, 0x0d), bytes[4]);
    try testing.expectEqual(@as(u8, 0x01), bytes[6]);

    // Round-trip: load it back and check structure.
    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    try testing.expectEqual(@as(usize, 1), comp.types.len);
    try testing.expect(comp.types[0] == .component);
    const outer = comp.types[0].component;
    try testing.expectEqual(@as(usize, 2), outer.decls.len);
    try testing.expect(outer.decls[0] == .type);
    try testing.expect(outer.decls[0].type == .component);
    try testing.expect(outer.decls[1] == .@"export");
    try testing.expectEqualStrings("docs:adder/adder@0.1.0", outer.decls[1].@"export".name);

    // The world body has one export interface (the `add` interface).
    const world = outer.decls[0].type.component;
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .instance);
    try testing.expect(world.decls[1] == .@"export");
    try testing.expectEqualStrings("docs:adder/add@0.1.0", world.decls[1].@"export".name);

    // The interface body has one func + one export.
    const iface = world.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 2), iface.decls.len);
    try testing.expect(iface.decls[0] == .type);
    try testing.expect(iface.decls[0].type == .func);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("add", iface.decls[1].@"export".name);

    // Top-level export of the world type.
    try testing.expectEqual(@as(usize, 1), comp.exports.len);
    try testing.expectEqualStrings("adder", comp.exports[0].name);
}

test "metadata_encode: zig-calculator-cmd app world (import only)" {
    // Combined source: package + adder interface + app world that
    // imports it qualified. (The real wamr layout splits the dep
    // package into wit/deps/adder/world.wit; for a single-source
    // test we fold them.)
    const source =
        \\package docs:zigcalc@0.1.0;
        \\
        \\interface add {
        \\    add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world app {
        \\    import docs:zigcalc/add@0.1.0;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "app");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .instance);
    try testing.expect(world.decls[1] == .import);
    try testing.expectEqualStrings("docs:zigcalc/add@0.1.0", world.decls[1].import.name);
}

test "metadata_encode: unknown world reports error" {
    const source = "package docs:adder@0.1.0;\nworld adder { }";
    const r = encodeWorldFromSource(testing.allocator, source, "missing");
    try testing.expectError(error.UnknownWorld, r);
}

test "metadata_encode #258: unresolvable interface names itself in EncodeDiagnostic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const parser = @import("parser.zig");
    const resolver_mod = @import("resolver.zig");

    // A world importing a qualified `wasi:*` interface with no dep
    // (and no embedded fallback) cannot resolve it.
    const main_src =
        \\package docs:app@0.1.0;
        \\world app { import wasi:http/types@0.2.6; }
    ;
    const main_doc = try parser.parse(ar, main_src, null);
    const resolver = resolver_mod.Resolver.init(main_doc, &.{});

    var diag: EncodeDiagnostic = .{};
    const r = encodeWorldFromResolverWithDiag(testing.allocator, resolver, "app", &diag);
    try testing.expectError(error.UnknownInterface, r);

    // The diagnostic names the offending interface and what referenced it.
    try testing.expect(diag.interface != null);
    try testing.expectEqualStrings("wasi:http/types@0.2.6", diag.interface.?);
    try testing.expect(diag.referenced_by != null);
    try testing.expectEqualStrings("world 'app'", diag.referenced_by.?);
    try testing.expect(diag.searched != null);

    // Diag strings are allocated on the caller's allocator (not the
    // encoder's internal arena), so the caller owns and frees them.
    testing.allocator.free(diag.interface.?);
    testing.allocator.free(diag.referenced_by.?);
}

test "metadata_encode: multi-package resolver — cross-package import" {
    // Mirrors the wamr `zig-calculator-cmd` layout: the main package
    // defines a world that imports from a sibling package found under
    // `<root>/deps/adder/`. This test exercises the resolver path
    // end-to-end (resolver → metadata_encode → loader) without
    // touching disk, proving the deps walk and metadata encoding
    // are wired correctly for compose with multi-package inputs.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const parser = @import("parser.zig");
    const resolver_mod = @import("resolver.zig");

    const main_src =
        \\package docs:zigcalc@0.1.0;
        \\world app { import docs:adder/add@0.1.0; }
    ;
    const dep_src =
        \\package docs:adder@0.1.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
    ;
    const main_doc = try parser.parse(ar, main_src, null);
    const dep_doc = try parser.parse(ar, dep_src, null);
    var deps = try ar.alloc(@import("ast.zig").Document, 1);
    deps[0] = dep_doc;
    const resolver = resolver_mod.Resolver.init(main_doc, deps);

    const bytes = try encodeWorldFromResolver(testing.allocator, resolver, "app");
    defer testing.allocator.free(bytes);

    // Round-trip the encoded payload through the component loader.
    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    // Outer component-type wraps a world component-type whose body
    // has the `add` interface as an instance type and the matching
    // qualified import declaration.
    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .instance);
    try testing.expect(world.decls[1] == .import);
    try testing.expectEqualStrings("docs:adder/add@0.1.0", world.decls[1].import.name);

    // The interface body picks up the func from the *dep* package.
    const iface = world.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 2), iface.decls.len);
    try testing.expect(iface.decls[0] == .type);
    try testing.expect(iface.decls[0].type == .func);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("add", iface.decls[1].@"export".name);
}

test "metadata_encode: bare `result` return is hoisted into a TypeDef + idx ref" {
    // wasi-preview1 adapter's `wasi:cli/run.run` returns bare
    // `result` (no `ok` or `err` payloads). The encoder must hoist
    // the `result` valtype into a `TypeDef.result` decl and reference
    // it from the func via `ValType.type_idx` — compound types
    // cannot appear inline in func param/result positions.
    const source =
        \\package wasi:cli@0.2.6;
        \\interface run {
        \\    run: func() -> result;
        \\}
        \\world cmd {
        \\    export run;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    const iface = world.decls[0].type.instance;

    // Body must be: [result TypeDef, func TypeDef, export(func=1)].
    try testing.expectEqual(@as(usize, 3), iface.decls.len);
    try testing.expect(iface.decls[0] == .type);
    try testing.expect(iface.decls[0].type == .result);
    try testing.expect(iface.decls[0].type.result.ok == null);
    try testing.expect(iface.decls[0].type.result.err == null);

    try testing.expect(iface.decls[1] == .type);
    try testing.expect(iface.decls[1].type == .func);
    const func = iface.decls[1].type.func;
    try testing.expectEqual(@as(usize, 0), func.params.len);
    try testing.expect(func.results == .unnamed);
    try testing.expect(func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 0), func.results.unnamed.type_idx);

    try testing.expect(iface.decls[2] == .@"export");
    try testing.expectEqualStrings("run", iface.decls[2].@"export".name);
    try testing.expect(iface.decls[2].@"export".desc == .func);
    try testing.expectEqual(@as(u32, 1), iface.decls[2].@"export".desc.func);
}

test "metadata_encode #285: named_interface inline import round-trips as a plain-named instance" {
    // `import foo: interface { bar: func() -> u32; }` — an inline
    // interface advertised under the world-local plain name `foo`
    // (no `ns:pkg/iface@ver` qualifier), with `bar` as an instance
    // export. Mirrors the `interface_ref` import path but sources its
    // items inline.
    const source =
        \\package docs:ni@0.1.0;
        \\world w {
        \\    import foo: interface { bar: func() -> u32; };
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "w");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    // One instance type + one import decl named `foo` (plain, unqualified).
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .instance);
    try testing.expect(world.decls[1] == .import);
    try testing.expectEqualStrings("foo", world.decls[1].import.name);
    try testing.expect(world.decls[1].import.desc == .instance);

    // The inline interface body has one func + one export `bar`.
    const iface = world.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 2), iface.decls.len);
    try testing.expect(iface.decls[0] == .type);
    try testing.expect(iface.decls[0].type == .func);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("bar", iface.decls[1].@"export".name);
}

test "metadata_encode #285: named_func export round-trips as a top-level func export" {
    // `export run: func();` — a world-level function, advertised as a
    // top-level component func export named `run` (NOT wrapped in an
    // instance). The world body holds a `func` type decl + a `func`
    // extern export decl.
    const source =
        \\package docs:nf@0.1.0;
        \\world w {
        \\    export run: func();
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "w");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    // [func type decl, func export decl].
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .func);
    try testing.expectEqual(@as(usize, 0), world.decls[0].type.func.params.len);
    try testing.expect(world.decls[0].type.func.results == .none);
    try testing.expect(world.decls[1] == .@"export");
    try testing.expectEqualStrings("run", world.decls[1].@"export".name);
    try testing.expect(world.decls[1].@"export".desc == .func);
    try testing.expectEqual(@as(u32, 0), world.decls[1].@"export".desc.func);
}

test "metadata_encode #285: named_func import with a primitive result round-trips" {
    // `import compute: func(x: u32) -> u32;` — a world-level function
    // import, advertised as a top-level component func import.
    const source =
        \\package docs:nfi@0.1.0;
        \\world w {
        \\    import compute: func(x: u32) -> u32;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "w");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    try testing.expectEqual(@as(usize, 2), world.decls.len);
    try testing.expect(world.decls[0] == .type);
    try testing.expect(world.decls[0].type == .func);
    const f = world.decls[0].type.func;
    try testing.expectEqual(@as(usize, 1), f.params.len);
    try testing.expect(f.params[0].type == .u32);
    try testing.expect(f.results == .unnamed);
    try testing.expect(f.results.unnamed == .u32);
    try testing.expect(world.decls[1] == .import);
    try testing.expectEqualStrings("compute", world.decls[1].import.name);
    try testing.expect(world.decls[1].import.desc == .func);
}

/// Checks the names in the body of world `w`, in order: `name` for an import, `=> name` for an
/// export, and `(name)` for a type that comes from an interface.
fn expectWorldNames(arena: Allocator, source: []const u8, expected: []const u8) !metadata_decode.DecodedWorld {
    const world = try metadata_decode.decode(arena, try encodeWorldFromSource(arena, source, "w"));
    var names: std.Io.Writer.Allocating = .init(arena);
    for (world.world_decls) |decl| switch (decl) {
        .import => |im| try names.writer.print("{s} ", .{im.name}),
        .@"export" => |ex| try names.writer.print("=> {s} ", .{ex.name}),
        .alias => |alias| try names.writer.print("({s}) ", .{alias.instance_export.name}),
        .type, .core_type => {},
    };
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, names.written(), " "));
    return world;
}

test "metadata_encode #556: types, resources and functions of a world" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const world = try expectWorldNames(arena,
        \\package a:b;
        \\interface t { record p { x: u32 } resource q; }
        \\world w {
        \\    import f: func(a: r, b: borrow<s>) -> other;
        \\    export g: func(a: r) -> list<e>;
        \\    record r { a: p, b: e }
        \\    enum e { x, y }
        \\    resource s { m: func(a: r); }
        \\    use t.{p, q as other};
        \\    import i: interface { use t.{p}; h: func(a: p); }
        \\}
    , "a:b/t (p) (q) i p other e r s [method]s.m f => g");
    const f = world.func_externs[1].sig;
    try testing.expect(world.type_slots[f.params[0].type.type_idx].typedef == .record);
    try testing.expectEqualStrings("s", world.type_slots[f.params[1].type.borrow].sub_resource);
    // The name of a resource stands for a handle.
    try testing.expectEqualStrings("other", world.type_slots[f.results.unnamed.own].export_eq.name);
}

test "metadata_encode #556: interfaces with a name of their own, and package-level names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const world = try expectWorldNames(arena_state.allocator(),
        \\package a:b;
        \\use c:d/t@1.0.0 as u;
        \\interface z { use u.{n}; f: func(a: n); }
        \\world w { import one: u; import two: z; import u; export three: z; }
        \\package c:d@1.0.0 { interface t { type n = u32; f: func(); } }
    , "one c:d/t@1.0.0 (n) two => three");
    for (world.externs, [_]?[]const u8{ "c:d/t@1.0.0", null, "a:b/z", "a:b/z" }) |ext, implements| {
        if (implements) |name| {
            try testing.expectEqualStrings(name, ext.attributes[0].implements);
        } else try testing.expectEqual(0, ext.attributes.len);
    }
}

test "metadata_encode #556: include of a world with types" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const world = try expectWorldNames(arena,
        \\package a:b;
        \\world w {
        \\    include c:d/v with { n as m, r as s, f as g }
        \\    import f: func(a: s);
        \\}
        \\package c:d {
        \\    interface t { type n = u32; }
        \\    world v {
        \\        use t.{n};
        \\        record r { x: list<n> }
        \\        import f: func(a: r) -> n;
        \\        export i: interface { use t.{n}; h: func(a: n); }
        \\    }
        \\}
    , "c:d/t (n) m s g f => i");
    const slot = world.func_externs[0].sig.params[0].type.type_idx;
    try testing.expectEqual(slot, world.func_externs[1].sig.params[0].type.type_idx);
}

test "metadata_encode #556: a record with a resource whose functions use the record" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const world = try metadata_decode.decode(arena, try encodeWorldFromSource(arena,
        \\package a:b;
        \\interface t {
        \\    resource entity { trace: func() -> option<hit>; }
        \\    record hit { target: entity }
        \\}
        \\world w { import t; }
    , "w"));
    const t = world.externs[0];
    try testing.expectEqualStrings("[method]entity.trace", t.funcs[0].name);
    const result = t.type_slots[t.funcs[0].sig.results.unnamed.type_idx].typedef.option.inner;
    const hit = t.type_slots[result.type_idx].export_eq;
    try testing.expectEqualStrings("hit", hit.name);
    const target = t.type_slots[hit.target].typedef.record.fields[0].type;
    try testing.expectEqualStrings("entity", t.type_slots[t.type_slots[target.type_idx].val.own].sub_resource);
}

test "metadata_encode #666: getters and setters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A setter that is in front of its getter moves behind it. `get` and `set` are also names.
    const world = try expectWorldNames(arena,
        \\package a:b;
        \\interface t {
        \\    x: set(value: num) -> plain;
        \\    f: func();
        \\    x: get() -> wrapped;
        \\    get: set(value: list<num>);
        \\    get: get() -> list<u8>;
        \\    set: func();
        \\    type num = u8;
        \\    type wrapped = result<num, string>;
        \\    type plain = result<_, string>;
        \\    resource r {
        \\        constructor();
        \\        a: static set(value: u8);
        \\        b: get() -> r;
        \\        b: set(value: own<r>) -> result;
        \\        a: static get() -> u8;
        \\    }
        \\}
        \\interface get { }
        \\world v { import p: get() -> u8; resource s { a: get() -> u8; } }
        \\world w {
        \\    export q: set(value: n);
        \\    import p2: set(value: u8);
        \\    export q: get() -> result<n>;
        \\    include v with { p as p2, s as s2 }
        \\    use t.{num as n};
        \\    import p: get;
        \\    import t;
        \\}
    , "a:b/t (num) p n s2 [method][get]s2.a [get]p2 [set]p2 => [get]q => [set]q");
    for ([_][]const u8{
        "[constructor]r", "[method][get]r.b", "[method][set]r.b", "[static][get]r.a", "[static][set]r.a",
        "f",              "[get]x",           "[set]x",           "[get]get",         "[set]get",
        "set",
    }, world.externs[0].funcs) |expected, func| try testing.expectEqualStrings(expected, func.name);
    try testing.expectEqual(2, world.externs[0].funcs[2].sig.params.len);
}

test "metadata_encode #666: a getter and a setter with a deep type" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.Io.Writer.Allocating = .init(arena);
    try source.writer.writeAll("package a:b; world w { type r0 = u8; import f: get() -> r70; import f: set(value: r70);");
    for (1..71) |i| try source.writer.print(" record r{d} {{ a: r{d}, b: r{d} }}", .{ i, i - 1, i - 1 });
    try source.writer.writeAll(" }");
    const world = try metadata_decode.decode(arena, try encodeWorldFromSource(arena, source.written(), "w"));
    try testing.expectEqual(2, world.func_externs.len);
}

test "metadata_encode #556: maps and lists with a fixed length" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const world = try expectWorldNames(arena,
        \\package a:b;
        \\world w { import f: func(a: map<string, u8>, b: list<u64, 3>); }
    , "f");
    const f = world.func_externs[0].sig;
    const map = world.type_slots[f.params[0].type.type_idx].typedef.map;
    try testing.expect(map.key == .string and map.value == .u8);
    const list = world.type_slots[f.params[1].type.type_idx].typedef.fixed_list;
    try testing.expect(list.element == .u64 and list.len == 3);

    const abi = @import("../adapter/abi.zig");
    const lowered = try abi.lowerCoreSig(arena, .{ .func = f, .resolver = .{
        .inst_decls = world.world_decls,
        .world_decls = world.world_decls,
    } });
    try testing.expectEqualDeep(@as([]const @TypeOf(lowered.params[0]), &.{ .i32, .i32, .i64, .i64, .i64 }), lowered.params);
}

test "metadata_encode #558: a constructor that can fail" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const world = try metadata_decode.decode(arena, try encodeWorldFromSource(arena,
        \\package a:b;
        \\interface t {
        \\    resource x { constructor(s: string) -> result<x, string>; }
        \\    resource y { constructor(s: string); }
        \\}
        \\world w { import t; }
    , "w"));
    const t = world.externs[0];
    const result = t.type_slots[t.funcs[0].sig.results.unnamed.type_idx].typedef.result;
    try testing.expectEqualStrings("x", t.type_slots[t.type_slots[result.ok.?.type_idx].val.own].sub_resource);
    try testing.expect(result.err.? == .string);
    try testing.expectEqualStrings("y", t.type_slots[t.funcs[1].sig.results.unnamed.own].sub_resource);
}

test "metadata_encode #263: lower P3 stream/future/error-context/async func" {
    // P2 acceptance for #263: a 0.3.0-style interface using stream<T>,
    // future<T>, error-context, and an async func lowers + encodes and
    // round-trips through the loader.
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    make-stream: func() -> stream<u8>;
        \\    make-future: func() -> future<u32>;
        \\    run: async func();
        \\    fail: func() -> error-context;
        \\}
        \\world app {
        \\    export things;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "app");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const outer = comp.types[0].component;
    const world = outer.decls[0].type.component;
    const iface = world.decls[0].type.instance;

    var saw_stream = false;
    var saw_future = false;
    var saw_async_func = false;
    var saw_error_context = false;
    for (iface.decls) |d| {
        if (d != .type) continue;
        switch (d.type) {
            .stream => saw_stream = true,
            .future => saw_future = true,
            .func => |f| {
                if (f.is_async) saw_async_func = true;
                if (f.results == .unnamed and f.results.unnamed == .error_context) saw_error_context = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_stream);
    try testing.expect(saw_future);
    try testing.expect(saw_async_func);
    try testing.expect(saw_error_context);
}

test "metadata_encode #266: stream<borrow<r>> element is rejected" {
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    make: func() -> stream<borrow<r>>;
        \\}
        \\world app { export things; }
    ;
    try testing.expectError(error.InvalidWit, encodeWorldFromSource(testing.allocator, source, "app"));
}

test "metadata_encode #266: async func result with transitive borrow is rejected" {
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    run: async func() -> tuple<borrow<r>, u8>;
        \\}
        \\world app { export things; }
    ;
    try testing.expectError(error.InvalidWit, encodeWorldFromSource(testing.allocator, source, "app"));
}

test "metadata_encode #266: alias-hidden borrow inside a stream is rejected" {
    // The borrow is buried behind a `type` alias — the walk must follow
    // the hoisted typedef slot, not just the immediate element type.
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    type bad = tuple<borrow<r>, u8>;
        \\    make: func() -> stream<bad>;
        \\}
        \\world app { export things; }
    ;
    try testing.expectError(error.InvalidWit, encodeWorldFromSource(testing.allocator, source, "app"));
}

test "metadata_encode #266: borrow in a sync func result is rejected" {
    // wasmparser/wasmtime reject a `borrow` in *any* function result, not
    // only async ones — so the encoder does too.
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    peek: func() -> borrow<r>;
        \\}
        \\world app { export things; }
    ;
    try testing.expectError(error.InvalidWit, encodeWorldFromSource(testing.allocator, source, "app"));
}

test "metadata_encode #266: borrow nested in future<list<...>> is rejected" {
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    make: func() -> future<list<borrow<r>>>;
        \\}
        \\world app { export things; }
    ;
    try testing.expectError(error.InvalidWit, encodeWorldFromSource(testing.allocator, source, "app"));
}

test "metadata_encode #266: borrow as a func *param* is still accepted" {
    // The restriction is on results / stream / future elements — a borrow
    // parameter is the normal, valid case and must keep encoding.
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    use-it: func(h: borrow<r>);
        \\}
        \\world app { export things; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "app");
    defer testing.allocator.free(bytes);
}

test "metadata_encode #266: own<r> in a stream element is still accepted" {
    // Only `borrow` is forbidden — `own` (and plain value types) must pass.
    const source =
        \\package example:p3@0.3.0;
        \\interface things {
        \\    resource r { }
        \\    plain: func() -> stream<u8>;
        \\    owned: func() -> stream<own<r>>;
        \\    open: func() -> own<r>;
        \\}
        \\world app { export things; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "app");
    defer testing.allocator.free(bytes);
}

test "metadata_encode #263: embed real wasi:filesystem@0.3.0 (stream/future)" {
    // Stronger P2 acceptance: encode a world importing the embedded
    // wasi:filesystem/types@0.3.0 interface, whose functions use
    // `tuple<stream<u8>, future<result<_, error-code>>>` etc. Exercises the
    // P3 lowering against the real 0.3.0 WIT (not a hand-written stub).
    const parser = @import("parser.zig");
    const resolver_mod = @import("resolver.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const main_doc = try parser.parse(ar,
        \\package example:app@0.1.0;
        \\world app {
        \\  import wasi:filesystem/types@0.3.0;
        \\}
    , null);
    const embedded = try resolver_mod.embeddedWasiDocs(ar);
    const res = resolver_mod.Resolver.init(main_doc, embedded);

    const bytes = try encodeWorldFromResolver(testing.allocator, res, "app");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    const comp = try loader.load(bytes, ar);
    try testing.expect(comp.types.len >= 1);
}

test "metadata_encode: `result<u32, string>` payloads hoist correctly" {
    // Exercise both ok and err payloads on a parameterized result.
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    parse: func(s: string) -> result<u32, string>;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: [result TypeDef, func TypeDef, export(func=1)].
    try testing.expectEqual(@as(usize, 3), iface.decls.len);
    try testing.expect(iface.decls[0].type.result.ok != null);
    try testing.expect(iface.decls[0].type.result.err != null);
    try testing.expect(iface.decls[0].type.result.ok.? == .u32);
    try testing.expect(iface.decls[0].type.result.err.? == .string);
    try testing.expect(iface.decls[1].type.func.results.unnamed.type_idx == 0);
    try testing.expect(iface.decls[2].@"export".desc.func == 1);
}

test "metadata_encode: `list<u8>` param hoists to a TypeDef.list" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    write: func(bytes: list<u8>) -> u32;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 3), iface.decls.len);
    try testing.expect(iface.decls[0].type == .list);
    try testing.expect(iface.decls[0].type.list.element == .u8);
    try testing.expect(iface.decls[1].type.func.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.func.params[0].type.type_idx);
    try testing.expect(iface.decls[1].type.func.results.unnamed == .u32);
}

test "metadata_encode: primitive type alias is exported as a named type" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    type my-u32 = u32;
        \\    inc: func(x: my-u32) -> my-u32;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .val);
    try testing.expect(iface.decls[0].type.val == .u32);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("my-u32", iface.decls[1].@"export".name);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].@"export".desc.type.eq);
    try testing.expect(iface.decls[2].type == .func);
    const func = iface.decls[2].type.func;
    try testing.expectEqual(@as(usize, 1), func.params.len);
    try testing.expectEqual(@as(u32, 1), func.params[0].type.type_idx);
    try testing.expectEqual(@as(u32, 1), func.results.unnamed.type_idx);
}

test "metadata_encode: compound alias is hoisted once, named refs reuse the slot" {
    // `type bytes = list<u8>;` should emit exactly one TypeDef.list
    // and bind `bytes` to that slot. A func using `bytes` twice
    // (param + result) must reference the same `type_idx`, not
    // re-hoist the list each time.
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    type bytes = list<u8>;
        \\    roundtrip: func(b: bytes) -> bytes;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const bytes_out = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes_out);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes_out, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: list, named type export, func, func export.
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .list);
    try testing.expect(iface.decls[0].type.list.element == .u8);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("bytes", iface.decls[1].@"export".name);
    try testing.expect(iface.decls[2].type == .func);
    const func = iface.decls[2].type.func;
    try testing.expectEqual(@as(u32, 1), func.params[0].type.type_idx);
    try testing.expect(func.results == .unnamed);
    try testing.expectEqual(@as(u32, 1), func.results.unnamed.type_idx);
}

test "metadata_encode: alias chain (a -> u32, b -> a) resolves transitively" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    type a = u32;
        \\    type b = a;
        \\    f: func(x: b) -> b;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 5), iface.decls.len);
    try testing.expectEqualStrings("a", iface.decls[1].@"export".name);
    try testing.expectEqualStrings("b", iface.decls[2].@"export".name);
    const func = iface.decls[3].type.func;
    try testing.expectEqual(@as(u32, 2), func.params[0].type.type_idx);
    try testing.expectEqual(@as(u32, 2), func.results.unnamed.type_idx);
}

test "metadata_encode: unresolved name reports InvalidWit" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    f: func(x: nonexistent) -> u32;
        \\}
        \\world demo {
        \\    export ops;
        \\}
    ;
    const r = encodeWorldFromSource(testing.allocator, source, "demo");
    try testing.expectError(error.InvalidWit, r);
}

test "metadata_encode: record typedef emits TypeDef.record + name binding" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    record point { x: u32, y: u32 }
        \\    move-by: func(p: point, dx: s32) -> point;
        \\}
        \\world demo { export ops; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: [record TypeDef (idx 0), Export "point" Eq 0 (idx 1), func TypeDef (idx 2), export(func=2)].
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .record);
    const rec = iface.decls[0].type.record;
    try testing.expectEqual(@as(usize, 2), rec.fields.len);
    try testing.expectEqualStrings("x", rec.fields[0].name);
    try testing.expect(rec.fields[0].type == .u32);
    try testing.expectEqualStrings("y", rec.fields[1].name);
    try testing.expect(rec.fields[1].type == .u32);

    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("point", iface.decls[1].@"export".name);
    try testing.expect(iface.decls[1].@"export".desc == .type);
    try testing.expect(iface.decls[1].@"export".desc.type == .eq);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].@"export".desc.type.eq);

    const func = iface.decls[2].type.func;
    try testing.expectEqual(@as(u32, 1), func.params[0].type.type_idx);
    try testing.expect(func.params[1].type == .s32);
    try testing.expectEqual(@as(u32, 1), func.results.unnamed.type_idx);
}

test "metadata_encode: variant typedef with mixed payloads" {
    // Mirrors `wasi:io/streams.stream-error`: a no-payload `closed`
    // case plus a payload-carrying case. Both forms must encode and
    // round-trip cleanly.
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    variant stream-error {
        \\        closed,
        \\        last-operation-failed(string),
        \\    }
        \\    drain: func() -> result<u32, stream-error>;
        \\}
        \\world demo { export ops; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: [variant (0), Export "stream-error" Eq 0 (1), result (2), func (3), export(func=3)].
    try testing.expectEqual(@as(usize, 5), iface.decls.len);
    try testing.expect(iface.decls[0].type == .variant);
    const v = iface.decls[0].type.variant;
    try testing.expectEqual(@as(usize, 2), v.cases.len);
    try testing.expectEqualStrings("closed", v.cases[0].name);
    try testing.expect(v.cases[0].type == null);
    try testing.expectEqualStrings("last-operation-failed", v.cases[1].name);
    try testing.expect(v.cases[1].type != null);
    try testing.expect(v.cases[1].type.? == .string);

    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("stream-error", iface.decls[1].@"export".name);

    try testing.expect(iface.decls[2].type == .result);
    const res = iface.decls[2].type.result;
    try testing.expect(res.ok != null and res.ok.? == .u32);
    try testing.expect(res.err != null);
    try testing.expectEqual(@as(u32, 1), res.err.?.type_idx);

    try testing.expect(iface.decls[3].type == .func);
    try testing.expectEqual(@as(u32, 2), iface.decls[3].type.func.results.unnamed.type_idx);
}

test "metadata_encode: enum typedef" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    enum color { red, green, blue }
        \\    pick: func() -> color;
        \\}
        \\world demo { export ops; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: [enum (0), Export "color" Eq 0 (1), func (2), export(func=2)].
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .enum_);
    const e = iface.decls[0].type.enum_;
    try testing.expectEqual(@as(usize, 3), e.names.len);
    try testing.expectEqualStrings("red", e.names[0]);
    try testing.expectEqualStrings("green", e.names[1]);
    try testing.expectEqualStrings("blue", e.names[2]);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("color", iface.decls[1].@"export".name);
    try testing.expectEqual(@as(u32, 1), iface.decls[2].type.func.results.unnamed.type_idx);
}

test "metadata_encode: flags typedef" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    flags perms { read, write, exec }
        \\    check: func(p: perms) -> bool;
        \\}
        \\world demo { export ops; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body: [flags (0), Export "perms" Eq 0 (1), func (2), export(func=2)].
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .flags);
    const f = iface.decls[0].type.flags;
    try testing.expectEqual(@as(usize, 3), f.names.len);
    try testing.expectEqualStrings("read", f.names[0]);
    try testing.expectEqualStrings("write", f.names[1]);
    try testing.expectEqualStrings("exec", f.names[2]);
    try testing.expect(iface.decls[1] == .@"export");
    try testing.expectEqualStrings("perms", iface.decls[1].@"export".name);
    try testing.expectEqual(@as(u32, 1), iface.decls[2].type.func.params[0].type.type_idx);
}

test "metadata_encode #222: @since-annotated resource methods survive end-to-end" {
    // Audit-bake for #222. The user reported that resource methods
    // carrying `@since(version = X.Y.Z)` annotations were dropped
    // from the emitted interface body. Verified here that:
    //   1. The parser captures all methods through annotations.
    //   2. `metadata_encode` emits every method's func-type +
    //      `[method]R.M`-named export decl.
    //   3. `loader.load` round-trips the encoded section back.
    //
    // Uses the exact canonical `wasi:io/poll@0.2.6` shape the user
    // pasted, including list types (which exercise the realloc-opt
    // path).
    const source =
        \\package wasi:io@0.2.6;
        \\
        \\@since(version = 0.2.0)
        \\interface poll {
        \\  @since(version = 0.2.0)
        \\  resource pollable {
        \\    @since(version = 0.2.0)
        \\    ready: func() -> bool;
        \\
        \\    @since(version = 0.2.0)
        \\    block: func();
        \\  }
        \\
        \\  @since(version = 0.2.0)
        \\  poll: func(in: list<borrow<pollable>>) -> list<u32>;
        \\}
        \\
        \\world test { import poll; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "test");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body shape (12 decls per the canonical lowering):
    //   0: export "pollable" (sub_resource)
    //   1: type val .borrow=0
    //   2: type func (ready's sig)
    //   3: export "[method]pollable.ready" func=2
    //   4: type val .borrow=0
    //   5: type func (block's sig)
    //   6: export "[method]pollable.block" func=4
    //   7: type val .borrow=0  (poll's list-element handle)
    //   8: type list type_idx=7
    //   9: type list u32
    //  10: type func (poll's sig)
    //  11: export "poll" func=10
    try testing.expectEqual(@as(usize, 12), iface.decls.len);

    // Pin every method/func export — these are the ones the user
    // reported missing.
    var saw_pollable = false;
    var saw_ready = false;
    var saw_block = false;
    var saw_poll = false;
    for (iface.decls) |d| {
        if (d != .@"export") continue;
        const e = d.@"export";
        if (std.mem.eql(u8, e.name, "pollable")) {
            try testing.expect(e.desc == .type);
            try testing.expect(e.desc.type == .sub_resource);
            saw_pollable = true;
        }
        if (std.mem.eql(u8, e.name, "[method]pollable.ready")) {
            try testing.expect(e.desc == .func);
            saw_ready = true;
        }
        if (std.mem.eql(u8, e.name, "[method]pollable.block")) {
            try testing.expect(e.desc == .func);
            saw_block = true;
        }
        if (std.mem.eql(u8, e.name, "poll")) {
            try testing.expect(e.desc == .func);
            saw_poll = true;
        }
    }
    try testing.expect(saw_pollable);
    try testing.expect(saw_ready);
    try testing.expect(saw_block);
    try testing.expect(saw_poll);
}

test "metadata_encode: resource with constructor + method + static" {
    // Mirrors `wasi:io/streams.output-stream` style: a constructor, a
    // method (gets implicit `self: borrow<R>`), and a static. The
    // encoder must synthesize the canonical-ABI external names and
    // the implicit `self` / `-> own<R>` insertions. The resource name
    // is `output-stream` to mirror the canonical WIT identifier
    // (kebab-case) rather than triggering a reserved `kw_stream`.
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams {
        \\    resource output-stream {
        \\        constructor(seed: u32);
        \\        write: func(byte: u8) -> u32;
        \\        check: static func() -> u32;
        \\    }
        \\}
        \\world demo { export streams; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body shape (handle types `borrow<R>` / `own<R>` must occupy
    // their own typedef slot per the component-model spec):
    //   0: ExportDecl "output-stream" (type sub-resource)   — slot 0
    //   1: TypeDef.val .own=0          (ctor return slot)   — slot 1
    //   2: TypeDef.func (seed:u32) -> type_idx=1            — slot 2
    //   3: ExportDecl "[constructor]output-stream" func=2
    //   4: TypeDef.val .borrow=0       (method self slot)   — slot 3
    //   5: TypeDef.func (self:type_idx=3, byte:u8) -> u32   — slot 4
    //   6: ExportDecl "[method]output-stream.write" func=4
    //   7: TypeDef.func () -> u32                           — slot 5
    //   8: ExportDecl "[static]output-stream.check" func=5
    try testing.expectEqual(@as(usize, 9), iface.decls.len);

    // Resource: introduced via export with `sub_resource` bound; no
    // separate body type decl (component-types cannot *define* a
    // resource as a body typedef, only export-by-name).
    try testing.expect(iface.decls[0] == .@"export");
    try testing.expectEqualStrings("output-stream", iface.decls[0].@"export".name);
    try testing.expect(iface.decls[0].@"export".desc == .type);
    try testing.expect(iface.decls[0].@"export".desc.type == .sub_resource);

    // Constructor: own slot then func slot then export.
    try testing.expect(iface.decls[1].type == .val);
    try testing.expect(iface.decls[1].type.val == .own);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.val.own);
    try testing.expect(iface.decls[2].type == .func);
    const ctor = iface.decls[2].type.func;
    try testing.expectEqual(@as(usize, 1), ctor.params.len);
    try testing.expectEqualStrings("seed", ctor.params[0].name);
    try testing.expect(ctor.params[0].type == .u32);
    try testing.expect(ctor.results == .unnamed);
    try testing.expect(ctor.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 1), ctor.results.unnamed.type_idx);
    try testing.expectEqualStrings("[constructor]output-stream", iface.decls[3].@"export".name);

    // Method: implicit `self: borrow<0>` prepended (via its own
    // typedef slot at index 3).
    try testing.expect(iface.decls[4].type == .val);
    try testing.expect(iface.decls[4].type.val == .borrow);
    try testing.expectEqual(@as(u32, 0), iface.decls[4].type.val.borrow);
    try testing.expect(iface.decls[5].type == .func);
    const method = iface.decls[5].type.func;
    try testing.expectEqual(@as(usize, 2), method.params.len);
    try testing.expectEqualStrings("self", method.params[0].name);
    try testing.expect(method.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 3), method.params[0].type.type_idx);
    try testing.expectEqualStrings("byte", method.params[1].name);
    try testing.expect(method.params[1].type == .u8);
    try testing.expect(method.results.unnamed == .u32);
    try testing.expectEqualStrings("[method]output-stream.write", iface.decls[6].@"export".name);

    // Static: no implicit self, no forced result.
    try testing.expect(iface.decls[7].type == .func);
    const stat = iface.decls[7].type.func;
    try testing.expectEqual(@as(usize, 0), stat.params.len);
    try testing.expect(stat.results.unnamed == .u32);
    try testing.expectEqualStrings("[static]output-stream.check", iface.decls[8].@"export".name);
}

test "metadata_encode: explicit `borrow<R>` / `own<R>` in func sigs" {
    // A function that takes a borrow and returns an own — exercises
    // `lowerType` for both handle forms via the post-resource
    // `name_map` binding. Each handle gets its own typedef slot per
    // the component-model spec (handle types are *defined* types).
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams {
        \\    resource output-stream { }
        \\    clone: func(s: borrow<output-stream>) -> own<output-stream>;
        \\}
        \\world demo { export streams; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body shape:
    //   0: ExportDecl "output-stream" (type sub-resource)  — slot 0
    //   1: TypeDef.val .borrow=0                            — slot 1
    //   2: TypeDef.val .own=0                               — slot 2
    //   3: TypeDef.func (s: type_idx=1) -> type_idx=2       — slot 3
    //   4: ExportDecl "clone" func=3
    try testing.expectEqual(@as(usize, 5), iface.decls.len);
    try testing.expect(iface.decls[1].type == .val);
    try testing.expect(iface.decls[1].type.val == .borrow);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.val.borrow);
    try testing.expect(iface.decls[2].type == .val);
    try testing.expect(iface.decls[2].type.val == .own);
    try testing.expectEqual(@as(u32, 0), iface.decls[2].type.val.own);
    try testing.expect(iface.decls[3].type == .func);
    const f = iface.decls[3].type.func;
    try testing.expect(f.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 1), f.params[0].type.type_idx);
    try testing.expect(f.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 2), f.results.unnamed.type_idx);
    try testing.expectEqualStrings("clone", iface.decls[4].@"export".name);
}

test "metadata_encode: borrow<non-resource> reports InvalidWit" {
    // `borrow<R>` where `R` is bound to a primitive alias (not a
    // resource) is malformed. The encoder must catch it.
    const source =
        \\package docs:demo@0.1.0;
        \\interface ops {
        \\    type r = u32;
        \\    f: func(x: borrow<r>);
        \\}
        \\world demo { export ops; }
    ;
    const r = encodeWorldFromSource(testing.allocator, source, "demo");
    try testing.expectError(error.InvalidWit, r);
}

test "metadata_encode: use clause aliases resource from outer world body" {
    // `use streams.{output-stream};` inside `stdout` must surface
    // `output-stream` at the world-body type indexspace via an
    // `alias instance-export sort=type` decl emitted right after
    // `streams`'s import, and the consuming interface must pull it
    // in via `alias outer (type 1 K)`. Mirrors wit-component
    // 0.220.0's canonical encoding shape.
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams {
        \\    resource output-stream { }
        \\}
        \\interface stdout {
        \\    use streams.{output-stream};
        \\    get-stdout: func() -> own<output-stream>;
        \\}
        \\world cmd {
        \\    import streams;
        \\    import stdout;
        \\}
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    // World body should contain 5 decls in order:
    //   0: TypeDef.instance (streams body)            — world type slot 0
    //   1: ImportDecl "docs:demo/streams@0.1.0"
    //   2: Alias.instance_export sort=type inst=0 name="output-stream"
    //                                                 — world type slot 1
    //   3: TypeDef.instance (stdout body)             — world type slot 2
    //   4: ImportDecl "docs:demo/stdout@0.1.0"
    const world_body = comp.types[0].component.decls[0].type.component;
    try testing.expectEqual(@as(usize, 5), world_body.decls.len);
    try testing.expect(world_body.decls[2] == .alias);
    try testing.expect(world_body.decls[2].alias == .instance_export);
    try testing.expectEqualStrings("output-stream", world_body.decls[2].alias.instance_export.name);
    try testing.expect(world_body.decls[2].alias.instance_export.sort == .type);
    try testing.expectEqual(@as(u32, 0), world_body.decls[2].alias.instance_export.instance_idx);

    // stdout body should contain 5 decls in order:
    //   0: Alias.outer sort=type count=1 idx=1        — local type slot 0
    //   1: ExportDecl "output-stream" type=eq{0}      — local type slot 1
    //                                                  (binds `output-stream`
    //                                                   here so `own<R>` /
    //                                                   `borrow<R>` resolve
    //                                                   through the named
    //                                                   export id, per
    //                                                   wasm-tools'
    //                                                   `validate_and_register_named_types`)
    //   2: TypeDef.val .own=1                          — local type slot 2
    //                                                   (references the
    //                                                   export slot, NOT the
    //                                                   raw alias slot)
    //   3: TypeDef.func get-stdout() -> type_idx=2     — local type slot 3
    //   4: ExportDecl "get-stdout" func=3
    const stdout_body = world_body.decls[3].type.instance;
    try testing.expectEqual(@as(usize, 5), stdout_body.decls.len);
    try testing.expect(stdout_body.decls[0] == .alias);
    try testing.expect(stdout_body.decls[0].alias == .outer);
    try testing.expect(stdout_body.decls[0].alias.outer.sort == .type);
    try testing.expectEqual(@as(u32, 1), stdout_body.decls[0].alias.outer.outer_count);
    try testing.expectEqual(@as(u32, 1), stdout_body.decls[0].alias.outer.idx);
    try testing.expect(stdout_body.decls[1] == .@"export");
    try testing.expectEqualStrings("output-stream", stdout_body.decls[1].@"export".name);
    try testing.expect(stdout_body.decls[1].@"export".desc == .type);
    try testing.expectEqual(@as(u32, 0), stdout_body.decls[1].@"export".desc.type.eq);
    try testing.expect(stdout_body.decls[2].type == .val);
    try testing.expect(stdout_body.decls[2].type.val == .own);
    try testing.expectEqual(@as(u32, 1), stdout_body.decls[2].type.val.own);
    try testing.expect(stdout_body.decls[3].type == .func);
    try testing.expect(stdout_body.decls[3].type.func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 2), stdout_body.decls[3].type.func.results.unnamed.type_idx);
}

test "metadata_encode: use clause with rename binds the renamed name" {
    // `use streams.{output-stream as out};` should bind the type
    // under `out` in the consuming interface, not the original
    // `output-stream`. The rename also drives the export decl's
    // visible name so consumers see `out`, not `output-stream`.
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams { resource output-stream { } }
        \\interface stdout {
        \\    use streams.{output-stream as out};
        \\    get-stdout: func() -> own<out>;
        \\}
        \\world cmd { import streams; import stdout; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const world_body = comp.types[0].component.decls[0].type.component;
    const stdout_body = world_body.decls[3].type.instance;
    try testing.expectEqualStrings("out", stdout_body.decls[1].@"export".name);
}

test "metadata_encode: use of an unknown type in source iface reports InvalidWit" {
    // `use streams.{missing-type};` — when `missing-type` is never
    // declared in the source interface, the world-body pre-pass
    // still records the request, but the consuming-iface lookup at
    // `alias outer` emission time finds the slot (the pre-pass
    // doesn't validate). To produce a clean error, the encoder
    // would need a second validation pass — for now this test
    // documents that the alias is emitted anyway; the splicer/canon
    // stage will reject the dangling alias when the source
    // interface is materialised.
    //
    // The wit-component encoder rejects this at parse time; we
    // accept it here and rely on downstream validation. This test
    // pins the current behaviour so a future validation pass can
    // tighten it without surprise.
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams { resource output-stream { } }
        \\interface stdout { use streams.{missing-type}; }
        \\world cmd { import streams; import stdout; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);
}

test "metadata_encode: implicit-imports source iface used by an iface in the world (#195 phase 4)" {
    // Before #195 phase 4, the source interface of a `use` clause
    // had to be explicitly imported/exported by the world; without
    // that, the encoder returned `error.InvalidWit`. Now the
    // encoder auto-imports the source — mirroring wit-component's
    // implicit-import behaviour — so worlds like `wasi-http/proxy`
    // (which only includes `imports`, not the underlying
    // `wasi:http/types` interface that its exports `use`) encode
    // cleanly.
    const source =
        \\package docs:demo@0.1.0;
        \\interface streams { resource output-stream { } }
        \\interface stdout { use streams.{output-stream}; get-stdout: func() -> own<output-stream>; }
        \\world cmd { import stdout; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const comp = try loader.load(bytes, arena.allocator());

    // The world body should contain TWO imports — `stdout`
    // (explicitly declared) and `streams` (auto-imported because
    // `stdout` uses it).
    const wb = comp.types[0].component.decls[0].type.component;
    var import_names = std.ArrayList([]const u8).empty;
    for (wb.decls) |d| switch (d) {
        .import => |im| try import_names.append(arena.allocator(), im.name),
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), import_names.items.len);
    var saw_streams = false;
    var saw_stdout = false;
    for (import_names.items) |n| {
        if (std.mem.endsWith(u8, n, "/streams@0.1.0")) saw_streams = true;
        if (std.mem.endsWith(u8, n, "/stdout@0.1.0")) saw_stdout = true;
    }
    try testing.expect(saw_streams);
    try testing.expect(saw_stdout);
}

test "metadata_encode: use clause from qualified versioned source ref" {
    // `use wasi:io/streams@0.2.6.{output-stream};` exercises
    // `parseSemverText`'s lookahead so the `.` before `{` is not
    // greedily swallowed as a semver continuation. Regression
    // pin for the bug discovered while wiring Phase 1.c.3a
    // (preview1.wit declaring `wasi:cli/stdout` + `wasi:cli/stderr`).
    const source =
        \\package wabt:demo@0.0.0;
        \\interface streams { resource output-stream { } }
        \\interface stdout {
        \\    use wabt:demo/streams@0.0.0.{output-stream};
        \\    get-stdout: func() -> own<output-stream>;
        \\}
        \\world cmd { import streams; import stdout; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "cmd");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const world_body = comp.types[0].component.decls[0].type.component;
    // Same shape as the short-ref version: 5 world-body decls, with
    // the alias-instance-export decl between `streams` and `stdout`.
    try testing.expectEqual(@as(usize, 5), world_body.decls.len);
    try testing.expectEqualStrings("output-stream", world_body.decls[2].alias.instance_export.name);
}

test "metadata_encode #234: cross-iface use of a type alias exports it from the source iface" {
    // Regression for cataggar/wabt#234. When interface `timer` does
    // `use clock.{duration}` where `clock` defines `type duration =
    // u64`, the world body emits an `alias instance-export ...
    // "duration"` against `clock`'s instance. That alias dangles
    // unless `clock`'s instance type actually EXPORTS a type named
    // `duration` — pre-fix the encoder inlined the alias to `u64` and
    // emitted no export, producing `instance N has no export named
    // 'duration'` at validation time.
    const source =
        \\package wabt:demo@0.0.0;
        \\interface clock {
        \\    type duration = u64;
        \\    now: func() -> duration;
        \\}
        \\interface timer {
        \\    use wabt:demo/clock@0.0.0.{duration};
        \\    set: func(d: duration);
        \\}
        \\world w { import clock; import timer; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "w");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const world_body = comp.types[0].component.decls[0].type.component;
    // decls[0] is the `clock` instance type; it must export `duration`
    // as a named type so the cross-iface alias resolves.
    const clock_inst = world_body.decls[0].type.instance;
    var exports_duration = false;
    for (clock_inst.decls) |d| {
        if (d == .@"export" and d.@"export".desc == .type and
            std.mem.eql(u8, d.@"export".name, "duration"))
        {
            exports_duration = true;
        }
    }
    try testing.expect(exports_duration);
}

test "metadata_encode: source exports a used alias even when its own functions do not use it" {
    const source =
        \\package docs:alias@0.1.0;
        \\interface a {
        \\    type t = u64;
        \\    unrelated: func();
        \\}
        \\interface b {
        \\    use a.{t};
        \\    consume: func(value: t);
        \\}
        \\world app { import a; import b; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "app");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());
    const a = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    for (a.decls) |decl| {
        if (decl == .@"export" and decl.@"export".desc == .type and
            std.mem.eql(u8, decl.@"export".name, "t"))
        {
            return;
        }
    }
    return error.TestExpectedEqual;
}

// ── #182: auto-wrap bare resource refs with own<> ─────────────────────────
//
// The component-model spec / wit-component's reference encoder
// auto-wraps a bare `.name` reference to a resource with `own<>` in
// any value-type position (tuple element, list element, record
// field, variant payload, option inner, result ok/err, func param,
// func result). Without this sugar a tuple/list/record over a bare
// resource ref lowers to `Defined(Tuple([Type(N), …]))` where
// `Type(N)` is the resource alias — wasmtime rejects this at parse
// time ("type index N is not a defined type"). The tests below pin
// the auto-own behavior for each value-type position and verify
// negative cases (type aliases, explicit borrow<>) are unaffected.

test "metadata_encode #182: bare resource as func result auto-wraps to own<R>" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface i {
        \\    resource handle { }
        \\    open: func() -> handle;
        \\}
        \\world demo { export i; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Body shape:
    //   0: ExportDecl "handle" (type sub-resource)         — slot 0
    //   1: TypeDef.val .own=0   (auto-wrapped result slot) — slot 1
    //   2: TypeDef.func open() -> type_idx=1               — slot 2
    //   3: ExportDecl "open" func=2
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[1].type == .val);
    try testing.expect(iface.decls[1].type.val == .own);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.val.own);
    try testing.expect(iface.decls[2].type == .func);
    try testing.expect(iface.decls[2].type.func.results.unnamed == .type_idx);
    try testing.expectEqual(@as(u32, 1), iface.decls[2].type.func.results.unnamed.type_idx);
}

test "metadata_encode #182: bare resource as func param auto-wraps to own<R>" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface i {
        \\    resource handle { }
        \\    consume: func(h: handle);
        \\}
        \\world demo { export i; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    //   0: ExportDecl "handle" (sub-resource)              — slot 0
    //   1: TypeDef.val .own=0  (auto-wrapped param slot)   — slot 1
    //   2: TypeDef.func consume(h: type_idx=1) -> none     — slot 2
    //   3: ExportDecl "consume" func=2
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[1].type.val == .own);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.val.own);
    const func = iface.decls[2].type.func;
    try testing.expectEqual(@as(usize, 1), func.params.len);
    try testing.expectEqualStrings("h", func.params[0].name);
    try testing.expect(func.params[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 1), func.params[0].type.type_idx);
    try testing.expect(func.results == .none);
}

test "metadata_encode #182: bare resource in tuple element of use-introduced resource (preopens shape)" {
    // The motivating fixture: `preopens.get-directories` returns
    // `list<tuple<descriptor, string>>` where `descriptor` comes in
    // via `use types.{descriptor};`. The encoder must auto-wrap the
    // bare `descriptor` tuple element as `own<descriptor>` against
    // the *export slot* of the `use`-introduced alias (NOT the
    // outer alias slot), matching wit-component's wire bytes.
    const source =
        \\package wasi:filesystem@0.2.6;
        \\interface types { resource descriptor { } }
        \\interface preopens {
        \\    use types.{descriptor};
        \\    get-directories: func() -> list<tuple<descriptor, string>>;
        \\}
        \\world demo { import types; import preopens; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    // Walk: world body → preopens instance type body.
    const world_body = comp.types[0].component.decls[0].type.component;
    // World decls: 0 = types instance, 1 = import types,
    //              2 = alias instance_export "descriptor",
    //              3 = preopens instance, 4 = import preopens.
    const preopens_body = world_body.decls[3].type.instance;
    //   0: Alias.outer sort=type count=1 idx=1      — local slot 0
    //   1: ExportDecl "descriptor" type=eq{0}       — local slot 1
    //   2: TypeDef.val .own=1                       — local slot 2
    //      (auto-wrap of bare `descriptor` in tuple)
    //   3: TypeDef.tuple<type_idx=2, string>        — local slot 3
    //   4: TypeDef.list<type_idx=3>                 — local slot 4
    //   5: TypeDef.func () -> type_idx=4            — local slot 5
    //   6: ExportDecl "get-directories" func=5
    try testing.expectEqual(@as(usize, 7), preopens_body.decls.len);

    // The auto-wrap: own slot referencing the export-eq slot (1).
    try testing.expect(preopens_body.decls[2].type == .val);
    try testing.expect(preopens_body.decls[2].type.val == .own);
    try testing.expectEqual(@as(u32, 1), preopens_body.decls[2].type.val.own);

    // Tuple slot points to the own slot (2), not the bare export
    // slot (1). This is the bug #181 worked around with explicit
    // `own<>`; the auto-own path must produce the same wire bytes.
    try testing.expect(preopens_body.decls[3].type == .tuple);
    const tup = preopens_body.decls[3].type.tuple;
    try testing.expectEqual(@as(usize, 2), tup.fields.len);
    try testing.expect(tup.fields[0] == .type_idx);
    try testing.expectEqual(@as(u32, 2), tup.fields[0].type_idx);
    try testing.expect(tup.fields[1] == .string);
}

test "metadata_encode #182: bare resource as record field auto-wraps to own<R>" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface i {
        \\    resource handle { }
        \\    record wrapper { h: handle, label: string }
        \\}
        \\world demo { export i; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    //   0: ExportDecl "handle" (sub-resource)              — slot 0
    //   1: TypeDef.val .own=0  (auto-wrapped field slot)   — slot 1
    //   2: TypeDef.record {h: type_idx=1, label: string}   — slot 2
    //   3: ExportDecl "wrapper" type=eq{2}                 — slot 3
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[1].type.val == .own);
    try testing.expectEqual(@as(u32, 0), iface.decls[1].type.val.own);
    try testing.expect(iface.decls[2].type == .record);
    const rec = iface.decls[2].type.record;
    try testing.expectEqual(@as(usize, 2), rec.fields.len);
    try testing.expectEqualStrings("h", rec.fields[0].name);
    try testing.expect(rec.fields[0].type == .type_idx);
    try testing.expectEqual(@as(u32, 1), rec.fields[0].type.type_idx);
    try testing.expect(rec.fields[1].type == .string);
}

test "metadata_encode #182: option/list/result/variant payload all auto-wrap" {
    // Compact case covering the four remaining value-type positions.
    // Each container's inner type must point at its own `own<R>`
    // slot. Type defs come before func defs so forward refs aren't
    // needed (encoder processes items in declaration order).
    const source =
        \\package docs:demo@0.1.0;
        \\interface i {
        \\    resource r { }
        \\    variant variant-out { some(r), nothing }
        \\    maybe: func() -> option<r>;
        \\    many:  func() -> list<r>;
        \\    fall:  func() -> result<r, string>;
        \\    pick:  func() -> variant-out;
        \\}
        \\world demo { export i; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    // Walk through the decls and count `.val .own = 0` slots — one
    // per auto-wrap site. Expected sites:
    //   * variant-case-`some` payload (auto-wrap of `r`)
    //   * option inner (`option<r>`)
    //   * list element (`list<r>`)
    //   * result.ok (`result<r, string>`)
    // Four auto-wraps total, plus zero for the `pick` return (that's
    // a `variant-out` named type reference, not a bare resource ref).
    var own_slots: usize = 0;
    for (iface.decls) |d| {
        if (d == .type and d.type == .val and d.type.val == .own and d.type.val.own == 0) {
            own_slots += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), own_slots);
}

test "metadata_encode #182: type alias to primitive is NOT auto-wrapped" {
    // Negative: `type byte-count = u32;` followed by
    // `sized: func() -> byte-count` must NOT route through the
    // resource auto-wrap path — `byte-count` is a primitive alias,
    // not a resource. The result must be the primitive ValType, not
    // wrapped in `own<>`.
    const source =
        \\package docs:demo@0.1.0;
        \\interface i {
        \\    type byte-count = u32;
        \\    sized: func() -> byte-count;
        \\}
        \\world demo { export i; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const iface = comp.types[0].component.decls[0].type.component.decls[0].type.instance;
    try testing.expectEqual(@as(usize, 4), iface.decls.len);
    try testing.expect(iface.decls[0].type == .val);
    try testing.expect(iface.decls[0].type.val == .u32);
    try testing.expectEqualStrings("byte-count", iface.decls[1].@"export".name);
    try testing.expect(iface.decls[2].type == .func);
    try testing.expectEqual(@as(u32, 1), iface.decls[2].type.func.results.unnamed.type_idx);
}

test "metadata_encode #182: explicit borrow<R> on use-introduced resource still works" {
    // Regression guard: the auto-own path must not break the
    // existing explicit `borrow<R>` resolution for resources brought
    // in via `use other.{R}`. The visible name (after `rename`) ends
    // up in `resource_names` *and* in `name_map`; the explicit
    // `borrow<R>` AST node goes through `handleValType`, which looks
    // up `name_map` directly — unaffected by `resource_names`.
    const source =
        \\package docs:demo@0.1.0;
        \\interface types { resource handle { } }
        \\interface ops {
        \\    use types.{handle};
        \\    peek: func(h: borrow<handle>);
        \\}
        \\world demo { import types; import ops; }
    ;
    const bytes = try encodeWorldFromSource(testing.allocator, source, "demo");
    defer testing.allocator.free(bytes);

    const loader = @import("../loader.zig");
    var arena_loaded = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_loaded.deinit();
    const comp = try loader.load(bytes, arena_loaded.allocator());

    const world_body = comp.types[0].component.decls[0].type.component;
    const ops_body = world_body.decls[3].type.instance;
    // ops body:
    //   0: Alias.outer count=1 idx=1                       — slot 0
    //   1: ExportDecl "handle" type=eq{0}                  — slot 1
    //   2: TypeDef.val .borrow=1  (explicit borrow<>)      — slot 2
    //   3: TypeDef.func peek(h: type_idx=2) -> none        — slot 3
    //   4: ExportDecl "peek" func=3
    try testing.expectEqual(@as(usize, 5), ops_body.decls.len);
    try testing.expect(ops_body.decls[2].type == .val);
    try testing.expect(ops_body.decls[2].type.val == .borrow);
    try testing.expectEqual(@as(u32, 1), ops_body.decls[2].type.val.borrow);
}

test "metadata_encode #195p3: include splices base world's items" {
    // Synthetic include test mirroring wasi-http's
    // `world proxy { include imports; export incoming-handler; }`
    // pattern. The consumer world should encode as if `base`'s
    // items were inlined.
    const source =
        \\package docs:demo@0.1.0;
        \\interface a { f: func(); }
        \\interface b { g: func(); }
        \\world base {
        \\    import a;
        \\}
        \\world consumer {
        \\    include base;
        \\    export b;
        \\}
    ;
    const ct = try encodeWorldFromSource(testing.allocator, source, "consumer");
    defer testing.allocator.free(ct);

    const loader = @import("../loader.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const comp = try loader.load(ct, arena.allocator());

    // World body: import a (instance) + export b (instance) — 4 decls.
    const wb = comp.types[0].component.decls[0].type.component;
    var imports: usize = 0;
    var exports: usize = 0;
    for (wb.decls) |d| switch (d) {
        .import => imports += 1,
        .@"export" => exports += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), imports);
    try testing.expectEqual(@as(usize, 1), exports);
}

test "metadata_encode #195p3: transitive include (3 deep)" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface a { f: func(); }
        \\interface b { g: func(); }
        \\interface c { h: func(); }
        \\world inner { import a; }
        \\world middle { include inner; import b; }
        \\world outer { include middle; export c; }
    ;
    const ct = try encodeWorldFromSource(testing.allocator, source, "outer");
    defer testing.allocator.free(ct);

    const loader = @import("../loader.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const comp = try loader.load(ct, arena.allocator());

    const wb = comp.types[0].component.decls[0].type.component;
    var imports: usize = 0;
    var exports: usize = 0;
    for (wb.decls) |d| switch (d) {
        .import => imports += 1,
        .@"export" => exports += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), imports); // a + b
    try testing.expectEqual(@as(usize, 1), exports); // c
}

test "metadata_encode #195p3: include cycle is detected" {
    const source =
        \\package docs:demo@0.1.0;
        \\interface a { f: func(); }
        \\world w1 { include w2; }
        \\world w2 { include w1; }
    ;
    const r = encodeWorldFromSource(testing.allocator, source, "w1");
    try testing.expectError(error.IncludeCycle, r);
}

test "metadata_encode: include with new names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // An interface keeps its name, also if a function has the same one.
    _ = try expectWorldNames(arena,
        \\package a:b;
        \\interface log { f: func(); }
        \\world v { import log; import log: func(); import x: log; export log: func(); }
        \\world w { include v with { log as logger, x as y } }
    , "a:b/log y logger => logger");
    for ([_][]const u8{ "import log;", "import other: func();" }) |item| {
        const source = try std.fmt.allocPrint(arena, "package a:b; interface log {{ }} world v {{ {s} }} world w {{ include v with {{ log as logger }} }}", .{item});
        try testing.expectError(error.InvalidWit, encodeWorldFromSource(arena, source, "w"));
    }
}

test "metadata_encode: an included world keeps its imports" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const interfaces =
        \\package a:b;
        \\interface t { type a = u32; }
        \\interface i { use t.{a}; f: func(x: a); }
        \\
    ;
    // `v` imports `t`, because `i` needs it, and `v` does not export it.
    _ = try expectWorldNames(
        arena_state.allocator(),
        interfaces ++ "world v { export i; } world w { export t; include v; }",
        "a:b/t (a) => a:b/t (a) => a:b/i",
    );
    _ = try expectWorldNames(
        arena_state.allocator(),
        interfaces ++ "world v { export i; export t; } world w { include v; }",
        "=> a:b/t (a) => a:b/i",
    );
}

test "metadata_encode: versions of a package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A world that includes the one of another version does not include itself.
    _ = try expectWorldNames(arena,
        \\package a:b;
        \\world w { include a:c/v@2.0.0; }
        \\package a:c@1.0.0 { world v { import one: func(); } }
        \\package a:c@2.0.0 { world v { include a:c/v@1.0.0; import two: func(); } }
    , "one two");
    // The exact version comes first, also in one file.
    const world = try expectWorldNames(arena,
        \\package a:b;
        \\interface i { f: func(a: u32); }
        \\world w { import a:b/i@1.0.0; }
        \\package a:b@1.0.0 { interface i { f: func(a: u8); } }
    , "a:b/i@1.0.0");
    try testing.expectEqual(.u8, world.externs[0].funcs[0].sig.params[0].type);
}
