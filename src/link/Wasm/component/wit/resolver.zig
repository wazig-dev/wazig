//! Multi-package WIT resolver.
//!
//! Mirrors the directory layout convention used by `wasm-tools`'s
//! `wit-parser::Resolve::push_dir` (and accepted by `wasm-tools
//! component embed --deps`):
//!
//! ```text
//!   <root>/*.wit                  ← the "main" package (concatenated)
//!   <root>/deps/<pkg-dir>/*.wit   ← one dependency package per subdir
//!   <root>/deps/<pkg>.wit         ← single-file dependency package
//! ```
//!
//! Parsing is one-AST-per-package (each `*.wit` directory is
//! combined into a single source for a single `parser.parse` call).
//! The resolver keeps the parsed docs around and lets
//! `metadata_encode.encodeWorldFromResolver` look up qualified
//! interface references across the package set.
//!
//! The wamr fixtures (`zig-calculator-cmd`, `mixed-zig-rust-calc`)
//! use this exact layout: `wit/world.wit` + `wit/deps/adder/world.wit`.
//! Before this resolver, `encodeWorld` only saw the main doc and
//! would fail with `error.UnknownInterface` whenever the world
//! imported an interface declared in a sibling package.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ast = @import("ast.zig");
const parser = @import("parser.zig");
const wasi_canon = @import("wasi_canon.zig");

pub const Resolver = struct {
    /// The "main" parsed doc — the package the world being embedded
    /// belongs to. Always present.
    main: ast.Document,
    /// Sibling packages found under `<root>/deps/`. May be empty.
    deps: []const ast.Document,

    pub fn init(main: ast.Document, deps: []const ast.Document) Resolver {
        return .{ .main = main, .deps = deps };
    }

    /// Look up the interface body for an interface reference.
    ///
    ///   * `ref.package == null`  → look in `self.main`.
    ///   * `ref.package != null`  → search `self.main` then `self.deps`
    ///     for a doc whose `package` declaration matches `ref.package`.
    pub fn findInterface(self: Resolver, ref: ast.InterfaceRef) ?ast.Interface {
        if (self.findInterfaceWithPkg(ref)) |hit| return hit.iface;
        return null;
    }

    /// Like `findInterface` but also returns the package the interface
    /// was found in. Needed by `metadata_encode` to compute qualified
    /// names for short in-package references — e.g. a `use foo.{T};`
    /// inside an interface located in `wasi:cli` must resolve `foo` as
    /// `wasi:cli/foo`, not as a ref into the world's main package.
    pub fn findInterfaceWithPkg(self: Resolver, ref: ast.InterfaceRef) ?Lookup {
        return self.findInterfaceWithPkgCtx(ref, null);
    }

    /// Variant of `findInterfaceWithPkg` that accepts a `ctx_pkg`
    /// fallback package id. When `ref.package == null` (a short ref
    /// like `use error.{error};`) the lookup tries `ctx_pkg` first
    /// — this is the package the *consuming* interface lives in.
    /// Falls back to `self.main` if `ctx_pkg` is null or doesn't
    /// contain the named interface. Same package matched (relaxed
    /// version compare) as `findInterfaceWithPkg`.
    pub fn findInterfaceWithPkgCtx(self: Resolver, ref: ast.InterfaceRef, ctx_pkg: ?ast.PackageId) ?Lookup {
        return self.find(Lookup, ref, ctx_pkg, lookupInDoc);
    }

    /// Looks up an interface or a world.
    fn find(
        self: Resolver,
        comptime T: type,
        ref: ast.InterfaceRef,
        ctx_pkg: ?ast.PackageId,
        comptime findInDoc: fn (ast.Document, []const u8) ?T,
    ) ?T {
        if (ref.package) |pkg| return self.findInPackage(T, pkg, ref.name, findInDoc);
        if (ctx_pkg) |pkg| if (self.findInPackage(T, pkg, ref.name, findInDoc)) |hit| return hit;
        if (findInDoc(self.main, ref.name)) |hit| return hit;
        return self.findInPackage(T, self.main.package orelse return null, ref.name, findInDoc);
    }

    fn findInPackage(
        self: Resolver,
        comptime T: type,
        pkg: ast.PackageId,
        name: []const u8,
        comptime findInDoc: fn (ast.Document, []const u8) ?T,
    ) ?T {
        for ([_]Match{ .exact, .relaxed }) |match| {
            if (documentMatches(self.main, pkg, match)) if (findInDoc(self.main, name)) |hit| return hit;
            for (self.deps) |dep| if (documentMatches(dep, pkg, match)) {
                if (findInDoc(dep, name)) |hit| return hit;
            };
        }
        return null;
    }

    pub const Lookup = struct {
        iface: ast.Interface,
        pkg: ast.PackageId,
        /// See `ast.Document.is_bundled`.
        is_bundled: bool = false,
    };

    /// Like `findInterfaceWithPkgCtx`, but only looks in the bundled packages. They always refer to
    /// each other with a version.
    pub fn findBundledInterface(self: Resolver, ref: ast.InterfaceRef, ctx_pkg: ast.PackageId) ?Lookup {
        const pkg = ref.package orelse ctx_pkg;
        const version = pkg.version orelse return null;
        for (self.deps) |dep| {
            if (!dep.is_bundled or !packageMatches(dep.package.?, pkg)) continue;
            if (!std.mem.eql(u8, dep.package.?.version.?, version)) continue;
            if (lookupInDoc(dep, ref.name)) |hit| return hit;
        }
        return null;
    }

    pub const UsedTypeProblem = enum {
        /// The interface does not have the type.
        missing,
        /// A bundled interface uses the type, and it is not the one that this interface needs.
        different,
        /// A bundled interface uses the type, and the package that has it has no version.
        no_version,
    };

    /// Whether `consumer` can use the type `name` of `source`. An interface that is not in the WIT of
    /// the user comes from a bundled package, but what it uses can be in the WIT of the user.
    pub fn checkUsedType(
        self: Resolver,
        consumer: Lookup,
        source: Lookup,
        name: []const u8,
    ) ?UsedTypeProblem {
        const scope: TypeScope = .{ .resolver = self, .iface = source };
        if (scope.find(name, max_type_depth) == null) return .missing;
        if (!consumer.is_bundled or source.is_bundled) return null;
        if (source.pkg.version == null) return .no_version;
        const original = self.findBundledInterface(.{ .name = source.iface.name }, source.pkg) orelse return null;
        const original_scope: TypeScope = .{ .resolver = self, .iface = original, .only_bundled = true };
        const type_name: ast.Type = .{ .name = name };
        const is_same = scope.sameType(type_name, original_scope, type_name, max_type_depth) catch false;
        return if (is_same) null else .different;
    }

    /// Whether a function with this accessor can have the result `t`, a type of `iface`. Returns true
    /// if nothing defines the type, because that is another mistake.
    pub fn canReturn(self: Resolver, iface: Lookup, accessor: ast.Accessor, t: ast.Type) bool {
        const scope: TypeScope = .{ .resolver = self, .iface = iface };
        _, const result = scope.followNames(t) orelse return true;
        return switch (accessor) {
            .get => result != .result or result.result.ok != null,
            .set => result == .result and result.result.ok == null,
        };
    }

    /// Whether a setter takes the type that its getter returns, or the value of a `result` that the getter
    /// returns. Like `canReturn`, returns true if there is another mistake.
    pub fn isSameProperty(self: Resolver, iface: Lookup, getter: ast.Type, setter: ast.Type) bool {
        const scope: TypeScope = .{ .resolver = self, .iface = iface };
        const result_scope, const result = scope.followNames(getter) orelse return true;
        if (result != .result) return scope.sameType(getter, scope, setter, max_type_depth) catch true;
        const value = result.result.ok orelse return true;
        return result_scope.sameType(value.*, scope, setter, max_type_depth) catch true;
    }

    /// Look up a world by reference. Same package-matching rules as
    /// `findInterfaceWithPkg`. Used by `metadata_encode` to expand
    /// `include` items.
    pub fn findWorld(self: Resolver, ref: ast.InterfaceRef) ?WorldLookup {
        return self.findWorldCtx(ref, null);
    }

    pub fn findWorldCtx(self: Resolver, ref: ast.InterfaceRef, ctx_pkg: ?ast.PackageId) ?WorldLookup {
        return self.find(WorldLookup, ref, ctx_pkg, findWorldInDoc);
    }

    pub const WorldLookup = struct {
        world: ast.World,
        pkg: ast.PackageId,
    };
};

fn findWorldInDoc(doc: ast.Document, name: []const u8) ?Resolver.WorldLookup {
    for (doc.items) |it| {
        if (it == .world and std.mem.eql(u8, it.world.name, name))
            return .{ .world = it.world, .pkg = doc.package orelse return null };
    }
    return null;
}

fn findInterfaceInDoc(doc: ast.Document, name: []const u8) ?ast.Interface {
    for (doc.items) |it| {
        if (it == .interface and std.mem.eql(u8, it.interface.name, name)) {
            return it.interface;
        }
    }
    return null;
}

fn lookupInDoc(doc: ast.Document, name: []const u8) ?Resolver.Lookup {
    const iface = findInterfaceInDoc(doc, name) orelse return null;
    return .{ .iface = iface, .pkg = doc.package orelse return null, .is_bundled = doc.is_bundled };
}

/// WIT types can't be recursive, but nothing has checked that yet.
const max_type_depth = 64;

/// The interface that the names in a type refer to.
const TypeScope = struct {
    resolver: Resolver,
    iface: Resolver.Lookup,
    only_bundled: bool = false,

    const Definition = struct {
        scope: TypeScope,
        def: ast.TypeDef,

        /// Whether both are the same place in the WIT. Bundled packages of several versions can share their text.
        fn isSame(a: Definition, b: Definition) bool {
            return a.def.name.ptr == b.def.name.ptr and a.scope.iface.pkg.eql(b.scope.iface.pkg) and
                a.scope.only_bundled == b.scope.only_bundled;
        }
    };

    /// Finds the definition that `name` stands for, which is not just another name.
    fn find(scope: TypeScope, name: []const u8, depth: usize) ?Definition {
        if (depth == 0) return null;
        for (scope.iface.iface.items) |item| switch (item) {
            .type => |def| {
                if (!std.mem.eql(u8, def.name, name)) continue;
                if (def.kind == .alias and def.kind.alias == .name) return scope.find(def.kind.alias.name, depth - 1);
                return .{ .scope = scope, .def = def };
            },
            .use => |use| for (use.names) |used| {
                if (!std.mem.eql(u8, used.rename orelse used.name, name)) continue;
                var source = scope;
                source.iface = (if (scope.only_bundled)
                    scope.resolver.findBundledInterface(use.from, scope.iface.pkg)
                else
                    scope.resolver.findInterfaceWithPkgCtx(use.from, scope.iface.pkg)) orelse return null;
                return source.find(used.name, depth - 1);
            },
            .func => {},
        };
        return null;
    }

    /// Returns the type that `t` stands for, and where its names are from. A type that only has a name, such as
    /// a record, stays as it is. Returns null if nothing defines the name.
    fn followNames(scope: TypeScope, t: ast.Type) ?struct { TypeScope, ast.Type } {
        const found = scope.find(typeName(t) orelse return .{ scope, t }, max_type_depth) orelse return null;
        return if (found.def.kind == .alias) found.scope.followNames(found.def.kind.alias) else .{ scope, t };
    }

    /// Nothing defines a name in one of the types, or they are too deep.
    const CompareError = error{UnknownType};

    fn sameType(a: TypeScope, a_type: ast.Type, b: TypeScope, b_type: ast.Type, depth: usize) CompareError!bool {
        if (depth == 0) return error.UnknownType;
        const a_def = if (typeName(a_type)) |name| a.find(name, depth) orelse return error.UnknownType else null;
        const b_def = if (typeName(b_type)) |name| b.find(name, depth) orelse return error.UnknownType else null;
        if (a_def != null and b_def != null and a_def.?.isSame(b_def.?)) return true;
        if (a_def) |def| if (def.def.kind == .alias)
            return def.scope.sameType(def.def.kind.alias, b, b_type, depth - 1);
        if (b_def) |def| if (def.def.kind == .alias)
            return a.sameType(a_type, def.scope, def.def.kind.alias, depth - 1);
        if (a_def != null and b_def != null) return sameDefinition(a_def.?, b_def.?, depth - 1);
        if (std.meta.activeTag(a_type) != std.meta.activeTag(b_type)) return false;
        return switch (a_type) {
            .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .f32, .f64, .char, .string, .error_context => true,
            .list => |element| try a.sameType(element.*, b, b_type.list.*, depth - 1),
            .fixed_list => |list| list.len == b_type.fixed_list.len and
                try a.sameType(list.element.*, b, b_type.fixed_list.element.*, depth - 1),
            .map => |map| try a.sameType(map.key.*, b, b_type.map.key.*, depth - 1) and
                try a.sameType(map.value.*, b, b_type.map.value.*, depth - 1),
            .option => |payload| try a.sameType(payload.*, b, b_type.option.*, depth - 1),
            .result => |result| try a.sameOptionalType(result.ok, b, b_type.result.ok, depth - 1) and
                try a.sameOptionalType(result.err, b, b_type.result.err, depth - 1),
            .tuple => |types| types.len == b_type.tuple.len and for (types, b_type.tuple) |a_item, b_item| {
                if (!try a.sameType(a_item, b, b_item, depth - 1)) break false;
            } else true,
            .future => |payload| try a.sameOptionalType(payload, b, b_type.future, depth - 1),
            .stream => |element| try a.sameOptionalType(element, b, b_type.stream, depth - 1),
            .borrow => |name| try a.sameType(.{ .name = name }, b, .{ .name = b_type.borrow }, depth - 1),
            .own, .name => unreachable, // Both types would have a definition.
        };
    }

    fn sameOptionalType(a: TypeScope, a_type: ?*const ast.Type, b: TypeScope, b_type: ?*const ast.Type, depth: usize) CompareError!bool {
        if (a_type == null or b_type == null) return a_type == null and b_type == null;
        return a.sameType(a_type.?.*, b, b_type.?.*, depth);
    }

    fn sameDefinition(a: Definition, b: Definition, depth: usize) CompareError!bool {
        if (std.meta.activeTag(a.def.kind) != std.meta.activeTag(b.def.kind)) return false;
        switch (a.def.kind) {
            .alias => unreachable, // `sameType` follows aliases.
            .record => |fields| {
                if (fields.len != b.def.kind.record.len) return false;
                for (fields, b.def.kind.record) |a_field, b_field| {
                    if (!std.mem.eql(u8, a_field.name, b_field.name)) return false;
                    if (!try a.scope.sameType(a_field.type, b.scope, b_field.type, depth)) return false;
                }
                return true;
            },
            .variant => |cases| {
                if (cases.len != b.def.kind.variant.len) return false;
                for (cases, b.def.kind.variant) |a_case, b_case| {
                    if (!std.mem.eql(u8, a_case.name, b_case.name)) return false;
                    const a_payload = if (a_case.type) |*payload| payload else null;
                    const b_payload = if (b_case.type) |*payload| payload else null;
                    if (!try a.scope.sameOptionalType(a_payload, b.scope, b_payload, depth)) return false;
                }
                return true;
            },
            .@"enum" => |names| return sameNames(names, b.def.kind.@"enum"),
            .flags => |names| return sameNames(names, b.def.kind.flags),
            // Who only uses the resource does not need its functions.
            .resource => return std.mem.eql(u8, a.def.name, b.def.name) and
                std.mem.eql(u8, a.scope.iface.iface.name, b.scope.iface.iface.name) and
                packageMatches(a.scope.iface.pkg, b.scope.iface.pkg),
        }
    }

    fn sameNames(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |a_name, b_name| if (!std.mem.eql(u8, a_name, b_name)) return false;
        return true;
    }

    /// The name of the type if it has one. The name of a resource stands for `own` of it.
    fn typeName(t: ast.Type) ?[]const u8 {
        return switch (t) {
            .name, .own => |name| name,
            else => null,
        };
    }
};

/// Two `PackageId`s match when their namespace + name match, and
/// either both versions match exactly or one of them is unspecified.
/// This is the relaxed comparison `wasm-tools` performs when resolving
/// a `<ns>:<pkg>/<iface>[@<ver>]` ref against the packages it knows
/// about — wamr's fixtures pin the version on the ref but a number
/// of upstream patterns leave it off in the dep package's own
/// `package <id>;` line.
fn packageMatches(have: ast.PackageId, want: ast.PackageId) bool {
    if (!std.mem.eql(u8, have.namespace, want.namespace)) return false;
    if (!std.mem.eql(u8, have.name, want.name)) return false;
    const have_v = have.version orelse return true;
    const want_v = want.version orelse return true;
    return std.mem.eql(u8, have_v, want_v);
}

/// The WIT of the user can have a package with several versions and without one, so `exact` is tried
/// before `relaxed`. A package of the user is preferred to a bundled one, also if it has no version.
const Match = enum { exact, relaxed };

fn documentMatches(doc: ast.Document, want: ast.PackageId, match: Match) bool {
    const have = doc.package orelse return false;
    if (!packageMatches(have, want)) return false;
    return switch (match) {
        .exact => !doc.is_bundled and (have.version == null) == (want.version == null),
        .relaxed => true,
    };
}

// ── source combiner ─────────────────────────────────────────────────────────

/// A `*.wit` source. `path` is only used in error messages.
pub const WitSource = struct {
    path: []const u8,
    text: []const u8,
};

/// What is around the path of a file in a combined source. Neither paths nor WIT can have a NUL.
const path_start = "\x00wit\x00";
const path_end = "\x00";

/// Combines the `.wit` files of a package to one source for `parser.parse`. Use it for a single file,
/// too, so that `locate` knows its path.
pub fn combineWitSources(gpa: Allocator, sources: []const WitSource) Allocator.Error![]u8 {
    var combined: std.ArrayList(u8) = .empty;
    errdefer combined.deinit(gpa);
    for (sources) |source| {
        for ([_][]const u8{ path_start, source.path, path_end, source.text }) |part| try combined.appendSlice(gpa, part);
    }
    return combined.toOwnedSlice(gpa);
}

/// The files of a source that `combineWitSources` returned. Another source is one file without a path.
pub fn splitWitSources(source: []const u8) WitSourceIterator {
    if (std.mem.cutPrefix(u8, source, path_start)) |rest| return .{ .rest = rest };
    return .{ .rest = source, .has_path = false };
}

pub const WitSourceIterator = struct {
    rest: ?[]const u8,
    has_path: bool = true,

    pub fn next(it: *WitSourceIterator) ?WitSource {
        const rest = it.rest orelse return null;
        if (!it.has_path) {
            it.rest = null;
            return .{ .path = "", .text = rest };
        }
        const path, const texts = std.mem.cut(u8, rest, path_end) orelse {
            // This is not from `combineWitSources`, but in the WIT, which can't have a NUL.
            it.rest = null;
            return .{ .path = "", .text = path_start };
        };
        const text, it.rest = std.mem.cut(u8, texts, path_start) orelse .{ texts, null };
        return .{ .path = path, .text = std.mem.cutPrefix(u8, text, "\u{feff}") orelse text };
    }
};

pub const Location = struct {
    path: []const u8,
    /// These start at 1. The column counts bytes.
    line: usize,
    column: usize,
};

/// Finds the position of `part`, which can be a name in the AST, in the combined source that it is
/// from. Returns null if it is from another source.
pub fn locate(source: []const u8, part: []const u8) ?Location {
    var files = splitWitSources(source);
    while (files.next()) |file| {
        const offset = @intFromPtr(part.ptr) -% @intFromPtr(file.text.ptr);
        if (file.path.len == 0 or offset > file.text.len) continue;
        const before = file.text[0..offset];
        const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |newline| newline + 1 else 0;
        return .{
            .path = file.path,
            .line = 1 + std.mem.countScalar(u8, before, '\n'),
            .column = 1 + offset - line_start,
        };
    }
    return null;
}

/// Finalize a `Resolver`, appending the embedded canonical WASI
/// packages (all versions, see `wasi_canon.version_sets`) as
/// **lowest-priority** deps. If `main`, a package nested in it or an
/// on-disk dep defines the same package, the embedded one adds the
/// interfaces and worlds that the others lack. Resolution precedence
/// becomes: `main` → nested packages → on-disk deps → embedded wasi-canon.
/// Among the embedded packages, those that are defined elsewhere too come
/// first, so that references without a version prefer their version.
pub fn finishWithEmbedded(
    arena: Allocator,
    main: ast.Document,
    on_disk: []const ast.Document,
) parser.ParseError!Resolver {
    var all: std.ArrayList(ast.Document) = .empty;
    // Packages nested in the main file take precedence over everything but `main`.
    try all.appendSlice(arena, main.nested);
    try all.appendSlice(arena, on_disk);

    const defined_len = all.items.len;
    const embedded = try embeddedWasiDocs(arena);
    for ([_]bool{ true, false }) |is_defined| {
        for (embedded) |edoc| {
            const epkg = edoc.package orelse continue;
            const provided = for (all.items[0..defined_len]) |d| {
                if (packageMatches(d.package orelse continue, epkg)) break true;
            } else false;
            if (provided == is_defined) try all.append(arena, edoc);
        }
    }

    return Resolver.init(main, try all.toOwnedSlice(arena));
}

/// Parse every embedded canonical WASI package (across all version
/// sets) into one `ast.Document` per package. Documents are emitted in
/// `wasi_canon.version_sets` order (newest version first) so that for an
/// UNVERSIONED `wasi:*` reference the first matching package — the
/// newest embedded version — wins. Documents are allocated into `arena`.
pub fn embeddedWasiDocs(arena: Allocator) parser.ParseError![]ast.Document {
    var docs: std.ArrayList(ast.Document) = .empty;
    for (wasi_canon.version_sets) |vs| {
        for (vs.packages) |pkg| {
            var sources = try arena.alloc(WitSource, pkg.files.len);
            for (pkg.files, 0..) |file, j| {
                sources[j] = .{ .path = file.path, .text = file.content };
            }
            var doc = try parser.parseFiles(arena, sources, null);
            doc.is_bundled = true;
            try docs.append(arena, doc);
        }
    }
    return docs.toOwnedSlice(arena);
}

// ── tests ───────────────────────────────────────────────────────────────────

test "resolver: same-package interface lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const src =
        \\package docs:adder@0.1.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
        \\world adder { export add; }
    ;
    const doc = try parser.parse(ar, src, null);
    const res = Resolver.init(doc, &.{});

    const ref: ast.InterfaceRef = .{ .package = null, .name = "add" };
    const iface = res.findInterface(ref);
    try std.testing.expect(iface != null);
    try std.testing.expectEqualStrings("add", iface.?.name);
}

test "resolver: cross-package interface lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const main_src =
        \\package docs:zigcalc@0.1.0;
        \\world app { import docs:adder/add@0.1.0; }
    ;
    const dep_src =
        \\package docs:adder@0.1.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
        \\world adder { export add; }
    ;
    const main_doc = try parser.parse(ar, main_src, null);
    const dep_doc = try parser.parse(ar, dep_src, null);
    var deps = try ar.alloc(ast.Document, 1);
    deps[0] = dep_doc;
    const res = Resolver.init(main_doc, deps);

    const ref: ast.InterfaceRef = .{
        .package = .{ .namespace = "docs", .name = "adder", .version = "0.1.0" },
        .name = "add",
    };
    const iface = res.findInterface(ref);
    try std.testing.expect(iface != null);
    try std.testing.expectEqualStrings("add", iface.?.name);
    try std.testing.expectEqual(@as(usize, 1), iface.?.items.len);
}

test "resolver: package version mismatch returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const dep_src =
        \\package docs:adder@0.2.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
    ;
    const dep_doc = try parser.parse(ar, dep_src, null);
    var deps = try ar.alloc(ast.Document, 1);
    deps[0] = dep_doc;
    const main_doc = try parser.parse(ar, "package docs:zigcalc@0.1.0;", null);
    const res = Resolver.init(main_doc, deps);

    const ref: ast.InterfaceRef = .{
        .package = .{ .namespace = "docs", .name = "adder", .version = "0.1.0" },
        .name = "add",
    };
    try std.testing.expect(res.findInterface(ref) == null);
}

test "resolver: package missing version on either side matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const dep_src =
        \\package docs:adder;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
    ;
    const dep_doc = try parser.parse(ar, dep_src, null);
    var deps = try ar.alloc(ast.Document, 1);
    deps[0] = dep_doc;
    const main_doc = try parser.parse(ar, "package docs:zigcalc;", null);
    const res = Resolver.init(main_doc, deps);

    const ref: ast.InterfaceRef = .{
        .package = .{ .namespace = "docs", .name = "adder", .version = "0.1.0" },
        .name = "add",
    };
    const iface = res.findInterface(ref);
    try std.testing.expect(iface != null);
}

test "resolver #195p2: multi-file primary package — decl in non-first file" {
    // Repro mirrors wasi-http/wit/: handler.wit (no pkg decl),
    // proxy.wit (carries the decl), types.wit (no pkg decl).
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const sources = [_]WitSource{
        .{ .path = "a-handler.wit", .text = "interface handler { handle: func(); }" },
        .{ .path = "b-proxy.wit", .text = "package wasi:http@0.2.6;\nworld w { import handler; }" },
        .{ .path = "c-types.wit", .text = "interface types { t: func(); }" },
        .{ .path = "d-other.wit", .text = "package other:name { interface i { } }" },
    };

    const main = try parser.parse(allocator, try combineWitSources(allocator, &sources), null);
    try std.testing.expectFmt("wasi:http@0.2.6", "{f}", .{main.package.?});
    try std.testing.expectFmt("other:name", "{f}", .{main.nested[0].package.?});
    // All files' items should be merged into one document.
    // Order: items from the decl-bearing file first (just `world w`),
    // then alphabetical others (`handler` then `types`).
    try std.testing.expectEqual(@as(usize, 3), main.items.len);
    try std.testing.expectEqualStrings("w", main.items[0].world.name);
    try std.testing.expectEqualStrings("handler", main.items[1].interface.name);
}

test "resolver #195p2: duplicate-but-matching package decls are deduped" {
    // wasi-http does NOT actually do this (only one file carries the
    // decl), but other multi-file packages might. Verify the resolver
    // accepts duplicated identical decls.
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const sources = [_]WitSource{
        .{ .path = "a.wit", .text = "package ex:p@1.0.0;\ninterface ia { f: func(); }" },
        .{ .path = "b.wit", .text = "package ex:p@1.0.0;\ninterface ib { f: func(); }" },
    };

    const main = try parser.parseFiles(allocator, &sources, null);
    try std.testing.expectFmt("ex:p@1.0.0", "{f}", .{main.package.?});
    try std.testing.expectEqual(@as(usize, 2), main.items.len);
}

test "resolver #195p2: canonical wasi-http proxy world resolves through the layout" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const http_sources = [_]WitSource{
        .{ .path = "handler.wit", .text = @embedFile("wasi-canon/0.2.6/http/handler.wit") },
        .{ .path = "proxy.wit", .text = @embedFile("wasi-canon/0.2.6/http/proxy.wit") },
        .{ .path = "types.wit", .text = @embedFile("wasi-canon/0.2.6/http/types.wit") },
    };
    const res = try finishWithEmbedded(allocator, try parser.parseFiles(allocator, &http_sources, null), &.{});

    // Main package is wasi:http@0.2.6.
    try std.testing.expect(res.main.package != null);
    try std.testing.expectEqualStrings("wasi", res.main.package.?.namespace);
    try std.testing.expectEqualStrings("http", res.main.package.?.name);
    try std.testing.expectEqualStrings("0.2.6", res.main.package.?.version.?);

    try std.testing.expect(res.deps.len >= 6);
    var saw_cli = false;
    var saw_clocks = false;
    var saw_filesystem = false;
    var saw_io = false;
    var saw_random = false;
    var saw_sockets = false;
    for (res.deps) |dep| {
        try std.testing.expect(dep.package != null);
        const n = dep.package.?.name;
        if (std.mem.eql(u8, n, "cli")) saw_cli = true;
        if (std.mem.eql(u8, n, "clocks")) saw_clocks = true;
        if (std.mem.eql(u8, n, "filesystem")) saw_filesystem = true;
        if (std.mem.eql(u8, n, "io")) saw_io = true;
        if (std.mem.eql(u8, n, "random")) saw_random = true;
        if (std.mem.eql(u8, n, "sockets")) saw_sockets = true;
    }
    try std.testing.expect(saw_cli);
    try std.testing.expect(saw_clocks);
    try std.testing.expect(saw_filesystem);
    try std.testing.expect(saw_io);
    try std.testing.expect(saw_random);
    try std.testing.expect(saw_sockets);
}

test "resolver #256: wasi:* refs resolve from embedded set (no on-disk deps)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app {
        \\  import wasi:io/streams@0.2.6;
        \\  import wasi:http/types@0.2.6;
        \\  import wasi:http/incoming-handler@0.2.6;
        \\}
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{});

    const v: []const u8 = "0.2.6";
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = v },
        .name = "streams",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "http", .version = v },
        .name = "types",
    }) != null);
    // incoming-handler lives in handler.wit, which carries NO package
    // decl — exercises the embedded multi-file combine.
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "http", .version = v },
        .name = "incoming-handler",
    }) != null);
    // A version-less ref still matches the pinned 0.2.6 embedded set
    // (relaxed packageMatches).
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "random", .version = null },
        .name = "random",
    }) != null);
}

test "resolver #261: multi-version embedded set + proposals resolve (no on-disk deps)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app {
        \\  import wasi:io/streams@0.2.12;
        \\  import wasi:io/streams@0.2.6;
        \\  import wasi:config/store@0.2.0-rc.1;
        \\  import wasi:keyvalue/store@0.2.0-draft;
        \\  import wasi:tls/types@0.2.0-draft;
        \\  import wasi:nn/tensor@0.2.0-rc-2024-10-28;
        \\}
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{});

    // Both P2 core versions resolve, selected exactly by version.
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = "0.2.12" },
        .name = "streams",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = "0.2.6" },
        .name = "streams",
    }) != null);

    // Off-by-default proposals resolve from their own version sets.
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "config", .version = "0.2.0-rc.1" },
        .name = "store",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "keyvalue", .version = "0.2.0-draft" },
        .name = "store",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "tls", .version = "0.2.0-draft" },
        .name = "types",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "nn", .version = "0.2.0-rc-2024-10-28" },
        .name = "tensor",
    }) != null);

    // An UNVERSIONED wasi:io reference prefers the newest embedded P2
    // version (0.2.12), per version_sets precedence order.
    const hit = res.findInterfaceWithPkg(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = null },
        .name = "streams",
    });
    try std.testing.expect(hit != null);
    try std.testing.expectEqualStrings("0.2.12", hit.?.pkg.version.?);
}

test "resolver #261: WASI 0.3.0 (P3) packages resolve from embedded set" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app {
        \\  import wasi:cli/run@0.3.0;
        \\  import wasi:filesystem/types@0.3.0;
        \\}
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{});

    // `wasi:filesystem/types@0.3.0` exercises an interface whose
    // functions use `stream<u8>` / `future<result<...>>`.
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "filesystem", .version = "0.3.0" },
        .name = "types",
    }) != null);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "cli", .version = "0.3.0" },
        .name = "run",
    }) != null);

    // Unversioned `wasi:cli` prefers the newest embedded version (0.3.0).
    const cli_hit = res.findInterfaceWithPkg(.{
        .package = .{ .namespace = "wasi", .name = "cli", .version = null },
        .name = "run",
    });
    try std.testing.expect(cli_hit != null);
    try std.testing.expectEqualStrings("0.3.0", cli_hit.?.pkg.version.?);

    // 0.3.0 has no `wasi:io`, so an unversioned `wasi:io` falls through
    // to the newest version that provides it (0.2.12).
    const io_hit = res.findInterfaceWithPkg(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = null },
        .name = "streams",
    });
    try std.testing.expect(io_hit != null);
    try std.testing.expectEqualStrings("0.2.12", io_hit.?.pkg.version.?);
}

test "resolver #256: explicit dep overrides embedded copy" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app { import wasi:io/streams@0.2.6; }
    , null);
    const custom_io = try parser.parse(allocator,
        \\package wasi:io@0.2.6;
        \\interface streams { sentinel-marker: func(); }
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{custom_io});

    const streams = res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = "0.2.6" },
        .name = "streams",
    });
    try std.testing.expect(streams != null);
    // The explicit dep copy (one item) wins over the embedded set.
    try std.testing.expectEqual(@as(usize, 1), streams.?.items.len);
}

test "resolver: nested package definitions resolve and override the embedded copy" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app { import wasi:io/streams@0.2.6; import example:other/thing@1.0.0; }
        \\package wasi:io@0.2.6 {
        \\  interface streams { sentinel-marker: func(); }
        \\}
        \\package example:other@1.0.0 {
        \\  interface thing { f: func(); }
        \\}
    , null);
    try std.testing.expectEqual(@as(usize, 1), main.items.len);
    try std.testing.expectEqual(@as(usize, 2), main.nested.len);

    const res = try finishWithEmbedded(allocator, main, &.{});
    const streams = res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = "0.2.6" },
        .name = "streams",
    });
    try std.testing.expect(streams != null);
    try std.testing.expectEqual(@as(usize, 1), streams.?.items.len);
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "example", .name = "other", .version = "1.0.0" },
        .name = "thing",
    }) != null);
}

test "resolver #256: unknown wasi:* subinterface resolves to null (no panic)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\world app { import wasi:io/streams@0.2.6; }
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{});

    // Package matches embedded wasi:io, but the sub-interface does not
    // exist → clean null, not a crash.
    try std.testing.expect(res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "io", .version = "0.2.6" },
        .name = "does-not-exist",
    }) == null);
}

test "resolver #216: bundled wasi-cli deps expose stdin" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator, "package example:app@0.1.0;", null);
    const res = try finishWithEmbedded(allocator, main, &.{});

    const stdin_iface = res.findInterface(.{
        .package = .{ .namespace = "wasi", .name = "cli", .version = "0.2.6" },
        .name = "stdin",
    });
    try std.testing.expect(stdin_iface != null);
}

test "resolver: a WASI package of the user is merged with the bundled one" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator,
        \\package example:app@0.1.0;
        \\package wasi:cli@0.2.6 {
        \\  interface run { sentinel-marker: func(); }
        \\}
    , null);
    const res = try finishWithEmbedded(allocator, main, &.{});
    const cli: ast.PackageId = .{ .namespace = "wasi", .name = "cli", .version = "0.2.6" };

    const run = res.findInterfaceWithPkg(.{ .package = cli, .name = "run" }).?;
    try std.testing.expect(!run.is_bundled);
    try std.testing.expectEqualStrings("sentinel-marker", run.iface.items[0].func.name);
    try std.testing.expect(res.findInterfaceWithPkg(.{ .package = cli, .name = "stdout" }).?.is_bundled);
    try std.testing.expect(res.findWorld(.{ .package = cli, .name = "imports" }) != null);

    // Without a version, the bundled package of the same version comes before newer ones.
    const any_version: ast.PackageId = .{ .namespace = "wasi", .name = "cli" };
    const stdout = res.findInterfaceWithPkg(.{ .package = any_version, .name = "stdout" }).?;
    try std.testing.expectEqualStrings("0.2.6", stdout.pkg.version.?);
}

test "resolver: a WIT file with the text that is between files" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const source = try combineWitSources(ar.allocator(), &.{.{ .path = "a.wit", .text = "package a:b;" ++ path_start }});
    try std.testing.expectError(error.UnexpectedChar, parser.parse(ar.allocator(), source, null));
}

test "resolver: a package with a version next to one without" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const main = try parser.parse(allocator, "package a:b; world w { }", null);
    var deps: [3]ast.Document = undefined;
    for (&deps, [_][]const u8{
        "package a:c; interface i { none: func(); } interface only-here { } world v { import i; }",
        "package a:c@1.0.0; interface i { one: func(); } world v { import i; }",
        "package a:c@2.0.0; interface i { two: func(); } world v { import i; }",
    }) |*dep, source| dep.* = try parser.parse(allocator, source, null);
    const res = try finishWithEmbedded(allocator, main, &deps);

    for ([_]?[]const u8{ null, "1.0.0", "2.0.0" }, [_][]const u8{ "none", "one", "two" }) |version, func| {
        const pkg: ast.PackageId = .{ .namespace = "a", .name = "c", .version = version };
        const world = res.findWorld(.{ .package = pkg, .name = "v" }).?;
        try std.testing.expectEqualDeep(pkg, world.pkg);
        // Also if the package is only known from where the name is.
        for ([_]?Resolver.Lookup{
            res.findInterfaceWithPkg(.{ .package = pkg, .name = "i" }),
            res.findInterfaceWithPkgCtx(world.world.items[0].import.interface_ref.ref, world.pkg),
        }) |hit| try std.testing.expectEqualStrings(func, hit.?.iface.items[0].func.name);
    }
    const second: ast.PackageId = .{ .namespace = "a", .name = "c", .version = "2.0.0" };
    // If only the package without a version has it, that one is used.
    try std.testing.expect(res.findInterface(.{ .package = second, .name = "only-here" }) != null);
}

test "resolver: types that a bundled interface can use" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const allocator = ar.allocator();

    const Case = struct { []const u8, []const u8, []const u8, ?Resolver.UsedTypeProblem };
    for ([_]Case{
        .{ "cli", "interface types { enum error-code { io, illegal-byte-sequence, pipe } }", "error-code", null },
        .{ "cli", "interface types { enum error-code { io, pipe, illegal-byte-sequence } }", "error-code", .different },
        .{ "cli", "interface types { enum error-code { io } }", "error-code", .different },
        .{ "cli", "interface types { flags error-code { io, illegal-byte-sequence, pipe } }", "error-code", .different },
        .{ "cli", "interface types { enum other { io } }", "error-code", .missing },
        .{ "cli", "interface types { type error-code = error-code; }", "error-code", .missing },
        .{ "clocks", "interface system-clock { record instant { seconds: s64, nanoseconds: u32 } }", "instant", null },
        .{ "clocks", "interface system-clock { type s = s64; record i { seconds: s, nanoseconds: u32 } type instant = i; }", "instant", null },
        .{ "clocks", "interface system-clock { record instant { seconds: u64, nanoseconds: u32 } }", "instant", .different },
        .{ "clocks", "interface system-clock { record instant { seconds: s64 } }", "instant", .different },
        // Functions of the resource only matter to those who call them.
        .{ "filesystem", "interface types { resource descriptor; }", "descriptor", null },
        .{ "filesystem", "interface types { type descriptor = u32; }", "descriptor", .different },
        // `new-timestamp` is a variant that has an `instant` of another package.
        .{ "filesystem", "interface types { use wasi:clocks/system-clock@0.3.0.{instant as i}; variant new-timestamp { no-change, now, timestamp(i) } }", "new-timestamp", null },
        .{ "filesystem", "interface types { variant new-timestamp { no-change, now, timestamp(u64) } }", "new-timestamp", .different },
        .{ "filesystem", "interface types { variant new-timestamp { no-change, now, timestamp } }", "new-timestamp", .different },
    }) |case| {
        const package, const source, const name, const expected = case;
        errdefer std.debug.print("{s}\n", .{source});
        const text = try std.fmt.allocPrint(allocator, "package example:app; package wasi:{s}@0.3.0 {{ {s} }}", .{ package, source });
        const main = try parser.parse(allocator, text, null);
        const res = try finishWithEmbedded(allocator, main, &.{});
        const own: Resolver.Lookup = .{ .iface = main.nested[0].items[0].interface, .pkg = main.nested[0].package.? };
        const bundled = res.findBundledInterface(.{ .name = own.iface.name }, own.pkg).?;
        try std.testing.expectEqual(expected, res.checkUsedType(bundled, own, name));
        // The user can use other types as they like.
        try std.testing.expectEqual(if (expected == .different) null else expected, res.checkUsedType(own, own, name));
    }
}
