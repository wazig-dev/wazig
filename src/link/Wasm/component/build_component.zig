//! Wrap a core wasm module (with embedded `component-type:<world>` metadata)
//! into a top-level WebAssembly component.
//!
//! Vendored from `wazig-dev/zabt`, formerly `cataggar/wabt` (`src/tools/component_new.zig`, Apache-2.0).

const std = @import("std");
const core_module = @import("Module.zig");
const core_types = @import("core_types.zig");
const ctypes = @import("types.zig");
const extern_name = @import("extern_name.zig");
const writer = @import("writer.zig");
const resource_intrinsics = @import("resource_intrinsics.zig");
const interface_types = @import("interface_types.zig");
const StringEncodings = @import("StringEncodings.zig");
const task_hooks = @import("task_hooks.zig");
const wit_mod = struct {
    pub const ast = @import("wit/ast.zig");
    pub const lexer = @import("wit/lexer.zig");
    pub const parser = @import("wit/parser.zig");
    pub const embed = @import("wit/embed.zig");
    pub const metadata_decode = @import("wit/metadata_decode.zig");
    pub const metadata_encode = @import("wit/metadata_encode.zig");
    pub const resolver = @import("wit/resolver.zig");
    pub const wasi_canon = @import("wit/wasi_canon.zig");
};
const adapter_mod = struct {
    pub const abi = @import("adapter/abi.zig");
    pub const adapter = @import("adapter/adapter.zig");
    pub const core_imports = @import("adapter/core_imports.zig");
    pub const decode = @import("adapter/decode.zig");
    pub const fixup = @import("adapter/fixup.zig");
    pub const gc = @import("adapter/gc.zig");
    pub const shim = @import("adapter/shim.zig");
    pub const stack_init = @import("adapter/stack_init.zig");
    pub const world_gc = @import("adapter/world_gc.zig");
};
const wabt = struct {
    pub const types = core_types;
    pub const component = struct {
        pub const types = ctypes;
        pub const writer = @import("writer.zig");
        pub const loader = @import("loader.zig");
        pub const resource_intrinsics = @import("resource_intrinsics.zig");
        pub const wit = wit_mod;
        pub const adapter = adapter_mod;
    };
};
pub const builtin_adapter = struct {
    pub const wasi_preview1_command_wasm: []const u8 = @embedFile("adapter/wasi_snapshot_preview1.command.wasm");
    pub const wasi_preview1_reactor_wasm: []const u8 = @embedFile("adapter/wasi_snapshot_preview1.reactor.wasm");
};

const metadata_decode = wit_mod.metadata_decode;
const core_imports = adapter_mod.core_imports;
const component_abi = adapter_mod.abi;
const core_wtypes = core_types;
const root_name = metadata_decode.root_name;
const ResourceIdentity = metadata_decode.ResourceIdentity;
const ResourceRegistry = metadata_decode.ResourceRegistry;

fn ResourceMap(comptime Value: type) type {
    return metadata_decode.ResourceIdentityMap(Value);
}

pub fn coreImportsModule(
    alloc: std.mem.Allocator,
    core_bytes: []const u8,
    module_name: []const u8,
) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const owned = core_imports.extract(arena.allocator(), core_bytes) catch return false;
    for (owned.interface.imports) |im| {
        if (std.mem.eql(u8, im.module_name, module_name)) return true;
    }
    return false;
}

/// A wired import's name plus the canonical-ABI core signature its
/// `canon.lower` is guaranteed to produce. `module` is the import
/// instance's qualified name (e.g. `wasi:http/types@0.2.6`); `field`
/// is the canonical method-encoded func name (e.g.
/// `[static]response-outparam.set`).
pub const ExpectedImportSig = struct {
    module: []const u8,
    field: []const u8,
    params: []const wabt.types.ValType,
    results: []const wabt.types.ValType,
    /// For synchronous calls of an async function: the type for asynchronous ones, for the message.
    async_sig: ?core_imports.FuncSig = null,
};

/// Validate that the guest core module's declared import signature for
/// each wired func matches the canonical-ABI lowering wabt provides for
/// it. A mismatch means the produced component cannot link on a
/// spec-compliant host (e.g. wasmtime rejects it at load with a core
/// type mismatch), so fail early with an actionable diagnostic instead
/// of emitting a component that only crashes at runtime. See #244: a
/// guest that flattens an `error-code`-bearing import without the
/// canonical `i64` widening trips exactly this check.
pub fn validateGuestImportSigs(
    alloc: std.mem.Allocator,
    opts: BuildComponentOptions,
    core_iface: core_imports.CoreInterface,
    expected: []const ExpectedImportSig,
) error{ OutOfMemory, CoreImportSignatureMismatch }!void {
    // A module can have the same import with different types.
    for (expected) |e| for (core_iface.imports) |import| {
        if (import.kind != .func or !std.mem.eql(u8, import.module_name, e.module) or
            !std.mem.eql(u8, import.field_name, e.field)) continue;
        const declared = import.sig orelse continue;
        if (valTypesEql(declared.params, e.params) and valTypesEql(declared.results, e.results)) continue;
        const is_builtin = std.mem.startsWith(u8, e.module, "[") or std.mem.endsWith(u8, e.field, "]");
        const is_preview1 = if (opts.adapter) |adapter| std.mem.eql(u8, e.module, adapter.name) else false;
        if (opts.diagnostic) |out| out.* = if (is_builtin or is_preview1) try std.fmt.allocPrint(
            alloc,
            "the program imports {s}'{s}' of '{s}' as {f}, but its type is {f}",
            .{ if (is_builtin) "the built-in function " else "", e.field, e.module, CoreSigText{ .sig = declared }, CoreSigText{ .sig = .{ .params = e.params, .results = e.results } } },
        ) else try std.fmt.allocPrint(
            alloc,
            "the program imports '{s}' of '{s}' as {f}, but the WIT world declares it as {f}{s}{f}",
            .{
                e.field,
                e.module,
                CoreSigText{ .sig = declared },
                CoreSigText{ .sig = .{ .params = e.params, .results = e.results } },
                if (e.async_sig != null) ", or for asynchronous calls as " else "",
                CoreSigText{ .sig = e.async_sig },
            },
        );
        return error.CoreImportSignatureMismatch;
    };
}

/// The parameters and the result of built-in functions: `i` is an `i32`, `l` an `i64`, and `p` a pointer or
/// a length. Those with names like `[waitable-set-new]` are in `$root` or in the module of an export. The types
/// of other built-in functions are checked where they are used.
const builtin_types: std.StaticStringMap([2][]const u8) = .initComptime(.{
    .{ "[stream]new", .{ "", "l" } },
    .{ "[stream]read", .{ "ipp", "p" } },
    .{ "[stream]write", .{ "ipp", "p" } },
    .{ "[stream]cancel-read", .{ "i", "i" } },
    .{ "[stream]cancel-write", .{ "i", "i" } },
    .{ "[stream]drop-readable", .{ "i", "" } },
    .{ "[stream]drop-writable", .{ "i", "" } },
    .{ "[future]new", .{ "", "l" } },
    .{ "[future]read", .{ "ip", "i" } },
    .{ "[future]write", .{ "ip", "i" } },
    .{ "[future]cancel-read", .{ "i", "i" } },
    .{ "[future]cancel-write", .{ "i", "i" } },
    .{ "[future]drop-readable", .{ "i", "" } },
    .{ "[future]drop-writable", .{ "i", "" } },
    .{ "[error-context]new", .{ "pp", "i" } },
    .{ "[error-context]debug-message", .{ "ip", "" } },
    .{ "[error-context]drop", .{ "i", "" } },
    .{ "[waitable-set]new", .{ "", "i" } },
    .{ "[waitable-set]wait", .{ "ip", "i" } },
    .{ "[waitable-set]poll", .{ "ip", "i" } },
    .{ "[waitable-set]drop", .{ "i", "" } },
    .{ "[waitable]join", .{ "ii", "" } },
    .{ "[backpressure]inc", .{ "", "" } },
    .{ "[backpressure]dec", .{ "", "" } },
    .{ "[task]cancel", .{ "", "" } },
    .{ "[subtask]cancel", .{ "i", "i" } },
    .{ "[subtask]drop", .{ "i", "" } },
    .{ "[yield]yield", .{ "", "i" } },
    .{ "[waitable-set-new]", .{ "", "i" } },
    .{ "[waitable-set-wait]", .{ "ip", "i" } },
    .{ "[waitable-set-poll]", .{ "ip", "i" } },
    .{ "[waitable-set-drop]", .{ "i", "" } },
    .{ "[waitable-join]", .{ "ii", "" } },
    .{ "[backpressure-inc]", .{ "", "" } },
    .{ "[backpressure-dec]", .{ "", "" } },
    .{ "[task-cancel]", .{ "", "" } },
    .{ "[subtask-cancel]", .{ "i", "i" } },
    .{ "[subtask-drop]", .{ "i", "" } },
});

/// Adds the types of the built-in functions that the module imports.
fn addBuiltinSigs(
    ar: std.mem.Allocator,
    expected: *std.ArrayList(ExpectedImportSig),
    core_iface: core_imports.CoreInterface,
    world: metadata_decode.DecodedWorld,
    is_memory64: bool,
) !void {
    const externs = try world.externsWithRoot(ar);
    for (core_iface.imports) |im| {
        if (im.kind != .func) continue;
        const sig = if (try taskReturnRef(ar, im.module_name, im.field_name)) |export_ref|
            try taskReturnSig(ar, externs, world.world_decls, export_ref, is_memory64) orelse continue
        else sig: {
            const key = if (std.mem.eql(u8, im.module_name, root_name) or std.mem.startsWith(u8, im.module_name, export_intrinsic_prefix))
                std.mem.cutPrefix(u8, im.field_name, async_lower_prefix) orelse im.field_name
            else key: {
                const family_end = std.mem.indexOfScalar(u8, im.module_name, ']') orelse continue;
                const name = std.mem.cutSuffix(u8, im.field_name, "-async") orelse im.field_name;
                break :key try std.mem.concat(ar, u8, &.{ im.module_name[0 .. family_end + 1], name });
            };
            const params, const results = builtin_types.get(key) orelse continue;
            break :sig component_abi.LoweredCoreSig{
                .params = try builtinValTypes(ar, params, is_memory64),
                .results = try builtinValTypes(ar, results, is_memory64),
            };
        };
        try expected.append(ar, .{
            .module = im.module_name,
            .field = im.field_name,
            .params = sig.params,
            .results = sig.results,
        });
    }
}

fn builtinValTypes(ar: std.mem.Allocator, text: []const u8, is_memory64: bool) error{OutOfMemory}![]const core_wtypes.ValType {
    const result = try ar.alloc(core_wtypes.ValType, text.len);
    for (result, text) |*val_type, c| val_type.* = switch (c) {
        'i' => .i32,
        'l' => .i64,
        'p' => if (is_memory64) .i64 else .i32,
        else => unreachable,
    };
    return result;
}

/// The type of `task.return` for an exported function. Null if the world does not have it.
fn taskReturnSig(
    ar: std.mem.Allocator,
    externs: []const metadata_decode.WorldExtern,
    world_decls: []const ctypes.Decl,
    export_ref: []const u8,
    is_memory64: bool,
) !?component_abi.LoweredCoreSig {
    const iface, const fn_name = splitExportRef(export_ref);
    for (externs) |ext| {
        if (!ext.is_export or !std.mem.eql(u8, ext.qualified_name, iface)) continue;
        for (ext.funcs) |func| if (std.mem.eql(u8, func.name, fn_name)) {
            const params: []const ctypes.NamedValType = switch (func.sig.results) {
                .none => &.{},
                .unnamed => |v| try ar.dupe(ctypes.NamedValType, &.{.{ .name = "", .type = v }}),
                .named => |named| named,
            };
            return try component_abi.lowerCoreSigForArch(ar, .{
                .func = .{ .params = params, .results = .none },
                .resolver = .{ .inst_decls = ext.inst_decls, .world_decls = world_decls },
            }, is_memory64);
        };
    }
    return null;
}

/// Fails if the module imports a function with two types. Linkers join imports only if they have the same type.
/// The component would be invalid.
fn checkDuplicateImports(
    alloc: std.mem.Allocator,
    opts: BuildComponentOptions,
    core_iface: core_imports.CoreInterface,
) error{ OutOfMemory, UnsupportedImport }!void {
    for (core_iface.imports, 0..) |im, i| {
        if (im.kind != .func) continue;
        for (core_iface.imports[0..i]) |other| {
            if (!std.mem.eql(u8, other.module_name, im.module_name) or !std.mem.eql(u8, other.field_name, im.field_name)) continue;
            if (opts.diagnostic) |out| out.* = try std.fmt.allocPrint(
                alloc,
                "the program imports '{s}' of '{s}' as {f} and as {f}, but it can only have one type",
                .{ im.field_name, im.module_name, CoreSigText{ .sig = other.sig }, CoreSigText{ .sig = im.sig } },
            );
            return error.UnsupportedImport;
        }
    }
}

/// Fails if the component lacks a function that the module imports. The component would be invalid.
fn checkArgs(
    alloc: std.mem.Allocator,
    opts: BuildComponentOptions,
    core_iface: core_imports.CoreInterface,
    core_instances: []const ctypes.CoreInstanceExpr,
    args: []const ctypes.CoreInstantiateArg,
) error{ OutOfMemory, UnsupportedImport }!void {
    try checkDuplicateImports(alloc, opts, core_iface);
    imports: for (core_iface.imports) |im| {
        if (im.kind != .func) continue;
        for (args) |arg| {
            if (!std.mem.eql(u8, arg.name, im.module_name)) continue;
            for (core_instances[arg.instance_idx].exports) |exp| {
                if (std.mem.eql(u8, exp.name, im.field_name)) continue :imports;
            }
        }
        if (opts.diagnostic) |out| out.* = try std.fmt.allocPrint(
            alloc,
            "the program imports '{s}' of '{s}', but this is neither in the WIT world nor a known built-in function",
            .{ im.field_name, im.module_name },
        );
        return error.UnsupportedImport;
    }
}

fn valTypesEql(a: []const wabt.types.ValType, b: []const wabt.types.ValType) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// A component `ValType` that is a no-memory inline scalar primitive —
/// one flat core slot, no hoisted typedef, no `(memory)`/`(realloc)`
/// lift opts. Excludes `string` / `error_context` (need memory or are
/// P3 async), every compound (`list`/`tuple`/`record`/… or a hoisted
/// `type_idx`), and resource handles (`own`/`borrow`).
fn isInlineScalarValType(vt: ctypes.ValType) bool {
    return switch (vt) {
        .bool, .s8, .u8, .s16, .u16, .s32, .u32, .s64, .u64, .f32, .f64, .char => true,
        else => false,
    };
}

/// Whether a top-level world func (`named_func`) signature is liftable
/// by `buildComponent`'s fast path: every param and result is an inline
/// scalar primitive and the param count stays within the canonical flat
/// limit (so nothing spills to memory). Non-simple sigs are rejected
/// (rather than emitted verbatim, which would dangle a `type_idx` into
/// the wrong type space — an invalid component).
fn topLevelFuncSigIsSimple(sig: ctypes.FuncType) bool {
    if (sig.params.len > wabt.component.adapter.abi.MAX_FLAT_PARAMS) return false;
    for (sig.params) |p| if (!isInlineScalarValType(p.type)) return false;
    switch (sig.results) {
        .none => {},
        .unnamed => |vt| if (!isInlineScalarValType(vt)) return false,
        .named => return false, // multi/named results: needs memory, out of scope
    }
    return true;
}

const CoreSigText = struct {
    sig: ?core_imports.FuncSig,

    pub fn format(text: CoreSigText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const sig = text.sig orelse return;
        try w.writeAll("(func");
        for (sig.params) |param| try w.print(" (param {t})", .{param});
        for (sig.results) |result| try w.print(" (result {t})", .{result});
        try w.writeByte(')');
    }
};

/// Result of inspecting the embed core for `_start`. `parse_error`
/// is preserved separately so `pickBuiltinAdapter` can fall back to
/// the command adapter for malformed cores (matching pre-#167
/// behavior), while a cleanly-parsing core that simply omits
/// `_start` selects the reactor adapter.
pub const StartExportProbe = enum { yes, no, parse_error };

pub fn probeStartExport(alloc: std.mem.Allocator, core_bytes: []const u8) StartExportProbe {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const owned = core_imports.extract(arena.allocator(), core_bytes) catch return .parse_error;
    const ex = owned.interface.findExport("_start") orelse return .no;
    return if (ex.kind == .func) .yes else .no;
}

/// Pick the bundled wasi-preview1 → preview2 adapter shape for an
/// auto-attach. Mirrors wit-component's heuristic: an embed that
/// exports `_start` is a command-shape program (the adapter's `$run`
/// calls back into `_start`); a cleanly-parsing embed without
/// `_start` is treated as reactor-shape, where the wrapping
/// component lifts the embed's own exports directly. A malformed
/// core falls back to the command adapter so the downstream splice
/// produces the same error message it did pre-#167. Tracked under
/// cataggar/wabt#167.
pub fn pickBuiltinAdapter(alloc: std.mem.Allocator, core_bytes: []const u8) []const u8 {
    return switch (probeStartExport(alloc, core_bytes)) {
        .yes, .parse_error => builtin_adapter.wasi_preview1_command_wasm,
        .no => builtin_adapter.wasi_preview1_reactor_wasm,
    };
}

/// Conservative predicate: does this imported func's sig fit the
/// #202-scope shape (all `own`/`borrow` slots resolve to a resource
/// bound LOCAL to the same import's instance-type body; no compound
/// types, no value-type refs requiring cross-iface alias plumbing)?
///
/// A component that imports any other func needs the shim path.
fn sigFitsImportBody(
    sig: ctypes.FuncType,
    ext_slots: []const metadata_decode.TypeSlot,
    local_resource_idx: *std.StringHashMapUnmanaged(u32),
) bool {
    const checkVT = struct {
        fn run(
            v: ctypes.ValType,
            slots: []const metadata_decode.TypeSlot,
            local: *std.StringHashMapUnmanaged(u32),
        ) bool {
            return switch (v) {
                .own, .borrow => |k| blk: {
                    const name = metadata_decode.resourceNameForSlot(slots, k) orelse
                        break :blk false;
                    break :blk local.contains(name);
                },
                // Compound types and outer-scope type_idx refs would
                // require `alias outer` plumbing inside the body.
                .type_idx => false,
                else => true,
            };
        }
    }.run;

    for (sig.params) |p| if (!checkVT(p.type, ext_slots, local_resource_idx)) return false;
    switch (sig.results) {
        .none => {},
        .unnamed => |v| if (!checkVT(v, ext_slots, local_resource_idx)) return false,
        .named => |named| for (named) |nv| {
            if (!checkVT(nv.type, ext_slots, local_resource_idx)) return false;
        },
    }
    return true;
}

/// Rewrite a `FuncType`'s value-type tree so `own`/`borrow` references
/// in its `.ext_slots` form land on the body-local type-index slot
/// where the named resource was bound via a `sub_resource` export
/// declarator. Used to construct the func-type declarators that live
/// inside an instance-type body for an imported interface — the
/// surrounding body's local type-index space is the only scope those
/// handle refs can validly target.
///
/// Callers must gate with `sigFitsImportBody` before invoking; this
/// helper returns `error.UnresolvedResource` for any slot that doesn't
/// reduce to a locally-bound resource.
fn rewriteSigForInstanceBody(
    ar: std.mem.Allocator,
    sig: ctypes.FuncType,
    ext_slots: []const metadata_decode.TypeSlot,
    local_resource_idx: *std.StringHashMapUnmanaged(u32),
    inst_decls: *std.ArrayList(ctypes.Decl),
    local_type_idx: *u32,
) !ctypes.FuncType {
    const rewriteVT = struct {
        fn run(
            v: ctypes.ValType,
            slots: []const metadata_decode.TypeSlot,
            local: *std.StringHashMapUnmanaged(u32),
            decls: *std.ArrayList(ctypes.Decl),
            next_type: *u32,
            arena: std.mem.Allocator,
        ) !ctypes.ValType {
            return switch (v) {
                .own, .borrow => |k| blk: {
                    const name = metadata_decode.resourceNameForSlot(slots, k) orelse
                        return error.UnresolvedResource;
                    const resource_idx = local.get(name) orelse return error.UnresolvedResource;
                    const handle: ctypes.ValType = switch (v) {
                        .own => .{ .own = resource_idx },
                        .borrow => .{ .borrow = resource_idx },
                        else => unreachable,
                    };
                    try decls.append(arena, .{ .type = .{ .val = handle } });
                    const idx = next_type.*;
                    next_type.* += 1;
                    break :blk .{ .type_idx = idx };
                },
                else => v,
            };
        }
    }.run;

    const params = try ar.alloc(ctypes.NamedValType, sig.params.len);
    for (sig.params, 0..) |p, i| {
        params[i] = .{
            .name = p.name,
            .type = try rewriteVT(
                p.type,
                ext_slots,
                local_resource_idx,
                inst_decls,
                local_type_idx,
                ar,
            ),
        };
    }
    const results: ctypes.FuncType.ResultList = switch (sig.results) {
        .none => .none,
        .unnamed => |v| .{ .unnamed = try rewriteVT(
            v,
            ext_slots,
            local_resource_idx,
            inst_decls,
            local_type_idx,
            ar,
        ) },
        .named => |named| n: {
            const dst = try ar.alloc(ctypes.NamedValType, named.len);
            for (named, 0..) |nv, i| {
                dst[i] = .{
                    .name = nv.name,
                    .type = try rewriteVT(
                        nv.type,
                        ext_slots,
                        local_resource_idx,
                        inst_decls,
                        local_type_idx,
                        ar,
                    ),
                };
            }
            break :n .{ .named = dst };
        },
    };
    return .{ .params = params, .results = results, .is_async = sig.is_async };
}

// ── Resource built-in intrinsic imports (cataggar/wabt#248) ─────────
//
// A guest core module can import the canonical resource built-ins
// directly, e.g.
//   (import "wasi:io/streams@0.2.6" "[resource-drop]output-stream"
//           (func (param i32)))
// These are NOT WIT-declared methods (they never appear in
// `ext.funcs`), so the normal method-wiring path leaves them dangling
// and the produced component is rejected at instantiation
// ("does not export an item named `[resource-drop]output-stream`").
// We recognise them and wire each to a
// `canon resource.{drop,new,rep} <resource-type>` placed in the same
// import bundle, exactly as wit-component / wasm-tools do.

const ResourceIntrinsic = struct {
    /// Import module name == the bundle key fed to the main core
    /// module's `(with …)` arg.
    module: []const u8,
    /// Full canonical field name (e.g. `[resource-drop]output-stream`)
    /// — used verbatim as the bundle's inline-export name so it
    /// satisfies the guest's core import.
    field: []const u8,
    /// Bare resource name (e.g. `output-stream`).
    resource: []const u8,
    kind: resource_intrinsics.Kind,
};

/// Scan the guest core module's imports for resource built-in
/// intrinsics. Returns `ar`-owned copies.
fn collectResourceIntrinsics(
    ar: std.mem.Allocator,
    core_iface: core_imports.CoreInterface,
) ![]const ResourceIntrinsic {
    var list = std.ArrayList(ResourceIntrinsic).empty;
    for (core_iface.imports) |im| {
        if (im.kind != .func) continue;
        const c = resource_intrinsics.classify(im.field_name) orelse continue;
        try list.append(ar, .{
            .module = try ar.dupe(u8, im.module_name),
            .field = try ar.dupe(u8, im.field_name),
            .resource = try ar.dupe(u8, c.resource),
            .kind = c.kind,
        });
    }
    return list.toOwnedSlice(ar);
}

/// The canonical-ABI core signature a resource built-in intrinsic
/// import must have (#251). All take the rep/handle `i32`; `new` and
/// `rep` also return an `i32`, `drop` returns nothing.
fn intrinsicExpectedSig(it: ResourceIntrinsic) ExpectedImportSig {
    const sig = it.kind.coreSignature();
    return .{
        .module = it.module,
        .field = it.field,
        .params = sig.params,
        .results = sig.results,
    };
}

/// Validate each resource intrinsic import's declared core signature
/// against its fixed canonical-ABI shape, reusing the #244 diagnostic.
/// A mismatch (e.g. `[resource-drop]<R>` declared with a result) means
/// the produced component can't link on a spec host, so fail early.
fn validateResourceIntrinsicSigs(
    alloc: std.mem.Allocator,
    ar: std.mem.Allocator,
    opts: BuildComponentOptions,
    core_iface: core_imports.CoreInterface,
    intrinsics: []const ResourceIntrinsic,
) !void {
    if (intrinsics.len == 0) return;
    var expected = std.ArrayList(ExpectedImportSig).empty;
    for (intrinsics) |it| try expected.append(ar, intrinsicExpectedSig(it));
    try validateGuestImportSigs(alloc, opts, core_iface, expected.items);
}

/// A resource intrinsic resolved against the world's imports: which
/// import instance provides the resource type (the `alias
/// instance_export sort=type` source the canon operand needs).
const ResolvedIntrinsic = struct {
    field: []const u8,
    resource: ResourceIdentity,
    kind: resource_intrinsics.Kind,
    /// Component-instance index of `resource.provider`. Null if the world itself has the resource.
    owner_inst_idx: ?u32,
};

/// What the core module imports from an interface.
const ImportShape = struct {
    /// The module that it imports from. For another version of the interface than the component imports, this is not
    /// the name of the interface.
    qualified_name: []const u8,
    resources: []const []const u8,
    funcs: []const metadata_decode.FuncRef,
    ext_slots: []const metadata_decode.TypeSlot,
    inst_decls: []const ctypes.Decl,
    attributes: []const ctypes.ExternNameAttribute,
    /// For another version, the index of the shape with the interface that the component imports. Then, `funcs` only
    /// has those that the core module imports.
    version_of: ?u32 = null,
    /// Whether the core module imports from several versions of the interface. Then, it can lack some of `funcs`.
    has_versions: bool = false,

    fn isRoot(shape: ImportShape) bool {
        return std.mem.eql(u8, shape.qualified_name, root_name);
    }

    /// Whether the core module imports all of `funcs`, or it does not matter if the component has more.
    fn hasAll(shape: ImportShape) bool {
        return !shape.has_versions or shape.version_of != null;
    }

    /// The instance that the component imports. `idx` is that of the shape.
    fn instanceIdx(shape: ImportShape, idx: usize) u32 {
        return shape.version_of orelse @intCast(idx);
    }

    fn isImported(shape: ImportShape, core_iface: core_imports.CoreInterface, name: []const u8) bool {
        return for (core_iface.imports) |import| {
            if (isImportOf(import, shape.qualified_name, name)) break true;
        } else false;
    }

    /// Adds shapes for the other versions of interfaces that the core module imports from. They come last, because
    /// the component has no imports for them.
    fn addVersions(
        ar: std.mem.Allocator,
        shapes: *std.ArrayList(ImportShape),
        core_iface: core_imports.CoreInterface,
        string_encodings: StringEncodings,
    ) error{OutOfMemory}!void {
        const interface_count = shapes.items.len;
        // The names of the functions that the core module imports from each module that is another version.
        var versions: std.StringArrayHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty;
        var is_version = false;
        var module: []const u8 = "";
        for (core_iface.imports) |import| {
            if (import.kind != .func) continue;
            if (!std.mem.eql(u8, import.module_name, module)) {
                module = import.module_name;
                is_version = for (shapes.items) |shape| {
                    if (std.mem.eql(u8, shape.qualified_name, module)) break false;
                } else true;
            }
            if (!is_version) continue;
            const names = try versions.getOrPutValue(ar, module, .empty);
            try names.value_ptr.put(ar, withoutAsyncLower(import.field_name), {});
        }
        for (versions.keys(), versions.values()) |name, imported| {
            const idx = for (shapes.items[0..interface_count], 0..) |shape, i| {
                if (extern_name.isCompatible(shape.qualified_name, name)) break i;
            } else continue;
            shapes.items[idx].has_versions = true;
            var version = shapes.items[idx];
            version.qualified_name = name;
            version.version_of = @intCast(idx);
            var funcs: std.ArrayList(metadata_decode.FuncRef) = .empty;
            for (version.funcs) |func| if (imported.contains(func.name)) {
                var copy = func;
                copy.string_encoding = string_encodings.get(false, name, func.name).value;
                try funcs.append(ar, copy);
            };
            version.funcs = funcs.items;
            try shapes.append(ar, version);
        }
    }
};

/// Group resource intrinsics by the import shape whose qualified name
/// equals the intrinsic's module (the bundle that feeds the main core
/// module under that name). Validates that the bundle namespace is an
/// imported interface and that the named resource is provided by some
/// imported interface; otherwise fails with an actionable error (#248
/// decision: hard error, never silently leave the import dangling).
fn resolveResourceIntrinsicsByShape(
    ar: std.mem.Allocator,
    intrinsics: []const ResourceIntrinsic,
    shapes: []const ImportShape,
    resources: *const ResourceRegistry,
    import_inst_idx_for: *const std.StringHashMapUnmanaged(u32),
) ![]const []const ResolvedIntrinsic {
    var by_shape = try ar.alloc(std.ArrayList(ResolvedIntrinsic), shapes.len);
    for (by_shape) |*l| l.* = .empty;
    for (intrinsics) |it| {
        var shape_idx: ?usize = null;
        for (shapes, 0..) |shape, i| {
            if (std.mem.eql(u8, shape.qualified_name, it.module)) {
                shape_idx = i;
                break;
            }
        }
        const si = shape_idx orelse {
            std.debug.print(
                "error: core import `{s}` of `{s}` is a resource intrinsic, " ++
                    "but `{s}` is not an imported interface in the world\n",
                .{ it.field, it.module, it.module },
            );
            return error.UnresolvedResourceIntrinsic;
        };
        const interface = shapes[shapes[si].instanceIdx(si)].qualified_name;
        const identity = resources.identityForVisible(interface, it.resource) orelse {
            std.debug.print(
                "error: core import `{s}` of `{s}` references resource `{s}`, " ++
                    "which that imported interface does not provide\n",
                .{ it.field, it.module, it.resource },
            );
            return error.UnresolvedResourceIntrinsic;
        };
        const owner_inst_idx = import_inst_idx_for.get(identity.provider) orelse if (std.mem.eql(u8, identity.provider, root_name)) null else {
            std.debug.print(
                "error: core import `{s}` of `{s}` references resource `{s}`, " ++
                    "whose providing interface `{s}` was not wired as an import instance\n",
                .{ it.field, it.module, it.resource, identity.provider },
            );
            return error.UnresolvedResourceIntrinsic;
        };
        try by_shape[si].append(ar, .{
            .field = it.field,
            .resource = identity,
            .kind = it.kind,
            .owner_inst_idx = owner_inst_idx,
        });
    }
    var out = try ar.alloc([]const ResolvedIntrinsic, shapes.len);
    for (by_shape, 0..) |*l, i| out[i] = try l.toOwnedSlice(ar);
    return out;
}

// ── Guest-implemented (exported) resources (cataggar/wabt#250) ──────
//
// A guest core module can *define* a resource exported by one of its
// interfaces. Then it:
//   * exports a destructor core func `<iface>#[dtor]<resource>` (only
//     when the WIT resource declares one), and
//   * imports the canonical built-ins it uses to manage its own
//     handles — `[resource-new]<R>` / `[resource-rep]<R>` /
//     `[resource-drop]<R>` — from the module `[export]<iface>`.
// The wrapping component must declare the exported resource type
// (with its destructor wired through the shim so the host can call
// back into the guest), export it from the interface instance, and
// satisfy those `[export]…` intrinsic imports with `canon
// resource.{new,rep,drop}` referencing the *exported* resource type.
// Matches `wit-component` / `wasm-tools` (see validation.rs
// `match_wit_resource_dtor`, encoding.rs `ShimKind::ResourceDtor`).

/// Module-name prefix a guest uses for intrinsics that operate on a
/// resource it exports (e.g. `[export]docs:demo/i@0.1.0`).
const export_intrinsic_prefix = "[export]";

/// A resource defined by an exported interface of the guest.
const ExportedResource = struct {
    /// Qualified name of the exporting interface (the export
    /// instance's name, e.g. `docs:demo/i@0.1.0`).
    ext_qualified: []const u8,
    /// Bare resource WIT name (e.g. `thing`).
    name: []const u8,
    /// Core-export name of the guest's destructor, or null when the
    /// resource declares no destructor.
    dtor_export: ?[]const u8,
};

pub const BuildComponentOptions = struct {
    /// Allocated with the allocator passed to `buildComponentWithOptions`.
    diagnostic: ?*[]const u8 = null,
    string_encodings: StringEncodings = .{},
    /// The encoded world, if it is not the one in the core module.
    world: ?[]const u8 = null,
    /// Versions of interfaces that the program has imports for, but the component does not, because it imports a newer
    /// one.
    replaced_versions: []const []const u8 = &.{},
    /// Implements WASI Preview 1 for the core module. `world` has to include what it needs.
    adapter: ?*adapter_mod.adapter.Adapter = null,
};

const ExportLiftKind = enum {
    sync,
    async_callback,
    async_stackful,
};

const SelectedExportLift = struct {
    kind: ExportLiftKind,
    core_name: []const u8,
    core_sig: core_imports.FuncSig,
    callback_name: ?[]const u8 = null,
    callback_sig: ?core_imports.FuncSig = null,
    post_return_name: ?[]const u8 = null,
};

fn failExport(
    alloc: std.mem.Allocator,
    opts: BuildComponentOptions,
    comptime fmt: []const u8,
    args: anytype,
) error{ OutOfMemory, InvalidWorldExport } {
    if (opts.diagnostic) |out| out.* = try std.fmt.allocPrint(alloc, fmt, args);
    return error.InvalidWorldExport;
}

fn coreFuncExport(
    core_iface: core_imports.CoreInterface,
    name: []const u8,
) ?core_imports.ExportEntry {
    const found = core_iface.findExport(name) orelse return null;
    if (found.kind != .func or found.sig == null) return null;
    return found;
}

fn taskReturnMatches(im: core_imports.ImportEntry, core_name: []const u8) bool {
    if (im.kind != .func) return false;
    if (std.mem.startsWith(u8, im.module_name, "[task-return]")) {
        return std.mem.eql(u8, im.module_name["[task-return]".len..], core_name);
    }
    if (!std.mem.startsWith(u8, im.module_name, "[export]") or
        !std.mem.startsWith(u8, im.field_name, "[task-return]"))
        return false;
    if (std.mem.eql(u8, im.module_name, "[export]$root")) {
        return std.mem.eql(u8, im.field_name["[task-return]".len..], core_name);
    }
    const hash = std.mem.lastIndexOfScalar(u8, core_name, '#') orelse return false;
    return std.mem.eql(u8, im.module_name["[export]".len..], core_name[0..hash]) and
        std.mem.eql(u8, im.field_name["[task-return]".len..], core_name[hash + 1 ..]);
}

fn taskReturnResults(
    arena: std.mem.Allocator,
    world_types: *interface_types.World,
    decoded: metadata_decode.DecodedWorld,
    export_ref: []const u8,
) !?ctypes.FuncType.ResultList {
    const iface_name, const fn_name = splitExportRef(export_ref);
    for (try decoded.externsWithRoot(arena), 0..) |ext, ext_idx| {
        if (!ext.is_export or !std.mem.eql(u8, ext.qualified_name, iface_name)) continue;
        for (ext.funcs) |fn_ref| {
            if (!std.mem.eql(u8, fn_ref.name, fn_name)) continue;
            return switch (fn_ref.sig.results) {
                .none => .none,
                .unnamed => |v| .{ .unnamed = try world_types.valType(ext_idx, v) },
                .named => |named| n: {
                    const dst = try arena.alloc(ctypes.NamedValType, named.len);
                    for (named, 0..) |nv, i| dst[i] = .{
                        .name = nv.name,
                        .type = try world_types.valType(ext_idx, nv.type),
                    };
                    break :n .{ .named = dst };
                },
            };
        }
    }
    return null;
}

/// The exported function that the import is the `task.return` of, as `<iface>#<fn>`, or as `<fn>` for a
/// function that the world itself exports. Null for other imports.
fn taskReturnRef(ar: std.mem.Allocator, module: []const u8, field: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.mem.cutPrefix(u8, module, "[task-return]")) |export_ref| return export_ref;
    const iface = std.mem.cutPrefix(u8, module, export_intrinsic_prefix) orelse return null;
    const fn_name = std.mem.cutPrefix(u8, field, "[task-return]") orelse return null;
    return if (std.mem.eql(u8, iface, root_name)) fn_name else try std.fmt.allocPrint(ar, "{s}#{s}", .{ iface, fn_name });
}

/// The interface and the function in `<iface>#<fn>`, or in `<fn>` for a function that the world
/// itself exports.
fn splitExportRef(export_ref: []const u8) struct { []const u8, []const u8 } {
    const hash = std.mem.lastIndexOfScalar(u8, export_ref, '#') orelse return .{ root_name, export_ref };
    return .{ export_ref[0..hash], export_ref[hash + 1 ..] };
}

fn sigEqualsCore(a: core_imports.FuncSig, b: component_abi.LoweredCoreSig) bool {
    return std.mem.eql(core_wtypes.ValType, a.params, b.params) and
        std.mem.eql(core_wtypes.ValType, a.results, b.results);
}

fn selectExportLift(
    arena: std.mem.Allocator,
    diagnostic_alloc: std.mem.Allocator,
    opts: BuildComponentOptions,
    core: *core_imports.Owned,
    core_name: []const u8,
    ftr: component_abi.FuncTypeRef,
    is_memory64: bool,
) !SelectedExportLift {
    const core_iface = core.interface;
    const async_name = try std.fmt.allocPrint(arena, "[async-lift]{s}", .{core_name});
    const stackful_name = try std.fmt.allocPrint(arena, "[async-lift-stackful]{s}", .{core_name});
    const callback_name = try std.fmt.allocPrint(arena, "[callback][async-lift]{s}", .{core_name});
    const post_return_name = try std.fmt.allocPrint(arena, "cabi_post_{s}", .{core_name});
    const async_post_return_name = try std.fmt.allocPrint(arena, "[async-lift]cabi_post_{s}", .{core_name});
    const stackful_post_return_name = try std.fmt.allocPrint(arena, "[async-lift-stackful]cabi_post_{s}", .{core_name});

    const plain = coreFuncExport(core_iface, core_name);
    const async_export = coreFuncExport(core_iface, async_name);
    const stackful = coreFuncExport(core_iface, stackful_name);
    const count: u2 = @as(u2, @intFromBool(plain != null)) +
        @as(u2, @intFromBool(async_export != null)) +
        @as(u2, @intFromBool(stackful != null));
    if (count == 0) {
        return failExport(
            diagnostic_alloc,
            opts,
            "the WIT world exports '{s}', but the core module exports none of '{s}', '{s}', or '{s}'",
            .{ core_name, core_name, async_name, stackful_name },
        );
    }
    if (count != 1) {
        return failExport(
            diagnostic_alloc,
            opts,
            "the WIT function '{s}' has more than one core export form; export exactly one of '{s}', '{s}', or '{s}'",
            .{ core_name, core_name, async_name, stackful_name },
        );
    }

    const kind: ExportLiftKind = if (plain != null)
        .sync
    else if (async_export != null)
        .async_callback
    else
        .async_stackful;
    const selected_name = switch (kind) {
        .sync => core_name,
        .async_callback => async_name,
        .async_stackful => stackful_name,
    };
    const selected = switch (kind) {
        .sync => plain.?,
        .async_callback => async_export.?,
        .async_stackful => stackful.?,
    };

    if (kind != .sync and !ftr.func.is_async) {
        return failExport(
            diagnostic_alloc,
            opts,
            "core export '{s}' uses an async lift name, but WIT function '{s}' is not async",
            .{ selected_name, core_name },
        );
    }

    if (kind == .sync and ftr.func.is_async) {
        for (core_iface.imports, 0..) |im, i| {
            if (!taskReturnMatches(im, core_name) or !try core.usesImport(i)) continue;
            return failExport(
                diagnostic_alloc,
                opts,
                "the async WIT function '{s}' is exported under its synchronous core name but calls task.return; export it as '{s}'",
                .{ core_name, stackful_name },
            );
        }
    }

    const expected = try component_abi.exportCoreSigForArch(
        arena,
        ftr,
        is_memory64,
        switch (kind) {
            .sync => .sync,
            .async_callback => .async_callback,
            .async_stackful => .async_stackful,
        },
    );
    if (!sigEqualsCore(selected.sig.?, expected)) {
        return failExport(
            diagnostic_alloc,
            opts,
            "core export '{s}' has the wrong signature: expected {any} -> {any}, found {any} -> {any}",
            .{
                selected_name,
                expected.params,
                expected.results,
                selected.sig.?.params,
                selected.sig.?.results,
            },
        );
    }

    const plain_post_return = coreFuncExport(core_iface, post_return_name);
    const async_post_return = coreFuncExport(core_iface, async_post_return_name);
    const stackful_post_return = coreFuncExport(core_iface, stackful_post_return_name);
    const post_return_count: u2 = @as(u2, @intFromBool(plain_post_return != null)) +
        @as(u2, @intFromBool(async_post_return != null)) +
        @as(u2, @intFromBool(stackful_post_return != null));
    if (post_return_count > 1) {
        return failExport(
            diagnostic_alloc,
            opts,
            "the WIT function '{s}' has more than one post-return core export",
            .{core_name},
        );
    }
    const selected_post_return_name: ?[]const u8 = if (plain_post_return != null)
        post_return_name
    else if (async_post_return != null)
        async_post_return_name
    else if (stackful_post_return != null)
        stackful_post_return_name
    else
        null;
    const selected_post_return = plain_post_return orelse async_post_return orelse stackful_post_return;
    if (selected_post_return) |post_return| {
        if (kind != .sync) {
            return failExport(
                diagnostic_alloc,
                opts,
                "post-return core export '{s}' cannot be used with async core export '{s}'",
                .{ selected_post_return_name.?, selected_name },
            );
        }
        const expected_post_return = try component_abi.postReturnCoreSigForArch(arena, ftr, is_memory64);
        if (!sigEqualsCore(post_return.sig.?, expected_post_return)) {
            return failExport(
                diagnostic_alloc,
                opts,
                "post-return core export '{s}' has the wrong signature: expected {any} -> {any}, found {any} -> {any}",
                .{
                    selected_post_return_name.?,
                    expected_post_return.params,
                    expected_post_return.results,
                    post_return.sig.?.params,
                    post_return.sig.?.results,
                },
            );
        }
    }

    if (kind == .async_callback) {
        const callback = coreFuncExport(core_iface, callback_name) orelse
            return failExport(
                diagnostic_alloc,
                opts,
                "async core export '{s}' requires callback export '{s}'",
                .{ async_name, callback_name },
            );
        const callback_params = [_]core_wtypes.ValType{ .i32, .i32, .i32 };
        const callback_results = [_]core_wtypes.ValType{.i32};
        if (!std.mem.eql(core_wtypes.ValType, callback.sig.?.params, &callback_params) or
            !std.mem.eql(core_wtypes.ValType, callback.sig.?.results, &callback_results))
        {
            return failExport(
                diagnostic_alloc,
                opts,
                "callback export '{s}' has the wrong signature: expected {any} -> {any}, found {any} -> {any}",
                .{
                    callback_name,
                    callback_params,
                    callback_results,
                    callback.sig.?.params,
                    callback.sig.?.results,
                },
            );
        }
        return .{
            .kind = kind,
            .core_name = selected_name,
            .core_sig = selected.sig.?,
            .callback_name = callback_name,
            .callback_sig = callback.sig.?,
            .post_return_name = selected_post_return_name,
        };
    }

    return .{
        .kind = kind,
        .core_name = selected_name,
        .core_sig = selected.sig.?,
        .post_return_name = selected_post_return_name,
    };
}

fn buildFastLiftOpts(
    arena: std.mem.Allocator,
    kind: ExportLiftKind,
    callback_core_idx: ?u32,
    post_return_core_idx: ?u32,
) ![]const ctypes.CanonOpt {
    const count: usize = switch (kind) {
        .sync => @intFromBool(post_return_core_idx != null),
        .async_callback => 2,
        .async_stackful => 1,
    };
    if (count == 0) return &.{};
    const opts = try arena.alloc(ctypes.CanonOpt, count);
    switch (kind) {
        .sync => opts[0] = .{ .post_return = post_return_core_idx.? },
        .async_callback => {
            opts[0] = .async_;
            opts[1] = .{ .callback = callback_core_idx.? };
        },
        .async_stackful => opts[0] = .async_,
    }
    return opts;
}

/// True iff the core module exports a *func* named `name`. Scans the
/// export section only; a parse failure is reported (callers gate on
/// it for dtor detection where a missing export simply means "no
/// destructor").
fn coreExportsFunc(core_bytes: []const u8, name: []const u8) !bool {
    if (core_bytes.len < 8) return error.InvalidCoreModule;
    if (!std.mem.eql(u8, core_bytes[0..4], "\x00asm")) return error.InvalidCoreModule;

    var i: usize = 8;
    while (i < core_bytes.len) {
        const id = core_bytes[i];
        i += 1;
        const sz = try readU32Leb(core_bytes, i);
        i += sz.bytes_read;
        if (i + sz.value > core_bytes.len) return error.InvalidCoreModule;
        const body = core_bytes[i .. i + sz.value];
        i += sz.value;
        if (id != 7) continue; // export section

        var p: usize = 0;
        const n = try readU32Leb(body, p);
        p += n.bytes_read;
        var k: u32 = 0;
        while (k < n.value) : (k += 1) {
            const nl = try readU32Leb(body, p);
            p += nl.bytes_read;
            if (p + nl.value > body.len) return error.InvalidCoreModule;
            const ename = body[p .. p + nl.value];
            p += nl.value;
            if (p >= body.len) return error.InvalidCoreModule;
            const kind = body[p];
            p += 1;
            const idx = try readU32Leb(body, p);
            p += idx.bytes_read;
            if (kind == 0 and std.mem.eql(u8, ename, name)) return true;
        }
        break;
    }
    return false;
}

/// Collect every resource defined by an exported interface, detecting
/// each one's guest-exported destructor (if any). `ar`-owned copies.
fn collectExportedResources(
    ar: std.mem.Allocator,
    decoded: metadata_decode.DecodedWorld,
    stripped_core: []const u8,
) ![]const ExportedResource {
    var list = std.ArrayList(ExportedResource).empty;
    for (decoded.externs) |ext| {
        if (!ext.is_export) continue;
        for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| {
                const dtor_name = try std.fmt.allocPrint(
                    ar,
                    "{s}#[dtor]{s}",
                    .{ ext.qualified_name, name },
                );
                const has_dtor = coreExportsFunc(stripped_core, dtor_name) catch false;
                try list.append(ar, .{
                    .ext_qualified = ext.qualified_name,
                    .name = try ar.dupe(u8, name),
                    .dtor_export = if (has_dtor) dtor_name else null,
                });
            },
            else => {},
        };
    }
    return list.toOwnedSlice(ar);
}

/// One resource built-in intrinsic that operates on a guest-exported
/// resource (`[export]<iface>` module). Grouped by `module` so each
/// distinct `(with "[export]<iface>" …)` arg gets one bundle.
const ExportSideIntrinsic = struct {
    /// Full `[export]<iface>` module name — the `(with …)` arg key.
    module: []const u8,
    /// Canonical field name (e.g. `[resource-new]thing`).
    field: []const u8,
    /// Provider-qualified identity of the guest-defined resource.
    resource: ResourceIdentity,
    kind: resource_intrinsics.Kind,
};

/// Partition collected intrinsics into import-side (resolved against
/// imported interfaces by the existing `resolveResourceIntrinsicsByShape`)
/// and export-side (`[export]<iface>` module, operating on a
/// guest-exported resource). Export-side intrinsics must name a
/// resource that some exported interface defines; otherwise it is a
/// hard error (never leave the guest import dangling).
fn partitionResourceIntrinsics(
    ar: std.mem.Allocator,
    intrinsics: []const ResourceIntrinsic,
    exported: []const ExportedResource,
) !struct {
    import_side: []const ResourceIntrinsic,
    export_side: []const ExportSideIntrinsic,
} {
    var imp = std.ArrayList(ResourceIntrinsic).empty;
    var exp = std.ArrayList(ExportSideIntrinsic).empty;
    for (intrinsics) |it| {
        if (std.mem.startsWith(u8, it.module, export_intrinsic_prefix)) {
            const provider = it.module[export_intrinsic_prefix.len..];
            var found = false;
            for (exported) |er| {
                if (std.mem.eql(u8, er.ext_qualified, provider) and
                    std.mem.eql(u8, er.name, it.resource))
                {
                    found = true;
                    break;
                }
            }
            if (!found) {
                std.debug.print(
                    "error: core import `{s}` of `{s}` is an exported-resource " ++
                        "intrinsic, but no exported interface defines resource `{s}`\n",
                    .{ it.field, it.module, it.resource },
                );
                return error.UnresolvedResourceIntrinsic;
            }
            try exp.append(ar, .{
                .module = it.module,
                .field = it.field,
                .resource = .{ .provider = provider, .name = it.resource },
                .kind = it.kind,
            });
        } else {
            try imp.append(ar, it);
        }
    }
    return .{
        .import_side = try imp.toOwnedSlice(ar),
        .export_side = try exp.toOwnedSlice(ar),
    };
}

/// Group export-side intrinsics by their `[export]<iface>` module so
/// each distinct module yields one inline-exports bundle + one main
/// `(with …)` arg. Preserves first-seen module order.
fn groupExportSideByModule(
    ar: std.mem.Allocator,
    export_side: []const ExportSideIntrinsic,
) ![]const []const ExportSideIntrinsic {
    var modules = std.ArrayList([]const u8).empty;
    var groups = std.ArrayList(std.ArrayList(ExportSideIntrinsic)).empty;
    for (export_side) |it| {
        var gi: ?usize = null;
        for (modules.items, 0..) |m, i| {
            if (std.mem.eql(u8, m, it.module)) {
                gi = i;
                break;
            }
        }
        const idx = gi orelse blk: {
            try modules.append(ar, it.module);
            try groups.append(ar, .empty);
            break :blk groups.items.len - 1;
        };
        try groups.items[idx].append(ar, it);
    }
    var out = try ar.alloc([]const ExportSideIntrinsic, groups.items.len);
    for (groups.items, 0..) |*g, i| out[i] = try g.toOwnedSlice(ar);
    return out;
}

/// Add the functions for a module that the core module imports from. An
/// exported interface can have both resource and async built-ins.
fn addCoreImports(
    ar: std.mem.Allocator,
    core_instances: *std.ArrayList(ctypes.CoreInstanceExpr),
    args: *std.ArrayList(ctypes.CoreInstantiateArg),
    module: []const u8,
    funcs: []const ctypes.CoreInlineExport,
) !void {
    for (args.items) |arg| if (std.mem.eql(u8, arg.name, module)) {
        const instance = &core_instances.items[arg.instance_idx];
        instance.* = .{ .exports = try std.mem.concat(ar, ctypes.CoreInlineExport, &.{ instance.exports, funcs }) };
        return;
    };
    try core_instances.append(ar, .{ .exports = funcs });
    try args.append(ar, .{ .name = module, .instance_idx = @intCast(core_instances.items.len - 1) });
}

/// The types of the world's interfaces in a component that already has its
/// imports.
fn initInterfaceTypes(
    ar: std.mem.Allocator,
    section: interface_types.TypeSection,
    decoded: metadata_decode.DecodedWorld,
    import_inst_idx_for: *const std.StringHashMapUnmanaged(u32),
) !interface_types.World {
    const world = try interface_types.World.init(ar, section, decoded.world_decls);
    if (world.interfaces.len != decoded.externs.len) return error.UnsupportedShape;
    for (decoded.externs, world.interfaces) |ext, *interface| {
        if (!ext.is_export) interface.instance_idx = import_inst_idx_for.get(ext.qualified_name);
    }
    return world;
}

/// Set the types of the resources that the component exports.
fn defineExportedResources(
    world: *interface_types.World,
    decoded: metadata_decode.DecodedWorld,
    exported_resource_type_idx: *const ResourceMap(u32),
) !void {
    for (decoded.externs, 0..) |ext, i| {
        if (!ext.is_export) continue;
        for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| if (exported_resource_type_idx.get(.{
                .provider = ext.qualified_name,
                .name = name,
            })) |type_idx| try world.defineResource(i, name, type_idx),
            else => {},
        };
    }
}

/// Export the world's interfaces. Their lifted functions have to be next to
/// each other, in order. Returns the number of functions.
fn exportInterfaces(
    ar: std.mem.Allocator,
    world: *interface_types.World,
    externs: []const metadata_decode.WorldExtern,
    first_func_idx: u32,
    import_inst_count: u32,
    nested_components: *std.ArrayList(*ctypes.Component),
    instances: *std.ArrayList(ctypes.InstanceExpr),
    exports: *std.ArrayList(ctypes.ExportDecl),
) !u32 {
    const order = world.section.order;
    var func_idx = first_func_idx;
    for (externs, 0..) |ext, i| {
        if (!ext.is_export) continue;
        const funcs = try ar.alloc(u32, ext.funcs.len);
        for (funcs) |*f| {
            f.* = func_idx;
            func_idx += 1;
        }
        const component_idx: u32 = @intCast(nested_components.items.len);
        const instance_item_idx: u32 = @intCast(instances.items.len);
        const instance_idx = import_inst_count + instance_item_idx;
        const exported = try world.exportInterface(i, funcs, component_idx, instance_idx);
        if (exported.nested) |component| {
            try nested_components.append(ar, component);
            try order.append(ar, .{ .kind = .component, .start = component_idx, .count = 1 });
        }
        try instances.append(ar, exported.instance);
        try order.append(ar, .{ .kind = .instance, .start = instance_item_idx, .count = 1 });
        try exports.append(ar, .{
            .name = ext.qualified_name,
            .desc = .{ .instance = 0 },
            .attributes = ext.attributes,
            .sort_idx = .{ .sort = .instance, .idx = instance_idx },
        });
    }
    return func_idx - first_func_idx;
}

/// Synthetic core-import module prefixes that name a component-model
/// async built-in family (cataggar/wabt#263). These are wired to `canon`
/// core funcs in a dedicated pre-pass, distinct from real interface
/// imports (and from the `[export]<iface>` resource-intrinsic modules).
const async_intrinsic_prefixes = [_][]const u8{
    "[task-return]",
    "[stream]",
    "[future]",
    "[error-context]",
    "[waitable-set]",
    "[waitable]",
    "[backpressure]",
    "[task]",
    "[subtask]",
    "[context]",
    "[yield]",
    "[thread]",
};

fn isAsyncIntrinsic(im: core_imports.ImportEntry) bool {
    if (im.kind != .func) return false;
    // The other imports from `$root` are functions and resources of the world, such as `f` and
    // `[resource-drop]r`. Unlike those, intrinsics such as `[context-get-0]` have nothing after the `]`.
    if (std.mem.eql(u8, im.module_name, root_name)) return std.mem.endsWith(u8, im.field_name, "]");
    if (std.mem.eql(u8, im.module_name, export_intrinsic_prefix ++ root_name)) return true;
    if (std.mem.startsWith(u8, im.module_name, export_intrinsic_prefix))
        return std.mem.startsWith(u8, im.field_name, "[task-return]") or std.mem.eql(u8, im.field_name, "[task-cancel]");
    for (async_intrinsic_prefixes) |p| {
        if (std.mem.startsWith(u8, im.module_name, p)) return true;
    }
    return false;
}

/// Cooperative threading (🧵, WASI 0.3.3) intrinsic kind, shared across
/// wabt's `[thread]` prefix convention and upstream wit-component's `$root`
/// (`[thread-*]`) convention.
const ThreadIntrinsic = enum {
    index,
    new_indirect,
    resume_later,
    suspend_,
    yield,
    suspend_then_resume,
    yield_then_resume,
    suspend_then_promote,
    yield_then_promote,

    fn toDirectCanon(self: ThreadIntrinsic) ?ctypes.Canon {
        return switch (self) {
            .index => .thread_index,
            .new_indirect => null, // requires post-instantiation __indirect_function_table alias
            .resume_later => .thread_resume_later,
            .suspend_ => .thread_suspend,
            .yield => .{ .thread_yield = false },
            .suspend_then_resume => .thread_suspend_then_resume,
            .yield_then_resume => .thread_yield_then_resume,
            .suspend_then_promote => .thread_suspend_then_promote,
            .yield_then_promote => .thread_yield_then_promote,
        };
    }

    fn matchesDirectSig(self: ThreadIntrinsic, sig: ?core_imports.FuncSig) bool {
        const none = [_]wabt.types.ValType{};
        const one_i32 = [_]wabt.types.ValType{.i32};
        return switch (self) {
            .index, .suspend_, .yield => sigEquals(sig, &none, &one_i32),
            .resume_later => sigEquals(sig, &one_i32, &none),
            .suspend_then_resume,
            .yield_then_resume,
            .suspend_then_promote,
            .yield_then_promote,
            => sigEquals(sig, &one_i32, &one_i32),
            .new_indirect => false,
        };
    }
};

/// Whether other threads of the program can run before the built-in function returns. A call of an `async` function can
/// do that too, if it is synchronous. Asynchronous calls, `waitable-set.poll`, and destructors can't: if the callee has
/// to wait, the thread that called it continues.
fn builtinWaits(module: []const u8, field: []const u8) bool {
    const eql = std.mem.eql;
    if (std.mem.startsWith(u8, module, "[stream]") or std.mem.startsWith(u8, module, "[future]")) {
        return for ([_][]const u8{ "read", "write", "cancel-read", "cancel-write" }) |name| {
            if (eql(u8, field, name)) break true;
        } else false;
    }
    if (eql(u8, module, "[waitable-set]")) return eql(u8, field, "wait");
    if (eql(u8, module, "[subtask]")) return eql(u8, field, "cancel");
    if (eql(u8, module, "[yield]")) return eql(u8, field, "yield");
    const is_thread = eql(u8, module, "[thread]");
    if (!is_thread and !eql(u8, module, root_name) and !std.mem.startsWith(u8, module, export_intrinsic_prefix)) return false;
    return if (parseThreadField(field, !is_thread)) |intrinsic| switch (intrinsic) {
        .suspend_, .yield, .suspend_then_resume, .yield_then_resume, .suspend_then_promote, .yield_then_promote => true,
        .index, .new_indirect, .resume_later => false,
    } else eql(u8, field, "[waitable-set-wait]") or eql(u8, field, "[subtask-cancel]");
}

/// Whether the module needs wrappers for imports that wait. See `adapter/fixup.zig`. Only programs with threads have
/// the hook. The fixup also has the wrappers for synchronous calls of `async` functions, which always need it.
fn needsWaitWrappers(core_iface: core_imports.CoreInterface) bool {
    if (coreFuncExport(core_iface, task_hooks.hook_name) == null) return false;
    return for (core_iface.imports) |import| {
        if (import.kind == .func and builtinWaits(import.module_name, import.field_name)) break true;
    } else false;
}

/// The globals of the running thread that the module exports.
fn threadGlobals(core: *const core_imports.Owned, is_memory64: bool) adapter_mod.fixup.ThreadGlobals {
    var globals: adapter_mod.fixup.ThreadGlobals = .{ .is_64 = is_memory64 };
    if (coreFuncExport(core.interface, task_hooks.hook_name) == null) return globals;
    for (core.module.exports.items) |exp| {
        if (exp.kind != .global or exp.var_.index >= core.module.globals.items.len) continue;
        const global_type = core.module.globals.items[exp.var_.index].type;
        if (global_type.mutability != .mutable or global_type.val_type != @as(core_wtypes.ValType, if (is_memory64) .i64 else .i32)) continue;
        if (std.mem.eql(u8, exp.name, adapter_mod.fixup.ThreadGlobals.stack_pointer_name)) globals.stack_pointer = true;
        if (std.mem.eql(u8, exp.name, adapter_mod.fixup.ThreadGlobals.tls_base_name)) globals.tls_base = true;
    }
    return globals;
}

fn parseThreadField(field: []const u8, is_root: bool) ?ThreadIntrinsic {
    if (is_root) {
        if (std.mem.eql(u8, field, "[thread-index]")) return .index;
        if (std.mem.eql(u8, field, "[thread-new-indirect-v0]")) return .new_indirect;
        if (std.mem.eql(u8, field, "[thread-resume-later]")) return .resume_later;
        if (std.mem.eql(u8, field, "[thread-suspend]")) return .suspend_;
        if (std.mem.eql(u8, field, "[thread-yield]")) return .yield;
        if (std.mem.eql(u8, field, "[thread-suspend-then-resume]")) return .suspend_then_resume;
        if (std.mem.eql(u8, field, "[thread-yield-then-resume]")) return .yield_then_resume;
        if (std.mem.eql(u8, field, "[thread-suspend-then-promote]")) return .suspend_then_promote;
        if (std.mem.eql(u8, field, "[thread-yield-then-promote]")) return .yield_then_promote;
        return null;
    }
    if (std.mem.eql(u8, field, "index")) return .index;
    if (std.mem.eql(u8, field, "new-indirect")) return .new_indirect;
    if (std.mem.eql(u8, field, "resume-later")) return .resume_later;
    if (std.mem.eql(u8, field, "suspend")) return .suspend_;
    if (std.mem.eql(u8, field, "yield")) return .yield;
    if (std.mem.eql(u8, field, "suspend-then-resume")) return .suspend_then_resume;
    if (std.mem.eql(u8, field, "yield-then-resume")) return .yield_then_resume;
    if (std.mem.eql(u8, field, "suspend-then-promote")) return .suspend_then_promote;
    if (std.mem.eql(u8, field, "yield-then-promote")) return .yield_then_promote;
    return null;
}

fn sigEquals(
    sig: ?core_imports.FuncSig,
    expected_params: []const wabt.types.ValType,
    expected_results: []const wabt.types.ValType,
) bool {
    const s = sig orelse return false;
    return std.mem.eql(wabt.types.ValType, s.params, expected_params) and
        std.mem.eql(wabt.types.ValType, s.results, expected_results);
}

/// Parse additional no-memory upstream wit-component `$root` intrinsics and
/// verify their declared core import signatures match the canonical ABI.
fn parseRootNoMemCanon(field: []const u8, sig: ?core_imports.FuncSig) ?ctypes.Canon {
    const none = [_]wabt.types.ValType{};
    const one_i32 = [_]wabt.types.ValType{.i32};
    const two_i32 = [_]wabt.types.ValType{ .i32, .i32 };
    if (std.mem.eql(u8, field, "[backpressure-inc]"))
        return if (sigEquals(sig, &none, &none)) .backpressure_inc else null;
    if (std.mem.eql(u8, field, "[backpressure-dec]"))
        return if (sigEquals(sig, &none, &none)) .backpressure_dec else null;
    if (std.mem.eql(u8, field, "[task-cancel]"))
        return if (sigEquals(sig, &none, &none)) .task_cancel else null;
    if (std.mem.eql(u8, field, "[subtask-drop]"))
        return if (sigEquals(sig, &one_i32, &none)) .subtask_drop else null;
    if (std.mem.eql(u8, field, "[subtask-cancel]"))
        return if (sigEquals(sig, &one_i32, &one_i32)) .{ .subtask_cancel = false } else null;
    if (std.mem.eql(u8, field, "[subtask-cancel-async]") or std.mem.eql(u8, field, "[async-lower][subtask-cancel]"))
        return if (sigEquals(sig, &one_i32, &one_i32)) .{ .subtask_cancel = true } else null;
    if (std.mem.eql(u8, field, "[waitable-set-new]"))
        return if (sigEquals(sig, &none, &one_i32)) .waitable_set_new else null;
    if (std.mem.eql(u8, field, "[waitable-set-drop]"))
        return if (sigEquals(sig, &one_i32, &none)) .waitable_set_drop else null;
    if (std.mem.eql(u8, field, "[waitable-join]"))
        return if (sigEquals(sig, &two_i32, &none)) .waitable_join else null;
    if (std.mem.eql(u8, field, "[error-context-drop]"))
        return if (sigEquals(sig, &one_i32, &none)) .error_context_drop else null;
    return null;
}

const RootMemOp = union(enum) {
    none,
    thread_new_indirect,
    waitable_set_wait,
    waitable_set_poll,
    /// The encoding of the string.
    error_context_new: ctypes.StringEncoding,
    error_context_debug_message: ctypes.StringEncoding,
};

fn parseRootMemOp(field: []const u8) ?RootMemOp {
    if (std.mem.eql(u8, field, "[waitable-set-wait]")) return .waitable_set_wait;
    if (std.mem.eql(u8, field, "[waitable-set-poll]")) return .waitable_set_poll;
    const encodings: std.StaticStringMap(ctypes.StringEncoding) = .initComptime(.{
        .{ "utf8]", .utf8 },
        .{ "utf16]", .utf16 },
        .{ "latin1+utf16]", .latin1_utf16 },
    });
    if (std.mem.cutPrefix(u8, field, "[error-context-new-")) |encoding|
        return .{ .error_context_new = encodings.get(encoding) orelse return null };
    if (std.mem.cutPrefix(u8, field, "[error-context-debug-message-")) |encoding|
        return .{ .error_context_debug_message = encodings.get(encoding) orelse return null };
    return null;
}

fn toContextCoreValType(vt: wabt.types.ValType) ?ctypes.CoreValType {
    return switch (vt) {
        .i32 => .i32,
        .i64 => .i64,
        else => null,
    };
}

/// Validate a context.get / context.set core import signature against `(is_set, ty)`.
fn contextSigMatches(is_set: bool, ty: ctypes.CoreValType, s: core_imports.FuncSig) bool {
    if (is_set) {
        if (s.params.len != 1 or s.results.len != 0) return false;
        return toContextCoreValType(s.params[0]) == ty;
    }
    if (s.params.len != 0 or s.results.len != 1) return false;
    return toContextCoreValType(s.results[0]) == ty;
}

/// Parse upstream wit-component `$root` context intrinsic names:
/// `[context-get-<N>]` and `[context-set-<N>]` where `N < 2` and the declared
/// core import signature is `() -> i32|i64` (get) or `(i32|i64) -> ()` (set).
fn parseRootContextField(field: []const u8, sig: ?core_imports.FuncSig) ?ContextField {
    const is_set = std.mem.startsWith(u8, field, "[context-set-");
    const is_get = std.mem.startsWith(u8, field, "[context-get-");
    if (!is_set and !is_get) return null;
    if (!std.mem.endsWith(u8, field, "]")) return null;
    const prefix_len: usize = "[context-get-".len;
    if (field.len <= prefix_len + 1) return null;
    const slot_str = field[prefix_len .. field.len - 1];
    const slot = std.fmt.parseInt(u32, slot_str, 10) catch return null;
    if (slot >= 2) return null;
    const s = sig orelse return null;
    const ty: ctypes.CoreValType = if (is_set) blk: {
        if (s.params.len != 1 or s.results.len != 0) return null;
        break :blk toContextCoreValType(s.params[0]) orelse return null;
    } else blk: {
        if (s.params.len != 0 or s.results.len != 1) return null;
        break :blk toContextCoreValType(s.results[0]) orelse return null;
    };
    return .{ .is_set = is_set, .ty = ty, .slot = slot };
}

/// Parsed `[context]` intrinsic field, formatted `<op>-<ty>-<slot>`
/// (e.g. `get-i32-0`, `set-i32-1`). `is_set` selects `context.set` over
/// `context.get`; `ty` is the slot's core valtype (`i32`/`i64`) and `slot`
/// its index (`0` or `1`).
const ContextField = struct { is_set: bool, ty: ctypes.CoreValType, slot: u32 };

fn parseContextField(field: []const u8, sig: ?core_imports.FuncSig) ?ContextField {
    const is_set = std.mem.startsWith(u8, field, "set-");
    const is_get = std.mem.startsWith(u8, field, "get-");
    if (!is_set and !is_get) return null;
    const rest = field[4..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const ty_str = rest[0..dash];
    const ty: ctypes.CoreValType = if (std.mem.eql(u8, ty_str, "i32"))
        .i32
    else if (std.mem.eql(u8, ty_str, "i64"))
        .i64
    else
        return null;
    const slot = std.fmt.parseInt(u32, rest[dash + 1 ..], 10) catch return null;
    if (slot >= 2) return null;
    if (sig) |s| {
        if (!contextSigMatches(is_set, ty, s)) return null;
    }
    return .{ .is_set = is_set, .ty = ty, .slot = slot };
}

fn findIndirectFunctionTable(module: *const core_module.Module) ?*const core_module.Table {
    for (module.exports.items) |ex| {
        if (ex.kind != .table) continue;
        if (!std.mem.eql(u8, ex.name, "__indirect_function_table")) continue;
        if (ex.var_ != .index) return null;
        const idx = ex.var_.index;
        if (idx >= module.tables.items.len) return null;
        return &module.tables.items[idx];
    }
    return null;
}

/// Decoded `[stream]`/`[future]` cancel intrinsic field. `is_write` selects
/// `cancel-write` over `cancel-read`; `is_async` is the cancellable flag
/// (field suffix `-async`, which Wasmtime gates behind
/// `component-model-more-async-builtins`). `cancel-{read,write}` are
/// no-memory direct canons (type index + async byte, no `(memory)` opt).
const StreamCancelField = struct { is_write: bool, is_async: bool };

fn parseStreamCancelField(field: []const u8) ?StreamCancelField {
    if (std.mem.eql(u8, field, "cancel-read")) return .{ .is_write = false, .is_async = false };
    if (std.mem.eql(u8, field, "cancel-read-async")) return .{ .is_write = false, .is_async = true };
    if (std.mem.eql(u8, field, "cancel-write")) return .{ .is_write = true, .is_async = false };
    if (std.mem.eql(u8, field, "cancel-write-async")) return .{ .is_write = true, .is_async = true };
    return null;
}

/// True if an import interface's instance-type body exports a named type
/// (e.g. a `use`d enum like `wasi:cli/types`'s `error-code`). Such
/// type-only imports define types other imports' bodies reference via
/// cross-iface aliases, so they must be imported (not skipped) for the
/// rebase to resolve.
fn instProvidesType(decls: []const ctypes.Decl) bool {
    for (decls) |d| switch (d) {
        inline .import, .@"export" => |e| if (e.desc == .type and e.desc.type == .eq) return true,
        else => {},
    };
    return false;
}

/// Map a WIT primitive type name to a component `ValType`. Returns null
/// for non-primitive / unknown names.
fn primValType(name: []const u8) ?ctypes.ValType {
    const Pair = struct { n: []const u8, v: ctypes.ValType };
    const prims = [_]Pair{
        .{ .n = "bool", .v = .bool },     .{ .n = "s8", .v = .s8 },                       .{ .n = "u8", .v = .u8 },
        .{ .n = "s16", .v = .s16 },       .{ .n = "u16", .v = .u16 },                     .{ .n = "s32", .v = .s32 },
        .{ .n = "u32", .v = .u32 },       .{ .n = "s64", .v = .s64 },                     .{ .n = "u64", .v = .u64 },
        .{ .n = "f32", .v = .f32 },       .{ .n = "f64", .v = .f64 },                     .{ .n = "char", .v = .char },
        .{ .n = "string", .v = .string }, .{ .n = "error-context", .v = .error_context },
    };
    for (prims) |p| if (std.mem.eql(u8, p.n, name)) return p.v;
    return null;
}

/// Parse the element type from a `stream<T>` / `future<T>` spec (the part
/// of a `[stream]`/`[future]` import module after the family prefix).
/// Only primitive element types are supported for now; returns null
/// otherwise so the caller can reject the intrinsic with a clear error.
fn parseAsyncElement(spec: []const u8) ?ctypes.ValType {
    const lt = std.mem.indexOfScalar(u8, spec, '<') orelse return null;
    const gt = std.mem.lastIndexOfScalar(u8, spec, '>') orelse return null;
    if (gt <= lt + 1) return null;
    return primValType(spec[lt + 1 .. gt]);
}

// ── #280: non-primitive (complex / resource-bearing) async element types ────
//
// A `stream<u8>` element is a primitive (`parseAsyncElement` handles it). But
// `wasi:http`'s `response.new` needs a
// `future<result<option<trailers>, error-code>>` whose element carries the
// `trailers` (= `fields`) RESOURCE handle — a nominal type that must share
// identity with the `wasi:http/types` import. A bare structural spell-out in
// the import module string is both ambiguous (`error-code` exists in several
// interfaces) and unwieldy, so the guest⇄wabt contract for a complex element
// is a **function reference**: `[future]<iface>@<ver>#<fn>#<async-idx>` (and
// `[stream]…`), naming the function whose signature already contains the type.
// wabt walks `<fn>`'s sig, takes the `<async-idx>`-th stream/future (in
// appearance order — params then results, and what is in the element of
// another one comes before it), and transcribes its element resource-aware.
// This mirrors `[task-return]<iface>#<fn>`, and the numbering matches
// wit-bindgen's `[<op>-N][static]<fn>` intrinsic indices.

/// Finds the streams and futures in a function signature, in the order in which
/// wit-bindgen numbers them, see `Function::find_futures_and_streams` of
/// wit-parser.
const AsyncTypes = struct {
    ar: std.mem.Allocator,
    externs: []const metadata_decode.WorldExtern,
    found: std.ArrayList(AsyncElemRef) = .empty,

    fn addSig(a: *AsyncTypes, ext_idx: usize, sig: ctypes.FuncType) error{OutOfMemory}!void {
        for (sig.params) |p| try a.add(ext_idx, p.type);
        switch (sig.results) {
            .none => {},
            .unnamed => |v| try a.add(ext_idx, v),
            .named => |named| for (named) |nv| try a.add(ext_idx, nv.type),
        }
    }

    /// `v` belongs to the types of `externs[ext_idx]`.
    fn add(a: *AsyncTypes, ext_idx: usize, v: ctypes.ValType) error{OutOfMemory}!void {
        const ext = a.externs[ext_idx];
        const slot = switch (v) {
            .type_idx => |slot| slot,
            else => return,
        };
        if (slot >= ext.type_slots.len) return;
        switch (ext.type_slots[slot]) {
            .val => |vv| try a.add(ext_idx, vv),
            .export_eq => |e| try a.add(ext_idx, .{ .type_idx = e.target }),
            // A type of the world, or one that the world has from another interface.
            .alias_outer => |world_slot| for (a.externs, 0..) |root, root_idx| {
                if (!std.mem.eql(u8, root.qualified_name, root_name)) continue;
                return a.add(root_idx, .{ .type_idx = world_slot });
            },
            .alias_instance_export => |ie| if (ie.instance_idx < a.externs.len) {
                for (a.externs[ie.instance_idx].type_slots, 0..) |source, i| {
                    if (source != .export_eq or !std.mem.eql(u8, source.export_eq.name, ie.name)) continue;
                    return a.add(ie.instance_idx, .{ .type_idx = @intCast(i) });
                }
            },
            .sub_resource => {},
            .typedef => |td| switch (td) {
                inline .future, .stream => |channel, tag| {
                    if (channel.element) |e| try a.add(ext_idx, e);
                    try a.found.append(a.ar, .{
                        .is_future = tag == .future,
                        .element = channel.element,
                        .slots = ext.type_slots,
                        .owner = ext.qualified_name,
                    });
                },
                .option => |o| try a.add(ext_idx, o.inner),
                .result => |r| {
                    if (r.ok) |okv| try a.add(ext_idx, okv);
                    if (r.err) |errv| try a.add(ext_idx, errv);
                },
                .list => |l| try a.add(ext_idx, l.element),
                .fixed_list => |l| try a.add(ext_idx, l.element),
                .map => |m| try a.add(ext_idx, m.value),
                .tuple => |t| for (t.fields) |fty| try a.add(ext_idx, fty),
                .record => |rec| for (rec.fields) |fld| try a.add(ext_idx, fld.type),
                .variant => |vv| for (vv.cases) |c| {
                    if (c.type) |ct| try a.add(ext_idx, ct);
                },
                else => {},
            },
        }
    }
};

/// A resolved complex async element: its element value type still references
/// `slots`, so a caller transcribes it (resource-aware) with that slot space.
/// `owner` is the qualified name of the interface the element belongs to, used
/// to scope same-named type resolution to the right package (#302).
const AsyncElemRef = struct {
    is_future: bool,
    element: ?ctypes.ValType,
    slots: []const metadata_decode.TypeSlot,
    owner: []const u8,
    /// That of the function.
    string_encoding: ctypes.StringEncoding = .utf8,
};

/// The package portion (`<ns>:<pkg>`) of a qualified interface name
/// (`<ns>:<pkg>/<iface>[@<ver>]`), or the whole string if it has no `/`.
fn packageOf(qualified: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, qualified, '/')) |i| qualified[0..i] else qualified;
}

/// Resolve a function-reference async spec `<iface>#<fn>#<idx>` (the part of a
/// `[future]`/`[stream]` module after the family prefix) against the decoded
/// world externs, from `DecodedWorld.externsWithRoot`, to the `<idx>`-th
/// stream/future of `<fn>`. Returns null when the spec isn't a function
/// reference (no `#`) or doesn't resolve.
fn resolveAsyncRef(
    ar: std.mem.Allocator,
    externs: []const metadata_decode.WorldExtern,
    opts: BuildComponentOptions,
    spec: []const u8,
) error{OutOfMemory}!?AsyncElemRef {
    const explicit_export = std.mem.startsWith(u8, spec, "[export]");
    const qualified = if (explicit_export) spec["[export]".len..] else spec;
    const h1 = std.mem.indexOfScalar(u8, qualified, '#') orelse return null;
    const tail = qualified[h1 + 1 ..];
    const h2 = std.mem.lastIndexOfScalar(u8, tail, '#') orelse return null;
    const iface = qualified[0..h1];
    const fn_name = tail[0..h2];
    const idx = std.fmt.parseInt(u32, tail[h2 + 1 ..], 10) catch return null;
    const exported = for (externs, 0..) |ext, i| {
        if (ext.is_export and std.mem.eql(u8, ext.qualified_name, iface)) break i;
    } else null;
    const imported = if (explicit_export) null else metadata_decode.findImport(externs, iface);
    // A name without `[export]` can be for an export if the program does not import that version.
    const is_import = for (opts.replaced_versions) |name| {
        if (std.mem.eql(u8, name, iface)) break true;
    } else if (imported) |i| std.mem.eql(u8, externs[i].qualified_name, iface) else false;
    for (if (is_import) [_]?usize{ imported, exported } else [_]?usize{ exported, imported }) |candidate| {
        const ext_idx = candidate orelse continue;
        for (externs[ext_idx].funcs) |fn_ref| {
            if (!std.mem.eql(u8, fn_ref.name, fn_name)) continue;
            var types: AsyncTypes = .{ .ar = ar, .externs = externs };
            try types.addSig(ext_idx, fn_ref.sig);
            if (idx >= types.found.items.len) break;
            var ref = types.found.items[idx];
            ref.string_encoding = opts.string_encodings.get(externs[ext_idx].is_export, iface, fn_name).value;
            return ref;
        }
    }
    return null;
}

/// An async element spec resolved to either a primitive `elem` (no slots) or a
/// complex `elem_raw` + `elem_slots` pair needing deferred resource-aware
/// transcription at the canon site.
const ResolvedElem = struct {
    elem: ctypes.ValType = .u8,
    elem_raw: ?ctypes.ValType = null,
    elem_slots: ?[]const metadata_decode.TypeSlot = null,
    /// Owning interface qualified name (for package-scoped type resolution, #302).
    elem_owner: ?[]const u8 = null,
    string_encoding: ctypes.StringEncoding = .utf8,
};

/// Resolve a `[stream]`/`[future]` element spec (the part after the family
/// prefix): a function reference (`<iface>#<fn>#<idx>`, contains `#`) yields a
/// complex element; otherwise a primitive `stream<T>`/`future<T>`. Returns
/// null when neither resolves so the caller rejects the intrinsic.
fn resolveElemSpec(
    ar: std.mem.Allocator,
    externs: []const metadata_decode.WorldExtern,
    opts: BuildComponentOptions,
    spec: []const u8,
) error{OutOfMemory}!?ResolvedElem {
    if (std.mem.lastIndexOfScalar(u8, spec, '#')) |hash| {
        // A stream or future without an element. `normalizeAsyncImportNames` can add a zero.
        if (std.mem.eql(u8, std.mem.trimStart(u8, spec[hash + 1 ..], "0"), "unit")) return .{ .elem_slots = &.{} };
        const r = (try resolveAsyncRef(ar, externs, opts, spec)) orelse return null;
        return .{
            .elem_raw = r.element,
            .elem_slots = r.slots,
            .elem_owner = r.owner,
            .string_encoding = r.string_encoding,
        };
    }
    const e = parseAsyncElement(spec) orelse return null;
    return .{ .elem = e };
}

/// The interface that `slots` belong to.
fn externOfSlots(externs: []const metadata_decode.WorldExtern, slots: []const metadata_decode.TypeSlot) usize {
    for (externs, 0..) |ext, i| if (ext.type_slots.ptr == slots.ptr) return i;
    unreachable;
}

/// Whether a stream or future with this element, whose type is in `slots`, transfers strings.
fn elementUsesStrings(
    externs: []const metadata_decode.WorldExtern,
    world_decls: []const ctypes.Decl,
    slots: []const metadata_decode.TypeSlot,
    element: ctypes.ValType,
) bool {
    const func: ctypes.FuncType = .{ .params = &.{.{ .name = "", .type = element }}, .results = .none };
    const resolver: component_abi.TypeResolver = .{
        .inst_decls = externs[externOfSlots(externs, slots)].inst_decls,
        .world_decls = world_decls,
    };
    return component_abi.classifyFunc(.{ .func = func, .resolver = resolver }).opts.string_encoding;
}

/// Whether there are strings in the parameters or the result of `func` of `externs[ext_idx]`, or in its
/// streams and futures.
pub fn usesStrings(
    ar: std.mem.Allocator,
    externs: []const metadata_decode.WorldExtern,
    world_decls: []const ctypes.Decl,
    ext_idx: usize,
    func: metadata_decode.FuncRef,
) error{OutOfMemory}!bool {
    const resolver: component_abi.TypeResolver = .{ .inst_decls = externs[ext_idx].inst_decls, .world_decls = world_decls };
    if (component_abi.classifyFunc(.{ .func = func.sig, .resolver = resolver }).opts.string_encoding) return true;
    var types: AsyncTypes = .{ .ar = ar, .externs = externs };
    try types.addSig(ext_idx, func.sig);
    return for (types.found.items) |channel| {
        const element = channel.element orelse continue;
        if (elementUsesStrings(externs, world_decls, channel.slots, element)) break true;
    } else false;
}

/// #280: true if the export func named by `export_ref` (`<iface>#<fn>`) has a
/// result whose lowering needs memory, so its `[task-return]` canon must carry
/// the `(memory)` + `string-encoding` options (matching wit-bindgen). Reuses
/// `abi.classifyFuncLift` (the same classifier the export lift uses) over a
/// synthetic params-less sig, so cross-instance named types (e.g. a `use`d
/// `error-code` whose variant lives in another instance) resolve correctly.
fn taskReturnNeedsMemory(
    externs: []const metadata_decode.WorldExtern,
    world_decls: []const ctypes.Decl,
    export_ref: []const u8,
) bool {
    const iface, const fn_name = splitExportRef(export_ref);
    for (externs) |ext| {
        if (!ext.is_export) continue;
        if (!std.mem.eql(u8, ext.qualified_name, iface)) continue;
        for (ext.funcs) |fn_ref| {
            if (!std.mem.eql(u8, fn_ref.name, fn_name)) continue;
            const resolver = wabt.component.adapter.abi.TypeResolver{ .inst_decls = ext.inst_decls, .world_decls = world_decls };
            const synth = ctypes.FuncType{ .params = &.{}, .results = fn_ref.sig.results, .is_async = fn_ref.sig.is_async };
            return wabt.component.adapter.abi.classifyFuncLift(.{ .func = synth, .resolver = resolver }).memory;
        }
    }
    return false;
}

/// How the exported function `export_ref` encodes strings.
fn taskReturnEncoding(externs: []const metadata_decode.WorldExtern, export_ref: []const u8) ctypes.StringEncoding {
    const iface, const fn_name = splitExportRef(export_ref);
    for (externs) |ext| {
        if (!ext.is_export or !std.mem.eql(u8, ext.qualified_name, iface)) continue;
        for (ext.funcs) |func| if (std.mem.eql(u8, func.name, fn_name)) return func.string_encoding;
    }
    return .utf8;
}

/// True if the core imports any memory-opt async intrinsic
/// (`stream.read`/`.write`, `future.read`/`.write`) — these need
/// `(memory)`/`(realloc)` canon opts pointing at the main instance,
/// forcing the shim/fixup path.
fn coreNeedsAsyncMemOpShim(core_iface: core_imports.CoreInterface) bool {
    for (core_iface.imports) |im| {
        if (im.kind != .func) continue;
        if (std.mem.startsWith(u8, im.module_name, "[stream]") and
            (std.mem.eql(u8, im.field_name, "read") or
                std.mem.eql(u8, im.field_name, "write") or
                std.mem.eql(u8, im.field_name, "read-async") or
                std.mem.eql(u8, im.field_name, "write-async") or
                std.mem.indexOfScalar(u8, im.module_name, '#') != null))
            return true;
        if (std.mem.startsWith(u8, im.module_name, "[future]") and
            (std.mem.eql(u8, im.field_name, "read") or
                std.mem.eql(u8, im.field_name, "write") or
                std.mem.eql(u8, im.field_name, "read-async") or
                std.mem.eql(u8, im.field_name, "write-async") or
                std.mem.indexOfScalar(u8, im.module_name, '#') != null))
            return true;
        if (std.mem.startsWith(u8, im.module_name, "[waitable-set]") and
            (std.mem.eql(u8, im.field_name, "wait") or std.mem.eql(u8, im.field_name, "poll")))
            return true;
        if (std.mem.eql(u8, im.module_name, "[error-context]") and
            (std.mem.eql(u8, im.field_name, "new") or std.mem.eql(u8, im.field_name, "debug-message")))
            return true;
        if (std.mem.startsWith(u8, im.module_name, "[thread]") and
            parseThreadField(im.field_name, false) == .new_indirect)
            return true;
        if (std.mem.eql(u8, im.module_name, "$root") and
            (parseThreadField(im.field_name, true) == .new_indirect or
                parseRootMemOp(im.field_name) != null))
            return true;
    }
    return false;
}

/// Construct the wrapping component bytes from a core module that
/// has an embedded `component-type:<world>` custom section.
pub fn buildComponent(alloc: std.mem.Allocator, core_bytes: []const u8) ![]u8 {
    return buildComponentWithOptions(alloc, core_bytes, .{});
}

pub fn buildComponentWithOptions(
    alloc: std.mem.Allocator,
    core_bytes: []const u8,
    build_opts: BuildComponentOptions,
) ![]u8 {
    const payload = build_opts.world orelse if (try metadata_decode.extractFromCoreWasm(core_bytes)) |found|
        found.payload
    else
        return error.MissingComponentTypeSection;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const decoded = try build_opts.string_encodings.apply(ar, try metadata_decode.decode(ar, payload));

    // Strip the `component-type:*` custom sections from the core
    // module — they're metadata for `component new`, not part of the
    // module that goes inside the wrapping component.
    var stripped_core = try stripComponentTypeSections(ar, core_bytes);
    var core = try core_imports.extract(alloc, stripped_core);
    defer core.deinit();
    const export_core_info = try probeCoreExports(stripped_core);
    stripped_core = try renameAsyncCalls(ar, stripped_core, &core, decoded, export_core_info.is_memory64);
    stripped_core = try addExportWrappers(alloc, ar, build_opts, stripped_core, &core, decoded, export_core_info.is_memory64);
    const core_iface = core.interface;

    // ── Phase 1: collect resource-providing and func-bearing imports.
    //
    // For each `is_export=false` extern, record the
    // (qualified_name -> [resource names], [funcs], ext_slots) shape so
    // we can emit an instance-type import that lets the exported funcs
    // reach those resources by name AND can lower the imported funcs
    // back into the core wasm. Resource identity is the defining
    // interface plus canonical source name; same-named resources from
    // different providers therefore remain distinct.
    const resource_registry = try ResourceRegistry.init(ar, decoded);
    // The fast path has only simple functions for what the world itself imports and exports.
    var any_func_needs_opts = build_opts.adapter != null or decoded.hasOwnTypes() or for (decoded.func_externs) |fext| {
        if (!fext.is_export or !topLevelFuncSigIsSimple(fext.sig)) break true;
    } else false;
    var import_shapes = std.ArrayList(ImportShape).empty;
    for (decoded.externs) |ext| {
        if (ext.is_export) continue;
        if (instProvidesType(ext.inst_decls)) {
            any_func_needs_opts = true;
        }
        var rs = std.ArrayList([]const u8).empty;
        for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| try rs.append(ar, name),
            else => {},
        };
        if (rs.items.len == 0 and ext.funcs.len == 0) continue;
        const owned = try rs.toOwnedSlice(ar);
        try import_shapes.append(ar, .{
            .qualified_name = ext.qualified_name,
            .resources = owned,
            .funcs = ext.funcs,
            .ext_slots = ext.type_slots,
            .inst_decls = ext.inst_decls,
            .attributes = ext.attributes,
        });
    }
    try ImportShape.addVersions(ar, &import_shapes, core_iface, build_opts.string_encodings);

    // ── Phase 1.5: classify every imported func to decide whether
    //    canon.lower needs the `(memory <main>) + (realloc <cabi>)`
    //    options bundle. Funcs whose sigs reach `string`/`list` (or
    //    multi-result indirect lowering) need the opts; everything
    //    else (handle-only, primitives, enum) lowers cleanly with
    //    `.opts = &.{}` via the #202 fast path.
    //
    // Computing this upfront lets us avoid the shim/fixup
    // machinery entirely when no func needs it — keeping the #202
    // reproducer's wire output bit-identical, and avoiding the
    // forward-reference cycle on `(memory main_inst …)` aliases
    // that the shim/fixup pattern exists to break.
    for (import_shapes.items) |shape| {
        const resolver = wabt.component.adapter.abi.TypeResolver{
            .inst_decls = shape.inst_decls,
            .world_decls = decoded.world_decls,
        };
        var resources = std.StringHashMapUnmanaged(u32).empty;
        for (shape.resources) |name| try resources.put(ar, name, 0);
        for (shape.funcs) |fn_ref| {
            // The fast path below can only import simple signatures.
            if (fn_ref.sig.is_async or !sigFitsImportBody(fn_ref.sig, shape.ext_slots, &resources)) {
                any_func_needs_opts = true;
                break;
            }
            const ftr = wabt.component.adapter.abi.FuncTypeRef{
                .func = fn_ref.sig,
                .resolver = resolver,
            };
            const cls = wabt.component.adapter.abi.classifyFunc(ftr);
            if (cls.opts.memory or cls.opts.realloc or cls.opts.string_encoding) {
                any_func_needs_opts = true;
                break;
            }
        }
        if (any_func_needs_opts) break;
    }

    // ── #253: an exported func whose lift needs `(memory)` / `(realloc)`
    //    / string-encoding / `(post-return)` (its sig reaches
    //    string/list/indirect) also requires the shim/fixup path, which
    //    aliases `memory` + `cabi_realloc`. Scan exported funcs too.
    if (!any_func_needs_opts) {
        outer: for (decoded.externs) |ext| {
            if (!ext.is_export) continue;
            for (ext.type_slots) |ts| switch (ts) {
                .export_eq => |e| if (e.target < ext.type_slots.len and ext.type_slots[e.target] == .typedef) {
                    any_func_needs_opts = true;
                    break :outer;
                },
                else => {},
            };
            const resolver = wabt.component.adapter.abi.TypeResolver{
                .inst_decls = ext.inst_decls,
                .world_decls = decoded.world_decls,
            };
            for (ext.funcs) |fn_ref| {
                const ftr = wabt.component.adapter.abi.FuncTypeRef{
                    .func = fn_ref.sig,
                    .resolver = resolver,
                };
                if (wabt.component.adapter.abi.liftNeedsOpts(
                    wabt.component.adapter.abi.classifyFuncLift(ftr),
                )) {
                    any_func_needs_opts = true;
                    break :outer;
                }
            }
        }
    }

    // ── #250: collect guest-defined (exported) resources. A resource
    //    with a destructor forces the shim/fixup path: its `(type
    //    (resource … (dtor …)))` references a core func that only
    //    exists once main is instantiated, but main's `[resource-new]`
    //    / `[resource-rep]` imports reference that resource type — a
    //    forward-reference cycle that the shim trampoline breaks
    //    (exactly as wit-component's `ShimKind::ResourceDtor`).
    //    Dtor-less exported resources have no cycle and stay on the
    //    fast path.
    const exported_resources = try collectExportedResources(ar, decoded, stripped_core);
    var any_exported_dtor = false;
    for (exported_resources) |er| {
        if (er.dtor_export != null) {
            any_exported_dtor = true;
            break;
        }
    }

    if (any_func_needs_opts or any_exported_dtor or coreNeedsAsyncMemOpShim(core_iface) or needsWaitWrappers(core_iface)) {
        return try buildComponentShimFixup(
            alloc,
            ar,
            decoded,
            stripped_core,
            build_opts,
            &core,
            export_core_info,
        );
    }

    // ── Build component AST.
    var core_modules = try ar.alloc(ctypes.CoreModule, 1);
    core_modules[0] = .{ .data = stripped_core };

    // Core instances list: each `is_export=false` import that has funcs
    // contributes one inline-exports bundle (built in Phase 2.5 below);
    // the main core-module instantiation is appended last. The main
    // instance's index is therefore `K = bundles.len`, where K is
    // computed once Phase 2.5 has run.
    var core_instances = std.ArrayList(ctypes.CoreInstanceExpr).empty;

    var aliases = std.ArrayList(ctypes.Alias).empty;
    var types = std.ArrayList(ctypes.TypeDef).empty;
    var canons = std.ArrayList(ctypes.Canon).empty;
    var instances = std.ArrayList(ctypes.InstanceExpr).empty;
    var exports = std.ArrayList(ctypes.ExportDecl).empty;
    var imports = std.ArrayList(ctypes.ImportDecl).empty;

    // Component-level type-index counter. Bumped whenever a type or
    // type-sort alias is emitted; consulted to know the wire index
    // any newly-allocated slot will receive.
    var comp_type_idx: u32 = 0;
    // Section emission order — appended to as items are inserted so
    // the on-wire layout exactly matches insertion order. Avoids
    // section_order batching surprises (resource aliases must be
    // adjacent to the hoisted typedefs that reference them).
    var order = std.ArrayList(ctypes.SectionEntry).empty;
    const Section = struct {
        fn appendType(o: *std.ArrayList(ctypes.SectionEntry), ar2: std.mem.Allocator, types_len: usize) !void {
            try o.append(ar2, .{ .kind = .type, .start = @intCast(types_len - 1), .count = 1 });
        }
        fn appendAlias(o: *std.ArrayList(ctypes.SectionEntry), ar2: std.mem.Allocator, aliases_len: usize) !void {
            try o.append(ar2, .{ .kind = .alias, .start = @intCast(aliases_len - 1), .count = 1 });
        }
    };

    // ── Phase 2: emit instance-type + import for each
    //    resource-providing or func-bearing import. Records the
    //    component-instance index allocated to the import for later
    //    aliasing.
    //
    // The instance-type body lists, in order:
    //   1. an `.@"export" sub_resource` decl per imported resource
    //      (bumps the body-local type-index space by 1 each);
    //   2. a `.type func` decl per imported func, with its sig rewritten so `own`/`borrow` slots
    //      resolve against the body-local sub_resource slots (bumps
    //      the body-local type-index space by 1 each);
    //   3. an `.@"export" func` decl per such imported func, naming
    //      the func and pointing at its body-local type-index.
    //
    // Every func fits this, or the shim path would have been selected above.
    var import_inst_idx_for = std.StringHashMapUnmanaged(u32).empty;
    var wired_funcs_by_shape = try ar.alloc(
        []const metadata_decode.FuncRef,
        import_shapes.items.len,
    );
    for (import_shapes.items, 0..) |shape, i| {
        var wired = std.ArrayList(metadata_decode.FuncRef).empty;
        for (shape.funcs) |fn_ref| {
            if (shape.hasAll() or shape.isImported(core_iface, fn_ref.name)) try wired.append(ar, fn_ref);
        }
        wired_funcs_by_shape[i] = try wired.toOwnedSlice(ar);
        if (shape.version_of != null) continue;

        // resource_name → body-local type-index (where the
        // sub_resource export binds it). Built as we emit them.
        var local_resource_idx = std.StringHashMapUnmanaged(u32).empty;

        var inst_decls = std.ArrayList(ctypes.Decl).empty;
        var local_type_idx: u32 = 0;
        for (shape.resources) |name| {
            try inst_decls.append(ar, .{ .@"export" = .{
                .name = name,
                .desc = .{ .type = .sub_resource },
            } });
            try local_resource_idx.put(ar, name, local_type_idx);
            local_type_idx += 1;
        }
        for (shape.funcs) |fn_ref| {
            const rewritten = try rewriteSigForInstanceBody(
                ar,
                fn_ref.sig,
                shape.ext_slots,
                &local_resource_idx,
                &inst_decls,
                &local_type_idx,
            );
            try inst_decls.append(ar, .{ .type = .{ .func = rewritten } });
            const ft_local_idx = local_type_idx;
            local_type_idx += 1;
            try inst_decls.append(ar, .{ .@"export" = .{
                .name = fn_ref.name,
                .desc = .{ .func = ft_local_idx },
            } });
        }

        try types.append(ar, .{ .instance = .{ .decls = try inst_decls.toOwnedSlice(ar) } });
        try Section.appendType(&order, ar, types.items.len);
        const inst_type_idx = comp_type_idx;
        comp_type_idx += 1;
        try imports.append(ar, .{
            .name = shape.qualified_name,
            .desc = .{ .instance = inst_type_idx },
            .attributes = shape.attributes,
        });
        try order.append(ar, .{ .kind = .import, .start = @intCast(imports.items.len - 1), .count = 1 });
        try import_inst_idx_for.put(ar, shape.qualified_name, @intCast(i));
    }

    // Validate the guest's declared core import sigs against the
    // canonical lowering before wiring them (mirrors the shim path's
    // Phase 2.9 / #244). Funcs wired here lower with empty canon opts
    // but still flatten per the canonical ABI, so a guest that
    // mis-flattens (e.g. a `u64` param declared as `i32`) is caught
    // early with an actionable diff instead of a host load failure.
    {
        const abi = wabt.component.adapter.abi;
        const fast_core_exports = probeCoreExports(stripped_core) catch CoreExports{
            .memory_name = null,
            .realloc_name = null,
        };
        var expected = std.ArrayList(ExpectedImportSig).empty;
        for (import_shapes.items, 0..) |shape, i| {
            const resolver = abi.TypeResolver{
                .inst_decls = shape.inst_decls,
                .world_decls = decoded.world_decls,
            };
            for (wired_funcs_by_shape[i]) |fn_ref| {
                const lowered = try abi.lowerCoreSigForArch(
                    ar,
                    .{ .func = fn_ref.sig, .resolver = resolver },
                    fast_core_exports.is_memory64,
                );
                try expected.append(ar, .{
                    .module = shape.qualified_name,
                    .field = fn_ref.name,
                    .params = lowered.params,
                    .results = lowered.results,
                });
            }
        }
        try addBuiltinSigs(ar, &expected, core_iface, decoded, fast_core_exports.is_memory64);
        try validateGuestImportSigs(alloc, build_opts, core_iface, expected.items);
    }
    const import_inst_count: u32 = @intCast(imports.items.len);

    // ── #250: declare each guest-defined (exported) resource type.
    //    On the fast path every exported resource is dtor-less (a
    //    destructor forces the shim path above), so the type carries
    //    no destructor. `own`/`borrow` refs in exported func sigs and
    //    the `[export]…` `resource.{new,rep,drop}` intrinsics below
    //    resolve to these slots.
    var exported_resource_type_idx = ResourceMap(u32).empty;
    for (exported_resources) |er| {
        const identity = ResourceIdentity{
            .provider = er.ext_qualified,
            .name = er.name,
        };
        if (exported_resource_type_idx.contains(identity)) continue;
        try types.append(ar, .{ .resource = .{ .destructor = null } });
        try Section.appendType(&order, ar, types.items.len);
        try exported_resource_type_idx.put(ar, identity, comp_type_idx);
        comp_type_idx += 1;
    }

    // ── #248/#250: resolve resource built-in intrinsic imports
    //    (`[resource-drop|new|rep]<R>`). Import-side intrinsics group
    //    by the import shape whose bundle feeds the main core module;
    //    export-side intrinsics (`[export]<iface>` module) operate on
    //    a guest-defined resource and resolve to the exported resource
    //    type declared above.
    const intrinsics = try collectResourceIntrinsics(ar, core_iface);
    // #251: validate the intrinsics' declared core import sigs against
    // their fixed canonical-ABI shapes before wiring them.
    try validateResourceIntrinsicSigs(alloc, ar, build_opts, core_iface, intrinsics);
    const parts = try partitionResourceIntrinsics(ar, intrinsics, exported_resources);
    const intrinsics_by_shape = try resolveResourceIntrinsicsByShape(
        ar,
        parts.import_side,
        import_shapes.items,
        &resource_registry,
        &import_inst_idx_for,
    );
    const export_groups = try groupExportSideByModule(ar, parts.export_side);
    // Resource-name → component type idx of the alias from its
    // providing import instance. Shared across the intrinsic canons
    // emitted in Phase 2.5.
    var intrinsic_resource_alias = ResourceMap(u32).empty;

    // ── Phase 2.5: wire each imported func through to the core wasm.
    //
    // Per imported func, emit (in this order):
    //   * `alias instance_export sort=.func` from the import instance,
    //     producing a component-level func indexspace slot;
    //   * `canon lower` of that component func into a core func.
    //
    // Then, per import that contributed funcs, emit a
    // `core_instance.exports` inline-exports bundle keyed by the func's
    // canonical method-encoded name (e.g. `[constructor]fields`). The
    // bundle's core-instance index is later referenced by the main
    // core-module instantiation's `(with …)` args, completing the
    // wire-up.
    //
    // `canon.lower.opts` is intentionally empty for now; wiring
    // memory + cabi_realloc opts is tracked under #203 (it requires
    // the wasm-tools shim/fixup trampoline pattern to break the
    // forward-reference cycle between the lowers and the main core
    // instance's exports).
    var comp_func_idx: u32 = 0;
    var core_func_idx: u32 = 0;
    // Per-import bundles, by import-shape index. `null` when the
    // import has no funcs to lower.
    const Bundle = struct { core_inst_idx: u32 };
    var bundles_by_shape = try ar.alloc(?Bundle, import_shapes.items.len);
    for (bundles_by_shape) |*b| b.* = null;

    for (import_shapes.items, 0..) |shape, i| {
        const wired = wired_funcs_by_shape[i];
        const drops = intrinsics_by_shape[i];
        if (wired.len == 0 and drops.len == 0) continue;
        const import_inst_idx = shape.instanceIdx(i);
        // 1. alias.instance_export(.func) per imported func.
        const fn_comp_func_idx_base = comp_func_idx;
        for (wired) |fn_ref| {
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .func,
                .instance_idx = import_inst_idx,
                .name = fn_ref.name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            comp_func_idx += 1;
        }
        // 2. canon.lower per imported func.
        const lowered_core_func_idx_base = core_func_idx;
        for (wired, 0..) |_, fi| {
            try canons.append(ar, .{ .lower = .{
                .func_idx = fn_comp_func_idx_base + @as(u32, @intCast(fi)),
                .opts = &.{},
            } });
            core_func_idx += 1;
        }
        if (wired.len > 0) {
            try order.append(ar, .{
                .kind = .canon,
                .start = @intCast(canons.items.len - wired.len),
                .count = @intCast(wired.len),
            });
        }

        // 2.5. #248: resource built-in intrinsics for this namespace.
        //   Each `[resource-drop|new|rep]<R>` gets a resource-type
        //   alias from its providing import instance plus a `canon
        //   resource.{drop,new,rep}` core func. These need no canon
        //   opts, so they slot cleanly into the fast path; the bundle
        //   below exposes each under its canonical field name.
        const intrinsic_core_idxs = try ar.alloc(u32, drops.len);
        for (drops, 0..) |d, di| {
            const type_idx = intrinsic_resource_alias.get(d.resource) orelse blk: {
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .type,
                    .instance_idx = d.owner_inst_idx.?,
                    .name = d.resource.name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = comp_type_idx;
                comp_type_idx += 1;
                try intrinsic_resource_alias.put(ar, d.resource, idx);
                break :blk idx;
            };
            try canons.append(ar, d.kind.canon(type_idx));
            try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
            intrinsic_core_idxs[di] = core_func_idx;
            core_func_idx += 1;
        }

        // 3. core_instance.exports bundle for this import.
        const bundle_exports = try ar.alloc(ctypes.CoreInlineExport, wired.len + drops.len);
        for (wired, 0..) |fn_ref, fi| {
            bundle_exports[fi] = .{
                .name = fn_ref.name,
                .sort_idx = .{
                    .sort = .func,
                    .idx = lowered_core_func_idx_base + @as(u32, @intCast(fi)),
                },
            };
        }
        for (drops, 0..) |d, di| {
            bundle_exports[wired.len + di] = .{
                .name = d.field,
                .sort_idx = .{ .sort = .func, .idx = intrinsic_core_idxs[di] },
            };
        }
        try core_instances.append(ar, .{ .exports = bundle_exports });
        bundles_by_shape[i] = .{ .core_inst_idx = @intCast(core_instances.items.len - 1) };
    }

    // ── #250: export-side resource intrinsic bundles. Each
    //    `[export]<iface>` module the guest imports from gets one
    //    bundle of `canon resource.{new,rep,drop} <exported R type>`
    //    core funcs, fed to the main instance under that module name
    //    so the guest's own handle-management imports are satisfied.
    var builtin_args = std.ArrayList(ctypes.CoreInstantiateArg).empty;
    for (export_groups) |group| {
        const bundle_exports = try ar.alloc(ctypes.CoreInlineExport, group.len);
        for (group, 0..) |it, gi| {
            const type_idx = exported_resource_type_idx.get(it.resource).?;
            try canons.append(ar, it.kind.canon(type_idx));
            try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
            bundle_exports[gi] = .{
                .name = it.field,
                .sort_idx = .{ .sort = .func, .idx = core_func_idx },
            };
            core_func_idx += 1;
        }
        try addCoreImports(ar, &core_instances, &builtin_args, group[0].module, bundle_exports);
    }

    var world_types = try initInterfaceTypes(ar, .{
        .ar = ar,
        .types = &types,
        .aliases = &aliases,
        .order = &order,
        .next_idx = &comp_type_idx,
    }, decoded, &import_inst_idx_for);
    try defineExportedResources(&world_types, decoded, &exported_resource_type_idx);

    // ── P3 async-intrinsic bundles (cataggar/wabt#263).
    //    Synthetic intrinsic import modules the guest core uses for the
    //    component-model async built-ins, each wired to `canon` core funcs
    //    in a bundle fed to the main instance under the module name —
    //    mirroring the resource-intrinsic bundles above but keyed by the
    //    synthetic module rather than an imported interface. The bundle +
    //    canons must precede the main instance so its `(with …)` arg can
    //    reference the bundle.
    //
    //    Handled now: `[task-return]<export>` → `canon task.return`;
    //    `[stream]stream<T>` → `canon stream.{new,drop-readable,drop-
    //    writable}` over a hoisted `(stream T)` type; `[future]future<T>`
    //    → `canon future.{new,drop-readable,drop-writable}` over a hoisted
    //    `(future T)` type. Ops needing `(memory)`/`(realloc)` opts
    //    (`stream.read`/`.write`, `future.read`/`.write`,
    //    `error-context.*`) require the main instance's memory — a
    //    forward-reference that needs the shim/fixup path — and are
    //    rejected here with `error.UnsupportedAsyncIntrinsic`.
    {
        // Group intrinsic imports by synthetic module (preserving first-
        // seen order); a module like `[stream]stream<u8>` carries several
        // fields (`new`, `drop-writable`, …) that share one bundle.
        const FastAsyncField = struct {
            name: []const u8,
            sig: ?core_imports.FuncSig = null,
        };
        const ModuleGroup = struct {
            module: []const u8,
            fields: std.ArrayList(FastAsyncField),
        };
        var groups = std.ArrayList(ModuleGroup).empty;
        for (core_iface.imports) |im| {
            if (!isAsyncIntrinsic(im)) continue;
            var gi: ?usize = null;
            for (groups.items, 0..) |grp, k| {
                if (std.mem.eql(u8, grp.module, im.module_name)) {
                    gi = k;
                    break;
                }
            }
            if (gi == null) {
                try groups.append(ar, .{ .module = try ar.dupe(u8, im.module_name), .fields = .empty });
                gi = groups.items.len - 1;
            }
            var dup_sig: ?core_imports.FuncSig = null;
            if (im.sig) |s| {
                dup_sig = .{
                    .params = try ar.dupe(wabt.types.ValType, s.params),
                    .results = try ar.dupe(wabt.types.ValType, s.results),
                };
            }
            try groups.items[gi.?].fields.append(ar, .{
                .name = try ar.dupe(u8, im.field_name),
                .sig = dup_sig,
            });
        }

        // `stream<T>` spec → component `(stream T)` type idx (shared by all
        // canons over the same element type).
        var stream_type_idx = std.StringHashMapUnmanaged(u32).empty;
        // `future<T>` spec → component `(future T)` type idx (same sharing).
        var future_type_idx = std.StringHashMapUnmanaged(u32).empty;
        var fast_context_ty: ?ctypes.CoreValType = null;

        for (groups.items) |grp| {
            var bundle_exports = std.ArrayList(ctypes.CoreInlineExport).empty;

            if (std.mem.startsWith(u8, grp.module, "[task-return]") or
                std.mem.startsWith(u8, grp.module, export_intrinsic_prefix))
            {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (try taskReturnRef(ar, grp.module, field)) |export_ref| blk: {
                        const results = try taskReturnResults(ar, &world_types, decoded, export_ref) orelse
                            return error.UnsupportedAsyncIntrinsic;
                        break :blk .{ .task_return = .{ .results = results, .opts = &.{} } };
                    } else parseRootNoMemCanon(field, fe.sig) orelse return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[stream]")) {
                const spec = grp.module["[stream]".len..]; // e.g. `stream<u8>`
                const elem = parseAsyncElement(spec) orelse return error.UnsupportedAsyncIntrinsic;
                const ty_idx = stream_type_idx.get(spec) orelse blk: {
                    try types.append(ar, .{ .stream = .{ .element = elem } });
                    try Section.appendType(&order, ar, types.items.len);
                    const idx = comp_type_idx;
                    comp_type_idx += 1;
                    try stream_type_idx.put(ar, spec, idx);
                    break :blk idx;
                };
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field, "new"))
                        .{ .stream_new = ty_idx }
                    else if (std.mem.eql(u8, field, "drop-readable"))
                        .{ .stream_drop_readable = ty_idx }
                    else if (std.mem.eql(u8, field, "drop-writable"))
                        .{ .stream_drop_writable = ty_idx }
                    else if (parseStreamCancelField(field)) |cc|
                        (if (cc.is_write)
                            ctypes.Canon{ .stream_cancel_write = .{ .type_idx = ty_idx, .is_async = cc.is_async } }
                        else
                            ctypes.Canon{ .stream_cancel_read = .{ .type_idx = ty_idx, .is_async = cc.is_async } })
                    else
                        // `read`/`write` need `(memory)` opts (shim path).
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[future]")) {
                const spec = grp.module["[future]".len..]; // e.g. `future<u8>`
                const elem = parseAsyncElement(spec) orelse return error.UnsupportedAsyncIntrinsic;
                const ty_idx = future_type_idx.get(spec) orelse blk: {
                    try types.append(ar, .{ .future = .{ .element = elem } });
                    try Section.appendType(&order, ar, types.items.len);
                    const idx = comp_type_idx;
                    comp_type_idx += 1;
                    try future_type_idx.put(ar, spec, idx);
                    break :blk idx;
                };
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field, "new"))
                        .{ .future_new = ty_idx }
                    else if (std.mem.eql(u8, field, "drop-readable"))
                        .{ .future_drop_readable = ty_idx }
                    else if (std.mem.eql(u8, field, "drop-writable"))
                        .{ .future_drop_writable = ty_idx }
                    else if (parseStreamCancelField(field)) |cc|
                        (if (cc.is_write)
                            ctypes.Canon{ .future_cancel_write = .{ .type_idx = ty_idx, .is_async = cc.is_async } }
                        else
                            ctypes.Canon{ .future_cancel_read = .{ .type_idx = ty_idx, .is_async = cc.is_async } })
                    else
                        // `read`/`write` need `(memory)` opts (shim path).
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[waitable-set]")) {
                // `new` / `drop` are no-memory; `wait`/`poll` need
                // `(memory)` opts and so only reach the shim/fixup path.
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field, "new"))
                        .waitable_set_new
                    else if (std.mem.eql(u8, field, "drop"))
                        .waitable_set_drop
                    else
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[waitable]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    if (!std.mem.eql(u8, field, "join")) return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, .waitable_join);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[backpressure]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field, "inc"))
                        .backpressure_inc
                    else if (std.mem.eql(u8, field, "dec"))
                        .backpressure_dec
                    else
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[task]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    if (!std.mem.eql(u8, field, "cancel")) return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, .task_cancel);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[subtask]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field, "drop"))
                        .subtask_drop
                    else if (std.mem.eql(u8, field, "cancel"))
                        .{ .subtask_cancel = false }
                    else if (std.mem.eql(u8, field, "cancel-async"))
                        .{ .subtask_cancel = true }
                    else
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[context]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const cf = parseContextField(field, fe.sig) orelse return error.UnsupportedAsyncIntrinsic;
                    if (fast_context_ty) |prev| {
                        if (prev != cf.ty) return error.UnsupportedAsyncIntrinsic;
                    } else {
                        fast_context_ty = cf.ty;
                    }
                    const canon: ctypes.Canon = if (cf.is_set)
                        .{ .context_set = .{ .ty = cf.ty, .slot = cf.slot } }
                    else
                        .{ .context_get = .{ .ty = cf.ty, .slot = cf.slot } };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[yield]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    // Component Model #716 removed `cancellable` from `thread.yield`.
                    if (!std.mem.eql(u8, field, "yield")) return error.UnsupportedAsyncIntrinsic;
                    const canon: ctypes.Canon = .{ .thread_yield = false };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.startsWith(u8, grp.module, "[thread]")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const ti = parseThreadField(field, false) orelse return error.UnsupportedAsyncIntrinsic;
                    if (!ti.matchesDirectSig(fe.sig)) return error.UnsupportedAsyncIntrinsic;
                    const canon = ti.toDirectCanon() orelse return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else if (std.mem.eql(u8, grp.module, "$root")) {
                for (grp.fields.items) |fe| {
                    const field = fe.name;
                    const canon: ctypes.Canon = if (parseThreadField(field, true)) |ti| blk: {
                        if (!ti.matchesDirectSig(fe.sig)) return error.UnsupportedAsyncIntrinsic;
                        break :blk ti.toDirectCanon() orelse return error.UnsupportedAsyncIntrinsic;
                    } else if (parseRootContextField(field, fe.sig)) |cf| blk: {
                        if (fast_context_ty) |prev| {
                            if (prev != cf.ty) return error.UnsupportedAsyncIntrinsic;
                        } else {
                            fast_context_ty = cf.ty;
                        }
                        break :blk if (cf.is_set)
                            ctypes.Canon{ .context_set = .{ .ty = cf.ty, .slot = cf.slot } }
                        else
                            ctypes.Canon{ .context_get = .{ .ty = cf.ty, .slot = cf.slot } };
                    } else if (parseRootNoMemCanon(field, fe.sig)) |dc|
                        dc
                    else
                        return error.UnsupportedAsyncIntrinsic;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    try bundle_exports.append(ar, .{ .name = field, .sort_idx = .{ .sort = .func, .idx = core_func_idx } });
                    core_func_idx += 1;
                }
            } else {
                // `[error-context]` (always needs the shim path for its
                // memory ops): not wired in this no-shim path.
                return error.UnsupportedAsyncIntrinsic;
            }

            try addCoreImports(ar, &core_instances, &builtin_args, grp.module, bundle_exports.items);
        }
    }

    // ── Main core_module + main core_instance.instantiate.
    //
    // The main instance's index in the core-instance indexspace is
    // `main_core_inst_idx`, which equals the number of inline-exports
    // bundles emitted in Phase 2.5. The `(with …)` args feed each
    // bundle into the core module under the import's qualified name.
    try order.append(ar, .{ .kind = .core_module, .start = 0, .count = 1 });

    var main_args = std.ArrayList(ctypes.CoreInstantiateArg).empty;
    for (import_shapes.items, 0..) |shape, i| {
        if (bundles_by_shape[i]) |b| {
            try main_args.append(ar, .{
                .name = shape.qualified_name,
                .instance_idx = b.core_inst_idx,
            });
        }
    }
    try main_args.appendSlice(ar, builtin_args.items);
    try checkArgs(alloc, build_opts, core_iface, core_instances.items, main_args.items);
    try core_instances.append(ar, .{ .instantiate = .{
        .module_idx = 0,
        .args = try main_args.toOwnedSlice(ar),
    } });
    const main_core_inst_idx: u32 = @intCast(core_instances.items.len - 1);
    // One contiguous `.core_instance` section covering bundles + main.
    try order.append(ar, .{
        .kind = .core_instance,
        .start = 0,
        .count = @intCast(core_instances.items.len),
    });

    // ── Phase 3: lift the exported functions. Interfaces are exported
    //    after that, by `exportInterfaces`.
    const CapturedFunc = struct {
        func_type_idx: u32,
        core_func_alias_idx: u32,
        lift_kind: ExportLiftKind,
        callback_core_idx: ?u32,
        post_return_core_idx: ?u32,
    };
    var captured_funcs = std.ArrayList(CapturedFunc).empty;
    // Core-func index counter is shared with Phase 2.5: `canon.lower`
    // bumped it once per imported func, and now each
    // `.alias instance_export` with `sort = .{.core = .func}` bumps it
    // once per exported func. Together they keep the core-func
    // indexspace strictly positional across both phases. The component
    // func indexspace (`comp_func_idx`) is likewise carried over —
    // Phase 2.5's func aliases already populated indices `0..M-1`, so
    // the lifts emitted here land at `M..M+exported_funcs-1`.

    for (decoded.externs, 0..) |ext, ext_idx| {
        if (!ext.is_export) continue;
        const lift_resolver = component_abi.TypeResolver{
            .inst_decls = ext.inst_decls,
            .world_decls = decoded.world_decls,
        };
        for (ext.funcs, 0..) |fn_ref, fn_idx| {
            const func_type_idx = try world_types.funcType(ext_idx, fn_idx);
            const core_func_export_name = try std.fmt.allocPrint(ar, "{s}#{s}", .{ ext.qualified_name, fn_ref.name });
            const selected = try selectExportLift(
                ar,
                alloc,
                build_opts,
                &core,
                core_func_export_name,
                .{ .func = fn_ref.sig, .resolver = lift_resolver },
                export_core_info.is_memory64,
            );
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .func },
                .instance_idx = main_core_inst_idx,
                .name = selected.core_name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            const cf_idx = core_func_idx;
            core_func_idx += 1;
            const callback_core_idx: ?u32 = if (selected.callback_name) |name| blk: {
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .{ .core = .func },
                    .instance_idx = main_core_inst_idx,
                    .name = name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = core_func_idx;
                core_func_idx += 1;
                break :blk idx;
            } else null;
            const post_return_core_idx: ?u32 = if (selected.post_return_name) |name| blk: {
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .{ .core = .func },
                    .instance_idx = main_core_inst_idx,
                    .name = name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = core_func_idx;
                core_func_idx += 1;
                break :blk idx;
            } else null;

            try captured_funcs.append(ar, .{
                .func_type_idx = func_type_idx,
                .core_func_alias_idx = cf_idx,
                .lift_kind = selected.kind,
                .callback_core_idx = callback_core_idx,
                .post_return_core_idx = post_return_core_idx,
            });
        }
    }

    // ── Top-level world func exports (`named_func`). Capture each like
    //    an interface export func — append its component func type and
    //    alias the guest's core export — but emit a top-level func
    //    export (not an instance) further below. The core export name
    //    convention is the plain func name (documented in the README).
    const CapturedTopFunc = struct {
        name: []const u8,
        func_type_idx: u32,
        core_func_alias_idx: u32,
        lift_kind: ExportLiftKind,
        callback_core_idx: ?u32,
        post_return_core_idx: ?u32,
    };
    var captured_top_funcs = std.ArrayList(CapturedTopFunc).empty;
    for (decoded.func_externs) |fext| {
        // Only exported top-level funcs whose signature is composed entirely of
        // no-memory inline scalar primitives (and stays within the
        // canonical flat-param/result limits) ride the fast path. For any other
        // func, the shim path was selected above.
        try types.append(ar, .{ .func = fext.sig });
        try Section.appendType(&order, ar, types.items.len);
        const func_type_idx = comp_type_idx;
        comp_type_idx += 1;

        const selected = try selectExportLift(
            ar,
            alloc,
            build_opts,
            &core,
            fext.name,
            .{ .func = fext.sig, .resolver = .{
                .inst_decls = &.{},
                .world_decls = decoded.world_decls,
            } },
            export_core_info.is_memory64,
        );
        try aliases.append(ar, .{ .instance_export = .{
            .sort = .{ .core = .func },
            .instance_idx = main_core_inst_idx,
            .name = selected.core_name,
        } });
        try Section.appendAlias(&order, ar, aliases.items.len);
        const cf_idx = core_func_idx;
        core_func_idx += 1;
        const callback_core_idx: ?u32 = if (selected.callback_name) |name| blk: {
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .func },
                .instance_idx = main_core_inst_idx,
                .name = name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            const idx = core_func_idx;
            core_func_idx += 1;
            break :blk idx;
        } else null;
        const post_return_core_idx: ?u32 = if (selected.post_return_name) |name| blk: {
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .func },
                .instance_idx = main_core_inst_idx,
                .name = name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            const idx = core_func_idx;
            core_func_idx += 1;
            break :blk idx;
        } else null;

        try captured_top_funcs.append(ar, .{
            .name = fext.name,
            .func_type_idx = func_type_idx,
            .core_func_alias_idx = cf_idx,
            .lift_kind = selected.kind,
            .callback_core_idx = callback_core_idx,
            .post_return_core_idx = post_return_core_idx,
        });
    }

    // ── Canon lifts and instance exprs: appended to flat lists,
    //    section_order entries appended after.
    const lifts_start: u32 = @intCast(canons.items.len);
    for (captured_funcs.items) |cf| {
        const opts = try buildFastLiftOpts(
            ar,
            cf.lift_kind,
            cf.callback_core_idx,
            cf.post_return_core_idx,
        );
        try canons.append(ar, .{ .lift = .{
            .core_func_idx = cf.core_func_alias_idx,
            .type_idx = cf.func_type_idx,
            .opts = opts,
        } });
    }
    // Lift the captured top-level func exports into the same canon
    // batch (after the interface export lifts, so their component func
    // indices follow contiguously — see the export emit loop below).
    for (captured_top_funcs.items) |cf| {
        const opts = try buildFastLiftOpts(
            ar,
            cf.lift_kind,
            cf.callback_core_idx,
            cf.post_return_core_idx,
        );
        try canons.append(ar, .{ .lift = .{
            .core_func_idx = cf.core_func_alias_idx,
            .type_idx = cf.func_type_idx,
            .opts = opts,
        } });
    }
    const lifts_count: u32 = @as(u32, @intCast(canons.items.len)) - lifts_start;
    if (lifts_count > 0) {
        try order.append(ar, .{ .kind = .canon, .start = lifts_start, .count = lifts_count });
    }

    var nested_components = std.ArrayList(*ctypes.Component).empty;
    comp_func_idx += try exportInterfaces(
        ar,
        &world_types,
        decoded.externs,
        comp_func_idx,
        import_inst_count,
        &nested_components,
        &instances,
        &exports,
    );

    // ── Top-level func exports: one component-level `export "<name>"
    //    (func …)` per captured top-level func. Their lifted component
    //    func indices follow the interface export funcs contiguously
    //    (`comp_func_idx` was left at the first free slot by the loop
    //    above, and the top-level lifts were appended to the canon
    //    batch after the interface lifts).
    for (captured_top_funcs.items) |cf| {
        const cfi = comp_func_idx;
        comp_func_idx += 1;
        try exports.append(ar, .{
            .name = cf.name,
            // `idx = 0` placeholder → the writer emits the un-ascribed
            // export form, deriving the func type from `sort_idx`.
            .desc = .{ .func = 0 },
            .sort_idx = .{ .sort = .func, .idx = cfi },
        });
    }

    if (exports.items.len > 0) {
        try order.append(ar, .{ .kind = .@"export", .start = 0, .count = @intCast(exports.items.len) });
    }

    var comp: ctypes.Component = .{
        .core_modules = core_modules,
        .core_instances = try core_instances.toOwnedSlice(ar),
        .core_types = &.{},
        .components = try nested_components.toOwnedSlice(ar),
        .instances = try instances.toOwnedSlice(ar),
        .aliases = try aliases.toOwnedSlice(ar),
        .types = try types.toOwnedSlice(ar),
        .canons = try canons.toOwnedSlice(ar),
        .imports = try imports.toOwnedSlice(ar),
        .exports = try exports.toOwnedSlice(ar),
        .section_order = try order.toOwnedSlice(ar),
    };
    if (coreExportsFunc(stripped_core, "_initialize") catch false) try appendInitialize(ar, &comp, main_core_inst_idx);
    return writer.encode(alloc, &comp);
}

/// `(module (import "" "" (func)) (start 0))`
const initialize_module = "\x00asm\x01\x00\x00\x00" ++
    "\x01\x04\x01\x60\x00\x00" ++
    "\x02\x05\x01\x00\x00\x00\x00" ++
    "\x08\x01\x00";

/// Run the main module's `_initialize`, which calls the constructors of C and C++ code, as the last
/// step of instantiating `comp`. The main module's own start function would be too early, because its
/// imports are not wired up yet. This is also what `wit-component` does.
pub fn appendInitialize(ar: std.mem.Allocator, comp: *ctypes.Component, main_core_inst_idx: u32) !void {
    var core_func_count: u32 = 0;
    for (comp.canons) |canon| {
        if (canon != .lift) core_func_count += 1;
    }
    for (comp.aliases) |alias| switch (alias) {
        .instance_export => |ie| {
            if (ie.sort == .core and ie.sort.core == .func) core_func_count += 1;
        },
        else => {},
    };
    const module_idx: u32 = @intCast(comp.core_modules.len);
    const alias_idx: u32 = @intCast(comp.aliases.len);
    const bundle_idx: u32 = @intCast(comp.core_instances.len);

    comp.core_modules = try std.mem.concat(ar, ctypes.CoreModule, &.{
        comp.core_modules, &.{.{ .data = initialize_module }},
    });
    comp.aliases = try std.mem.concat(ar, ctypes.Alias, &.{ comp.aliases, &.{.{ .instance_export = .{
        .sort = .{ .core = .func },
        .instance_idx = main_core_inst_idx,
        .name = "_initialize",
    } }} });
    const bundle = try ar.dupe(ctypes.CoreInlineExport, &.{
        .{ .name = "", .sort_idx = .{ .sort = .func, .idx = core_func_count } },
    });
    const args = try ar.dupe(ctypes.CoreInstantiateArg, &.{.{ .name = "", .instance_idx = bundle_idx }});
    comp.core_instances = try std.mem.concat(ar, ctypes.CoreInstanceExpr, &.{ comp.core_instances, &.{
        .{ .exports = bundle },
        .{ .instantiate = .{ .module_idx = module_idx, .args = args } },
    } });
    comp.section_order = try std.mem.concat(ar, ctypes.SectionEntry, &.{ comp.section_order.?, &.{
        .{ .kind = .core_module, .start = module_idx, .count = 1 },
        .{ .kind = .alias, .start = alias_idx, .count = 1 },
        .{ .kind = .core_instance, .start = bundle_idx, .count = 2 },
    } });
}

/// Shim/fixup path of `buildComponent`: emitted when at least one
/// imported func needs `(memory)` + `(realloc)` canon-lower opts to
/// lower its string / list / multi-result params or results
/// (cataggar/wabt#203), a guest-defined resource has a destructor
/// (#250), or the guest imports a memory-opt P3 async intrinsic
/// (`stream.read`/`.write`, `error-context.new`/`.debug-message` — #263).
/// All three share the same forward-reference cycle (the canon needs
/// main's `memory`/`realloc`, but main needs the canon's core func as a
/// `(with …)` arg) and are broken with the same trampoline pattern.
///
/// The forward-reference cycle — canon.lower needs the main
/// instance's `memory` / `cabi_realloc` exports, but the main
/// instance needs the lowered funcs as `(with …)` args — is broken
/// with the wasm-tools shim/fixup trampoline pattern:
///
///   1. `shim` core module exposes one trapping trampoline per
///      lowered func, all `call_indirect`-ing through a funcref
///      table also exported as `$imports`.
///   2. Instantiate shim. Per-import shim-stub bundles bind the
///      main module's imports to the shim's stubs by canonical
///      method name (`[constructor]fields`, `[method]fields.append`,
///      …).
///   3. Instantiate main with those bundles as `(with …)` args.
///      Main's `memory` + `cabi_realloc` are now reachable.
///   4. Alias main's memory and cabi_realloc, then emit
///      `canon.lower` per wired func with the opts pointing at them.
///   5. `fixup` core module has an active element segment that
///      populates the shim's `$imports` table from offset 0 with
///      the lowered funcs.
///   6. Instantiate fixup with `(with "" <bundle of lowered funcs +
///      shim.$imports>)`. The active elem fires on instantiation,
///      patching every shim stub to call the real lowered func.
///
/// Cross-iface handle refs in imported func sigs are rebased
/// before the body is transplanted: each `alias outer (type 1 K)`
/// in the body resolves into the metadata's world body at slot K,
/// which (when the encoder emitted it for a `use src.{T};` clause,
/// the only case currently in scope) is an
/// `alias instance_export sort=type inst=I name=N`. The wrapping
/// component emits a matching top-level
/// `alias instance_export sort=type, instance_idx=<wrapping inst
/// for I>, name=N`, then the body's outer-alias is rewritten to
/// point at that new top-level slot (cataggar/wabt#206). The "K
/// resolves to a direct typedef" case is currently passed through
/// unchanged — the wabt encoder doesn't produce it.
fn buildComponentShimFixup(
    alloc: std.mem.Allocator,
    ar: std.mem.Allocator,
    decoded: metadata_decode.DecodedWorld,
    stripped_core: []const u8,
    build_opts: BuildComponentOptions,
    core: *core_imports.Owned,
    export_core_info: CoreExports,
) ![]u8 {
    const core_iface = core.interface;
    const abi = wabt.component.adapter.abi;
    const shim_mod = wabt.component.adapter.shim;
    const fixup_mod = wabt.component.adapter.fixup;
    const wtypes = wabt.types;

    const core_exports = try probeCoreExports(stripped_core);

    // The functions that the world itself imports or exports are handled like
    // those of two more interfaces, which come last.
    const externs = try decoded.externsWithRoot(ar);

    // ── Phase 1: re-collect import shapes (same as the fast path).
    const resource_registry = try ResourceRegistry.init(ar, decoded);
    var import_shapes = std.ArrayList(ImportShape).empty;
    for (externs) |ext| {
        if (ext.is_export) continue;
        var rs = std.ArrayList([]const u8).empty;
        for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| try rs.append(ar, name),
            else => {},
        };
        if (rs.items.len == 0 and ext.funcs.len == 0 and !instProvidesType(ext.inst_decls)) continue;
        const owned = try rs.toOwnedSlice(ar);
        try import_shapes.append(ar, .{
            .qualified_name = ext.qualified_name,
            .resources = owned,
            .funcs = ext.funcs,
            .ext_slots = ext.type_slots,
            .inst_decls = ext.inst_decls,
            .attributes = ext.attributes,
        });
    }
    try ImportShape.addVersions(ar, &import_shapes, core_iface, build_opts.string_encodings);

    // ── Phase 2: classify each imported func + compute its lowered
    //    core signature. A func is "wired" (gets a canon.lower +
    //    shim slot) iff its body lift would be valid — i.e. its sig
    //    doesn't reach types that the instance-type body's alias
    //    decls bind. The resolver is seeded with the decoded world
    //    decls so outer-aliased compound types (e.g. a cross-iface
    //    `use`d `error-code` variant) resolve to their real
    //    definition; otherwise they'd fall back to scalar-handle and
    //    silently drop required canon-lower opts like `realloc`
    //    (#234). Genuinely unresolvable idxs still fall back to the
    //    scalar-handle shape, which is correct for resource handles.
    //
    //    An async function can be wired twice, for synchronous and for
    //    asynchronous calls.
    const WiredFunc = struct {
        /// The index in the `funcs` of the shape.
        func_idx: u32,
        fn_ref: metadata_decode.FuncRef,
        /// The names of the imports that it is for.
        names: []const []const u8,
        is_async: bool,
        /// See `ExpectedImportSig`.
        async_sig: ?core_imports.FuncSig,
        opts: abi.FuncOpts,
        slot_params: []const wtypes.ValType,
        slot_results: []const wtypes.ValType,
    };
    var wired_by_shape = try ar.alloc([]WiredFunc, import_shapes.items.len);
    var total_wired: u32 = 0;
    for (import_shapes.items, 0..) |shape, i| {
        var list = std.ArrayList(WiredFunc).empty;
        const resolver = abi.TypeResolver{
            .inst_decls = shape.inst_decls,
            .world_decls = decoded.world_decls,
        };
        for (shape.funcs, 0..) |fn_ref, func_idx| {
            // The world has the functions that only the adapter imports, or that are imported from other versions, too.
            const can_be_unused = (build_opts.adapter != null and !shape.isRoot()) or !shape.hasAll();
            if (can_be_unused and !shape.isImported(core_iface, fn_ref.name)) continue;
            var sync_names: std.ArrayList([]const u8) = .empty;
            var async_names: std.ArrayList([]const u8) = .empty;
            var async_sig: ?core_imports.FuncSig = null;
            if (fn_ref.sig.is_async) {
                const sig = try abi.lowerCoreSigForArch(ar, .{ .func = fn_ref.sig, .resolver = resolver }, core_exports.is_memory64);
                async_sig = .{ .params = sig.params, .results = sig.results };
                for (core_iface.imports) |import| {
                    if (!isImportOf(import, shape.qualified_name, fn_ref.name)) continue;
                    const names = if (isAsyncCall(import, sig)) &async_names else &sync_names;
                    try names.append(ar, import.field_name);
                }
            } else try sync_names.append(ar, fn_ref.name);
            for ([_][]const []const u8{ sync_names.items, async_names.items }, [_]bool{ false, true }) |names, is_async| {
                if (names.len == 0) continue;
                var sig = fn_ref.sig;
                sig.is_async = is_async;
                const ftr = abi.FuncTypeRef{ .func = sig, .resolver = resolver };
                const cls = abi.classifyFunc(ftr);
                const lowered = try abi.lowerCoreSigForArch(ar, ftr, core_exports.is_memory64);
                try list.append(ar, .{
                    .func_idx = @intCast(func_idx),
                    .fn_ref = fn_ref,
                    .names = names,
                    .is_async = is_async,
                    .async_sig = if (is_async) null else async_sig,
                    .opts = cls.opts,
                    .slot_params = lowered.params,
                    .slot_results = lowered.results,
                });
            }
        }
        wired_by_shape[i] = try list.toOwnedSlice(ar);
        total_wired += @intCast(wired_by_shape[i].len);
    }

    // ── Phase 2.9: validate the guest's declared core import sigs
    //    against the canonical lowering we're about to provide. A
    //    mismatch (e.g. #244's `error-code` flattened without the
    //    canonical `i64`) would otherwise produce a component that
    //    only fails to link at host load; fail early with a diff.
    {
        var expected = std.ArrayList(ExpectedImportSig).empty;
        for (import_shapes.items, 0..) |shape, i| {
            for (wired_by_shape[i]) |w| for (w.names) |name| try expected.append(ar, .{
                .module = shape.qualified_name,
                .field = name,
                .params = w.slot_params,
                .results = w.slot_results,
                .async_sig = w.async_sig,
            });
        }
        try addBuiltinSigs(ar, &expected, core_iface, decoded, core_exports.is_memory64);
        if (build_opts.adapter) |module| for (module.core.interface.exports) |item| {
            const sig = item.sig orelse continue;
            try expected.append(ar, .{ .module = module.name, .field = item.name, .params = sig.params, .results = sig.results });
        };
        try validateGuestImportSigs(alloc, build_opts, core_iface, expected.items);
    }

    const adapter: ?adapter_mod.adapter.Link = if (build_opts.adapter) |module| try .init(ar, module, core_iface, decoded) else null;
    const adapter_slots: []const shim_mod.Slot = if (adapter) |link| link.slots else &.{};

    // ── #250: guest-defined (exported) resources. Each one with a
    //    destructor needs a shim trampoline slot (sig `(i32)->()`) so
    //    its `(type (resource … (dtor …)))` can reference a core func
    //    before the main module is instantiated; the fixup later
    //    patches that slot to call main's real destructor export.
    const exported_resources = try collectExportedResources(ar, decoded, stripped_core);
    var dtor_resources = std.ArrayList(ExportedResource).empty;
    for (exported_resources) |er| {
        if (er.dtor_export != null) try dtor_resources.append(ar, er);
    }
    const dtor_count: u32 = @intCast(dtor_resources.items.len);

    // ── #263: async-intrinsic analysis. Group the synthetic intrinsic
    //    import modules (`[task-return]<export>`, `[stream]stream<T>`)
    //    and classify each field as no-memory (task.return, stream.new /
    //    drop-readable / drop-writable — direct canons) or memory-opt
    //    (stream.read / .write — need `(memory)`/`(realloc)` opts, so they
    //    route through a shim trampoline like the lowered imports). The
    //    mem-op fields contribute extra shim slots after the dtor slots.
    const AsyncField = struct {
        name: []const u8,
        is_mem_op: bool,
        mem_op_slot: u32 = 0,
        satisfy_core_idx: u32 = 0,
        export_ref: []const u8 = "",
        results: ctypes.FuncType.ResultList = .none,
        is_task_return: bool = false,
        /// For `thread.new-indirect`, the core valtype of the start function's
        /// closure parameter (i32 by default, or i64 under memory64).
        thread_closure_ty: ctypes.CoreValType = .i32,
        /// For `[context]` or `$root` `[context-get/set-N]`, the parsed slot/type.
        context_field: ?ContextField = null,
        /// For non-thread `$root` no-mem intrinsics (`[backpressure-inc]`, etc.).
        direct_canon: ?ctypes.Canon = null,
        /// For mem-op intrinsics of `$root`, `[thread]`, and `[error-context]`
        /// (`thread.new-indirect`, `[waitable-set-wait]`, etc.).
        root_mem_op: RootMemOp = .none,
        /// Resolved `core_types` index for `thread.new-indirect`'s start func type.
        thread_start_type_idx: u32 = 0,
    };
    const AsyncFamily = enum { stream, future, error_context, waitable_set, waitable, backpressure, task, subtask, context, yield, thread, root };
    const AsyncGroup = struct {
        module: []const u8,
        family: AsyncFamily,
        elem: ctypes.ValType,
        export_ref: []const u8,
        fields: []AsyncField,
        stream_type_idx: u32 = 0,
        results: ctypes.FuncType.ResultList = .none,
        /// #280: complex (resource-bearing) element — transcribed
        /// resource-aware at the canon site. Null `elem_slots` ⇒ use `elem`.
        elem_raw: ?ctypes.ValType = null,
        elem_slots: ?[]const metadata_decode.TypeSlot = null,
        /// #302: owning interface qualified name — scopes same-named type
        /// resolution of the element to the right package.
        elem_owner: ?[]const u8 = null,
        string_encoding: ctypes.StringEncoding = .utf8,
    };
    const ptr_ty: wtypes.ValType = if (core_exports.is_memory64) .i64 else .i32;
    const stream_rw_params = [_]wtypes.ValType{ .i32, ptr_ty, ptr_ty };
    const stream_rw_results = [_]wtypes.ValType{ptr_ty};
    const handle_ptr_params = [_]wtypes.ValType{ .i32, ptr_ty };
    const ptrx2_params = [_]wtypes.ValType{ ptr_ty, ptr_ty };
    const i32_results = [_]wtypes.ValType{.i32};
    var async_group_list = std.ArrayList(AsyncGroup).empty;
    var async_memop_slots = std.ArrayList(shim_mod.Slot).empty;
    {
        var modnames = std.ArrayList([]const u8).empty;
        var modfields = std.ArrayList(std.ArrayList([]const u8)).empty;
        for (core_iface.imports) |im| {
            if (!isAsyncIntrinsic(im)) continue;
            var gi: ?usize = null;
            for (modnames.items, 0..) |m, k| if (std.mem.eql(u8, m, im.module_name)) {
                gi = k;
                break;
            };
            if (gi == null) {
                try modnames.append(ar, try ar.dupe(u8, im.module_name));
                try modfields.append(ar, .empty);
                gi = modnames.items.len - 1;
            }
            try modfields.items[gi.?].append(ar, try ar.dupe(u8, im.field_name));
        }
        for (modnames.items, 0..) |module, mi| {
            const fsrc = modfields.items[mi].items;
            const fields = try ar.alloc(AsyncField, fsrc.len);
            if (std.mem.startsWith(u8, module, "[task-return]") or
                std.mem.startsWith(u8, module, export_intrinsic_prefix))
            {
                for (fsrc, 0..) |f, k| {
                    if (try taskReturnRef(ar, module, f)) |export_ref| {
                        // #280: a result whose lowering touches memory (string/list,
                        // e.g. http's `result<response, error-code>`) makes task.return
                        // a mem-op needing `(memory)` — routed via the shim/fixup like
                        // stream.write. A flat result (e.g. wasi:cli/run) stays no-mem.
                        const needs_mem = taskReturnNeedsMemory(externs, decoded.world_decls, export_ref);
                        fields[k] = .{
                            .name = f,
                            .is_mem_op = needs_mem,
                            .export_ref = export_ref,
                            .is_task_return = true,
                        };
                        if (needs_mem) {
                            fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                            var params: []const wtypes.ValType = &.{};
                            var results: []const wtypes.ValType = &.{};
                            for (core_iface.imports) |im2| {
                                if (im2.kind != .func) continue;
                                if (!std.mem.eql(u8, im2.module_name, module)) continue;
                                if (!std.mem.eql(u8, im2.field_name, f)) continue;
                                if (im2.sig) |s| {
                                    params = s.params;
                                    results = s.results;
                                }
                                break;
                            }
                            try async_memop_slots.append(ar, .{ .params = params, .results = results });
                        }
                    } else {
                        const sig = for (core_iface.imports) |im2| {
                            if (im2.kind == .func and
                                std.mem.eql(u8, im2.module_name, module) and
                                std.mem.eql(u8, im2.field_name, f))
                                break im2.sig;
                        } else null;
                        fields[k] = .{
                            .name = f,
                            .is_mem_op = false,
                            .direct_canon = parseRootNoMemCanon(f, sig) orelse
                                return error.UnsupportedAsyncIntrinsic,
                        };
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .root,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[stream]")) {
                const re = (try resolveElemSpec(ar, externs, build_opts, module["[stream]".len..])) orelse
                    return error.UnsupportedAsyncIntrinsic;
                for (fsrc, 0..) |f, k| {
                    const mem_op = std.mem.eql(u8, f, "read") or std.mem.eql(u8, f, "write") or
                        std.mem.eql(u8, f, "read-async") or std.mem.eql(u8, f, "write-async");
                    const no_mem = std.mem.eql(u8, f, "new") or
                        std.mem.eql(u8, f, "drop-readable") or std.mem.eql(u8, f, "drop-writable") or
                        parseStreamCancelField(f) != null;
                    if (!mem_op and !no_mem) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = mem_op };
                    if (mem_op) {
                        fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                        try async_memop_slots.append(ar, .{ .params = &stream_rw_params, .results = &stream_rw_results });
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .stream,
                    .elem = re.elem,
                    .elem_raw = re.elem_raw,
                    .elem_slots = re.elem_slots,
                    .elem_owner = re.elem_owner,
                    .string_encoding = re.string_encoding,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[future]")) {
                const re = (try resolveElemSpec(ar, externs, build_opts, module["[future]".len..])) orelse
                    return error.UnsupportedAsyncIntrinsic;
                for (fsrc, 0..) |f, k| {
                    const mem_op = std.mem.eql(u8, f, "read") or std.mem.eql(u8, f, "write") or
                        std.mem.eql(u8, f, "read-async") or std.mem.eql(u8, f, "write-async");
                    const no_mem = std.mem.eql(u8, f, "new") or
                        std.mem.eql(u8, f, "drop-readable") or std.mem.eql(u8, f, "drop-writable") or
                        parseStreamCancelField(f) != null;
                    if (!mem_op and !no_mem) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = mem_op };
                    if (mem_op) {
                        fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                        // future.read/write lower to (handle, ptr)->i32 — no
                        // count param (a future carries a single value).
                        try async_memop_slots.append(ar, .{ .params = &handle_ptr_params, .results = &i32_results });
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .future,
                    .elem = re.elem,
                    .elem_raw = re.elem_raw,
                    .elem_slots = re.elem_slots,
                    .elem_owner = re.elem_owner,
                    .string_encoding = re.string_encoding,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.eql(u8, module, "[error-context]")) {
                for (fsrc, 0..) |f, k| {
                    // new(ptr,len)->handle and debug-message(handle,retptr)
                    // read/write guest memory → mem-op; drop is no-memory.
                    const is_new = std.mem.eql(u8, f, "new");
                    const is_dm = std.mem.eql(u8, f, "debug-message");
                    const is_drop = std.mem.eql(u8, f, "drop");
                    if (!is_new and !is_dm and !is_drop) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = is_new or is_dm };
                    if (is_new) {
                        fields[k].root_mem_op = .{ .error_context_new = .utf8 };
                        fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                        try async_memop_slots.append(ar, .{ .params = &ptrx2_params, .results = &i32_results });
                    } else if (is_dm) {
                        fields[k].root_mem_op = .{ .error_context_debug_message = .utf8 };
                        fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                        try async_memop_slots.append(ar, .{ .params = &handle_ptr_params, .results = &.{} });
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .error_context,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[waitable-set]")) {
                for (fsrc, 0..) |f, k| {
                    // wait/poll write an event payload to a retptr → mem-op;
                    // new/drop are no-memory.
                    const mem_op = std.mem.eql(u8, f, "wait") or std.mem.eql(u8, f, "poll");
                    const no_mem = std.mem.eql(u8, f, "new") or std.mem.eql(u8, f, "drop");
                    if (!mem_op and !no_mem) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = mem_op };
                    if (mem_op) {
                        fields[k].mem_op_slot = @intCast(async_memop_slots.items.len);
                        // waitable-set.wait/poll lower to (set, event-ptr)->i32.
                        try async_memop_slots.append(ar, .{ .params = &handle_ptr_params, .results = &i32_results });
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .waitable_set,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[waitable]")) {
                for (fsrc, 0..) |f, k| {
                    if (!std.mem.eql(u8, f, "join")) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .waitable,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[backpressure]")) {
                for (fsrc, 0..) |f, k| {
                    if (!std.mem.eql(u8, f, "inc") and !std.mem.eql(u8, f, "dec"))
                        return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .backpressure,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[task]")) {
                for (fsrc, 0..) |f, k| {
                    if (!std.mem.eql(u8, f, "cancel")) return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .task,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[subtask]")) {
                for (fsrc, 0..) |f, k| {
                    if (!std.mem.eql(u8, f, "drop") and
                        !std.mem.eql(u8, f, "cancel") and
                        !std.mem.eql(u8, f, "cancel-async"))
                        return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .subtask,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[context]")) {
                for (fsrc, 0..) |f, k| {
                    var imp_sig: ?core_imports.FuncSig = null;
                    for (core_iface.imports) |im2| {
                        if (im2.kind != .func) continue;
                        if (!std.mem.eql(u8, im2.module_name, module)) continue;
                        if (!std.mem.eql(u8, im2.field_name, f)) continue;
                        imp_sig = im2.sig;
                        break;
                    }
                    const cf = parseContextField(f, imp_sig) orelse return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false, .context_field = cf };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .context,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[yield]")) {
                for (fsrc, 0..) |f, k| {
                    // Component Model #716 removed `cancellable` from `thread.yield`.
                    if (!std.mem.eql(u8, f, "yield"))
                        return error.UnsupportedAsyncIntrinsic;
                    fields[k] = .{ .name = f, .is_mem_op = false };
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = .yield,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else if (std.mem.startsWith(u8, module, "[thread]") or std.mem.eql(u8, module, "$root")) {
                const is_root = std.mem.eql(u8, module, "$root");
                for (fsrc, 0..) |f, k| {
                    var imp_sig: ?core_imports.FuncSig = null;
                    for (core_iface.imports) |im2| {
                        if (im2.kind != .func) continue;
                        if (!std.mem.eql(u8, im2.module_name, module)) continue;
                        if (!std.mem.eql(u8, im2.field_name, f)) continue;
                        imp_sig = im2.sig;
                        break;
                    }
                    if (parseThreadField(f, is_root)) |ti| {
                        if (ti == .new_indirect) {
                            const tbl = findIndirectFunctionTable(&core.module) orelse return error.MissingIndirectFunctionTable;
                            if (tbl.type.elem_type != .funcref) return error.UnsupportedAsyncIntrinsic;
                            const table_addr_ty: wtypes.ValType = if (tbl.is_table64) .i64 else .i32;
                            const s = imp_sig orelse return error.UnsupportedAsyncIntrinsic;
                            if (s.params.len != 2 or s.results.len != 1) return error.UnsupportedAsyncIntrinsic;
                            if (s.params[0] != table_addr_ty or s.results[0] != .i32) return error.UnsupportedAsyncIntrinsic;
                            const closure_ty = toContextCoreValType(s.params[1]) orelse return error.UnsupportedAsyncIntrinsic;
                            const params = try ar.dupe(wtypes.ValType, s.params);
                            const results = try ar.dupe(wtypes.ValType, s.results);
                            fields[k] = .{
                                .name = f,
                                .is_mem_op = true,
                                .mem_op_slot = @intCast(async_memop_slots.items.len),
                                .thread_closure_ty = closure_ty,
                                .root_mem_op = .thread_new_indirect,
                            };
                            try async_memop_slots.append(ar, .{ .params = params, .results = results });
                        } else {
                            if (!ti.matchesDirectSig(imp_sig)) return error.UnsupportedAsyncIntrinsic;
                            fields[k] = .{ .name = f, .is_mem_op = false };
                        }
                    } else if (is_root) {
                        if (parseRootMemOp(f)) |rmo| {
                            const slot: shim_mod.Slot = switch (rmo) {
                                .error_context_new => .{ .params = &ptrx2_params, .results = &i32_results },
                                .error_context_debug_message => .{ .params = &handle_ptr_params, .results = &.{} },
                                else => .{ .params = &handle_ptr_params, .results = &i32_results },
                            };
                            if (!sigEquals(imp_sig, slot.params, slot.results)) return error.UnsupportedAsyncIntrinsic;
                            fields[k] = .{
                                .name = f,
                                .is_mem_op = true,
                                .mem_op_slot = @intCast(async_memop_slots.items.len),
                                .root_mem_op = rmo,
                            };
                            try async_memop_slots.append(ar, slot);
                        } else if (parseRootContextField(f, imp_sig)) |cf| {
                            fields[k] = .{ .name = f, .is_mem_op = false, .context_field = cf };
                        } else if (parseRootNoMemCanon(f, imp_sig)) |dc| {
                            fields[k] = .{ .name = f, .is_mem_op = false, .direct_canon = dc };
                        } else {
                            return error.UnsupportedAsyncIntrinsic;
                        }
                    } else {
                        return error.UnsupportedAsyncIntrinsic;
                    }
                }
                try async_group_list.append(ar, .{
                    .module = module,
                    .family = if (is_root) .root else .thread,
                    .elem = .u8,
                    .export_ref = "",
                    .fields = fields,
                });
            } else {
                // [future] / [waitable-set] / [waitable]
                return error.UnsupportedAsyncIntrinsic;
            }
        }
    }
    const async_groups = try async_group_list.toOwnedSlice(ar);
    const async_memop_count: u32 = @intCast(async_memop_slots.items.len);

    // The built-in functions that wait but need no memory. Only for a wrapper, they get a slot too.
    const thread_globals = threadGlobals(core, core_exports.is_memory64);
    const has_wait_wrappers = thread_globals.stack_pointer or thread_globals.tls_base;
    var wait_fields: std.ArrayList(*AsyncField) = .empty;
    var wait_slots: std.ArrayList(shim_mod.Slot) = .empty;
    if (has_wait_wrappers) for (async_groups) |grp| for (grp.fields) |*field| {
        if (!builtinWaits(grp.module, field.name)) continue;
        if (field.is_mem_op) {
            async_memop_slots.items[field.mem_op_slot].waits = true;
            continue;
        }
        const sig = for (core_iface.imports) |import| {
            if (import.kind == .func and std.mem.eql(u8, import.module_name, grp.module) and
                std.mem.eql(u8, import.field_name, field.name)) break import.sig.?;
        } else unreachable;
        try wait_fields.append(ar, field);
        try wait_slots.append(ar, .{ .params = sig.params, .results = sig.results, .waits = true });
    };

    // Component Model requires all context.get/set slots in a component to
    // share one core value width (either all i32 or all i64).
    {
        var seen_context_ty: ?ctypes.CoreValType = null;
        for (async_groups) |grp| {
            if (grp.family != .context and grp.family != .root) continue;
            for (grp.fields) |field| {
                const cf = field.context_field orelse continue;
                if (seen_context_ty) |prev| {
                    if (prev != cf.ty) return error.UnsupportedAsyncIntrinsic;
                } else {
                    seen_context_ty = cf.ty;
                }
            }
        }
    }

    // Determine whether any lowered import, async mem-op, or lifted export
    // actually requires `$main`'s linear `memory` or `cabi_realloc` export.
    // Pure cooperative-threading modules using `thread.new-indirect` need only
    // `__indirect_function_table` and must not fail when memory/realloc are absent.
    var needs_memory = adapter != null;
    var needs_realloc = false;
    for (wired_by_shape) |wired| for (wired) |w| {
        if (w.opts.memory) needs_memory = true;
        if (w.opts.realloc) needs_realloc = true;
    };
    for (async_groups) |grp| {
        for (grp.fields) |field| {
            if (!field.is_mem_op) continue;
            switch (grp.family) {
                .stream, .future => {
                    needs_memory = true;
                    const is_read = std.mem.eql(u8, field.name, "read") or
                        std.mem.eql(u8, field.name, "read-async");
                    if (is_read and (grp.elem_raw != null or grp.elem == .string))
                        needs_realloc = true;
                },
                .waitable_set => needs_memory = true,
                .error_context, .thread, .root => {
                    if (field.root_mem_op != .thread_new_indirect) needs_memory = true;
                    if (field.root_mem_op == .error_context_debug_message) needs_realloc = true;
                },
                else => {},
            }
        }
    }
    for (externs) |ext| {
        if (!ext.is_export) continue;
        const lift_res = abi.TypeResolver{
            .inst_decls = ext.inst_decls,
            .world_decls = decoded.world_decls,
        };
        for (ext.funcs) |fn_ref| {
            const lo = abi.classifyFuncLift(.{ .func = fn_ref.sig, .resolver = lift_res });
            if (lo.memory) needs_memory = true;
            if (lo.realloc) needs_realloc = true;
        }
    }
    const memory_export_name: ?[]const u8 = if (needs_memory)
        (core_exports.memory_name orelse return error.MissingCoreExportMemory)
    else
        null;
    const realloc_export_name: ?[]const u8 = if (needs_realloc)
        (core_exports.realloc_name orelse return error.MissingCabiRealloc)
    else
        null;

    // ── Phase 3: build shim + fixup core wasm bytes. Slots are the
    //    wired imported funcs followed by one trampoline per dtor'd
    //    exported resource.
    const i32_slot = [_]wtypes.ValType{.i32};
    const shim_slots = try ar.alloc(shim_mod.Slot, total_wired + dtor_count + async_memop_count + adapter_slots.len + wait_slots.items.len);
    {
        var k: usize = 0;
        for (wired_by_shape) |wired| for (wired) |w| {
            shim_slots[k] = .{
                .params = w.slot_params,
                .results = w.slot_results,
                // Only a synchronous call of an async function has this.
                .waits = has_wait_wrappers and w.async_sig != null,
            };
            k += 1;
        };
        var d: usize = 0;
        while (d < dtor_count) : (d += 1) {
            shim_slots[total_wired + d] = .{ .params = &i32_slot, .results = &.{} };
        }
        // #263: async mem-op intrinsic slots follow the dtor slots, in
        // the order assigned during the async analysis above.
        for (async_memop_slots.items, 0..) |slot, j| {
            shim_slots[total_wired + dtor_count + j] = slot;
        }
        @memcpy(shim_slots[total_wired + dtor_count + async_memop_count ..][0..adapter_slots.len], adapter_slots);
        @memcpy(shim_slots[shim_slots.len - wait_slots.items.len ..], wait_slots.items);
    }
    const shim_bytes = try shim_mod.build(ar, shim_slots);
    const fixup_bytes = try fixup_mod.build(ar, shim_slots, thread_globals);

    // ── Phase 4: build the wrapping component AST.
    //
    // core_modules: [main(0), shim(1), fixup(2)]. The adapter comes later.
    var core_modules = std.ArrayList(ctypes.CoreModule).empty;
    try core_modules.appendSlice(ar, &.{ .{ .data = stripped_core }, .{ .data = shim_bytes }, .{ .data = fixup_bytes } });

    var core_instances = std.ArrayList(ctypes.CoreInstanceExpr).empty;
    var shim_core_types = std.ArrayList(ctypes.CoreTypeDef).empty;
    var aliases = std.ArrayList(ctypes.Alias).empty;
    var types = std.ArrayList(ctypes.TypeDef).empty;
    var canons = std.ArrayList(ctypes.Canon).empty;
    var instances = std.ArrayList(ctypes.InstanceExpr).empty;
    var exports = std.ArrayList(ctypes.ExportDecl).empty;
    var imports = std.ArrayList(ctypes.ImportDecl).empty;
    var comp_type_idx: u32 = 0;
    var order = std.ArrayList(ctypes.SectionEntry).empty;
    const Section = struct {
        fn appendType(o: *std.ArrayList(ctypes.SectionEntry), arx: std.mem.Allocator, n: usize) !void {
            try o.append(arx, .{ .kind = .type, .start = @intCast(n - 1), .count = 1 });
        }
        fn appendAlias(o: *std.ArrayList(ctypes.SectionEntry), arx: std.mem.Allocator, n: usize) !void {
            try o.append(arx, .{ .kind = .alias, .start = @intCast(n - 1), .count = 1 });
        }
    };

    // ── Phase 4a: emit instance-type + import per shape using the
    //    metadata's encoded body verbatim where possible. Cross-iface
    //    `alias outer (type 1 K)` decls inside the body reference
    //    slots in the metadata's world body — a scope we don't
    //    reconstruct verbatim in the wrapping component. Rebase
    //    those refs by walking the body, emitting top-level
    //    `alias instance_export sort=type` decls at the wrapping
    //    component level, and rewriting each `alias outer` to
    //    point at the new top-level slot (cataggar/wabt#206).
    //
    // To make the rebase work irrespective of shape iteration order
    // (a body in shape `i` may reference a type owned by shape `j`
    // with `j > i`), populate `import_inst_idx_for` for all shapes
    // first.
    var import_inst_idx_for = std.StringHashMapUnmanaged(u32).empty;
    for (import_shapes.items, 0..) |shape, i| {
        if (!shape.isRoot() and shape.version_of == null) try import_inst_idx_for.put(ar, shape.qualified_name, @intCast(i));
    }

    // World-body resolution tables. The metadata's encoded world
    // body is the outer scope `alias outer (type 1 K)` body refs
    // resolve against.
    //
    // * `world_inst_qname[wii]` — qualified name of the instance
    //   import/export at world-body instance-index slot `wii`.
    // * `world_type_kind[K]`    — kind of the world-body type-index
    //   slot at position K. Only `.alias_instance_export` is
    //   rebased; everything else passes through.
    const WorldTypeKind = union(enum) {
        alias_instance_export: struct { world_inst_idx: u32, name: []const u8 },
        other,
    };
    var world_inst_qname = std.ArrayList([]const u8).empty;
    var world_type_kind = std.ArrayList(WorldTypeKind).empty;
    for (decoded.world_decls) |d| switch (d) {
        .type => try world_type_kind.append(ar, .other),
        .core_type => try world_type_kind.append(ar, .other),
        .alias => |a| switch (a) {
            .instance_export => |ie| if (ie.sort == .type) {
                try world_type_kind.append(ar, .{ .alias_instance_export = .{
                    .world_inst_idx = ie.instance_idx,
                    .name = ie.name,
                } });
            },
            .outer => |o| if (o.sort == .type) {
                try world_type_kind.append(ar, .other);
            },
        },
        inline .import, .@"export" => |ext| switch (ext.desc) {
            .instance => try world_inst_qname.append(ar, ext.name),
            .type => try world_type_kind.append(ar, .other),
            else => {},
        },
    };

    // Cache: `<wrapping_inst_idx>::<name>` → new top-level
    // type-index slot. Reused across shapes — a single source type
    // referenced by multiple downstream bodies emits one alias.
    var rebase_cache = std.StringHashMapUnmanaged(u32).empty;

    const RebaseCtx = struct {
        ar: std.mem.Allocator,
        world_inst_qname: []const []const u8,
        world_type_kind: []const WorldTypeKind,
        import_inst_idx_for: *std.StringHashMapUnmanaged(u32),
        rebase_cache: *std.StringHashMapUnmanaged(u32),
        aliases: *std.ArrayList(ctypes.Alias),
        order: *std.ArrayList(ctypes.SectionEntry),
        comp_type_idx: *u32,

        /// Resolve `(world_inst_idx, name)` to a top-level
        /// type-index slot, emitting the alias if not cached.
        /// Returns `null` if the target's owning iface wasn't
        /// imported into the wrapping component.
        fn rebaseTarget(self: *@This(), wii: u32, name: []const u8) !?u32 {
            if (wii >= self.world_inst_qname.len) return null;
            const src_qname = self.world_inst_qname[wii];
            const wrapping_inst_idx = self.import_inst_idx_for.get(src_qname) orelse return null;
            const cache_key = try std.fmt.allocPrint(self.ar, "{d}::{s}", .{ wrapping_inst_idx, name });
            if (self.rebase_cache.get(cache_key)) |slot| return slot;
            try self.aliases.append(self.ar, .{ .instance_export = .{
                .sort = .type,
                .instance_idx = wrapping_inst_idx,
                .name = name,
            } });
            try self.order.append(self.ar, .{
                .kind = .alias,
                .start = @intCast(self.aliases.items.len - 1),
                .count = 1,
            });
            const slot = self.comp_type_idx.*;
            self.comp_type_idx.* += 1;
            try self.rebase_cache.put(self.ar, cache_key, slot);
            return slot;
        }

        /// Walk `body`, rewriting each cross-iface alias decl to
        /// point at a wrapping-component-scope slot. Returns a
        /// freshly-allocated decl slice with the same length and
        /// the same body-local type-indexspace shape.
        fn rebaseInstDecls(self: *@This(), body: []const ctypes.Decl) ![]ctypes.Decl {
            const out = try self.ar.alloc(ctypes.Decl, body.len);
            for (body, 0..) |d, i| {
                out[i] = blk: switch (d) {
                    .alias => |a| switch (a) {
                        .outer => |o| {
                            if (o.sort != .type or o.outer_count != 1) break :blk d;
                            if (o.idx >= self.world_type_kind.len) break :blk d;
                            switch (self.world_type_kind[o.idx]) {
                                .alias_instance_export => |ie| {
                                    const new_slot = (try self.rebaseTarget(ie.world_inst_idx, ie.name)) orelse break :blk d;
                                    break :blk .{ .alias = .{ .outer = .{
                                        .sort = .type,
                                        .outer_count = 1,
                                        .idx = new_slot,
                                    } } };
                                },
                                .other => break :blk d,
                            }
                        },
                        .instance_export => |ie| {
                            // Body-side `alias instance_export
                            // sort=type` references the outer
                            // (world) instance indexspace. Rebase
                            // identically; rewrite as an
                            // `alias outer` pointing at the new
                            // top-level slot.
                            if (ie.sort != .type) break :blk d;
                            const new_slot = (try self.rebaseTarget(ie.instance_idx, ie.name)) orelse break :blk d;
                            break :blk .{ .alias = .{ .outer = .{
                                .sort = .type,
                                .outer_count = 1,
                                .idx = new_slot,
                            } } };
                        },
                    },
                    else => d,
                };
            }
            return out;
        }
    };

    var rebase_ctx = RebaseCtx{
        .ar = ar,
        .world_inst_qname = world_inst_qname.items,
        .world_type_kind = world_type_kind.items,
        .import_inst_idx_for = &import_inst_idx_for,
        .rebase_cache = &rebase_cache,
        .aliases = &aliases,
        .order = &order,
        .comp_type_idx = &comp_type_idx,
    };

    for (import_shapes.items) |shape| {
        if (shape.isRoot() or shape.version_of != null) continue;
        const rebased = try rebase_ctx.rebaseInstDecls(shape.inst_decls);
        try types.append(ar, .{ .instance = .{ .decls = rebased } });
        try Section.appendType(&order, ar, types.items.len);
        const inst_type_idx = comp_type_idx;
        comp_type_idx += 1;
        try imports.append(ar, .{
            .name = shape.qualified_name,
            .desc = .{ .instance = inst_type_idx },
            .attributes = shape.attributes,
        });
        try order.append(ar, .{ .kind = .import, .start = @intCast(imports.items.len - 1), .count = 1 });
    }
    const import_inst_count: u32 = @intCast(imports.items.len);

    // Import the types and functions of the world itself. Its types can come
    // from the interfaces.
    var world_types = try initInterfaceTypes(ar, .{
        .ar = ar,
        .types = &types,
        .aliases = &aliases,
        .order = &order,
        .next_idx = &comp_type_idx,
    }, decoded, &import_inst_idx_for);
    try world_types.importRootTypes(&imports);
    const root_func_count: u32 = @intCast(world_types.root_funcs[0].len);
    for (world_types.root_funcs[0], 0..) |func, i| {
        const type_idx = try world_types.funcType(decoded.externs.len, i);
        try imports.append(ar, .{ .name = func.name, .desc = .{ .func = type_idx } });
        try order.append(ar, .{ .kind = .import, .start = @intCast(imports.items.len - 1), .count = 1 });
    }

    // ── #248/#250: resolve resource built-in intrinsic imports.
    //    Import-side group by import shape; export-side (`[export]…`)
    //    operate on a guest-defined resource.
    const intrinsics = try collectResourceIntrinsics(ar, core_iface);
    // #251: validate the intrinsics' declared core import sigs against
    // their fixed canonical-ABI shapes before wiring them.
    try validateResourceIntrinsicSigs(alloc, ar, build_opts, core_iface, intrinsics);
    const parts = try partitionResourceIntrinsics(ar, intrinsics, exported_resources);
    const intrinsics_by_shape = try resolveResourceIntrinsicsByShape(
        ar,
        parts.import_side,
        import_shapes.items,
        &resource_registry,
        &import_inst_idx_for,
    );
    const export_groups = try groupExportSideByModule(ar, parts.export_side);
    var intrinsic_resource_alias = ResourceMap(u32).empty;
    // #250: provider-qualified resource identity → component type idx of
    // the exported resource type declared below (Step 2.5).
    var exported_resource_type_idx = ResourceMap(u32).empty;

    // ── Phase 4b: alias each wired imported func into the
    //    component-level func indexspace. These slots become the
    //    `func_idx` operand of `canon.lower` in Phase 4f. The functions
    //    that the world itself imports have the first slots already.
    var comp_func_idx: u32 = root_func_count;
    const FuncAlias = struct { comp_func_idx: u32 };
    var func_alias_by_shape = try ar.alloc([]FuncAlias, import_shapes.items.len);
    for (import_shapes.items, 0..) |shape, i| {
        const wired = wired_by_shape[i];
        var slots = try ar.alloc(FuncAlias, wired.len);
        for (wired, 0..) |w, fi| {
            if (shape.isRoot()) {
                slots[fi] = .{ .comp_func_idx = w.func_idx };
                continue;
            }
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .func,
                .instance_idx = shape.instanceIdx(i),
                .name = w.fn_ref.name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            slots[fi] = .{ .comp_func_idx = comp_func_idx };
            comp_func_idx += 1;
        }
        func_alias_by_shape[i] = slots;
    }

    // ── Phase 4c: emit core modules section then start core_instance.
    try order.append(ar, .{ .kind = .core_module, .start = 0, .count = 3 });

    // Core-func index space: shim contributes `total_wired` stubs
    // when we alias them below; main exports + lowered funcs follow.
    var core_func_idx: u32 = 0;
    // Core-instance index counter — drives every `instance_idx`
    // payload that follows.
    //
    // Step 1: instantiate shim (no args).
    try core_instances.append(ar, .{ .instantiate = .{ .module_idx = 1, .args = &.{} } });
    const shim_inst_idx: u32 = @intCast(core_instances.items.len - 1);

    // Emit the shim instance as its own core-instance section now, so
    // the stub aliases that follow (which reference it) validate
    // against an already-defined core instance. The writer emits
    // sections strictly in `order` sequence, so a single core-instance
    // section at the end would place every instance *after* the alias
    // sections that name them — invalid (#234).
    try order.append(ar, .{ .kind = .core_instance, .start = shim_inst_idx, .count = 1 });

    // Step 2: alias the shim's stubs by name ("0","1",…) as core
    // funcs. These become the source funcs for the per-shape
    // bundles that satisfy main's `(with …)` args. The last
    // `dtor_count` stubs are the destructor trampolines (#250).
    const shim_stub_core_idx_base = core_func_idx;
    {
        var k: u32 = 0;
        while (k < shim_slots.len) : (k += 1) {
            const name = try std.fmt.allocPrint(ar, "{d}", .{k});
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .func },
                .instance_idx = shim_inst_idx,
                .name = name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            core_func_idx += 1;
        }
    }
    const dtor_stub_core_base = shim_stub_core_idx_base + total_wired;
    // #263: async mem-op stub core funcs follow the dtor stubs.
    const async_memop_stub_core_base = dtor_stub_core_base + dtor_count;
    const adapter_stub_core_base = async_memop_stub_core_base + async_memop_count;
    const wait_stub_core_base: u32 = adapter_stub_core_base + @as(u32, @intCast(adapter_slots.len));

    // ── #250 Step 2.5: declare each guest-defined (exported) resource
    //    type. A dtor'd resource references its shim destructor stub
    //    (aliased above) as a core func; the fixup later patches that
    //    stub to call main's real `<iface>#[dtor]<R>` export. These
    //    types must precede the export-side intrinsic canons and the
    //    Phase 5 lifted func types that reference them.
    for (exported_resources) |er| {
        const identity = ResourceIdentity{
            .provider = er.ext_qualified,
            .name = er.name,
        };
        if (exported_resource_type_idx.contains(identity)) continue;
        var dtor_idx: ?u32 = null;
        if (er.dtor_export != null) {
            for (dtor_resources.items, 0..) |dr, d| {
                if (std.mem.eql(u8, dr.ext_qualified, er.ext_qualified) and
                    std.mem.eql(u8, dr.name, er.name))
                {
                    dtor_idx = dtor_stub_core_base + @as(u32, @intCast(d));
                    break;
                }
            }
        }
        try types.append(ar, .{ .resource = .{ .destructor = dtor_idx } });
        try Section.appendType(&order, ar, types.items.len);
        try exported_resource_type_idx.put(ar, identity, comp_type_idx);
        comp_type_idx += 1;
    }

    // ── #248: emit a resource-type alias + `canon resource.{drop,
    //    new,rep}` per resource intrinsic. These need no canon opts
    //    and don't reference main's memory/realloc, so — unlike the
    //    method lowers (Phase 4f) — they can be emitted *before* the
    //    main bundle and placed directly into it; no shim/fixup
    //    trampoline is required. Their core funcs follow the shim
    //    stubs in the core-func indexspace.
    const intrinsic_core_idx_by_shape = try ar.alloc([]u32, import_shapes.items.len);
    for (intrinsics_by_shape, 0..) |drops, si| {
        const idxs = try ar.alloc(u32, drops.len);
        for (drops, 0..) |d, di| {
            const type_idx = intrinsic_resource_alias.get(d.resource) orelse blk: {
                const owner_inst_idx = d.owner_inst_idx orelse break :blk try world_types.rootResource(d.resource.name);
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .type,
                    .instance_idx = owner_inst_idx,
                    .name = d.resource.name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = comp_type_idx;
                comp_type_idx += 1;
                try intrinsic_resource_alias.put(ar, d.resource, idx);
                break :blk idx;
            };
            try canons.append(ar, d.kind.canon(type_idx));
            try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
            idxs[di] = core_func_idx;
            core_func_idx += 1;
        }
        intrinsic_core_idx_by_shape[si] = idxs;
    }

    // ── #250: export-side resource intrinsics. `canon resource.{new,
    //    rep,drop} <exported R type>` referencing the resource types
    //    declared in Step 2.5; their core funcs follow the import-side
    //    intrinsics. Grouped into a bundle per `[export]<iface>` below.
    const export_group_core_idxs = try ar.alloc([]u32, export_groups.len);
    for (export_groups, 0..) |group, gi| {
        const idxs = try ar.alloc(u32, group.len);
        for (group, 0..) |it, j| {
            const type_idx = exported_resource_type_idx.get(it.resource).?;
            try canons.append(ar, it.kind.canon(type_idx));
            try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
            idxs[j] = core_func_idx;
            core_func_idx += 1;
        }
        export_group_core_idxs[gi] = idxs;
    }

    try defineExportedResources(&world_types, decoded, &exported_resource_type_idx);

    // ── #263: async-intrinsic canons. No-memory ops (task.return,
    //    stream.{new,drop-readable,drop-writable}) are emitted now as
    //    direct core funcs; memory-opt ops (stream.read/.write) are
    //    satisfied by their shim stub here, with the real `(memory)`
    //    canon emitted in Phase 4f.2 and patched in by the fixup.
    for (async_groups) |*grp| {
        switch (grp.family) {
            .stream => {
                const element: ?ctypes.ValType = if (grp.elem_slots) |eslots|
                    if (grp.elem_raw) |raw|
                        try world_types.valType(externOfSlots(externs, eslots), raw)
                    else
                        null
                else
                    grp.elem;
                try types.append(ar, .{ .stream = .{ .element = element } });
                try Section.appendType(&order, ar, types.items.len);
                grp.stream_type_idx = comp_type_idx;
                comp_type_idx += 1;
                for (grp.fields) |*field| {
                    if (field.is_mem_op) {
                        field.satisfy_core_idx = async_memop_stub_core_base + field.mem_op_slot;
                        continue;
                    }
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field.name, "new"))
                        .{ .stream_new = grp.stream_type_idx }
                    else if (std.mem.eql(u8, field.name, "drop-readable"))
                        .{ .stream_drop_readable = grp.stream_type_idx }
                    else if (std.mem.eql(u8, field.name, "drop-writable"))
                        .{ .stream_drop_writable = grp.stream_type_idx }
                    else if (parseStreamCancelField(field.name)) |cc|
                        (if (cc.is_write)
                            ctypes.Canon{ .stream_cancel_write = .{ .type_idx = grp.stream_type_idx, .is_async = cc.is_async } }
                        else
                            ctypes.Canon{ .stream_cancel_read = .{ .type_idx = grp.stream_type_idx, .is_async = cc.is_async } })
                    else
                        unreachable;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .future => {
                const element: ?ctypes.ValType = if (grp.elem_slots) |eslots|
                    if (grp.elem_raw) |raw|
                        try world_types.valType(externOfSlots(externs, eslots), raw)
                    else
                        null
                else
                    grp.elem;
                try types.append(ar, .{ .future = .{ .element = element } });
                try Section.appendType(&order, ar, types.items.len);
                grp.stream_type_idx = comp_type_idx;
                comp_type_idx += 1;
                for (grp.fields) |*field| {
                    if (field.is_mem_op) {
                        field.satisfy_core_idx = async_memop_stub_core_base + field.mem_op_slot;
                        continue;
                    }
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field.name, "new"))
                        .{ .future_new = grp.stream_type_idx }
                    else if (std.mem.eql(u8, field.name, "drop-readable"))
                        .{ .future_drop_readable = grp.stream_type_idx }
                    else if (std.mem.eql(u8, field.name, "drop-writable"))
                        .{ .future_drop_writable = grp.stream_type_idx }
                    else if (parseStreamCancelField(field.name)) |cc|
                        (if (cc.is_write)
                            ctypes.Canon{ .future_cancel_write = .{ .type_idx = grp.stream_type_idx, .is_async = cc.is_async } }
                        else
                            ctypes.Canon{ .future_cancel_read = .{ .type_idx = grp.stream_type_idx, .is_async = cc.is_async } })
                    else
                        unreachable;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .waitable_set => {
                for (grp.fields) |*field| {
                    if (field.is_mem_op) {
                        field.satisfy_core_idx = async_memop_stub_core_base + field.mem_op_slot;
                        continue;
                    }
                    // `new` / `drop` are no-memory; `wait`/`poll` are mem-op.
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field.name, "new"))
                        .waitable_set_new
                    else
                        .waitable_set_drop;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .waitable => {
                for (grp.fields) |*field| {
                    // only `join`, no-memory.
                    try canons.append(ar, .waitable_join);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .error_context => {
                for (grp.fields) |*field| {
                    if (field.is_mem_op) {
                        field.satisfy_core_idx = async_memop_stub_core_base + field.mem_op_slot;
                        continue;
                    }
                    // only `drop` is no-memory.
                    try canons.append(ar, .error_context_drop);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .backpressure => {
                for (grp.fields) |*field| {
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field.name, "inc"))
                        .backpressure_inc
                    else
                        .backpressure_dec;
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .task => {
                for (grp.fields) |*field| {
                    // only `cancel`, no-memory.
                    try canons.append(ar, .task_cancel);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .subtask => {
                for (grp.fields) |*field| {
                    const canon: ctypes.Canon = if (std.mem.eql(u8, field.name, "drop"))
                        .subtask_drop
                    else if (std.mem.eql(u8, field.name, "cancel-async"))
                        .{ .subtask_cancel = true }
                    else
                        .{ .subtask_cancel = false };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .context => {
                for (grp.fields) |*field| {
                    const cf = field.context_field orelse return error.UnsupportedAsyncIntrinsic;
                    const canon: ctypes.Canon = if (cf.is_set)
                        .{ .context_set = .{ .ty = cf.ty, .slot = cf.slot } }
                    else
                        .{ .context_get = .{ .ty = cf.ty, .slot = cf.slot } };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .yield => {
                for (grp.fields) |*field| {
                    const canon: ctypes.Canon = .{ .thread_yield = false };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
            .thread, .root => {
                for (grp.fields) |*field| {
                    if (field.is_task_return) {
                        field.results = try taskReturnResults(ar, &world_types, decoded, field.export_ref) orelse
                            return error.UnsupportedAsyncIntrinsic;
                    }
                    if (field.is_mem_op) {
                        field.satisfy_core_idx = async_memop_stub_core_base + field.mem_op_slot;
                        continue;
                    }
                    const canon: ctypes.Canon = if (field.is_task_return)
                        .{ .task_return = .{ .results = field.results, .opts = &.{} } }
                    else if (field.direct_canon) |dc|
                        dc
                    else if (field.context_field) |cf|
                        (if (cf.is_set)
                            ctypes.Canon{ .context_set = .{ .ty = cf.ty, .slot = cf.slot } }
                        else
                            ctypes.Canon{ .context_get = .{ .ty = cf.ty, .slot = cf.slot } })
                    else blk: {
                        const ti = parseThreadField(field.name, grp.family == .root) orelse return error.UnsupportedAsyncIntrinsic;
                        break :blk ti.toDirectCanon() orelse unreachable;
                    };
                    try canons.append(ar, canon);
                    try order.append(ar, .{ .kind = .canon, .start = @intCast(canons.items.len - 1), .count = 1 });
                    field.satisfy_core_idx = core_func_idx;
                    core_func_idx += 1;
                }
            },
        }
    }

    // The program imports the stub, and the fixup gets the function.
    const wait_real_core_idxs = try ar.alloc(u32, wait_fields.items.len);
    for (wait_fields.items, wait_real_core_idxs, wait_stub_core_base..) |field, *real_core_idx, stub_core_idx| {
        real_core_idx.* = field.satisfy_core_idx;
        field.satisfy_core_idx = @intCast(stub_core_idx);
    }

    // Step 3: per import shape, build an inline-exports bundle
    // mapping each wired func's canonical method name to its shim
    // stub (plus any #248 resource intrinsics to their direct core
    // funcs). Bundle indices live in the core-instance indexspace.
    var bundle_for_main_args = std.ArrayList(ctypes.CoreInstantiateArg).empty;
    {
        var stub_cursor: u32 = shim_stub_core_idx_base;
        for (import_shapes.items, 0..) |shape, i| {
            const wired = wired_by_shape[i];
            const drops = intrinsics_by_shape[i];
            if (wired.len == 0 and drops.len == 0) continue;
            var bundle_exports = std.ArrayList(ctypes.CoreInlineExport).empty;
            for (wired) |w| {
                for (w.names) |name| try bundle_exports.append(ar, .{
                    .name = name,
                    .sort_idx = .{ .sort = .func, .idx = stub_cursor },
                });
                stub_cursor += 1;
            }
            for (drops, 0..) |d, di| {
                try bundle_exports.append(ar, .{
                    .name = d.field,
                    .sort_idx = .{ .sort = .func, .idx = intrinsic_core_idx_by_shape[i][di] },
                });
            }
            try core_instances.append(ar, .{ .exports = try bundle_exports.toOwnedSlice(ar) });
            const bundle_inst_idx: u32 = @intCast(core_instances.items.len - 1);
            try bundle_for_main_args.append(ar, .{
                .name = shape.qualified_name,
                .instance_idx = bundle_inst_idx,
            });
        }
        // #250: one bundle per `[export]<iface>` module.
        for (export_groups, 0..) |group, gi| {
            const bundle_exports = try ar.alloc(ctypes.CoreInlineExport, group.len);
            for (group, 0..) |it, j| {
                bundle_exports[j] = .{
                    .name = it.field,
                    .sort_idx = .{ .sort = .func, .idx = export_group_core_idxs[gi][j] },
                };
            }
            try addCoreImports(ar, &core_instances, &bundle_for_main_args, group[0].module, bundle_exports);
        }
        // #263: one bundle per async-intrinsic module; each field maps to
        // its satisfying core func (a direct canon for no-memory ops, a
        // shim stub for memory-opt ops).
        for (async_groups) |grp| {
            const be = try ar.alloc(ctypes.CoreInlineExport, grp.fields.len);
            for (grp.fields, 0..) |field, k| {
                be[k] = .{ .name = field.name, .sort_idx = .{ .sort = .func, .idx = field.satisfy_core_idx } };
            }
            try addCoreImports(ar, &core_instances, &bundle_for_main_args, grp.module, be);
        }
        if (adapter) |link| {
            const funcs = try link.mainImports(ar, adapter_stub_core_base);
            try addCoreImports(ar, &core_instances, &bundle_for_main_args, link.adapter.name, funcs);
        }
    }

    try checkArgs(alloc, build_opts, core_iface, core_instances.items, bundle_for_main_args.items);

    // Step 4: instantiate main with the per-shape bundles as args.
    try core_instances.append(ar, .{ .instantiate = .{
        .module_idx = 0,
        .args = try bundle_for_main_args.toOwnedSlice(ar),
    } });
    const main_core_inst_idx: u32 = @intCast(core_instances.items.len - 1);

    // Flush the per-shape bundles + main instance as a core-instance
    // section before the memory/realloc aliases (Phase 4d) and the
    // `$imports` table alias (Phase 4e) that reference them (#234).
    try order.append(ar, .{
        .kind = .core_instance,
        .start = shim_inst_idx + 1,
        .count = main_core_inst_idx - shim_inst_idx,
    });

    // ── Phase 4d: alias `memory` + `cabi_realloc` from main only when needed.
    const memory_core_idx: u32 = 0; // first core-memory we alias (if needed)
    if (memory_export_name) |mname| {
        try aliases.append(ar, .{ .instance_export = .{
            .sort = .{ .core = .memory },
            .instance_idx = main_core_inst_idx,
            .name = mname,
        } });
        try Section.appendAlias(&order, ar, aliases.items.len);
    }

    var realloc_core_idx: u32 = 0;
    if (realloc_export_name) |rname| {
        try aliases.append(ar, .{ .instance_export = .{
            .sort = .{ .core = .func },
            .instance_idx = main_core_inst_idx,
            .name = rname,
        } });
        try Section.appendAlias(&order, ar, aliases.items.len);
        realloc_core_idx = core_func_idx;
        core_func_idx += 1;
    }

    // ── Phase 4e: alias the shim's `$imports` table. Used as the
    //    `$imports` import of the fixup module's args bundle.
    try aliases.append(ar, .{ .instance_export = .{
        .sort = .{ .core = .table },
        .instance_idx = shim_inst_idx,
        .name = "$imports",
    } });
    try Section.appendAlias(&order, ar, aliases.items.len);
    const shim_table_core_idx: u32 = 0; // first core-table we alias

    // ── Phase 4e.2: if any `thread.new-indirect` intrinsic is imported,
    //    emit its start-function core type `(func (param <closure_ty>))` and
    //    alias `$main`'s `__indirect_function_table` (core table index 1).
    var indirect_table_core_idx: ?u32 = null;
    for (async_groups) |*grp| {
        if (grp.family != .thread and grp.family != .root) continue;
        for (grp.fields) |*field| {
            if (!field.is_mem_op or field.root_mem_op != .thread_new_indirect) continue;
            if (indirect_table_core_idx == null) {
                const tbl_name = core_exports.indirect_table_name orelse return error.MissingIndirectFunctionTable;
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .{ .core = .table },
                    .instance_idx = main_core_inst_idx,
                    .name = tbl_name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                indirect_table_core_idx = 1; // second core-table after shim `$imports`
            }
            const params = try ar.alloc(ctypes.CoreValType, 1);
            params[0] = field.thread_closure_ty;
            try shim_core_types.append(ar, .{ .func = .{ .params = params, .results = &.{} } });
            const ct_idx: u32 = @intCast(shim_core_types.items.len - 1);
            try order.append(ar, .{ .kind = .core_type, .start = ct_idx, .count = 1 });
            field.thread_start_type_idx = ct_idx;
        }
    }

    const definitions: adapter_mod.adapter.Definitions = .{
        .ar = ar,
        .core_modules = &core_modules,
        .core_instances = &core_instances,
        .aliases = &aliases,
        .canons = &canons,
        .order = &order,
        .type_idx = &comp_type_idx,
        .func_idx = &comp_func_idx,
        .core_func_idx = &core_func_idx,
    };
    const adapter_core_inst_idx: u32 = if (adapter) |link| try link.instantiate(
        definitions,
        core_iface,
        main_core_inst_idx,
        memory_core_idx,
        adapter_stub_core_base,
        &import_inst_idx_for,
    ) else undefined;

    // ── Phase 4f: canon.lower per wired func with opts pointing
    //    at the memory + cabi_realloc indices aliased in Phase 4d.
    const lowered_core_idx_base = core_func_idx;
    {
        const lowers_start: u32 = @intCast(canons.items.len);
        for (wired_by_shape, 0..) |wired, si| {
            for (wired, 0..) |w, fi| {
                const opts = try wabt.component.adapter.adapter.buildCanonLowerOpts(
                    ar,
                    w.opts,
                    memory_core_idx,
                    realloc_core_idx,
                    w.fn_ref.string_encoding,
                    w.is_async,
                );
                try canons.append(ar, .{ .lower = .{
                    .func_idx = func_alias_by_shape[si][fi].comp_func_idx,
                    .opts = opts,
                } });
                core_func_idx += 1;
            }
        }
        const lowers_count: u32 = @as(u32, @intCast(canons.items.len)) - lowers_start;
        if (lowers_count > 0) {
            try order.append(ar, .{ .kind = .canon, .start = lowers_start, .count = lowers_count });
        }
    }

    // ── #263 Phase 4f.2: real memory-opt async canons (stream.read /
    //    .write, future.read / .write, error-context.new / .debug-message)
    //    with `(memory)` / `(realloc)` opts pointing at main. Emitted in
    //    mem-op-slot order so slot j ↔ `async_memop_real_core_base + j`;
    //    the fixup (Phase 4g) patches each shim stub to call these.
    const async_memop_real_core_base = core_func_idx;
    {
        const memop_start: u32 = @intCast(canons.items.len);
        const mem_realloc = [_]ctypes.CanonOpt{ .{ .memory = memory_core_idx }, .{ .realloc = realloc_core_idx } };
        const mem_only = [_]ctypes.CanonOpt{.{ .memory = memory_core_idx }};
        for (async_groups) |grp| {
            // A complex (non-primitive) or `string` element may allocate during
            // `read` (`cabi_realloc` needed); `write` only lifts from guest memory
            // and never allocates.
            const read_needs_realloc = grp.elem_raw != null or grp.elem == .string;
            const uses_other_encoding = grp.string_encoding != .utf8 and if (grp.elem_raw) |element|
                elementUsesStrings(externs, decoded.world_decls, grp.elem_slots.?, element)
            else
                false;
            const encoding_opts: []const ctypes.CanonOpt =
                if (uses_other_encoding) &.{.{ .string_encoding = grp.string_encoding }} else &.{};
            for (grp.fields) |field| {
                if (!field.is_mem_op) continue;
                const canon: ctypes.Canon = switch (grp.family) {
                    .stream => blk: {
                        const is_async_op = std.mem.eql(u8, field.name, "read-async") or
                            std.mem.eql(u8, field.name, "write-async");
                        const is_write = std.mem.eql(u8, field.name, "write") or
                            std.mem.eql(u8, field.name, "write-async");
                        const base_opts: []const ctypes.CanonOpt = if (!is_write and read_needs_realloc) &mem_realloc else &mem_only;
                        const async_opts: []const ctypes.CanonOpt = if (is_async_op) &.{.async_} else &.{};
                        const opts = try std.mem.concat(ar, ctypes.CanonOpt, &.{ base_opts, encoding_opts, async_opts });
                        break :blk if (is_write)
                            .{ .stream_write = .{ .type_idx = grp.stream_type_idx, .opts = opts } }
                        else
                            .{ .stream_read = .{ .type_idx = grp.stream_type_idx, .opts = opts } };
                    },
                    .future => blk: {
                        const is_async_op = std.mem.eql(u8, field.name, "read-async") or
                            std.mem.eql(u8, field.name, "write-async");
                        const is_write = std.mem.eql(u8, field.name, "write") or
                            std.mem.eql(u8, field.name, "write-async");
                        const base_opts: []const ctypes.CanonOpt = if (!is_write and read_needs_realloc) &mem_realloc else &mem_only;
                        const async_opts: []const ctypes.CanonOpt = if (is_async_op) &.{.async_} else &.{};
                        const opts = try std.mem.concat(ar, ctypes.CanonOpt, &.{ base_opts, encoding_opts, async_opts });
                        break :blk if (is_write)
                            .{ .future_write = .{ .type_idx = grp.stream_type_idx, .opts = opts } }
                        else
                            .{ .future_read = .{ .type_idx = grp.stream_type_idx, .opts = opts } };
                    },
                    .waitable_set => if (std.mem.eql(u8, field.name, "poll"))
                        // wait/poll carry a bare memory index (not a CanonOpt
                        // list); cancellable=false for a plain blocking wait.
                        .{ .waitable_set_poll = .{ .cancellable = false, .memory = memory_core_idx } }
                    else
                        .{ .waitable_set_wait = .{ .cancellable = false, .memory = memory_core_idx } },
                    .waitable => unreachable, // waitable.join is never mem-op
                    .backpressure => unreachable, // backpressure.inc/dec are never mem-op
                    .task => unreachable, // task.cancel is never mem-op
                    .subtask => unreachable, // subtask.drop/cancel are never mem-op
                    .context => unreachable, // context.get/set are never mem-op
                    .yield => unreachable, // thread.yield is never mem-op
                    .error_context, .thread, .root => if (field.is_task_return) blk: {
                        const opts = try ar.dupe(ctypes.CanonOpt, &.{
                            .{ .memory = memory_core_idx },
                            .{ .string_encoding = taskReturnEncoding(externs, field.export_ref) },
                        });
                        break :blk .{ .task_return = .{ .results = field.results, .opts = opts } };
                    } else switch (field.root_mem_op) {
                        .thread_new_indirect => .{ .thread_new_indirect = .{
                            .func_ty_idx = field.thread_start_type_idx,
                            .table_idx = indirect_table_core_idx.?,
                        } },
                        .waitable_set_wait => .{ .waitable_set_wait = .{ .cancellable = false, .memory = memory_core_idx } },
                        .waitable_set_poll => .{ .waitable_set_poll = .{ .cancellable = false, .memory = memory_core_idx } },
                        .error_context_new => |encoding| .{ .error_context_new = try ar.dupe(ctypes.CanonOpt, &.{
                            .{ .memory = memory_core_idx },
                            .{ .string_encoding = encoding },
                        }) },
                        .error_context_debug_message => |encoding| .{ .error_context_debug_message = try ar.dupe(ctypes.CanonOpt, &.{
                            .{ .memory = memory_core_idx },
                            .{ .realloc = realloc_core_idx },
                            .{ .string_encoding = encoding },
                        }) },
                        .none => unreachable,
                    },
                };
                try canons.append(ar, canon);
                core_func_idx += 1;
            }
        }
        const memop_count: u32 = @as(u32, @intCast(canons.items.len)) - memop_start;
        if (memop_count > 0) {
            try order.append(ar, .{ .kind = .canon, .start = memop_start, .count = memop_count });
        }
    }
    //    `<iface>#[dtor]<R>` as core funcs. The fixup writes these into
    //    the shim table slots so the destructor trampolines forward to
    //    the guest's real destructors.
    const dtor_main_core_base = core_func_idx;
    for (dtor_resources.items) |dr| {
        try aliases.append(ar, .{ .instance_export = .{
            .sort = .{ .core = .func },
            .instance_idx = main_core_inst_idx,
            .name = dr.dtor_export.?,
        } });
        try Section.appendAlias(&order, ar, aliases.items.len);
        core_func_idx += 1;
    }

    const adapter_real_core_base = if (adapter) |link|
        try link.defineSlots(definitions, adapter_core_inst_idx, memory_core_idx)
    else
        undefined;

    // ── Phase 4g: build the fixup module's args bundle. Maps each
    //    slot's stable name ("0","1",…) to the lowered core func at
    //    `lowered_core_idx_base + i` (and each destructor slot to
    //    main's real dtor export), plus `$imports` → the shim's
    //    table. Then instantiate fixup with this bundle.
    const fixup_args_inst_idx: u32 = @intCast(core_instances.items.len);
    {
        // Only wrappers need the globals.
        var globals: std.ArrayList(ctypes.CoreInlineExport) = .empty;
        const has_waiting_slot = for (shim_slots) |slot| {
            if (slot.waits) break true;
        } else false;
        if (has_waiting_slot) for ([_]bool{ thread_globals.stack_pointer, thread_globals.tls_base }, [_][]const u8{
            fixup_mod.ThreadGlobals.stack_pointer_name, fixup_mod.ThreadGlobals.tls_base_name,
        }) |exists, name| {
            if (!exists) continue;
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .global },
                .instance_idx = main_core_inst_idx,
                .name = name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            try globals.append(ar, .{
                .name = name,
                .sort_idx = .{ .sort = .global, .idx = @intCast(globals.items.len) },
            });
        };
        const bundle = try ar.alloc(ctypes.CoreInlineExport, shim_slots.len + 1 + globals.items.len);
        @memcpy(bundle[shim_slots.len + 1 ..], globals.items);
        var k: u32 = 0;
        while (k < total_wired) : (k += 1) {
            const name = try std.fmt.allocPrint(ar, "{d}", .{k});
            bundle[k] = .{
                .name = name,
                .sort_idx = .{ .sort = .func, .idx = lowered_core_idx_base + k },
            };
        }
        var d: u32 = 0;
        while (d < dtor_count) : (d += 1) {
            const name = try std.fmt.allocPrint(ar, "{d}", .{total_wired + d});
            bundle[total_wired + d] = .{
                .name = name,
                .sort_idx = .{ .sort = .func, .idx = dtor_main_core_base + d },
            };
        }
        // #263: async mem-op slots → their real `(memory)` canon funcs.
        var a: u32 = 0;
        while (a < async_memop_count) : (a += 1) {
            const name = try std.fmt.allocPrint(ar, "{d}", .{total_wired + dtor_count + a});
            bundle[total_wired + dtor_count + a] = .{
                .name = name,
                .sort_idx = .{ .sort = .func, .idx = async_memop_real_core_base + a },
            };
        }
        for (bundle[total_wired + dtor_count + async_memop_count ..][0..adapter_slots.len], 0..) |*slot, i| slot.* = .{
            .name = try std.fmt.allocPrint(ar, "{d}", .{total_wired + dtor_count + async_memop_count + i}),
            .sort_idx = .{ .sort = .func, .idx = adapter_real_core_base + @as(u32, @intCast(i)) },
        };
        for (wait_real_core_idxs, shim_slots.len - wait_real_core_idxs.len..) |real_core_idx, i| bundle[i] = .{
            .name = try std.fmt.allocPrint(ar, "{d}", .{i}),
            .sort_idx = .{ .sort = .func, .idx = real_core_idx },
        };
        bundle[shim_slots.len] = .{
            .name = "$imports",
            .sort_idx = .{ .sort = .table, .idx = shim_table_core_idx },
        };
        try core_instances.append(ar, .{ .exports = bundle });

        const fixup_args = try ar.alloc(ctypes.CoreInstantiateArg, 1);
        fixup_args[0] = .{ .name = "", .instance_idx = fixup_args_inst_idx };
        try core_instances.append(ar, .{ .instantiate = .{
            .module_idx = 2,
            .args = fixup_args,
        } });
    }

    // Final core-instance section: the fixup-args bundle + fixup
    // instance (Phase 4g). It follows the canon.lower section (Phase
    // 4f) because the fixup args reference the lowered core funcs, and
    // follows the `$imports` alias (Phase 4e) (#234).
    try order.append(ar, .{
        .kind = .core_instance,
        .start = fixup_args_inst_idx,
        .count = 2,
    });

    // ── Phase 5: lift the exported functions, and export the interfaces.
    const CapturedFunc = struct {
        func_type_idx: u32,
        core_func_alias_idx: u32,
        lift_opts: abi.LiftOpts,
        string_encoding: ctypes.StringEncoding,
        post_return_core_idx: ?u32,
        lift_kind: ExportLiftKind,
        callback_core_idx: ?u32,
    };
    var captured_funcs = std.ArrayList(CapturedFunc).empty;

    for (externs, 0..) |ext, ext_idx| {
        if (!ext.is_export) continue;
        const lift_resolver = abi.TypeResolver{
            .inst_decls = ext.inst_decls,
            .world_decls = decoded.world_decls,
        };
        for (ext.funcs, 0..) |fn_ref, fn_idx| {
            const func_type_idx = try world_types.funcType(ext_idx, fn_idx);
            const core_func_export_name = if (ext_idx < decoded.externs.len)
                try std.fmt.allocPrint(ar, "{s}#{s}", .{ ext.qualified_name, fn_ref.name })
            else
                fn_ref.name;
            // The adapter has `wasi:cli/run`, which calls `_start` of the main module.
            const adapter_exports_it = if (build_opts.adapter) |module|
                coreFuncExport(module.core.interface, core_func_export_name) != null
            else
                false;
            const exporter_inst_idx = if (adapter_exports_it) adapter_core_inst_idx else main_core_inst_idx;
            const selected = try selectExportLift(
                ar,
                alloc,
                build_opts,
                if (adapter_exports_it) &build_opts.adapter.?.core else core,
                core_func_export_name,
                .{ .func = fn_ref.sig, .resolver = lift_resolver },
                export_core_info.is_memory64,
            );
            try aliases.append(ar, .{ .instance_export = .{
                .sort = .{ .core = .func },
                .instance_idx = exporter_inst_idx,
                .name = selected.core_name,
            } });
            try Section.appendAlias(&order, ar, aliases.items.len);
            const cf_idx = core_func_idx;
            core_func_idx += 1;
            const callback_core_idx: ?u32 = if (selected.callback_name) |name| blk: {
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .{ .core = .func },
                    .instance_idx = exporter_inst_idx,
                    .name = name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = core_func_idx;
                core_func_idx += 1;
                break :blk idx;
            } else null;

            var lift_sig = fn_ref.sig;
            lift_sig.is_async = selected.kind != .sync;
            const lift_opts = abi.classifyFuncLift(.{ .func = lift_sig, .resolver = lift_resolver });
            const post_idx: ?u32 = if (selected.post_return_name) |name| blk: {
                try aliases.append(ar, .{ .instance_export = .{
                    .sort = .{ .core = .func },
                    .instance_idx = exporter_inst_idx,
                    .name = name,
                } });
                try Section.appendAlias(&order, ar, aliases.items.len);
                const idx = core_func_idx;
                core_func_idx += 1;
                break :blk idx;
            } else null;

            try captured_funcs.append(ar, .{
                .func_type_idx = func_type_idx,
                .core_func_alias_idx = cf_idx,
                .lift_opts = lift_opts,
                .string_encoding = fn_ref.string_encoding,
                .post_return_core_idx = post_idx,
                .lift_kind = selected.kind,
                .callback_core_idx = callback_core_idx,
            });
        }
    }

    const lifts_start: u32 = @intCast(canons.items.len);
    for (captured_funcs.items) |cf| {
        var opts = try wabt.component.adapter.adapter.buildCanonLiftOpts(
            ar,
            cf.lift_opts,
            memory_core_idx,
            realloc_core_idx,
            cf.string_encoding,
            cf.post_return_core_idx,
        );
        const extra_opts: usize = switch (cf.lift_kind) {
            .sync => 0,
            .async_stackful => 1,
            .async_callback => 2,
        };
        if (extra_opts != 0) {
            const ext_opts = try ar.alloc(ctypes.CanonOpt, opts.len + extra_opts);
            @memcpy(ext_opts[0..opts.len], opts);
            ext_opts[opts.len] = .async_;
            if (cf.lift_kind == .async_callback) {
                ext_opts[opts.len + 1] = .{ .callback = cf.callback_core_idx.? };
            }
            opts = ext_opts;
        }
        try canons.append(ar, .{ .lift = .{
            .core_func_idx = cf.core_func_alias_idx,
            .type_idx = cf.func_type_idx,
            .opts = opts,
        } });
    }
    const lifts_count: u32 = @as(u32, @intCast(canons.items.len)) - lifts_start;
    if (lifts_count > 0) {
        try order.append(ar, .{ .kind = .canon, .start = lifts_start, .count = lifts_count });
    }

    var nested_components = std.ArrayList(*ctypes.Component).empty;
    comp_func_idx += try exportInterfaces(
        ar,
        &world_types,
        decoded.externs,
        comp_func_idx,
        import_inst_count,
        &nested_components,
        &instances,
        &exports,
    );

    // The functions that the world itself exports were lifted last.
    for (world_types.root_funcs[1]) |func| {
        try exports.append(ar, .{
            .name = func.name,
            .desc = .{ .func = 0 },
            .sort_idx = .{ .sort = .func, .idx = comp_func_idx },
        });
        comp_func_idx += 1;
    }

    if (exports.items.len > 0) {
        try order.append(ar, .{ .kind = .@"export", .start = 0, .count = @intCast(exports.items.len) });
    }

    var comp: ctypes.Component = .{
        .core_modules = core_modules.items,
        .core_instances = try core_instances.toOwnedSlice(ar),
        .core_types = try shim_core_types.toOwnedSlice(ar),
        .components = try nested_components.toOwnedSlice(ar),
        .instances = try instances.toOwnedSlice(ar),
        .aliases = try aliases.toOwnedSlice(ar),
        .types = try types.toOwnedSlice(ar),
        .canons = try canons.toOwnedSlice(ar),
        .imports = try imports.toOwnedSlice(ar),
        .exports = try exports.toOwnedSlice(ar),
        .section_order = try order.toOwnedSlice(ar),
    };
    if (coreExportsFunc(stripped_core, "_initialize") catch false) try appendInitialize(ar, &comp, main_core_inst_idx);
    return writer.encode(alloc, &comp);
}

/// Walk core wasm sections, dropping every `component-type:*` custom
/// section. Returns a freshly-allocated slice that borrows nothing.
fn stripComponentTypeSections(alloc: std.mem.Allocator, core_bytes: []const u8) ![]u8 {
    if (core_bytes.len < 8) return error.InvalidCoreModule;
    if (!std.mem.eql(u8, core_bytes[0..4], "\x00asm")) return error.InvalidCoreModule;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, core_bytes[0..8]);

    var i: usize = 8;
    while (i < core_bytes.len) {
        const id = core_bytes[i];
        i += 1;
        const sz = try readU32Leb(core_bytes, i);
        i += sz.bytes_read;
        if (i + sz.value > core_bytes.len) return error.InvalidCoreModule;
        const body = core_bytes[i .. i + sz.value];
        i += sz.value;

        if (id == 0) {
            const n = try readU32Leb(body, 0);
            const name_len = n.value;
            if (n.bytes_read + name_len > body.len) return error.InvalidCoreModule;
            const sec_name = body[n.bytes_read .. n.bytes_read + name_len];
            if (std.mem.startsWith(u8, sec_name, "component-type:")) continue;
        }
        try out.append(alloc, id);
        try writeU32Leb(alloc, &out, sz.value);
        try out.appendSlice(alloc, body);
    }
    return try out.toOwnedSlice(alloc);
}

const AsyncFuncIntrinsic = struct {
    family: []const u8,
    op: []const u8,
    func: []const u8,
    index: []const u8,
};

/// Parses `[stream-<op>-<index>]<func>` and `[future-<op>-<index>]<func>`, with an optional `[async-lower]` prefix.
/// For streams and futures without an element, the index is `unit`, and `<func>` can be empty.
fn parseAsyncFuncIntrinsic(field: []const u8) ?AsyncFuncIntrinsic {
    const lowered = std.mem.cutPrefix(u8, field, "[async-lower]");
    const rest = std.mem.cutPrefix(u8, lowered orelse field, "[") orelse return null;
    const name, const func = std.mem.cutScalar(u8, rest, ']') orelse return null;
    const op_name, const index = std.mem.cutScalarLast(u8, name, '-') orelse return null;
    if (!std.mem.eql(u8, index, "unit")) {
        if (func.len == 0 or index.len == 0) return null;
        for (index) |c| if (!std.ascii.isDigit(c)) return null;
    }
    const family, const op = std.mem.cutScalar(u8, op_name, '-') orelse return null;
    if (!std.mem.eql(u8, family, "stream") and !std.mem.eql(u8, family, "future")) return null;

    const sync_ops = [_][]const u8{ "new", "read", "write", "cancel-read", "cancel-write", "drop-readable", "drop-writable" };
    const async_ops = [_][]const u8{ "read-async", "write-async", "cancel-read-async", "cancel-write-async" };
    for (if (lowered == null) &sync_ops else &async_ops) |candidate| {
        const matches = if (lowered == null)
            std.mem.eql(u8, candidate, op)
        else
            std.mem.eql(u8, candidate[0 .. candidate.len - "-async".len], op);
        if (matches) return .{ .family = family, .op = candidate, .func = func, .index = index };
    }
    return null;
}

/// wit-bindgen and wit-component import the stream and future intrinsics of a function from the
/// module of its interface, such as `[async-lower][stream-read-0][static]request.new`. This renames
/// them to `[stream]<interface>#[static]request.new#0` and `read-async`, which the rest of this file
/// uses. `[stream-new-unit]` from `$root`, for streams without an element, becomes `new` from
/// `[stream]$root##unit`. Returns `core_bytes` if there are none.
///
/// If the module also imports the same intrinsic by that name, as libc and the standard library do,
/// the index of the renamed one gets a leading zero. A component can't have two imports with the same
/// name, and to merge them would change the index of each function.
pub fn normalizeAsyncImportNames(arena: std.mem.Allocator, core_bytes: []const u8) ![]const u8 {
    const section = (try ImportSection.parse(arena, core_bytes)) orelse return core_bytes;
    // Set for the imports that have a name from wit-bindgen.
    const intrinsics = try arena.alloc(?AsyncFuncIntrinsic, section.imports.len);
    var any_renamed = false;
    for (section.imports, intrinsics) |import, *intrinsic| {
        const module, const field = import.names;
        intrinsic.* = if (std.mem.startsWith(u8, module, "[export]") or (module.len != 0 and module[0] != '['))
            parseAsyncFuncIntrinsic(field)
        else
            null;
        if (intrinsic.* != null) any_renamed = true;
    }
    if (!any_renamed) return core_bytes;

    for (section.imports, intrinsics) |*import, maybe_intrinsic| {
        const intrinsic = maybe_intrinsic orelse continue;
        const prefix = try std.fmt.allocPrint(arena, "[{s}]{s}#{s}#", .{
            intrinsic.family, import.names[0], intrinsic.func,
        });
        const zero = for (section.imports, intrinsics) |other, other_intrinsic| {
            if (other_intrinsic != null or !std.mem.eql(u8, other.names[1], intrinsic.op)) continue;
            const index = std.mem.cutPrefix(u8, other.names[0], prefix) orelse continue;
            if (std.mem.eql(u8, index, intrinsic.index)) break "0";
        } else "";
        import.names = .{
            try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ prefix, zero, intrinsic.index }),
            intrinsic.op,
        };
    }
    return section.replaceIn(arena, core_bytes);
}

/// The import section of a core module, to change the names in it.
const ImportSection = struct {
    /// The position in the module.
    start: usize,
    end: usize,
    imports: []Import,

    const Import = struct {
        names: [2][]const u8,
        desc: []const u8,
    };

    /// Returns null if the module has none.
    fn parse(arena: std.mem.Allocator, core_bytes: []const u8) !?ImportSection {
        if (core_bytes.len < 8) return error.InvalidCoreModule;
        var i: usize = 8;
        while (i < core_bytes.len) {
            const start = i;
            const id = core_bytes[i];
            i += 1;
            const sz = try readU32Leb(core_bytes, i);
            i += sz.bytes_read;
            if (i + sz.value > core_bytes.len) return error.InvalidCoreModule;
            const body = core_bytes[i .. i + sz.value];
            i += sz.value;
            if (id != 2) continue;

            var is_memory64 = false;
            const n = try readU32Leb(body, 0);
            var p: usize = n.bytes_read;
            var imports: std.ArrayList(Import) = .empty;
            for (0..n.value) |_| {
                var names: [2][]const u8 = undefined;
                for (&names) |*name| {
                    const len = try readU32Leb(body, p);
                    p += len.bytes_read;
                    if (p + len.value > body.len) return error.InvalidCoreModule;
                    name.* = body[p..][0..len.value];
                    p += len.value;
                }
                const desc_start = p;
                p = try skipImportDesc(body, p, &is_memory64);
                try imports.append(arena, .{ .names = names, .desc = body[desc_start..p] });
            }
            return .{ .start = start, .end = i, .imports = imports.items };
        }
        return null;
    }

    /// Returns the module `core_bytes` with this section.
    fn replaceIn(section: ImportSection, arena: std.mem.Allocator, core_bytes: []const u8) ![]u8 {
        var body: std.ArrayList(u8) = .empty;
        try writeU32Leb(arena, &body, @intCast(section.imports.len));
        for (section.imports) |import| {
            for (import.names) |name| {
                try writeU32Leb(arena, &body, @intCast(name.len));
                try body.appendSlice(arena, name);
            }
            try body.appendSlice(arena, import.desc);
        }

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, core_bytes[0..section.start]);
        try out.append(arena, 2);
        try writeU32Leb(arena, &out, @intCast(body.items.len));
        try out.appendSlice(arena, body.items);
        try out.appendSlice(arena, core_bytes[section.end..]);
        return out.items;
    }
};

const async_lower_prefix = "[async-lower]";

/// Whether `import` is for the function `name` of the interface `module`. `renameAsyncCalls` can add a second prefix.
fn isImportOf(import: core_imports.ImportEntry, module: []const u8, name: []const u8) bool {
    return import.kind == .func and std.mem.eql(u8, import.module_name, module) and
        std.mem.eql(u8, withoutAsyncLower(import.field_name), name);
}

fn withoutAsyncLower(name: []const u8) []const u8 {
    var result = name;
    while (std.mem.cutPrefix(u8, result, async_lower_prefix)) |rest| result = rest;
    return result;
}

/// Whether the import of an async function is for asynchronous calls. For wit-bindgen and wit-component, these
/// imports start with `[async-lower]`, and the plain name is for synchronous calls. libc, the standard library,
/// and programs for earlier versions of wazig also use the plain name for asynchronous calls, which is clear from
/// the type: it is never the same for both. An asynchronous call always returns an `i32`. A synchronous one only
/// does so for a result that is one number. Then, the asynchronous one has a pointer for it after the parameters,
/// or after the pointer to them if there are more than four, so the number of parameters differs.
fn isAsyncCall(import: core_imports.ImportEntry, async_sig: component_abi.LoweredCoreSig) bool {
    if (std.mem.startsWith(u8, import.field_name, async_lower_prefix)) return true;
    return if (import.sig) |sig| sigEqualsCore(sig, async_sig) else false;
}

/// Bindings can import a function by its plain name for synchronous calls, while libc or other code uses the same
/// name for asynchronous ones. A component can't have two imports with the same name, so this adds
/// `[async-lower]` to the asynchronous one, and a second time if the module also imports that.
fn renameAsyncCalls(
    ar: std.mem.Allocator,
    core_bytes: []u8,
    core: *core_imports.Owned,
    world: metadata_decode.DecodedWorld,
    is_memory64: bool,
) ![]u8 {
    const imports = try ar.dupe(core_imports.ImportEntry, core.interface.imports);
    const externs = try world.externsWithRoot(ar);
    var any_renamed = false;
    for (imports, 0..) |*import, i| {
        if (import.kind != .func or !hasOtherImport(imports, i, import.field_name)) continue;
        const ext = externs[metadata_decode.findImport(externs, import.module_name) orelse continue];
        const async_sig = for (ext.funcs) |func| {
            if (!func.sig.is_async or !std.mem.eql(u8, func.name, import.field_name)) continue;
            const resolver: component_abi.TypeResolver = .{ .inst_decls = ext.inst_decls, .world_decls = world.world_decls };
            break try component_abi.lowerCoreSigForArch(ar, .{ .func = func.sig, .resolver = resolver }, is_memory64);
        } else continue;
        if (!isAsyncCall(import.*, async_sig)) continue;
        while (hasOtherImport(imports, i, import.field_name)) {
            import.field_name = try std.mem.concat(ar, u8, &.{ async_lower_prefix, import.field_name });
        }
        any_renamed = true;
    }
    if (!any_renamed) return core_bytes;

    const section = (try ImportSection.parse(ar, core_bytes)).?;
    for (section.imports, imports) |*import, renamed| import.names[1] = renamed.field_name;
    core.interface.imports = imports;
    return section.replaceIn(ar, core_bytes);
}

/// Adds wrappers to the core module for what the host can call. See `task_hooks.zig`.
fn addExportWrappers(
    alloc: std.mem.Allocator,
    ar: std.mem.Allocator,
    opts: BuildComponentOptions,
    core_bytes: []u8,
    core: *core_imports.Owned,
    world: metadata_decode.DecodedWorld,
    is_memory64: bool,
) ![]u8 {
    if (coreFuncExport(core.interface, task_hooks.hook_name) == null and !is_memory64) return core_bytes;

    const exports = try ar.dupe(core_imports.ExportEntry, core.interface.exports);
    core.interface.exports = exports;
    var functions: std.ArrayList([]const u8) = .empty;
    var with_rep64: std.ArrayList(task_hooks.WithRep64) = .empty;
    for (try world.externsWithRoot(ar)) |ext| if (ext.is_export) for (ext.funcs) |func| {
        const name = if (std.mem.eql(u8, ext.qualified_name, root_name))
            func.name
        else
            try std.fmt.allocPrint(ar, "{s}#{s}", .{ ext.qualified_name, func.name });
        try functions.append(ar, name);
        if (!is_memory64) continue;
        const ftr: component_abi.FuncTypeRef = .{
            .func = func.sig,
            .resolver = .{ .inst_decls = ext.inst_decls, .world_decls = world.world_decls },
        };
        const params32 = (try component_abi.exportCoreSigForArch(ar, ftr, true, .sync)).params;
        const params64 = try component_abi.exportParamsWithRep64(ar, ftr);
        if (std.mem.eql(core_wtypes.ValType, params32, params64)) continue;
        for ([_][]const u8{ "", "[async-lift]", "[async-lift-stackful]" }) |prefix| {
            try narrowReps(ar, exports, try std.mem.concat(ar, u8, &.{ prefix, name }), params32, params64, &with_rep64);
        }
    };
    var destructors: std.ArrayList([]const u8) = .empty;
    for (try collectExportedResources(ar, world, core_bytes)) |resource| {
        const name = resource.dtor_export orelse continue;
        try destructors.append(ar, name);
        if (is_memory64) try narrowReps(ar, exports, name, &.{.i32}, &.{.i64}, &with_rep64);
    }

    return task_hooks.wrapExports(ar, core_bytes, &core.module, .{
        .functions = functions.items,
        .destructors = destructors.items,
        .with_rep64 = with_rep64.items,
    }) catch |err| switch (err) {
        error.InvalidTaskHook => return failExport(
            alloc,
            opts,
            "core export '{s}' has the wrong signature: expected one i32 parameter and no result",
            .{task_hooks.hook_name},
        ),
        else => |e| return e,
    };
}

/// If the export takes representations of resources as an `i64`, this adds it to `with_rep64`, and changes its type to
/// that of the wrapper. `params32` and `params64` are what it can take.
fn narrowReps(
    ar: std.mem.Allocator,
    exports: []core_imports.ExportEntry,
    name: []const u8,
    params32: []const core_wtypes.ValType,
    params64: []const core_wtypes.ValType,
    with_rep64: *std.ArrayList(task_hooks.WithRep64),
) !void {
    for (exports) |*exp| {
        if (exp.kind != .func or !std.mem.eql(u8, exp.name, name)) continue;
        const sig = &(exp.sig orelse return);
        if (sig.params.len != params32.len) return;
        const params = try ar.dupe(core_wtypes.ValType, sig.params);
        for (params, params32, params64) |*param, param32, param64| {
            if (param.* == param64) param.* = param32;
        }
        if (std.mem.eql(core_wtypes.ValType, params, sig.params)) return;
        sig.params = params;
        return with_rep64.append(ar, .{ .name = name, .host_params = params });
    }
}

/// Whether one of the imports after or before `imports[index]` has the same module and the name `field`.
fn hasOtherImport(imports: []const core_imports.ImportEntry, index: usize, field: []const u8) bool {
    return for (imports, 0..) |other, i| {
        if (i != index and std.mem.eql(u8, other.module_name, imports[index].module_name) and
            std.mem.eql(u8, other.field_name, field)) break true;
    } else false;
}

const LebRead = struct { value: u32, bytes_read: usize };

/// Discover the `memory` and `cabi_realloc` exports of a stripped
/// core wasm module. Both are needed to lower imported component
/// methods that take or return `string` / `list` — the canon.lower
/// op references them via `(memory <main_inst.memory>)` +
/// `(realloc <main_inst.cabi_realloc>)`.
///
/// Scans the core wasm's export section only (assumes the
/// `component-type:*` custom sections have already been stripped).
/// Returns null for either field if the export is absent — callers
/// gate on these to decide whether shim+fixup wiring is even
/// possible.
const CoreExports = struct {
    /// Name under which the core module exports its memory, or null
    /// if no memory export was found.
    memory_name: ?[]const u8,
    /// Name under which the core module exports its `cabi_realloc`
    /// func, or null if no func export with that name exists.
    realloc_name: ?[]const u8,
    /// Name under which the core module exports `__indirect_function_table`,
    /// or null if absent (needed by `thread.new-indirect`).
    indirect_table_name: ?[]const u8 = null,
    /// True iff the core module's linear memory uses 64-bit addressing (memory64 / cm64).
    is_memory64: bool = false,
};

fn skipLeb(buf: []const u8, start: usize) !usize {
    var i: usize = start;
    while (i < buf.len) : (i += 1) {
        if ((buf[i] & 0x80) == 0) return i + 1;
    }
    return error.LebTruncated;
}

/// Returns the position after the import descriptor at `start`. Sets `is_memory64` for a memory with 64-bit addressing.
fn skipImportDesc(body: []const u8, start: usize, is_memory64: *bool) !usize {
    var p = start;
    if (p >= body.len) return error.InvalidCoreModule;
    const kind = body[p];
    p += 1;
    switch (kind) {
        0 => p = try skipLeb(body, p),
        1 => {
            if (p >= body.len) return error.InvalidCoreModule;
            const et = body[p];
            p += 1;
            if (et == 0x63 or et == 0x64) p = try skipLeb(body, p);
            const flags = try readU32Leb(body, p);
            p += flags.bytes_read;
            p = try skipLeb(body, p);
            if ((flags.value & 0x01) != 0) p = try skipLeb(body, p);
        },
        2 => {
            const flags = try readU32Leb(body, p);
            p += flags.bytes_read;
            if ((flags.value & 0x04) != 0) is_memory64.* = true;
            p = try skipLeb(body, p);
            if ((flags.value & 0x01) != 0) p = try skipLeb(body, p);
            if ((flags.value & 0x08) != 0) p = try skipLeb(body, p);
        },
        3 => {
            if (p >= body.len) return error.InvalidCoreModule;
            const vt = body[p];
            p += 1;
            if (vt == 0x63 or vt == 0x64) p = try skipLeb(body, p);
            if (p >= body.len) return error.InvalidCoreModule;
            p += 1;
        },
        4 => {
            if (p >= body.len) return error.InvalidCoreModule;
            p += 1;
            p = try skipLeb(body, p);
        },
        else => return error.InvalidCoreModule,
    }
    return p;
}

fn probeCoreExports(core_bytes: []const u8) !CoreExports {
    if (core_bytes.len < 8) return error.InvalidCoreModule;
    if (!std.mem.eql(u8, core_bytes[0..4], "\x00asm")) return error.InvalidCoreModule;

    var memory_name: ?[]const u8 = null;
    var realloc_name: ?[]const u8 = null;
    var indirect_table_name: ?[]const u8 = null;
    var is_memory64: bool = false;

    var i: usize = 8;
    while (i < core_bytes.len) {
        const id = core_bytes[i];
        i += 1;
        const sz = try readU32Leb(core_bytes, i);
        i += sz.bytes_read;
        if (i + sz.value > core_bytes.len) return error.InvalidCoreModule;
        const body = core_bytes[i .. i + sz.value];
        i += sz.value;

        switch (id) {
            2 => {
                // Section ID 2 = import section: check imported memory limits for memory64 flag (0x04).
                var p: usize = 0;
                const n = try readU32Leb(body, p);
                p += n.bytes_read;
                var k: u32 = 0;
                while (k < n.value) : (k += 1) {
                    const ml = try readU32Leb(body, p);
                    p += ml.bytes_read;
                    if (p + ml.value > body.len) return error.InvalidCoreModule;
                    p += ml.value;
                    const fl = try readU32Leb(body, p);
                    p += fl.bytes_read;
                    if (p + fl.value > body.len) return error.InvalidCoreModule;
                    p += fl.value;
                    p = try skipImportDesc(body, p, &is_memory64);
                }
            },
            5 => {
                // Section ID 5 = memory section: check first memory's limits flags for memory64 (0x04).
                var p: usize = 0;
                const n = try readU32Leb(body, p);
                p += n.bytes_read;
                if (n.value > 0) {
                    const flags = try readU32Leb(body, p);
                    if ((flags.value & 0x04) != 0) is_memory64 = true;
                }
            },
            7 => {
                // Section ID 7 = export section.
                var p: usize = 0;
                const n = try readU32Leb(body, p);
                p += n.bytes_read;
                var k: u32 = 0;
                while (k < n.value) : (k += 1) {
                    const nl = try readU32Leb(body, p);
                    p += nl.bytes_read;
                    if (p + nl.value > body.len) return error.InvalidCoreModule;
                    const name = body[p .. p + nl.value];
                    p += nl.value;
                    if (p >= body.len) return error.InvalidCoreModule;
                    const kind = body[p];
                    p += 1;
                    const idx = try readU32Leb(body, p);
                    p += idx.bytes_read;
                    // export kinds: 0=func, 1=table, 2=memory, 3=global, 4=tag.
                    switch (kind) {
                        0 => if (std.mem.eql(u8, name, "cabi_realloc")) {
                            realloc_name = name;
                        },
                        1 => if (std.mem.eql(u8, name, "__indirect_function_table")) {
                            indirect_table_name = name;
                        },
                        2 => if (memory_name == null) {
                            // First memory export wins; canonical convention
                            // is "memory" but a malformed name shouldn't trip
                            // the probe — the canon.lower opt references the
                            // memory by core-memory index, not by name.
                            memory_name = name;
                        },
                        else => {},
                    }
                }
                break;
            },
            else => {},
        }
    }

    return .{
        .memory_name = memory_name,
        .realloc_name = realloc_name,
        .indirect_table_name = indirect_table_name,
        .is_memory64 = is_memory64,
    };
}

fn readU32Leb(buf: []const u8, start: usize) !LebRead {
    var result: u32 = 0;
    var shift: u5 = 0;
    var i: usize = start;
    while (i < buf.len) : (i += 1) {
        const b = buf[i];
        result |= @as(u32, b & 0x7f) << shift;
        if ((b & 0x80) == 0) return .{ .value = result, .bytes_read = i + 1 - start };
        if (shift >= 25) return error.LebOverflow;
        shift += 7;
    }
    return error.LebTruncated;
}

fn writeU32Leb(alloc: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var x = v;
    while (true) {
        var b: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x != 0) b |= 0x80;
        try out.append(alloc, b);
        if (x == 0) break;
    }
}

// ── tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;
const metadata_encode = wabt.component.wit.metadata_encode;
const loader = wabt.component.loader;

test "builtinWaits: only functions that can let another thread run" {
    const Names = struct { []const u8, []const u8 };
    for ([_]Names{
        .{ "[stream]stream<u8>", "read" },
        .{ "[stream]stream<u8>", "cancel-write" },
        .{ "[future]wasi:http/types@0.3.0#[static]response.new#1", "write" },
        .{ "[future]$root##unit", "cancel-read" },
        .{ "[waitable-set]", "wait" },
        .{ "[subtask]", "cancel" },
        .{ "[yield]", "yield" },
        .{ "[thread]", "suspend" },
        .{ "[thread]", "yield-then-promote" },
        .{ "$root", "[waitable-set-wait]" },
        .{ "$root", "[subtask-cancel]" },
        .{ "$root", "[thread-yield]" },
        .{ "$root", "[thread-suspend-then-resume]" },
        .{ "[export]$root", "[waitable-set-wait]" },
    }) |names| try testing.expect(builtinWaits(names[0], names[1]));

    for ([_]Names{
        .{ "[stream]stream<u8>", "read-async" },
        .{ "[stream]stream<u8>", "cancel-read-async" },
        .{ "[stream]stream<u8>", "new" },
        .{ "[future]$root##unit", "drop-readable" },
        .{ "[waitable-set]", "poll" },
        .{ "[waitable]", "join" },
        .{ "[subtask]", "cancel-async" },
        .{ "[subtask]", "drop" },
        .{ "[thread]", "index" },
        .{ "[thread]", "new-indirect" },
        .{ "$root", "[waitable-set-poll]" },
        .{ "$root", "[async-lower][subtask-cancel]" },
        .{ "$root", "[thread-resume-later]" },
        .{ "$root", "[context-get-0]" },
        .{ "[export]$root", "[task-return]f" },
        // A function of an interface. The WIT world says whether it is `async`.
        .{ "wasi:cli/stdout@0.3.0", "wait" },
    }) |names| try testing.expect(!builtinWaits(names[0], names[1]));
}

pub const ExportTestImport = struct {
    module: []const u8,
    field: []const u8,
    params: []const core_wtypes.ValType,
    results: []const core_wtypes.ValType,
};

pub const ExportTestFunc = struct {
    name: []const u8,
    params: []const core_wtypes.ValType,
    results: []const core_wtypes.ValType,
    /// Instructions after the local-declaration count, including the final `end`.
    body: ?[]const u8 = null,
};

fn appendTestSection(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    id: u8,
    body: []const u8,
) !void {
    try out.append(alloc, id);
    try writeU32Leb(alloc, out, @intCast(body.len));
    try out.appendSlice(alloc, body);
}

fn appendTestName(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    name: []const u8,
) !void {
    try writeU32Leb(alloc, out, @intCast(name.len));
    try out.appendSlice(alloc, name);
}

fn appendTestFuncType(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    params: []const core_wtypes.ValType,
    results: []const core_wtypes.ValType,
) !void {
    try out.append(alloc, 0x60);
    try writeU32Leb(alloc, out, @intCast(params.len));
    for (params) |param| try out.append(alloc, @intCast(@backingInt(param)));
    try writeU32Leb(alloc, out, @intCast(results.len));
    for (results) |result| try out.append(alloc, @intCast(@backingInt(result)));
}

const ExportTestCoreOptions = struct {
    export_memory: bool = false,
    memory64: bool = false,
};

/// Also for the tests in `root.zig`.
pub fn buildExportTestCoreWithOptions(
    alloc: std.mem.Allocator,
    wit_source: []const u8,
    world_name: []const u8,
    imports: []const ExportTestImport,
    funcs: []const ExportTestFunc,
    options: ExportTestCoreOptions,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x00asm\x01\x00\x00\x00");

    {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try writeU32Leb(alloc, &body, @intCast(imports.len + funcs.len));
        for (imports) |im| try appendTestFuncType(&body, alloc, im.params, im.results);
        for (funcs) |func| try appendTestFuncType(&body, alloc, func.params, func.results);
        try appendTestSection(&out, alloc, 1, body.items);
    }

    if (imports.len != 0) {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try writeU32Leb(alloc, &body, @intCast(imports.len));
        for (imports, 0..) |im, i| {
            try appendTestName(&body, alloc, im.module);
            try appendTestName(&body, alloc, im.field);
            try body.append(alloc, 0);
            try writeU32Leb(alloc, &body, @intCast(i));
        }
        try appendTestSection(&out, alloc, 2, body.items);
    }

    if (funcs.len != 0) {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try writeU32Leb(alloc, &body, @intCast(funcs.len));
        for (funcs, 0..) |_, i| try writeU32Leb(alloc, &body, @intCast(imports.len + i));
        try appendTestSection(&out, alloc, 3, body.items);
    }

    if (options.export_memory) {
        try appendTestSection(&out, alloc, 5, if (options.memory64) &.{ 1, 0x04, 1 } else &.{ 1, 0, 1 });
    }

    {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try writeU32Leb(alloc, &body, @intCast(funcs.len + @intFromBool(options.export_memory)));
        if (options.export_memory) {
            try appendTestName(&body, alloc, "memory");
            try body.appendSlice(alloc, &.{ 2, 0 });
        }
        for (funcs, 0..) |func, i| {
            try appendTestName(&body, alloc, func.name);
            try body.append(alloc, 0);
            try writeU32Leb(alloc, &body, @intCast(imports.len + i));
        }
        try appendTestSection(&out, alloc, 7, body.items);
    }

    if (funcs.len != 0) {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try writeU32Leb(alloc, &body, @intCast(funcs.len));
        for (funcs) |func| {
            var code = std.ArrayList(u8).empty;
            defer code.deinit(alloc);
            try code.append(alloc, 0);
            if (func.body) |instructions| {
                try code.appendSlice(alloc, instructions);
            } else {
                for (func.results) |result| {
                    switch (result) {
                        .i32 => try code.appendSlice(alloc, &.{ 0x41, 0 }),
                        .i64 => try code.appendSlice(alloc, &.{ 0x42, 0 }),
                        else => return error.UnsupportedTestSignature,
                    }
                }
                try code.append(alloc, 0x0b);
            }
            try writeU32Leb(alloc, &body, @intCast(code.items.len));
            try body.appendSlice(alloc, code.items);
        }
        try appendTestSection(&out, alloc, 10, body.items);
    }

    const payload = try metadata_encode.encodeWorldFromSource(alloc, wit_source, world_name);
    defer alloc.free(payload);
    var custom = std.ArrayList(u8).empty;
    defer custom.deinit(alloc);
    const section_name = try std.fmt.allocPrint(alloc, "component-type:{s}", .{world_name});
    defer alloc.free(section_name);
    try appendTestName(&custom, alloc, section_name);
    try custom.appendSlice(alloc, payload);
    try appendTestSection(&out, alloc, 0, custom.items);
    return out.toOwnedSlice(alloc);
}

fn buildExportTestCore(
    alloc: std.mem.Allocator,
    wit_source: []const u8,
    world_name: []const u8,
    imports: []const ExportTestImport,
    funcs: []const ExportTestFunc,
    export_memory: bool,
) ![]u8 {
    return buildExportTestCoreWithOptions(
        alloc,
        wit_source,
        world_name,
        imports,
        funcs,
        .{ .export_memory = export_memory },
    );
}

fn expectLiftOptsDetailed(
    component_bytes: []const u8,
    expect_async: bool,
    expect_callback: bool,
    expect_post_return: bool,
) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(component_bytes, arena.allocator());
    var lift_count: usize = 0;
    for (component.canons) |canon| switch (canon) {
        .lift => |lift| {
            lift_count += 1;
            var saw_async = false;
            var saw_callback = false;
            var saw_post_return = false;
            for (lift.opts) |opt| switch (opt) {
                .async_ => saw_async = true,
                .callback => saw_callback = true,
                .post_return => saw_post_return = true,
                else => {},
            };
            try testing.expectEqual(expect_async, saw_async);
            try testing.expectEqual(expect_callback, saw_callback);
            try testing.expectEqual(expect_post_return, saw_post_return);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), lift_count);
}

fn expectLiftOpts(
    component_bytes: []const u8,
    expect_async: bool,
    expect_callback: bool,
) !void {
    return expectLiftOptsDetailed(component_bytes, expect_async, expect_callback, false);
}

test "packageOf: splits the package from a qualified interface name (#302)" {
    try testing.expectEqualStrings("wasi:cli", packageOf("wasi:cli/stdout@0.3.0"));
    try testing.expectEqualStrings("wasi:filesystem", packageOf("wasi:filesystem/types@0.3.0"));
    try testing.expectEqualStrings("wasi:cli", packageOf("wasi:cli/types@0.3.0"));
    // No `/` → whole string (defensive).
    try testing.expectEqualStrings("bare", packageOf("bare"));
}

test "buildComponent: export names select synchronous, callback, and stackful lifts on both paths" {
    const forms = [_]struct {
        prefix: []const u8,
        expect_async: bool,
        expect_callback: bool,
    }{
        .{ .prefix = "", .expect_async = false, .expect_callback = false },
        .{ .prefix = "[async-lift]", .expect_async = true, .expect_callback = true },
        .{ .prefix = "[async-lift-stackful]", .expect_async = true, .expect_callback = false },
    };
    for ([_]bool{ false, true }) |shim_path| {
        const wit_source = if (shim_path)
            \\package test:exports@0.1.0;
            \\interface api { run: async func(value: string); }
            \\world w { export api; }
        else
            \\package test:exports@0.1.0;
            \\interface api { run: async func(); }
            \\world w { export api; }
        ;
        const base_name = "test:exports/api@0.1.0#run";
        for (forms) |form| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const ar = arena.allocator();

            var funcs = std.ArrayList(ExportTestFunc).empty;
            const main_name = try std.fmt.allocPrint(ar, "{s}{s}", .{ form.prefix, base_name });
            try funcs.append(ar, .{
                .name = main_name,
                .params = if (shim_path) &.{ .i32, .i32 } else &.{},
                .results = if (form.expect_callback) &.{.i32} else &.{},
            });
            if (form.expect_callback) try funcs.append(ar, .{
                .name = try std.fmt.allocPrint(ar, "[callback][async-lift]{s}", .{base_name}),
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            });
            if (shim_path) try funcs.append(ar, .{
                .name = "cabi_realloc",
                .params = &.{ .i32, .i32, .i32, .i32 },
                .results = &.{.i32},
            });

            const core = try buildExportTestCore(
                testing.allocator,
                wit_source,
                "w",
                &.{},
                funcs.items,
                shim_path,
            );
            defer testing.allocator.free(core);
            const component = try buildComponent(testing.allocator, core);
            defer testing.allocator.free(component);
            try expectLiftOpts(component, form.expect_async, form.expect_callback);
        }
    }
}

test "buildComponent: guest export ABI handles compound and resource results on wasm32 and wasm64" {
    const ResultCase = struct {
        wit_source: []const u8,
        indirect_result: bool,
        string_param: bool = false,
    };
    const cases = [_]ResultCase{
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { record pair { x: s32, y: s32 } get: async func() -> pair; }
            \\world w { export api; }
            ,
            .indirect_result = true,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { get: async func() -> string; }
            \\world w { export api; }
            ,
            .indirect_result = true,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { get: async func() -> list<u8>; }
            \\world w { export api; }
            ,
            .indirect_result = true,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { get: async func() -> option<u32>; }
            \\world w { export api; }
            ,
            .indirect_result = true,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { get: async func() -> result<u32, string>; }
            \\world w { export api; }
            ,
            .indirect_result = true,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { resource item {} get: async func() -> own<item>; }
            \\world w { export api; }
            ,
            .indirect_result = false,
        },
        .{
            .wit_source =
            \\package test:results@0.1.0;
            \\interface api { resource item {} get: async func(label: string) -> own<item>; }
            \\world w { export api; }
            ,
            .indirect_result = false,
            .string_param = true,
        },
    };
    const forms = [_]struct {
        prefix: []const u8,
        kind: ExportLiftKind,
    }{
        .{ .prefix = "", .kind = .sync },
        .{ .prefix = "[async-lift]", .kind = .async_callback },
        .{ .prefix = "[async-lift-stackful]", .kind = .async_stackful },
    };
    const base_name = "test:results/api@0.1.0#get";

    for ([_]bool{ false, true }) |memory64| {
        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        for (cases) |case| {
            for (forms) |form| {
                var arena = std.heap.ArenaAllocator.init(testing.allocator);
                defer arena.deinit();
                const ar = arena.allocator();

                var funcs = std.ArrayList(ExportTestFunc).empty;
                try funcs.append(ar, .{
                    .name = try std.fmt.allocPrint(ar, "{s}{s}", .{ form.prefix, base_name }),
                    .params = if (case.string_param)
                        try ar.dupe(core_wtypes.ValType, &.{ ptr_ty, ptr_ty })
                    else
                        &.{},
                    .results = switch (form.kind) {
                        .sync => if (case.indirect_result)
                            try ar.dupe(core_wtypes.ValType, &.{ptr_ty})
                        else
                            &.{.i32},
                        .async_callback => &.{.i32},
                        .async_stackful => &.{},
                    },
                });
                if (form.kind == .async_callback) try funcs.append(ar, .{
                    .name = try std.fmt.allocPrint(ar, "[callback][async-lift]{s}", .{base_name}),
                    .params = &.{ .i32, .i32, .i32 },
                    .results = &.{.i32},
                });
                if (form.kind == .sync) try funcs.append(ar, .{
                    .name = try std.fmt.allocPrint(ar, "cabi_post_{s}", .{base_name}),
                    .params = if (case.indirect_result)
                        try ar.dupe(core_wtypes.ValType, &.{ptr_ty})
                    else
                        &.{.i32},
                    .results = &.{},
                });

                const needs_memory = case.indirect_result or case.string_param;
                if (needs_memory) try funcs.append(ar, .{
                    .name = "cabi_realloc",
                    .params = try ar.dupe(core_wtypes.ValType, &.{ ptr_ty, ptr_ty, ptr_ty, ptr_ty }),
                    .results = try ar.dupe(core_wtypes.ValType, &.{ptr_ty}),
                });

                const core = try buildExportTestCoreWithOptions(
                    testing.allocator,
                    case.wit_source,
                    "w",
                    &.{},
                    funcs.items,
                    .{ .export_memory = needs_memory, .memory64 = memory64 },
                );
                defer testing.allocator.free(core);
                const component = try buildComponent(testing.allocator, core);
                defer testing.allocator.free(component);
                try expectLiftOptsDetailed(
                    component,
                    form.kind != .sync,
                    form.kind == .async_callback,
                    form.kind == .sync,
                );
            }
        }
    }
}

test "buildComponent: guest exports spill more than sixteen parameters for every lift kind" {
    const wit_source =
        \\package test:wide@0.1.0;
        \\interface api {
        \\  run: async func(
        \\    p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32,
        \\    p7: u32, p8: u32, p9: u32, p10: u32, p11: u32, p12: u32,
        \\    p13: u32, p14: u32, p15: u32, p16: u32, p17: u32
        \\  );
        \\}
        \\world w { export api; }
    ;
    const base_name = "test:wide/api@0.1.0#run";
    const forms = [_]struct {
        prefix: []const u8,
        kind: ExportLiftKind,
    }{
        .{ .prefix = "", .kind = .sync },
        .{ .prefix = "[async-lift]", .kind = .async_callback },
        .{ .prefix = "[async-lift-stackful]", .kind = .async_stackful },
    };

    for ([_]bool{ false, true }) |memory64| {
        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        for (forms) |form| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var funcs = std.ArrayList(ExportTestFunc).empty;
            try funcs.append(ar, .{
                .name = try std.fmt.allocPrint(ar, "{s}{s}", .{ form.prefix, base_name }),
                .params = try ar.dupe(core_wtypes.ValType, &.{ptr_ty}),
                .results = if (form.kind == .async_callback) &.{.i32} else &.{},
            });
            if (form.kind == .async_callback) try funcs.append(ar, .{
                .name = try std.fmt.allocPrint(ar, "[callback][async-lift]{s}", .{base_name}),
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            });
            try funcs.append(ar, .{
                .name = "cabi_realloc",
                .params = try ar.dupe(core_wtypes.ValType, &.{ ptr_ty, ptr_ty, ptr_ty, ptr_ty }),
                .results = try ar.dupe(core_wtypes.ValType, &.{ptr_ty}),
            });

            const core = try buildExportTestCoreWithOptions(
                testing.allocator,
                wit_source,
                "w",
                &.{},
                funcs.items,
                .{ .export_memory = true, .memory64 = memory64 },
            );
            defer testing.allocator.free(core);
            const component = try buildComponent(testing.allocator, core);
            defer testing.allocator.free(component);
            try expectLiftOpts(component, form.kind != .sync, form.kind == .async_callback);
        }
    }
}

test "buildComponent: async guest exports keep five flat parameters direct" {
    const wit_source =
        \\package test:five@0.1.0;
        \\interface api { run: async func(a: u32, b: u32, c: u32, d: u32, e: u32); }
        \\world w { export api; }
    ;
    const base_name = "test:five/api@0.1.0#run";
    const five_i32 = [_]core_wtypes.ValType{ .i32, .i32, .i32, .i32, .i32 };
    const forms = [_]struct {
        prefix: []const u8,
        kind: ExportLiftKind,
    }{
        .{ .prefix = "", .kind = .sync },
        .{ .prefix = "[async-lift]", .kind = .async_callback },
        .{ .prefix = "[async-lift-stackful]", .kind = .async_stackful },
    };
    for (forms) |form| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const ar = arena.allocator();
        var funcs = std.ArrayList(ExportTestFunc).empty;
        try funcs.append(ar, .{
            .name = try std.fmt.allocPrint(ar, "{s}{s}", .{ form.prefix, base_name }),
            .params = &five_i32,
            .results = if (form.kind == .async_callback) &.{.i32} else &.{},
        });
        if (form.kind == .async_callback) try funcs.append(ar, .{
            .name = try std.fmt.allocPrint(ar, "[callback][async-lift]{s}", .{base_name}),
            .params = &.{ .i32, .i32, .i32 },
            .results = &.{.i32},
        });
        const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{}, funcs.items, false);
        defer testing.allocator.free(core);
        const component = try buildComponent(testing.allocator, core);
        defer testing.allocator.free(component);
        try expectLiftOpts(component, form.kind != .sync, form.kind == .async_callback);
    }
}

test "buildComponent: top-level functions use all three export lift names" {
    const wit_source =
        \\package test:top@0.1.0;
        \\world w { export run: async func(value: u32) -> u32; }
    ;
    const forms = [_]struct {
        prefix: []const u8,
        expect_async: bool,
        expect_callback: bool,
    }{
        .{ .prefix = "", .expect_async = false, .expect_callback = false },
        .{ .prefix = "[async-lift]", .expect_async = true, .expect_callback = true },
        .{ .prefix = "[async-lift-stackful]", .expect_async = true, .expect_callback = false },
    };
    for ([_]bool{ false, true }) |memory64| {
        for (forms) |form| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            const main_name = try std.fmt.allocPrint(ar, "{s}run", .{form.prefix});
            var funcs = std.ArrayList(ExportTestFunc).empty;
            try funcs.append(ar, .{
                .name = main_name,
                .params = &.{.i32},
                .results = if (form.expect_async and !form.expect_callback) &.{} else &.{.i32},
            });
            if (form.expect_callback) try funcs.append(ar, .{
                .name = "[callback][async-lift]run",
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            });
            const core = try buildExportTestCoreWithOptions(
                testing.allocator,
                wit_source,
                "w",
                &.{},
                funcs.items,
                .{ .export_memory = true, .memory64 = memory64 },
            );
            defer testing.allocator.free(core);
            const component = try buildComponent(testing.allocator, core);
            defer testing.allocator.free(component);
            try expectLiftOpts(component, form.expect_async, form.expect_callback);
        }
    }
}

test "buildComponent: top-level async exports resolve task.return on both paths" {
    const wit_source =
        \\package test:top-task@0.1.0;
        \\world w { export run: async func(value: u32) -> u32; }
    ;
    const forms = [_]ExportLiftKind{ .async_callback, .async_stackful };
    for ([_]bool{ false, true }) |memory64| {
        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        for ([_]bool{ false, true }) |shim_path| {
            for (forms) |kind| {
                var arena = std.heap.ArenaAllocator.init(testing.allocator);
                defer arena.deinit();
                const ar = arena.allocator();
                var imports = std.ArrayList(ExportTestImport).empty;
                try imports.append(ar, .{
                    .module = "[export]$root",
                    .field = "[task-return]run",
                    .params = &.{.i32},
                    .results = &.{},
                });
                if (shim_path) try imports.append(ar, .{
                    .module = "[waitable-set]",
                    .field = "wait",
                    .params = try ar.dupe(core_wtypes.ValType, &.{ .i32, ptr_ty }),
                    .results = &.{.i32},
                });

                var funcs = std.ArrayList(ExportTestFunc).empty;
                try funcs.append(ar, .{
                    .name = if (kind == .async_callback) "[async-lift]run" else "[async-lift-stackful]run",
                    .params = &.{.i32},
                    .results = if (kind == .async_callback) &.{.i32} else &.{},
                    .body = if (kind == .async_callback)
                        &.{ 0x41, 0, 0x10, 0, 0x41, 2, 0x0b }
                    else
                        &.{ 0x41, 0, 0x10, 0, 0x0b },
                });
                if (kind == .async_callback) try funcs.append(ar, .{
                    .name = "[callback][async-lift]run",
                    .params = &.{ .i32, .i32, .i32 },
                    .results = &.{.i32},
                });

                const core = try buildExportTestCoreWithOptions(
                    testing.allocator,
                    wit_source,
                    "w",
                    imports.items,
                    funcs.items,
                    .{ .export_memory = shim_path, .memory64 = memory64 },
                );
                defer testing.allocator.free(core);
                const component = try buildComponent(testing.allocator, core);
                defer testing.allocator.free(component);
                try expectLiftOpts(component, true, kind == .async_callback);
            }
        }
    }
}

test "buildComponent: types, resources and functions of the world itself (#556)" {
    const wit_source =
        \\package t:t;
        \\interface i { record p { x: u32 } resource q; f: func() -> q; }
        \\world w {
        \\    use i.{p, q};
        \\    resource r { constructor(name: string); }
        \\    record both { a: p, b: r }
        \\    import take: func(a: both, b: borrow<q>) -> list<p>;
        \\    import named: i;
        \\    export give: func(a: list<p>) -> string;
        \\}
    ;
    const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{
        .{ .module = "$root", .field = "[constructor]r", .params = &.{ .i32, .i32 }, .results = &.{.i32} },
        .{ .module = "$root", .field = "[resource-drop]r", .params = &.{.i32}, .results = &.{} },
        .{ .module = "$root", .field = "take", .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{} },
        .{ .module = "$root", .field = "[context-get-0]", .params = &.{}, .results = &.{.i32} },
        .{ .module = "named", .field = "f", .params = &.{}, .results = &.{.i32} },
    }, &.{
        .{ .name = "give", .params = &.{ .i32, .i32 }, .results = &.{.i32} },
        .{ .name = "cabi_post_give", .params = &.{.i32}, .results = &.{} },
        .{ .name = "cabi_realloc", .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} },
    }, true);
    defer testing.allocator.free(core);
    const bytes = try buildComponent(testing.allocator, core);
    defer testing.allocator.free(bytes);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(bytes, arena.allocator());
    const names = [_][]const u8{ "t:t/i", "named", "p", "q", "r", "both", "[constructor]r", "take" };
    try testing.expectEqual(names.len, component.imports.len);
    for (component.imports, names) |import, name| try testing.expectEqualStrings(name, import.name);
    try testing.expectEqualStrings("t:t/i", component.imports[1].attributes[0].implements);
    try testing.expectEqual(1, component.exports.len);
    try testing.expectEqualStrings("give", component.exports[0].name);

    const main = for (component.core_instances) |instance| {
        if (instance == .instantiate and instance.instantiate.module_idx == 0) break instance.instantiate;
    } else unreachable;
    try testing.expectEqual(3, main.args.len);
    try testing.expectEqualStrings("named", main.args[1].name);
    try testing.expectEqualStrings("$root", main.args[2].name);
    var fields: std.StringHashMapUnmanaged(void) = .empty;
    for (component.core_instances[main.args[2].instance_idx].exports) |func| try fields.put(arena.allocator(), func.name, {});
    for ([_][]const u8{ "[constructor]r", "[resource-drop]r", "take", "[context-get-0]" }) |field| {
        try testing.expect(fields.contains(field));
    }
}

test "buildComponent: streams and futures in others have the numbers of wit-bindgen" {
    const wit_source =
        \\package t:t;
        \\interface i { record r { a: future<u64> } }
        \\world w { use i.{r}; import f: async func(a: future<stream<u8>>, b: stream<r>); }
    ;
    const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{
        .{ .module = "$root", .field = "[stream-drop-readable-0]f", .params = &.{.i32}, .results = &.{} },
        .{ .module = "$root", .field = "[future-drop-readable-1]f", .params = &.{.i32}, .results = &.{} },
        .{ .module = "$root", .field = "[future-drop-readable-2]f", .params = &.{.i32}, .results = &.{} },
        .{ .module = "$root", .field = "[stream-drop-readable-3]f", .params = &.{.i32}, .results = &.{} },
    }, &.{}, true);
    defer testing.allocator.free(core);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(
        try buildComponent(arena.allocator(), try normalizeAsyncImportNames(arena.allocator(), core)),
        arena.allocator(),
    );
    const Channel = struct { is_future: bool, element: ctypes.ValType };
    var channels: std.ArrayList(Channel) = .empty;
    for (component.canons) |canon| {
        const type_idx = switch (canon) {
            .future_drop_readable, .stream_drop_readable => |type_idx| type_idx,
            else => continue,
        };
        try channels.append(arena.allocator(), switch (component.types[component.type_indexspace[type_idx].type_def]) {
            .future => |future| .{ .is_future = true, .element = future.element.? },
            .stream => |stream| .{ .is_future = false, .element = stream.element.? },
            else => unreachable,
        });
    }
    try testing.expectEqual(4, channels.items.len);
    try testing.expectEqualDeep(Channel{ .is_future = false, .element = .u8 }, channels.items[0]);
    try testing.expect(channels.items[1].is_future and channels.items[1].element == .type_idx);
    try testing.expectEqualDeep(Channel{ .is_future = true, .element = .u64 }, channels.items[2]);
    try testing.expect(!channels.items[3].is_future and channels.items[3].element == .type_idx);
}

test "buildComponent: top-level plain async export that calls task.return gets migration error" {
    const wit_source =
        \\package test:top-task@0.1.0;
        \\world w { export run: async func(value: u32) -> u32; }
    ;
    const imports = [_]ExportTestImport{.{
        .module = "[export]$root",
        .field = "[task-return]run",
        .params = &.{.i32},
        .results = &.{},
    }};
    const funcs = [_]ExportTestFunc{.{
        .name = "run",
        .params = &.{.i32},
        .results = &.{.i32},
        .body = &.{ 0x41, 0, 0x10, 0, 0x41, 0, 0x0b },
    }};
    const core = try buildExportTestCore(testing.allocator, wit_source, "w", &imports, &funcs, false);
    defer testing.allocator.free(core);
    var diagnostic: []const u8 = undefined;
    try testing.expectError(
        error.InvalidWorldExport,
        buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
    );
    defer testing.allocator.free(diagnostic);
    try testing.expect(std.mem.indexOf(u8, diagnostic, "export it as '[async-lift-stackful]run'") != null);
}

test "buildComponent: invalid async export names and signatures have diagnostics" {
    const wit_source =
        \\package test:errors@0.1.0;
        \\interface api { run: async func(); }
        \\world w { export api; }
    ;
    const base_name = "test:errors/api@0.1.0#run";
    const cases = [_]struct {
        funcs: []const ExportTestFunc,
        message: []const u8,
    }{
        .{
            .funcs = &.{.{
                .name = "[async-lift]test:errors/api@0.1.0#run",
                .params = &.{},
                .results = &.{.i32},
            }},
            .message = "requires callback export",
        },
        .{
            .funcs = &.{
                .{
                    .name = "[async-lift]test:errors/api@0.1.0#run",
                    .params = &.{},
                    .results = &.{},
                },
                .{
                    .name = "[callback][async-lift]test:errors/api@0.1.0#run",
                    .params = &.{ .i32, .i32, .i32 },
                    .results = &.{.i32},
                },
            },
            .message = "wrong signature",
        },
        .{
            .funcs = &.{
                .{
                    .name = "[async-lift]test:errors/api@0.1.0#run",
                    .params = &.{},
                    .results = &.{.i32},
                },
                .{
                    .name = "[callback][async-lift]test:errors/api@0.1.0#run",
                    .params = &.{ .i32, .i32 },
                    .results = &.{.i32},
                },
            },
            .message = "callback export",
        },
        .{
            .funcs = &.{.{
                .name = "[async-lift-stackful]test:errors/api@0.1.0#run",
                .params = &.{},
                .results = &.{.i32},
            }},
            .message = "wrong signature",
        },
        .{
            .funcs = &.{
                .{ .name = base_name, .params = &.{}, .results = &.{} },
                .{
                    .name = "[async-lift-stackful]test:errors/api@0.1.0#run",
                    .params = &.{},
                    .results = &.{},
                },
            },
            .message = "more than one core export form",
        },
    };
    for (cases) |case| {
        const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{}, case.funcs, false);
        defer testing.allocator.free(core);
        var diagnostic: []const u8 = undefined;
        try testing.expectError(
            error.InvalidWorldExport,
            buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
        );
        defer testing.allocator.free(diagnostic);
        try testing.expect(std.mem.indexOf(u8, diagnostic, base_name) != null);
        try testing.expect(std.mem.indexOf(u8, diagnostic, case.message) != null);
    }
}

test "buildComponent: async lift names require an async WIT function" {
    const wit_source =
        \\package test:sync-only@0.1.0;
        \\interface api { run: func() -> u32; }
        \\world w { export api; }
    ;
    const cases = [_][]const ExportTestFunc{
        &.{
            .{
                .name = "[async-lift]test:sync-only/api@0.1.0#run",
                .params = &.{},
                .results = &.{.i32},
            },
            .{
                .name = "[callback][async-lift]test:sync-only/api@0.1.0#run",
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            },
        },
        &.{.{
            .name = "[async-lift-stackful]test:sync-only/api@0.1.0#run",
            .params = &.{},
            .results = &.{},
        }},
    };
    for (cases) |funcs| {
        const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{}, funcs, false);
        defer testing.allocator.free(core);
        var diagnostic: []const u8 = undefined;
        try testing.expectError(
            error.InvalidWorldExport,
            buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
        );
        defer testing.allocator.free(diagnostic);
        try testing.expect(std.mem.indexOf(u8, diagnostic, "is not async") != null);
    }
}

test "buildComponent: post-return signatures are validated and async lifts reject them" {
    const wit_source =
        \\package test:post-return@0.1.0;
        \\interface api { get: async func() -> string; }
        \\world w { export api; }
    ;
    const base_name = "test:post-return/api@0.1.0#get";

    for ([_]bool{ false, true }) |memory64| {
        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        const realloc = ExportTestFunc{
            .name = "cabi_realloc",
            .params = if (memory64) &.{ .i64, .i64, .i64, .i64 } else &.{ .i32, .i32, .i32, .i32 },
            .results = if (memory64) &.{.i64} else &.{.i32},
        };

        {
            const funcs = [_]ExportTestFunc{
                .{ .name = base_name, .params = &.{}, .results = if (memory64) &.{.i64} else &.{.i32} },
                .{ .name = "cabi_post_test:post-return/api@0.1.0#get", .params = &.{}, .results = &.{} },
                realloc,
            };
            const core = try buildExportTestCoreWithOptions(
                testing.allocator,
                wit_source,
                "w",
                &.{},
                &funcs,
                .{ .export_memory = true, .memory64 = memory64 },
            );
            defer testing.allocator.free(core);
            var diagnostic: []const u8 = undefined;
            try testing.expectError(
                error.InvalidWorldExport,
                buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
            );
            defer testing.allocator.free(diagnostic);
            try testing.expect(std.mem.indexOf(u8, diagnostic, "post-return core export") != null);
            try testing.expect(std.mem.indexOf(u8, diagnostic, "wrong signature") != null);
        }

        for ([_]ExportLiftKind{ .async_callback, .async_stackful }) |kind| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var funcs = std.ArrayList(ExportTestFunc).empty;
            try funcs.append(ar, .{
                .name = try std.fmt.allocPrint(ar, "{s}{s}", .{
                    if (kind == .async_callback) "[async-lift]" else "[async-lift-stackful]",
                    base_name,
                }),
                .params = &.{},
                .results = if (kind == .async_callback) &.{.i32} else &.{},
            });
            if (kind == .async_callback) try funcs.append(ar, .{
                .name = "[callback][async-lift]test:post-return/api@0.1.0#get",
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            });
            try funcs.append(ar, .{
                .name = "cabi_post_test:post-return/api@0.1.0#get",
                .params = try ar.dupe(core_wtypes.ValType, &.{ptr_ty}),
                .results = &.{},
            });
            try funcs.append(ar, realloc);
            const core = try buildExportTestCoreWithOptions(
                testing.allocator,
                wit_source,
                "w",
                &.{},
                funcs.items,
                .{ .export_memory = true, .memory64 = memory64 },
            );
            defer testing.allocator.free(core);
            var diagnostic: []const u8 = undefined;
            try testing.expectError(
                error.InvalidWorldExport,
                buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
            );
            defer testing.allocator.free(diagnostic);
            try testing.expect(std.mem.indexOf(u8, diagnostic, "cannot be used with async core export") != null);
        }
    }
}

test "buildComponent: plain async export rejects used task.return but ignores unrelated or unused imports" {
    const wit_source =
        \\package test:task-return@0.1.0;
        \\interface api { run: async func() -> u32; }
        \\world w { export api; }
    ;
    const base_name = "test:task-return/api@0.1.0#run";
    const task_return = ExportTestImport{
        .module = "[task-return]test:task-return/api@0.1.0#run",
        .field = "task-return",
        .params = &.{.i32},
        .results = &.{},
    };

    {
        const funcs = [_]ExportTestFunc{.{
            .name = base_name,
            .params = &.{},
            .results = &.{.i32},
            .body = &.{ 0x41, 0, 0x10, 0, 0x41, 0, 0x0b },
        }};
        const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{task_return}, &funcs, false);
        defer testing.allocator.free(core);
        var diagnostic: []const u8 = undefined;
        try testing.expectError(
            error.InvalidWorldExport,
            buildComponentWithOptions(testing.allocator, core, .{ .diagnostic = &diagnostic }),
        );
        defer testing.allocator.free(diagnostic);
        try testing.expect(std.mem.indexOf(u8, diagnostic, "export it as '[async-lift-stackful]") != null);
        try testing.expect(std.mem.indexOf(u8, diagnostic, base_name) != null);
    }

    {
        const funcs = [_]ExportTestFunc{.{
            .name = base_name,
            .params = &.{},
            .results = &.{.i32},
            .body = &.{ 0x41, 0, 0x0b },
        }};
        const core = try buildExportTestCore(testing.allocator, wit_source, "w", &.{task_return}, &funcs, false);
        defer testing.allocator.free(core);
        const component = try buildComponent(testing.allocator, core);
        defer testing.allocator.free(component);
        try expectLiftOpts(component, false, false);
    }

    {
        const two_func_wit =
            \\package test:task-return@0.1.0;
            \\interface api {
            \\  run: async func() -> u32;
            \\  other: async func() -> u32;
            \\}
            \\world w { export api; }
        ;
        const other_task_return = ExportTestImport{
            .module = "[task-return]test:task-return/api@0.1.0#other",
            .field = "task-return",
            .params = &.{.i32},
            .results = &.{},
        };
        const funcs = [_]ExportTestFunc{
            .{
                .name = base_name,
                .params = &.{},
                .results = &.{.i32},
            },
            .{
                .name = "[async-lift-stackful]test:task-return/api@0.1.0#other",
                .params = &.{},
                .results = &.{},
                .body = &.{ 0x41, 0, 0x10, 0, 0x0b },
            },
        };
        const core = try buildExportTestCore(
            testing.allocator,
            two_func_wit,
            "w",
            &.{other_task_return},
            &funcs,
            false,
        );
        defer testing.allocator.free(core);
        const component = try buildComponent(testing.allocator, core);
        defer testing.allocator.free(component);
    }
}

test "buildComponent: builds a wrapping component for the adder fixture" {
    // Synthesize an embedded core wasm by hand: minimal core module
    // exporting `docs:adder/add@0.1.0#add` (i32, i32) -> i32, with
    // a `component-type:adder` custom section appended.
    const core_only = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        // type section: 1 type — (func (param i32 i32) (result i32))
        0x01, 0x07, 0x01, 0x60,
        0x02, 0x7f, 0x7f, 0x01,
        0x7f,
        // function section: 1 func of type 0
        0x03, 0x02, 0x01,
        0x00,
        // export section: 1 export
        0x07, 28,   0x01,
        24,   'd',  'o',  'c',
        's',  ':',  'a',  'd',
        'd',  'e',  'r',  '/',
        'a',  'd',  'd',  '@',
        '0',  '.',  '1',  '.',
        '0',  '#',  'a',  'd',
        'd',  0x00, 0x00,
        // code section: 1 body
        0x0a,
        0x09, 0x01, 0x07, 0x00,
        0x20, 0x00, 0x20, 0x01,
        0x6a, 0x0b,
    };

    // Compute the component-type:adder payload.
    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package docs:adder@0.1.0;
        \\
        \\interface add {
        \\    add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world adder {
        \\    export add;
        \\}
    , "adder");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, &core_only);
    const cs_name = "component-type:adder";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    // Component preamble check.
    try testing.expect(comp_bytes.len > 16);
    try testing.expectEqualSlices(u8, "\x00asm", comp_bytes[0..4]);
    try testing.expectEqual(@as(u8, 0x0d), comp_bytes[4]); // version
    try testing.expectEqual(@as(u8, 0x01), comp_bytes[6]); // layer

    // Round-trip through loader: structure should match.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());
    try testing.expectEqual(@as(usize, 1), loaded.core_modules.len);
    try testing.expectEqual(@as(usize, 1), loaded.core_instances.len);
    try testing.expectEqual(@as(usize, 1), loaded.aliases.len);
    try testing.expectEqual(@as(usize, 1), loaded.types.len);
    try testing.expectEqual(@as(usize, 1), loaded.canons.len);
    try testing.expectEqual(@as(usize, 1), loaded.instances.len);
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try testing.expectEqualStrings("docs:adder/add@0.1.0", loaded.exports[0].name);
}

test "buildComponent #198: wraps cross-iface-use resources with import + alias + hoist" {
    // Mirrors the #191 reproducer end-to-end: the world imports a
    // resource-providing interface and exports another interface
    // whose func uses those resources via `use` + `own<R>`. Before
    // #198, buildComponent placed the decoded `.own = N` refs
    // verbatim into the wrapping component's flat type list, where
    // N indexed the originating iface body's slots — producing
    // dangling type refs that `wasm-tools validate` rejected.
    //
    // Synth core module: exports
    // `wasi:http/incoming-handler@0.2.6#handle` taking two i32s.
    // Name length: 39 bytes.
    const core_only = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        // type section: 1 type — (func (param i32 i32))
        0x01, 0x06, 0x01, 0x60,
        0x02, 0x7f, 0x7f, 0x00,
        // function section: 1 func of type 0
        0x03, 0x02, 0x01, 0x00,
        // export section: 1 export
        //   body = 1(count) + 1(name_len) + 39(name) + 1(sort) + 1(idx) = 43
        0x07, 43,   0x01, 39,
        'w',  'a',  's',  'i',
        ':',  'h',  't',  't',
        'p',  '/',  'i',  'n',
        'c',  'o',  'm',  'i',
        'n',  'g',  '-',  'h',
        'a',  'n',  'd',  'l',
        'e',  'r',  '@',  '0',
        '.',  '2',  '.',  '6',
        '#',  'h',  'a',  'n',
        'd',  'l',  'e',  0x00,
        0x00,
        // code section: 1 body
        0x0a, 0x04, 0x01,
        0x02, 0x00, 0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:http@0.2.6;
        \\
        \\interface types {
        \\    resource incoming-request {}
        \\    resource response-outparam {}
        \\}
        \\
        \\interface incoming-handler {
        \\    use types.{incoming-request, response-outparam};
        \\    handle: func(request: incoming-request, response-out: response-outparam);
        \\}
        \\
        \\world http-hello {
        \\    import types;
        \\    export incoming-handler;
        \\}
    , "http-hello");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:http-hello";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    // 1 import for the resource-providing interface.
    try testing.expectEqual(@as(usize, 1), loaded.imports.len);
    try testing.expectEqualStrings("wasi:http/types@0.2.6", loaded.imports[0].name);
    try testing.expect(loaded.imports[0].desc == .instance);

    // The import references an instance type whose decls are two
    // sub_resource exports for incoming-request + response-outparam.
    const inst_type_idx = loaded.imports[0].desc.instance;
    try testing.expect(inst_type_idx < loaded.type_indexspace.len);
    const inst_contrib = loaded.type_indexspace[inst_type_idx];
    try testing.expect(inst_contrib == .type_def);
    const inst_td = loaded.types[inst_contrib.type_def];
    try testing.expect(inst_td == .instance);
    const inst_decls = inst_td.instance.decls;
    try testing.expectEqual(@as(usize, 2), inst_decls.len);
    var saw_in_req = false;
    var saw_out = false;
    for (inst_decls) |d| switch (d) {
        .@"export" => |e| switch (e.desc) {
            .type => |tb| switch (tb) {
                .sub_resource => {
                    if (std.mem.eql(u8, e.name, "incoming-request")) saw_in_req = true;
                    if (std.mem.eql(u8, e.name, "response-outparam")) saw_out = true;
                },
                else => return error.UnexpectedTypeBound,
            },
            else => return error.UnexpectedExportDesc,
        },
        else => return error.UnexpectedInstanceDecl,
    };
    try testing.expect(saw_in_req);
    try testing.expect(saw_out);

    // 2 type-sort aliases (one per imported resource) + 1
    // core-func-sort alias (for the handle export).
    try testing.expectEqual(@as(usize, 3), loaded.aliases.len);
    var type_alias_count: usize = 0;
    var core_func_alias_count: usize = 0;
    for (loaded.aliases) |a| switch (a) {
        .instance_export => |ie| switch (ie.sort) {
            .type => type_alias_count += 1,
            .core => |cs| if (cs == .func) {
                core_func_alias_count += 1;
            },
            else => {},
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), type_alias_count);
    try testing.expectEqual(@as(usize, 1), core_func_alias_count);

    // 1 export for the lifted interface.
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try testing.expectEqualStrings("wasi:http/incoming-handler@0.2.6", loaded.exports[0].name);
    try testing.expect(loaded.exports[0].desc == .instance);

    // Canon lift count: one per exported func.
    try testing.expectEqual(@as(usize, 1), loaded.canons.len);
    try testing.expect(loaded.canons[0] == .lift);
    // The lift's func type's params must reference hoisted typedefs
    // (.type_idx) — NOT raw .own/.borrow. Resolve through to confirm
    // each landed on a `(type (own <alias_slot>))`.
    const lift = loaded.canons[0].lift;
    try testing.expect(lift.type_idx < loaded.type_indexspace.len);
    const ft_contrib = loaded.type_indexspace[lift.type_idx];
    try testing.expect(ft_contrib == .type_def);
    const ft = loaded.types[ft_contrib.type_def];
    try testing.expect(ft == .func);
    const fsig = ft.func;
    try testing.expectEqual(@as(usize, 2), fsig.params.len);
    for (fsig.params) |p| {
        try testing.expect(p.type == .type_idx);
        try testing.expect(p.type.type_idx < loaded.type_indexspace.len);
        const own_contrib = loaded.type_indexspace[p.type.type_idx];
        try testing.expect(own_contrib == .type_def);
        const hoisted = loaded.types[own_contrib.type_def];
        try testing.expect(hoisted == .val);
        try testing.expect(hoisted.val == .own);
    }
}

test "buildComponent #202: emits canon.lower + with-args for imported interface methods" {
    // Reproducer from cataggar/wabt#202: an imported resource method
    // (here `[constructor]fields` returning `own<fields>`) must be
    // wired through the wrapping component into the core wasm's
    // matching import. Before #202, `core_instances[0].instantiate.args`
    // was empty and no `canon.lower` was emitted, so the core import
    // dangled and wamr's interpreter quietly returned 0.
    //
    // Synth core module: 1 type `(func -> i32)`, 1 type
    // `(func i32 i32 -> )`, 1 import
    // `wasi:http/types@0.2.6.[constructor]fields` (type 1), 1 defined
    // func of type 2, 1 export
    // `wasi:http/incoming-handler@0.2.6#handle` (defined func idx 1).
    const core_only = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        // type section: 3 types
        //   body = 1(count) + 3(type 0: (func)) + 4(type 1: (func -> i32))
        //   + 5(type 2: (func i32 i32 -> )) = 13
        0x01, 13,   3,    0x60,
        0x00, 0x00, 0x60, 0x00,
        0x01, 0x7f, 0x60, 0x02,
        0x7f, 0x7f, 0x00,
        // import section: 1 import — wasi:http/types@0.2.6 . [constructor]fields : (func -> i32)
        //   entry = 22(module: 1+21) + 20(field: 1+19) + 1(kind) + 1(typeidx) = 44
        //   body  = 1(count) + 44 = 45
        0x02,
        45,   1,    21,   'w',
        'a',  's',  'i',  ':',
        'h',  't',  't',  'p',
        '/',  't',  'y',  'p',
        'e',  's',  '@',  '0',
        '.',  '2',  '.',  '6',
        19,   '[',  'c',  'o',
        'n',  's',  't',  'r',
        'u',  'c',  't',  'o',
        'r',  ']',  'f',  'i',
        'e',  'l',  'd',  's',
        0x00, 1,
        // function section: 1 func of type 2 (the handle)
           0x03, 2,
        1,    2,
        // export section: handle export (defined-func idx 1)
        //   entry = 40(name: 1+39) + 1(sort) + 1(idx) = 42
        //   body  = 1(count) + 42 = 43
           0x07, 43,
        1,    39,   'w',  'a',
        's',  'i',  ':',  'h',
        't',  't',  'p',  '/',
        'i',  'n',  'c',  'o',
        'm',  'i',  'n',  'g',
        '-',  'h',  'a',  'n',
        'd',  'l',  'e',  'r',
        '@',  '0',  '.',  '2',
        '.',  '6',  '#',  'h',
        'a',  'n',  'd',  'l',
        'e',  0x00, 1,
        // code section: 1 body (nop)
           0x0a,
        4,    1,    2,    0x00,
        0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:http@0.2.6;
        \\
        \\interface types {
        \\    resource fields {
        \\        constructor();
        \\    }
        \\    resource incoming-request {}
        \\    resource response-outparam {}
        \\}
        \\
        \\interface incoming-handler {
        \\    use types.{incoming-request, response-outparam};
        \\    handle: func(request: incoming-request, response-out: response-outparam);
        \\}
        \\
        \\world http-hello {
        \\    import types;
        \\    export incoming-handler;
        \\}
    , "http-hello");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:http-hello";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    // (1) Single instance-import for wasi:http/types@0.2.6, whose
    // instance-type body now includes a func-bound export for
    // `[constructor]fields` in addition to the three sub_resource
    // declarators #198 already verified.
    try testing.expectEqual(@as(usize, 1), loaded.imports.len);
    try testing.expectEqualStrings("wasi:http/types@0.2.6", loaded.imports[0].name);
    try testing.expect(loaded.imports[0].desc == .instance);
    const inst_type_idx = loaded.imports[0].desc.instance;
    const inst_contrib = loaded.type_indexspace[inst_type_idx];
    try testing.expect(inst_contrib == .type_def);
    const inst_td = loaded.types[inst_contrib.type_def];
    try testing.expect(inst_td == .instance);
    var saw_ctor_func_export = false;
    var saw_fields_sub = false;
    for (inst_td.instance.decls) |d| switch (d) {
        .@"export" => |e| switch (e.desc) {
            .type => |tb| if (tb == .sub_resource and std.mem.eql(u8, e.name, "fields")) {
                saw_fields_sub = true;
            },
            .func => if (std.mem.eql(u8, e.name, "[constructor]fields")) {
                saw_ctor_func_export = true;
            },
            else => {},
        },
        else => {},
    };
    try testing.expect(saw_fields_sub);
    try testing.expect(saw_ctor_func_export);

    // (2) A component-level alias pulls `[constructor]fields` into the
    // wrapping component's func indexspace, sourced from the types
    // import instance (component-instance idx 0).
    var saw_ctor_alias = false;
    for (loaded.aliases) |a| switch (a) {
        .instance_export => |ie| if (ie.sort == .func and
            std.mem.eql(u8, ie.name, "[constructor]fields") and
            ie.instance_idx == 0)
        {
            saw_ctor_alias = true;
        },
        else => {},
    };
    try testing.expect(saw_ctor_alias);

    // (3) Exactly one canon.lower (for the constructor) and one
    // canon.lift (for the handle export). The lower's func_idx must
    // resolve back to an imported func — i.e. it must point at a
    // component func indexspace slot whose contributor is an alias.
    var n_lower: usize = 0;
    var n_lift: usize = 0;
    for (loaded.canons) |c| switch (c) {
        .lower => n_lower += 1,
        .lift => n_lift += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), n_lower);
    try testing.expectEqual(@as(usize, 1), n_lift);

    // (4) Two core instances: an inline-exports bundle (idx 0) and
    // the main instantiation (idx 1). The bundle exposes
    // `[constructor]fields` as a core func; the main carries one
    // `(with …)` arg sourcing it.
    try testing.expectEqual(@as(usize, 2), loaded.core_instances.len);
    try testing.expect(loaded.core_instances[0] == .exports);
    var saw_bundle_ctor = false;
    for (loaded.core_instances[0].exports) |ie| {
        if (std.mem.eql(u8, ie.name, "[constructor]fields") and ie.sort_idx.sort == .func) {
            saw_bundle_ctor = true;
        }
    }
    try testing.expect(saw_bundle_ctor);

    try testing.expect(loaded.core_instances[1] == .instantiate);
    const main_inst = loaded.core_instances[1].instantiate;
    try testing.expectEqual(@as(u32, 0), main_inst.module_idx);
    try testing.expectEqual(@as(usize, 1), main_inst.args.len);
    try testing.expectEqualStrings("wasi:http/types@0.2.6", main_inst.args[0].name);
    try testing.expectEqual(@as(u32, 0), main_inst.args[0].instance_idx);

    // (5) The handle export remains intact — Phase 3 still hooks the
    // exported func onto the main core instance (now idx 1, not 0).
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try testing.expectEqualStrings(
        "wasi:http/incoming-handler@0.2.6",
        loaded.exports[0].name,
    );

    // (6) #203 regression: the #202 reproducer must keep using the
    // no-opts fast path — every canon.lower opts list is empty and
    // there's exactly 1 core module (no shim/fixup machinery).
    try testing.expectEqual(@as(usize, 1), loaded.core_modules.len);
    for (loaded.canons) |c| switch (c) {
        .lower => |l| try testing.expectEqual(@as(usize, 0), l.opts.len),
        else => {},
    };
}

test "buildComponent #203a: string/list params trigger shim+fixup + opts" {
    // Reproducer for #203: an imported method whose sig contains
    // `string` and `list` forces canon.lower to take memory +
    // realloc + string-encoding opts. The wrapping component emits
    // the shim+fixup trampoline pattern to break the
    // forward-reference cycle between canon.lower (which needs
    // main's memory/cabi_realloc exports) and main's instantiation
    // (which needs the lowered funcs as `(with …)` args).
    //
    // Synth core wasm: exports `wasi:http/incoming-handler@0.2.6#handle`
    // plus the `memory` + `cabi_realloc` exports the shim/fixup
    // path requires.
    const core_only = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 14,   2,    0x60, 0x02, 0x7f, 0x7f, 0x00,
        0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 3,    2,    0,    1,    0x05, 3,    1,
        0x00, 0x01, 0x07, 67,   3,    39,   'w',  'a',
        's',  'i',  ':',  'h',  't',  't',  'p',  '/',
        'i',  'n',  'c',  'o',  'm',  'i',  'n',  'g',
        '-',  'h',  'a',  'n',  'd',  'l',  'e',  'r',
        '@',  '0',  '.',  '2',  '.',  '6',  '#',  'h',
        'a',  'n',  'd',  'l',  'e',  0x00, 0,    6,
        'm',  'e',  'm',  'o',  'r',  'y',  0x02, 0,
        12,   'c',  'a',  'b',  'i',  '_',  'r',  'e',
        'a',  'l',  'l',  'o',  'c',  0x00, 1,    0x0a,
        9,    2,    2,    0x00, 0x0b, 4,    0x00, 0x41,
        0x00, 0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:http@0.2.6;
        \\
        \\interface types {
        \\    resource fields {
        \\        constructor();
        \\        append: func(name: string, value: list<u8>) -> string;
        \\    }
        \\    resource incoming-request {}
        \\    resource response-outparam {}
        \\}
        \\
        \\interface incoming-handler {
        \\    use types.{incoming-request, response-outparam};
        \\    handle: func(request: incoming-request, response-out: response-outparam);
        \\}
        \\
        \\world http-hello {
        \\    import types;
        \\    export incoming-handler;
        \\}
    , "http-hello");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:http-hello";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    // (1) Three core modules: main, shim, fixup.
    try testing.expectEqual(@as(usize, 3), loaded.core_modules.len);

    // (2) At least one canon.lower carries memory + realloc +
    // string_encoding opts. The constructor (handle-only) lowers
    // without opts; append takes `string` + `list<u8>` and returns
    // `string`, forcing all three.
    var saw_full_opts = false;
    var saw_string_encoding_utf8 = false;
    for (loaded.canons) |c| switch (c) {
        .lower => |l| {
            var has_memory = false;
            var has_realloc = false;
            var has_encoding = false;
            for (l.opts) |o| switch (o) {
                .memory => has_memory = true,
                .realloc => has_realloc = true,
                .string_encoding => |enc| {
                    has_encoding = true;
                    if (enc == .utf8) saw_string_encoding_utf8 = true;
                },
                else => {},
            };
            if (has_memory and has_realloc and has_encoding) saw_full_opts = true;
        },
        else => {},
    };
    try testing.expect(saw_full_opts);
    try testing.expect(saw_string_encoding_utf8);

    // (3) Core-instance topology: shim, per-iface bundle (1),
    // main, fixup-args bundle, fixup. With one funcful import
    // shape that's 5 entries total.
    try testing.expectEqual(@as(usize, 5), loaded.core_instances.len);
    try testing.expect(loaded.core_instances[0] == .instantiate);
    try testing.expectEqual(@as(u32, 1), loaded.core_instances[0].instantiate.module_idx);
    try testing.expect(loaded.core_instances[4] == .instantiate);
    try testing.expectEqual(@as(u32, 2), loaded.core_instances[4].instantiate.module_idx);

    // (4) The handle export survives intact.
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try testing.expectEqualStrings(
        "wasi:http/incoming-handler@0.2.6",
        loaded.exports[0].name,
    );
}

test "buildComponent #203b: handle-only world stays on no-opts fast path" {
    // Verifies that a world whose imported funcs touch only handles
    // + primitives skips the shim/fixup machinery entirely. Same
    // WIT shape as the #202 reproducer but asserts the negative
    // side: no extra core modules, no extra core instances, no
    // canon.lower opts.
    const core_only = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        0x01, 13,   3,    0x60,
        0x00, 0x00, 0x60, 0x00,
        0x01, 0x7f, 0x60, 0x02,
        0x7f, 0x7f, 0x00, 0x02,
        45,   1,    21,   'w',
        'a',  's',  'i',  ':',
        'h',  't',  't',  'p',
        '/',  't',  'y',  'p',
        'e',  's',  '@',  '0',
        '.',  '2',  '.',  '6',
        19,   '[',  'c',  'o',
        'n',  's',  't',  'r',
        'u',  'c',  't',  'o',
        'r',  ']',  'f',  'i',
        'e',  'l',  'd',  's',
        0x00, 1,    0x03, 2,
        1,    2,    0x07, 43,
        1,    39,   'w',  'a',
        's',  'i',  ':',  'h',
        't',  't',  'p',  '/',
        'i',  'n',  'c',  'o',
        'm',  'i',  'n',  'g',
        '-',  'h',  'a',  'n',
        'd',  'l',  'e',  'r',
        '@',  '0',  '.',  '2',
        '.',  '6',  '#',  'h',
        'a',  'n',  'd',  'l',
        'e',  0x00, 1,    0x0a,
        4,    1,    2,    0x00,
        0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:http@0.2.6;
        \\
        \\interface types {
        \\    resource fields { constructor(); }
        \\    resource incoming-request {}
        \\    resource response-outparam {}
        \\}
        \\
        \\interface incoming-handler {
        \\    use types.{incoming-request, response-outparam};
        \\    handle: func(request: incoming-request, response-out: response-outparam);
        \\}
        \\
        \\world http-hello {
        \\    import types;
        \\    export incoming-handler;
        \\}
    , "http-hello");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:http-hello";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    try testing.expectEqual(@as(usize, 1), loaded.core_modules.len);
    // Fast path emits: 1 inline-export bundle + 1 main = 2 core instances.
    try testing.expectEqual(@as(usize, 2), loaded.core_instances.len);
    // No canon.lower opts: handle-only sigs.
    for (loaded.canons) |c| switch (c) {
        .lower => |l| try testing.expectEqual(@as(usize, 0), l.opts.len),
        else => {},
    };
}

test "buildComponent #203c: shim/fixup needed but core lacks memory export → error" {
    // Same WIT as #203a (forces shim/fixup), but the synth core
    // wasm omits both `memory` and `cabi_realloc`. The classifier
    // routes to the shim/fixup path, which then can't satisfy its
    // memory/realloc opts and must surface a clear error rather
    // than silently emitting unwirable canon.lower entries.
    const core_only = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60,
        0x02, 0x7f, 0x7f, 0x00,
        0x03, 0x02, 0x01, 0x00,
        0x07, 43,   0x01, 39,
        'w',  'a',  's',  'i',
        ':',  'h',  't',  't',
        'p',  '/',  'i',  'n',
        'c',  'o',  'm',  'i',
        'n',  'g',  '-',  'h',
        'a',  'n',  'd',  'l',
        'e',  'r',  '@',  '0',
        '.',  '2',  '.',  '6',
        '#',  'h',  'a',  'n',
        'd',  'l',  'e',  0x00,
        0x00, 0x0a, 0x04, 0x01,
        0x02, 0x00, 0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:http@0.2.6;
        \\
        \\interface types {
        \\    resource fields {
        \\        constructor();
        \\        append: func(name: string, value: list<u8>) -> string;
        \\    }
        \\    resource incoming-request {}
        \\    resource response-outparam {}
        \\}
        \\
        \\interface incoming-handler {
        \\    use types.{incoming-request, response-outparam};
        \\    handle: func(request: incoming-request, response-out: response-outparam);
        \\}
        \\
        \\world http-hello {
        \\    import types;
        \\    export incoming-handler;
        \\}
    , "http-hello");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:http-hello";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    try testing.expectError(
        error.MissingCoreExportMemory,
        buildComponent(testing.allocator, core_with_ct.items),
    );
}

test "buildComponent #206: cross-iface use in imported method body triggers outer-alias rebase" {
    // Reproducer for #206 (follow-up to #203). One imported iface
    // (`api`) `use`s a resource from another imported iface
    // (`streams`); its method's `string` param forces shim/fixup.
    // The encoded `api` body contains an
    // `alias outer (type 1 K)` whose K points at the metadata's
    // world body — a scope the wrapping component doesn't
    // reconstruct verbatim. Before this fix the body lift was
    // dangling; after the fix the wrapping component emits a
    // top-level `alias instance_export sort=.type` from the
    // `streams` import instance and rewrites the body's outer
    // alias to point at that new top-level slot.
    //
    // Synth core wasm: identical layout to #203a (handle export +
    // memory + cabi_realloc), reused for convenience. The `api`
    // import's wired `consume` func is unused by the core but
    // still gets a canon.lower + shim slot.
    const core_only = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 14,   2,    0x60, 0x02, 0x7f, 0x7f, 0x00,
        0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 3,    2,    0,    1,    0x05, 3,    1,
        0x00, 0x01, 0x07, 67,   3,    39,   'd',  'o',
        'c',  's',  ':',  'd',  'e',  'm',  'o',  '/',
        'i',  'n',  'c',  'o',  'm',  'i',  'n',  'g',
        '-',  'h',  'a',  'n',  'd',  'l',  'e',  'r',
        '@',  '0',  '.',  '1',  '.',  '0',  '#',  'h',
        'a',  'n',  'd',  'l',  'e',  0x00, 0,    6,
        'm',  'e',  'm',  'o',  'r',  'y',  0x02, 0,
        12,   'c',  'a',  'b',  'i',  '_',  'r',  'e',
        'a',  'l',  'l',  'o',  'c',  0x00, 1,    0x0a,
        9,    2,    2,    0x00, 0x0b, 4,    0x00, 0x41,
        0x00, 0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package docs:demo@0.1.0;
        \\
        \\interface streams {
        \\    resource input-stream { }
        \\}
        \\
        \\interface api {
        \\    use streams.{input-stream};
        \\    consume: func(name: string) -> own<input-stream>;
        \\}
        \\
        \\interface incoming-handler {
        \\    handle: func(a: u32, b: u32);
        \\}
        \\
        \\world demo {
        \\    import streams;
        \\    import api;
        \\    export incoming-handler;
        \\}
    , "demo");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:demo";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    // (1) Shim/fixup path — three core modules.
    try testing.expectEqual(@as(usize, 3), loaded.core_modules.len);

    // (2) Two instance imports — `streams` (idx 0) + `api` (idx 1).
    try testing.expectEqual(@as(usize, 2), loaded.imports.len);
    try testing.expectEqualStrings("docs:demo/streams@0.1.0", loaded.imports[0].name);
    try testing.expectEqualStrings("docs:demo/api@0.1.0", loaded.imports[1].name);

    // (3) A top-level `alias instance_export sort=.type` rebased
    // from `streams` exposes `input-stream` at wrapping-component
    // scope. This is the alias the rebase pass emits so the
    // `api` body's `alias outer` no longer dangles.
    var saw_rebased_alias = false;
    var rebased_alias_slot: ?u32 = null;
    for (loaded.type_indexspace, 0..) |contrib, slot| {
        if (contrib != .alias) continue;
        const a = loaded.aliases[contrib.alias];
        if (a != .instance_export) continue;
        const ie = a.instance_export;
        if (ie.sort == .type and
            ie.instance_idx == 0 and
            std.mem.eql(u8, ie.name, "input-stream"))
        {
            saw_rebased_alias = true;
            rebased_alias_slot = @intCast(slot);
        }
    }
    try testing.expect(saw_rebased_alias);
    try testing.expect(rebased_alias_slot != null);

    // (4) The `api` body's `alias outer (type 1 K)` decls have
    // been rewritten: K now points at a wrapping-component slot
    // whose contributor is an `alias instance_export sort=.type`
    // (i.e. the rebased alias from (3)), not at a dangling
    // metadata-world-body slot.
    const api_inst_type_idx = loaded.imports[1].desc.instance;
    const api_inst_contrib = loaded.type_indexspace[api_inst_type_idx];
    try testing.expect(api_inst_contrib == .type_def);
    const api_inst_td = loaded.types[api_inst_contrib.type_def];
    try testing.expect(api_inst_td == .instance);
    var saw_rebased_body_outer = false;
    for (api_inst_td.instance.decls) |d| switch (d) {
        .alias => |a| switch (a) {
            .outer => |o| {
                if (o.sort != .type) continue;
                try testing.expectEqual(@as(u32, 1), o.outer_count);
                // The rewritten idx must land on the top-level
                // rebased alias slot — both the value and the
                // contributor kind must match.
                try testing.expect(o.idx < loaded.type_indexspace.len);
                const contrib = loaded.type_indexspace[o.idx];
                try testing.expect(contrib == .alias);
                const top_alias = loaded.aliases[contrib.alias];
                try testing.expect(top_alias == .instance_export);
                try testing.expect(top_alias.instance_export.sort == .type);
                try testing.expectEqualStrings("input-stream", top_alias.instance_export.name);
                try testing.expectEqual(@as(u32, 0), top_alias.instance_export.instance_idx);
                saw_rebased_body_outer = true;
            },
            else => {},
        },
        else => {},
    };
    try testing.expect(saw_rebased_body_outer);

    // (5) `consume` is wired with full canon-lower opts (string
    // param forces memory + utf8 encoding; the `own<input-stream>`
    // result is a scalar handle so no realloc needed). At least
    // one canon.lower carries memory + string_encoding.
    var saw_consume_opts = false;
    for (loaded.canons) |c| switch (c) {
        .lower => |l| {
            var has_memory = false;
            var has_encoding = false;
            for (l.opts) |o| switch (o) {
                .memory => has_memory = true,
                .string_encoding => has_encoding = true,
                else => {},
            };
            if (has_memory and has_encoding) saw_consume_opts = true;
        },
        else => {},
    };
    try testing.expect(saw_consume_opts);
}

test "buildComponent #195p5: canonical wasi-http proxy world e2e" {
    const wit_encode = wabt.component.wit.metadata_encode;
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const alloc = ar.allocator();

    // Encode the proxy world's component-type metadata in-memory from bundled wasi-canon.
    const ct_payload = try wit_encode.encodeWorldFromSource(
        testing.allocator,
        @embedFile("wit/wasi-canon/0.2.6/http/proxy.wit"),
        "proxy",
    );
    defer testing.allocator.free(ct_payload);
    try testing.expect(ct_payload.len > 0);

    // Synthesise a core wasm exporting
    // `wasi:http/incoming-handler@0.2.6#handle (i32, i32) -> ()`
    // plus the `memory` + `cabi_realloc` exports any wasi:p2
    // proxy ships, since wasi:http's imported methods take
    // `string`/`list` args and so trip the #203 shim/fixup
    // emission path which canon.lower's against both.
    const core_only = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: 2 types
        //   type 0: (func i32 i32) -> ()             — handle
        //   type 1: (func i32 i32 i32 i32) -> i32    — cabi_realloc
        0x01, 14,   2,    0x60, 0x02, 0x7f, 0x7f, 0x00,
        0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f,
        // function section: 2 funcs
        0x03, 3,    2,    0,    1,
        // memory section: 1 memory, initial=1 page, no max
           0x05, 3,    1,
        0x00, 0x01,
        // export section: handle, memory, cabi_realloc
        //   body = 1(count) + 42(handle) + 9(memory) + 15(cabi) = 67
        0x07, 67,   3,    39,   'w',  'a',
        's',  'i',  ':',  'h',  't',  't',  'p',  '/',
        'i',  'n',  'c',  'o',  'm',  'i',  'n',  'g',
        '-',  'h',  'a',  'n',  'd',  'l',  'e',  'r',
        '@',  '0',  '.',  '2',  '.',  '6',  '#',  'h',
        'a',  'n',  'd',  'l',  'e',  0x00, 0,    6,
        'm',  'e',  'm',  'o',  'r',  'y',  0x02, 0,
        12,   'c',  'a',  'b',  'i',  '_',  'r',  'e',
        'a',  'l',  'l',  'o',  'c',  0x00, 1,
        // code section: 2 bodies
        //   handle:        size=2, locals=0, end
        //   cabi_realloc:  size=4, locals=0, i32.const 0, end
           0x0a,
        9,    2,    2,    0x00, 0x0b, 4,    0x00, 0x41,
        0x00, 0x0b,
    };
    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:proxy";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);
    try testing.expect(comp_bytes.len > 0);

    // The wrapping component must parse cleanly. Validators
    // (wasm-tools) accept this binary in interactive runs; this
    // in-process check uses the wabt loader as a smoke-test
    // proxy to keep the test self-contained.
    const loaded = try loader.load(comp_bytes, alloc);
    try testing.expect(loaded.imports.len >= 1);
    try testing.expect(loaded.exports.len >= 1);
    // The exported instance must be the proxy world's
    // incoming-handler export.
    var saw_export = false;
    for (loaded.exports) |e| {
        if (std.mem.indexOf(u8, e.name, "wasi:http/incoming-handler@0.2.6") != null) {
            saw_export = true;
            break;
        }
    }
    try testing.expect(saw_export);

    // (#206) Cross-iface alias rebase: every `alias outer (type 1
    // K)` decl inside any transplanted imported instance-type body
    // resolves into the wrapping-component typespace (not into the
    // dangling metadata-world-body typespace it referred to before
    // the rebase pass). For each imported instance type body in
    // the wrapping component, walk its decls and assert each
    // `alias outer` lands on a top-level slot whose contributor is
    // a `alias instance_export sort=.type` from an instance import
    // of the wrapping component.
    //
    // We also assert that at least one such rebased outer-alias
    // exists — the canonical wasi-http proxy world has dozens of
    // `use` clauses across `wasi:http/*`, so the rebase must have
    // fired on this fixture.
    var n_rebased: usize = 0;
    for (loaded.imports) |imp| {
        if (imp.desc != .instance) continue;
        const inst_type_idx = imp.desc.instance;
        if (inst_type_idx >= loaded.type_indexspace.len) continue;
        const contrib = loaded.type_indexspace[inst_type_idx];
        if (contrib != .type_def) continue;
        const td = loaded.types[contrib.type_def];
        if (td != .instance) continue;
        for (td.instance.decls) |d| switch (d) {
            .alias => |a| switch (a) {
                .outer => |o| {
                    if (o.sort != .type) continue;
                    try testing.expectEqual(@as(u32, 1), o.outer_count);
                    try testing.expect(o.idx < loaded.type_indexspace.len);
                    const tgt = loaded.type_indexspace[o.idx];
                    try testing.expect(tgt == .alias);
                    const top_alias = loaded.aliases[tgt.alias];
                    try testing.expect(top_alias == .instance_export);
                    try testing.expect(top_alias.instance_export.sort == .type);
                    try testing.expect(top_alias.instance_export.instance_idx < loaded.imports.len);
                    n_rebased += 1;
                },
                else => {},
            },
            else => {},
        };
    }
    try testing.expect(n_rebased > 0);
}

test "buildComponent: rejects core wasm without component-type section" {
    const bare = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
    };
    try testing.expectError(error.MissingComponentTypeSection, buildComponent(testing.allocator, &bare));
}

test "coreImportsModule: detects wasi_snapshot_preview1 import" {
    // Hand-rolled core wasm: 1 type `(func)`, 1 import
    // `wasi_snapshot_preview1.fd_write` of that type. Import section
    // body is: count(1) + LEB(22)+"wasi_snapshot_preview1"(22) +
    // LEB(8)+"fd_write"(8) + kind(1) + typeidx(1) = 35 bytes = 0x23.
    const core = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        // type section: 1 type — (func)
        0x01, 0x04, 0x01, 0x60,
        0x00, 0x00,
        // import section: 1 import — wasi_snapshot_preview1.fd_write (func type 0)
        0x02, 0x23,
        0x01, 22,   'w',  'a',
        's',  'i',  '_',  's',
        'n',  'a',  'p',  's',
        'h',  'o',  't',  '_',
        'p',  'r',  'e',  'v',
        'i',  'e',  'w',  '1',
        8,    'f',  'd',  '_',
        'w',  'r',  'i',  't',
        'e',  0x00, 0x00,
    };
    try testing.expect(coreImportsModule(testing.allocator, &core, "wasi_snapshot_preview1"));
    try testing.expect(!coreImportsModule(testing.allocator, &core, "env"));
}

test "coreImportsModule: bare core with no imports returns false" {
    const bare = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
    };
    try testing.expect(!coreImportsModule(testing.allocator, &bare, "wasi_snapshot_preview1"));
}

test "coreImportsModule: malformed input returns false (no crash)" {
    const garbage = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    try testing.expect(!coreImportsModule(testing.allocator, &garbage, "wasi_snapshot_preview1"));
}

test "builtin_adapter: embedded adapter wasm is a valid wasm preamble" {
    const bytes = builtin_adapter.wasi_preview1_command_wasm;
    try testing.expect(bytes.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm", bytes[0..4]);
}

test "builtin_adapter: embedded reactor adapter wasm is a valid wasm preamble" {
    const bytes = builtin_adapter.wasi_preview1_reactor_wasm;
    try testing.expect(bytes.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm", bytes[0..4]);
}

test "builtin_adapter: command artifact's encoded world declares wasi:cli/run export" {
    const adapter_decode = wabt.component.adapter.decode;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const world = try adapter_decode.parseFromAdapterCore(
        arena.allocator(),
        builtin_adapter.wasi_preview1_command_wasm,
    );
    // Command shape: exactly one export — `wasi:cli/run@0.2.6` —
    // since the wrapping component lifts the adapter's `$run` body
    // into a top-level `wasi:cli/run` instance.
    try testing.expectEqual(@as(usize, 1), world.exports.len);
    try testing.expect(std.mem.startsWith(u8, world.exports[0].name, "wasi:cli/run@"));
}

test "builtin_adapter: reactor artifact's encoded world declares no exports (no wasi:cli/run)" {
    const adapter_decode = wabt.component.adapter.decode;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const world = try adapter_decode.parseFromAdapterCore(
        arena.allocator(),
        builtin_adapter.wasi_preview1_reactor_wasm,
    );
    // Reactor shape: the wrapping component lifts the embed's own
    // exports directly (e.g. `wasi:http/incoming-handler.handle`),
    // so the adapter declares no `wasi:cli/run` (or any other)
    // export. Tracked under cataggar/wabt#167.
    try testing.expectEqual(@as(usize, 0), world.exports.len);
}

test "builtin_adapter: reactor world imports the same preview2 surface as command (minus the run export)" {
    const adapter_decode = wabt.component.adapter.decode;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const cmd_world = try adapter_decode.parseFromAdapterCore(
        arena.allocator(),
        builtin_adapter.wasi_preview1_command_wasm,
    );
    const rx_world = try adapter_decode.parseFromAdapterCore(
        arena.allocator(),
        builtin_adapter.wasi_preview1_reactor_wasm,
    );

    // Same import count + same import names in the same order.
    // `world reactor` in `preview1.wit` mirrors `world command`
    // verbatim (minus the trailing `export wasi:cli/run@0.2.6;`),
    // so the encoded world's import surface must match byte-for-byte.
    try testing.expectEqual(cmd_world.imports.len, rx_world.imports.len);
    for (cmd_world.imports, rx_world.imports) |c, r| {
        try testing.expectEqualStrings(c.name, r.name);
    }
}

// ── #208: `poll_oneoff` export presence + GC-pass survival ─────────────────
// wasi-libc + Zig stdlib pull `poll_oneoff` in via standard startup
// imports; the adapter must export it (even as an ENOSYS stub) so
// `gc.run`'s required-export seeding succeeds and `wabt component
// new` doesn't bail out with `error.MissingRequiredExport`.

test "builtin_adapter: command exports poll_oneoff with the canonical preview1 signature (#208)" {
    var owned = try core_imports.extract(testing.allocator, builtin_adapter.wasi_preview1_command_wasm);
    defer owned.deinit();

    const e = owned.interface.findExport("poll_oneoff") orelse {
        return error.PollOneoffMissingFromCommandAdapter;
    };
    try testing.expect(e.kind == .func);
    const sig = e.sig.?;
    // poll_oneoff(in_ptr, out_ptr, nsubscriptions, nevents_ptr) -> errno
    // Core-wasm shape: (i32, i32, i32, i32) -> i32.
    try testing.expectEqual(@as(usize, 4), sig.params.len);
    for (sig.params) |p| try testing.expectEqual(wabt.types.ValType.i32, p);
    try testing.expectEqual(@as(usize, 1), sig.results.len);
    try testing.expectEqual(wabt.types.ValType.i32, sig.results[0]);
}

test "builtin_adapter: reactor imports the embed's cabi_realloc, and no _start" {
    var owned = try core_imports.extract(testing.allocator, builtin_adapter.wasi_preview1_reactor_wasm);
    defer owned.deinit();
    // Without an allocator, nearly every preview1 call traps.
    var imports_realloc = false;
    for (owned.interface.imports) |im| {
        if (!std.mem.eql(u8, im.module_name, "__main_module__")) continue;
        try testing.expectEqualStrings("cabi_realloc", im.field_name);
        imports_realloc = true;
    }
    try testing.expect(imports_realloc);
}

test "builtin_adapter: reactor exports poll_oneoff with the canonical preview1 signature (#208)" {
    var owned = try core_imports.extract(testing.allocator, builtin_adapter.wasi_preview1_reactor_wasm);
    defer owned.deinit();

    const e = owned.interface.findExport("poll_oneoff") orelse {
        return error.PollOneoffMissingFromReactorAdapter;
    };
    try testing.expect(e.kind == .func);
    const sig = e.sig.?;
    try testing.expectEqual(@as(usize, 4), sig.params.len);
    for (sig.params) |p| try testing.expectEqual(wabt.types.ValType.i32, p);
    try testing.expectEqual(@as(usize, 1), sig.results.len);
    try testing.expectEqual(wabt.types.ValType.i32, sig.results[0]);
}

test "builtin_adapter: gc.run satisfies a poll_oneoff requirement (regression for #208)" {
    // Concrete repro of issue #208's failing path: an embed that
    // imports `wasi_snapshot_preview1.poll_oneoff` causes the
    // splicer to seed `gc.run`'s required-export set with
    // `"poll_oneoff"`. Before this fix the adapter had no
    // `poll_oneoff` export and `gc.run` returned
    // `error.MissingRequiredExport` immediately. With the ENOSYS
    // stub in place gc.run must succeed AND the survival-set
    // bytes must re-load cleanly.
    const gc = wabt.component.adapter.gc;
    const required = [_][]const u8{"poll_oneoff"};

    const out_cmd = try gc.run(
        testing.allocator,
        builtin_adapter.wasi_preview1_command_wasm,
        &required,
    );
    defer testing.allocator.free(out_cmd);
    try testing.expect(out_cmd.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm", out_cmd[0..4]);

    const out_rx = try gc.run(
        testing.allocator,
        builtin_adapter.wasi_preview1_reactor_wasm,
        &required,
    );
    defer testing.allocator.free(out_rx);
    try testing.expect(out_rx.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm", out_rx[0..4]);
}

test "probeStartExport: core with `_start` func export -> .yes" {
    // Hand-rolled core wasm:
    //   - type 0: (func)
    //   - 1 func (typeidx 0)
    //   - export "_start" func 0
    //   - code: 1 body, empty (just `end`)
    const core = [_]u8{
        // preamble
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: 1 type — (func)
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
        // function section: 1 func, type 0
        0x03, 0x02,
        0x01, 0x00,
        // export section: 1 export — "_start" func 0
        0x07, 0x0a, 0x01, 6,    '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00,
        // code section: 1 body — `(end)`
        0x0a, 0x04,
        0x01, 0x02, 0x00, 0x0b,
    };
    try testing.expectEqual(StartExportProbe.yes, probeStartExport(testing.allocator, &core));
}

test "probeStartExport: core without `_start` export -> .no" {
    // Same shape as above but exports `other` instead of `_start`.
    const core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x09, 0x01, 5,    'o',  't',
        'h',  'e',  'r',  0x00, 0x00, 0x0a, 0x04, 0x01,
        0x02, 0x00, 0x0b,
    };
    try testing.expectEqual(StartExportProbe.no, probeStartExport(testing.allocator, &core));
}

test "probeStartExport: bare core wasm preamble -> .no" {
    const bare = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
    };
    try testing.expectEqual(StartExportProbe.no, probeStartExport(testing.allocator, &bare));
}

test "probeStartExport: malformed input -> .parse_error" {
    const garbage = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    try testing.expectEqual(StartExportProbe.parse_error, probeStartExport(testing.allocator, &garbage));
}

test "pickBuiltinAdapter: command core selects command-shape adapter" {
    // Re-use the `_start` export fixture from probeStartExport.
    const core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0a, 0x01, 6,    '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00, 0x0a, 0x04,
        0x01, 0x02, 0x00, 0x0b,
    };
    const picked = pickBuiltinAdapter(testing.allocator, &core);
    try testing.expectEqual(builtin_adapter.wasi_preview1_command_wasm.ptr, picked.ptr);
}

test "pickBuiltinAdapter: reactor core (no _start) selects reactor-shape adapter" {
    const core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x09, 0x01, 5,    'o',  't',
        'h',  'e',  'r',  0x00, 0x00, 0x0a, 0x04, 0x01,
        0x02, 0x00, 0x0b,
    };
    const picked = pickBuiltinAdapter(testing.allocator, &core);
    try testing.expectEqual(builtin_adapter.wasi_preview1_reactor_wasm.ptr, picked.ptr);
}

test "pickBuiltinAdapter: malformed core falls back to command-shape adapter" {
    const garbage = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const picked = pickBuiltinAdapter(testing.allocator, &garbage);
    try testing.expectEqual(builtin_adapter.wasi_preview1_command_wasm.ptr, picked.ptr);
}

test "buildComponent #222: resource methods survive in wrapping component's imported instance body" {
    // Reproducer for #222 — `wabt component new` was dropping
    // `[method]X.Y` exports from imported interface bodies. The
    // user-visible case: `wasi:io/poll@0.2.6`'s `pollable` resource
    // came through with no methods at all (just the type-def and
    // the iface-level `poll` function), making the wrapping
    // component's import shape narrower than what the embed's
    // component-type metadata declared.
    //
    // Synth core: handle export + memory + cabi_realloc (identical
    // shape to #203a). The list<borrow<...>> param on `poll`
    // forces the shim/fixup path, which is where the narrowing
    // lives — `buildComponentShimFixup` Phase 4a copies
    // `shape.inst_decls` verbatim through `rebaseInstDecls`, so
    // the surfacing of all method exports here is the regression
    // pin.
    const core_only = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 14,   2,    0x60, 0x02, 0x7f, 0x7f, 0x00,
        0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 3,    2,    0,    1,    0x05, 3,    1,
        0x00, 0x01, 0x07, 51,   3,    23,   'w',  'a',
        's',  'i',  ':',  'i',  'o',  '/',  'p',  'o',
        'l',  'l',  '@',  '0',  '.',  '2',  '.',  '6',
        '#',  'p',  'o',  'l',  'l',  0x00, 0,    6,
        'm',  'e',  'm',  'o',  'r',  'y',  0x02, 0,
        12,   'c',  'a',  'b',  'i',  '_',  'r',  'e',
        'a',  'l',  'l',  'o',  'c',  0x00, 1,    0x0a,
        9,    2,    2,    0x00, 0x0b, 4,    0x00, 0x41,
        0x00, 0x0b,
    };

    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator,
        \\package wasi:io@0.2.6;
        \\
        \\interface poll {
        \\    resource pollable {
        \\        ready: func() -> bool;
        \\        block: func();
        \\    }
        \\    poll: func(in: list<borrow<pollable>>) -> list<u32>;
        \\}
        \\
        \\interface streams {
        \\    use poll.{pollable};
        \\    resource input-stream {
        \\        subscribe: func() -> pollable;
        \\    }
        \\}
        \\
        \\world demo {
        \\    import poll;
        \\    import streams;
        \\}
    , "demo");
    defer testing.allocator.free(ct_payload);

    var core_with_ct = std.ArrayList(u8).empty;
    defer core_with_ct.deinit(testing.allocator);
    try core_with_ct.appendSlice(testing.allocator, core_only[0..core_only.len]);
    const cs_name = "component-type:demo";
    var cs_body = std.ArrayList(u8).empty;
    defer cs_body.deinit(testing.allocator);
    try writeU32Leb(testing.allocator, &cs_body, @intCast(cs_name.len));
    try cs_body.appendSlice(testing.allocator, cs_name);
    try cs_body.appendSlice(testing.allocator, ct_payload);
    try core_with_ct.append(testing.allocator, 0);
    try writeU32Leb(testing.allocator, &core_with_ct, @intCast(cs_body.items.len));
    try core_with_ct.appendSlice(testing.allocator, cs_body.items);

    const comp_bytes = try buildComponent(testing.allocator, core_with_ct.items);
    defer testing.allocator.free(comp_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(comp_bytes, arena.allocator());

    // Exactly two imports — wasi:io/poll@0.2.6 + wasi:io/streams@0.2.6.
    // The wasi:io/poll body must carry the full canonical set of
    // decls (the `pollable` resource export + BOTH method exports
    // + the iface-level `poll` export). The bug pre-#222 narrowed
    // the wasi:io/poll body to just `pollable` + `poll`, dropping
    // the methods — because `wasi:io/poll` is reachable via the
    // `streams` body's `use poll.{pollable}` clause, the wrapping
    // emit path uses a narrowed pruning view here.
    try testing.expectEqual(@as(usize, 2), loaded.imports.len);
    var poll_inst_type_idx: ?u32 = null;
    for (loaded.imports) |im| {
        if (std.mem.eql(u8, im.name, "wasi:io/poll@0.2.6")) {
            poll_inst_type_idx = im.desc.instance;
        }
    }
    try testing.expect(poll_inst_type_idx != null);
    const contrib = loaded.type_indexspace[poll_inst_type_idx.?];
    try testing.expect(contrib == .type_def);
    const td = loaded.types[contrib.type_def];
    try testing.expect(td == .instance);

    var saw_pollable = false;
    var saw_ready = false;
    var saw_block = false;
    var saw_poll = false;
    for (td.instance.decls) |d| switch (d) {
        .@"export" => |e| {
            if (std.mem.eql(u8, e.name, "pollable") and e.desc == .type) saw_pollable = true;
            if (std.mem.eql(u8, e.name, "[method]pollable.ready") and e.desc == .func) saw_ready = true;
            if (std.mem.eql(u8, e.name, "[method]pollable.block") and e.desc == .func) saw_block = true;
            if (std.mem.eql(u8, e.name, "poll") and e.desc == .func) saw_poll = true;
        },
        else => {},
    };
    try testing.expect(saw_pollable);
    try testing.expect(saw_ready);
    try testing.expect(saw_block);
    try testing.expect(saw_poll);
}

/// Hand-build a minimal core wasm with a single func import of the
/// given param val types and no results (`(module.field) -> ()`).
/// Only the type + import sections are emitted, which is all
/// `core_imports.extract` needs to read the declared import sig. Name
/// and section lengths stay < 128 bytes so single-byte LEBs suffice.
fn buildCoreWithFuncImport(
    alloc: std.mem.Allocator,
    module: []const u8,
    field: []const u8,
    params: []const wabt.types.ValType,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    const writeSection = struct {
        fn f(buf: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, body: []const u8) !void {
            std.debug.assert(body.len < 0x80);
            try buf.append(a, id);
            try buf.append(a, @intCast(body.len));
            try buf.appendSlice(a, body);
        }
    }.f;

    // Type section: 1 type `(params...) -> ()`.
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try b.append(alloc, 0x01); // type count
        try b.append(alloc, 0x60); // func form
        std.debug.assert(params.len < 0x80);
        try b.append(alloc, @intCast(params.len));
        for (params) |p| try b.append(alloc, @intCast(@backingInt(p)));
        try b.append(alloc, 0x00); // 0 results
        try writeSection(&out, alloc, 0x01, b.items);
    }
    // Import section: `module.field` func with type idx 0.
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try b.append(alloc, 0x01); // import count
        try b.append(alloc, @intCast(module.len));
        try b.appendSlice(alloc, module);
        try b.append(alloc, @intCast(field.len));
        try b.appendSlice(alloc, field);
        try b.append(alloc, 0x00); // desc: func
        try b.append(alloc, 0x00); // type idx 0
        try writeSection(&out, alloc, 0x02, b.items);
    }
    return out.toOwnedSlice(alloc);
}

test "normalizeAsyncImportNames: stream and future intrinsics as named by wit-bindgen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const iface = "wasi:http/types@0.3.0";
    const renamed_module = "wasi:http/types@0.3.0#[static]request.new#";
    const cases = [_]struct { module: []const u8 = iface, field: []const u8, expected: [2][]const u8 }{
        .{ .field = "[stream-new-0][static]request.new", .expected = .{ "[stream]" ++ renamed_module ++ "0", "new" } },
        .{ .field = "[async-lower][stream-write-0][static]request.new", .expected = .{ "[stream]" ++ renamed_module ++ "0", "write-async" } },
        .{ .field = "[stream-cancel-write-0][static]request.new", .expected = .{ "[stream]" ++ renamed_module ++ "0", "cancel-write" } },
        .{ .field = "[future-read-12][static]request.new", .expected = .{ "[future]" ++ renamed_module ++ "12", "read" } },
        .{ .field = "[future-drop-writable-1][static]request.new", .expected = .{ "[future]" ++ renamed_module ++ "1", "drop-writable" } },
        .{ .field = "[async-lower][future-cancel-read-1][static]request.new", .expected = .{ "[future]" ++ renamed_module ++ "1", "cancel-read-async" } },
        .{
            .module = "[export]test:api/exports@0.1.0",
            .field = "[stream-drop-readable-0]st",
            .expected = .{ "[stream][export]test:api/exports@0.1.0#st#0", "drop-readable" },
        },
        .{
            .module = "[export]test:api/exports@0.1.0",
            .field = "[async-lower][future-read-1]load",
            .expected = .{ "[future][export]test:api/exports@0.1.0#load#1", "read-async" },
        },
        // Without an element.
        .{ .module = "$root", .field = "[future-new-unit]", .expected = .{ "[future]$root##unit", "new" } },
        .{ .module = "$root", .field = "[async-lower][stream-read-unit]", .expected = .{ "[stream]$root##unit", "read-async" } },
        .{ .field = "[future-write-unit][static]request.new", .expected = .{ "[future]" ++ renamed_module ++ "unit", "write" } },
        .{
            .module = "[export]$root",
            .field = "[task-cancel]",
            .expected = .{ "[export]$root", "[task-cancel]" },
        },
        .{
            .module = "[export]$root",
            .field = "[task-return]run",
            .expected = .{ "[export]$root", "[task-return]run" },
        },
        // Not stream or future intrinsics.
        .{ .field = "[static]request.new", .expected = .{ iface, "[static]request.new" } },
        .{ .field = "[async-lower][future-new-1][static]request.new", .expected = .{ iface, "[async-lower][future-new-1][static]request.new" } },
        .{ .field = "[resource-drop]request", .expected = .{ iface, "[resource-drop]request" } },
        .{ .module = "$root", .field = "[future-new-]", .expected = .{ "$root", "[future-new-]" } },
        .{ .module = "[stream]stream<u8>", .field = "read-async", .expected = .{ "[stream]stream<u8>", "read-async" } },
    };
    for (cases) |case| {
        const core = try buildCoreWithFuncImport(arena, case.module, case.field, &.{.i32});
        const normalized = try normalizeAsyncImportNames(arena, core);
        const is_renamed = !std.mem.eql(u8, case.module, case.expected[0]) or
            !std.mem.eql(u8, case.field, case.expected[1]);
        try testing.expectEqual(is_renamed, normalized.ptr != core.ptr);
        var extracted = try core_imports.extract(testing.allocator, normalized);
        defer extracted.deinit();
        const import = extracted.interface.imports[0];
        try testing.expectEqualStrings(case.expected[0], import.module_name);
        try testing.expectEqualStrings(case.expected[1], import.field_name);
        try testing.expectEqualSlices(wabt.types.ValType, &.{.i32}, import.sig.?.params);
    }
}

test "normalizeAsyncImportNames: intrinsics that are also imported by their other name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const func = "[method]file.read";
    const ops = [_]struct { name: []const u8, has_async: bool }{
        .{ .name = "new", .has_async = false },
        .{ .name = "read", .has_async = true },
        .{ .name = "write", .has_async = true },
        .{ .name = "cancel-read", .has_async = true },
        .{ .name = "cancel-write", .has_async = true },
        .{ .name = "drop-readable", .has_async = false },
        .{ .name = "drop-writable", .has_async = false },
    };
    var imports: std.ArrayList(ExportTestImport) = .empty;
    var expected: std.ArrayList([2][]const u8) = .empty;
    for ([_][]const u8{ "test:api/files@0.1.0", "[export]test:api/files@0.1.0" }) |iface| {
        for ([_][]const u8{ "stream", "future" }) |family| for (ops) |op| for ([_]bool{ false, true }) |is_async| {
            if (is_async and !op.has_async) continue;
            const field = try std.fmt.allocPrint(arena, "{s}{s}", .{ op.name, if (is_async) "-async" else "" });
            const lower = if (is_async) "[async-lower]" else "";
            // The name from wit-bindgen comes first or last.
            for ([2]bool{ is_async, !is_async }) |from_wit_bindgen| {
                const index = if (from_wit_bindgen) "01" else "1";
                const module = try std.fmt.allocPrint(arena, "[{s}]{s}#{s}#{s}", .{ family, iface, func, index });
                try expected.append(arena, .{ module, field });
                try imports.append(arena, .{
                    .module = if (from_wit_bindgen) iface else module,
                    .field = if (from_wit_bindgen)
                        try std.fmt.allocPrint(arena, "{s}[{s}-{s}-1]{s}", .{ lower, family, op.name, func })
                    else
                        field,
                    .params = &.{},
                    .results = &.{},
                });
            }
        };
    }
    // With another index, it is another type.
    try imports.append(arena, .{ .module = "test:api/files@0.1.0", .field = "[stream-new-0]" ++ func, .params = &.{}, .results = &.{} });
    try expected.append(arena, .{ "[stream]test:api/files@0.1.0#" ++ func ++ "#0", "new" });

    const core = try buildExportTestCoreWithOptions(arena, "package test:api; world w {}", "w", imports.items, &.{}, .{});
    var extracted = try core_imports.extract(testing.allocator, try normalizeAsyncImportNames(arena, core));
    defer extracted.deinit();
    try testing.expectEqual(expected.items.len, extracted.interface.imports.len);
    for (expected.items, extracted.interface.imports) |names, import| {
        try testing.expectEqualStrings(names[0], import.module_name);
        try testing.expectEqualStrings(names[1], import.field_name);
    }
}

test "buildComponent: wit-bindgen export-side async intrinsics work on both paths" {
    const wit_source =
        \\package test:channels@0.1.0;
        \\interface api { st: async func(input: stream<u8>) -> future<u32>; }
        \\world w { export api; }
    ;
    for ([_]bool{ false, true }) |memory64| {
        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        for ([_]bool{ false, true }) |shim_path| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var imports = std.ArrayList(ExportTestImport).empty;
            try imports.appendSlice(ar, &.{
                .{
                    .module = "[export]test:channels/api@0.1.0",
                    .field = "[task-return]st",
                    .params = &.{.i32},
                    .results = &.{},
                },
                .{
                    .module = "[export]$root",
                    .field = "[task-cancel]",
                    .params = &.{},
                    .results = &.{},
                },
                .{
                    .module = "[export]test:channels/api@0.1.0",
                    .field = "[stream-drop-readable-0]st",
                    .params = &.{.i32},
                    .results = &.{},
                },
                .{
                    .module = "[export]test:channels/api@0.1.0",
                    .field = "[future-drop-writable-1]st",
                    .params = &.{.i32},
                    .results = &.{},
                },
            });
            if (shim_path) try imports.append(ar, .{
                .module = "[export]test:channels/api@0.1.0",
                .field = "[async-lower][stream-read-0]st",
                .params = try ar.dupe(core_wtypes.ValType, &.{ .i32, ptr_ty, ptr_ty }),
                .results = try ar.dupe(core_wtypes.ValType, &.{ptr_ty}),
            });
            const funcs = [_]ExportTestFunc{
                .{
                    .name = "[async-lift]test:channels/api@0.1.0#st",
                    .params = &.{.i32},
                    .results = &.{.i32},
                },
                .{
                    .name = "[callback][async-lift]test:channels/api@0.1.0#st",
                    .params = &.{ .i32, .i32, .i32 },
                    .results = &.{.i32},
                },
                .{
                    .name = "cabi_realloc",
                    .params = if (memory64) &.{ .i64, .i64, .i64, .i64 } else &.{ .i32, .i32, .i32, .i32 },
                    .results = if (memory64) &.{.i64} else &.{.i32},
                },
            };
            const raw_core = try buildExportTestCoreWithOptions(
                testing.allocator,
                wit_source,
                "w",
                imports.items,
                &funcs,
                .{ .export_memory = shim_path, .memory64 = memory64 },
            );
            defer testing.allocator.free(raw_core);
            const normalized = try normalizeAsyncImportNames(ar, raw_core);
            const component = try buildComponent(testing.allocator, normalized);
            defer testing.allocator.free(component);
            try expectLiftOpts(component, true, true);
        }
    }
}

test "buildComponent: error-context functions for each encoding (#607)" {
    const encodings = [_][]const u8{ "utf8", "utf16", "latin1+utf16" };
    for ([_]bool{ false, true }) |memory64| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const ptr_ty: core_wtypes.ValType = if (memory64) .i64 else .i32;
        const new_params = [_]core_wtypes.ValType{ ptr_ty, ptr_ty };
        const message_params = [_]core_wtypes.ValType{ .i32, ptr_ty };
        var imports: std.ArrayList(ExportTestImport) = .empty;
        try imports.append(arena, .{ .module = "[future]future<error-context>", .field = "new", .params = &.{}, .results = &.{.i64} });
        for (encodings) |encoding| try imports.append(arena, .{
            .module = "$root",
            .field = try std.fmt.allocPrint(arena, "[error-context-new-{s}]", .{encoding}),
            .params = &new_params,
            .results = &.{.i32},
        });
        const cabi_realloc = [_]ExportTestFunc{.{
            .name = "cabi_realloc",
            .params = &@as([4]core_wtypes.ValType, @splat(ptr_ty)),
            .results = &.{ptr_ty},
        }};
        // Only `debug-message` allocates.
        for ([_]bool{ false, true }) |has_message| {
            if (has_message) for (encodings) |encoding| try imports.append(arena, .{
                .module = "$root",
                .field = try std.fmt.allocPrint(arena, "[error-context-debug-message-{s}]", .{encoding}),
                .params = &message_params,
                .results = &.{},
            });
            const core = try buildExportTestCoreWithOptions(
                arena,
                "package test:errors; world w {}",
                "w",
                imports.items,
                if (has_message) &cabi_realloc else &.{},
                .{ .export_memory = true, .memory64 = memory64 },
            );
            const loaded = try loader.load(try buildComponent(arena, core), arena);
            var found: std.Io.Writer.Allocating = .init(arena);
            for (loaded.canons) |canon| {
                const opts = switch (canon) {
                    .error_context_new, .error_context_debug_message => |opts| opts,
                    .future_new => |type_idx| {
                        try testing.expectEqual(.error_context, loaded.types[type_idx].future.element.?);
                        continue;
                    },
                    else => return error.TestUnexpectedResult,
                };
                try found.writer.print("{t}:", .{canon});
                for (opts) |opt| switch (opt) {
                    .string_encoding => |encoding| try found.writer.print(" {t}", .{encoding}),
                    else => try found.writer.print(" {t}", .{opt}),
                };
                try found.writer.writeByte('\n');
            }
            const expected_new =
                \\error_context_new: memory utf8
                \\error_context_new: memory utf16
                \\error_context_new: memory latin1_utf16
                \\
            ;
            const expected_message =
                \\error_context_debug_message: memory realloc utf8
                \\error_context_debug_message: memory realloc utf16
                \\error_context_debug_message: memory realloc latin1_utf16
                \\
            ;
            try testing.expectEqualStrings(if (has_message) expected_new ++ expected_message else expected_new, found.written());
        }
    }
}

test "buildComponent: types of the built-in functions (#620)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const i32_1 = [_]core_wtypes.ValType{.i32};
    const i32_2: [2]core_wtypes.ValType = @splat(.i32);
    const i32_3: [3]core_wtypes.ValType = @splat(.i32);
    const i64_1 = [_]core_wtypes.ValType{.i64};
    const wit_source =
        \\package t:t;
        \\interface i { f: func(x: stream); }
        \\interface e { text: async func() -> string; }
        \\interface n { number: async func() -> u32; }
        \\world w { import i; export e; }
        \\world numbers { export n; }
    ;
    const Case = struct {
        imports: []const ExportTestImport,
        /// Its component does not need the shim.
        is_simple: bool = false,
        /// Starts with "the program imports ". Null if there is none.
        message: ?[]const u8 = null,
    };
    for ([_]Case{
        // The same function with both of its names.
        .{ .imports = &.{
            .{ .module = "[stream]t:t/i#f#unit", .field = "new", .params = &.{}, .results = &i64_1 },
            .{ .module = "t:t/i", .field = "[stream-new-unit]f", .params = &.{}, .results = &i64_1 },
        } },
        .{
            .imports = &.{.{ .module = "$root", .field = "[future-new-unit]", .params = &.{}, .results = &i32_1 }},
            .message = "the built-in function 'new' of '[future]$root##unit' as (func (result i32)), but its type is (func (result i64))",
        },
        .{
            .imports = &.{.{ .module = "t:t/i", .field = "[async-lower][stream-read-0]f", .params = &i32_3, .results = &i32_1 }},
            .message = "the built-in function 'read-async' of '[stream]t:t/i#f#0' as (func (param i32) (param i32) (param i32) (result i32)), " ++
                "but its type is (func (param i32) (param i64) (param i64) (result i64))",
        },
        .{
            .is_simple = true,
            .imports = &.{.{ .module = "[stream]stream<u8>", .field = "drop-readable", .params = &i64_1, .results = &.{} }},
            .message = "the built-in function 'drop-readable' of '[stream]stream<u8>' as (func (param i64)), but its type is (func (param i32))",
        },
        .{
            .imports = &.{.{ .module = "$root", .field = "[waitable-set-wait]", .params = &i32_2, .results = &i32_1 }},
            .message = "the built-in function '[waitable-set-wait]' of '$root' as (func (param i32) (param i32) (result i32)), " ++
                "but its type is (func (param i32) (param i64) (result i32))",
        },
        .{
            .is_simple = true,
            .imports = &.{.{ .module = "[waitable]", .field = "join", .params = &i32_1, .results = &.{} }},
            .message = "the built-in function 'join' of '[waitable]' as (func (param i32)), but its type is (func (param i32) (param i32))",
        },
        .{ .imports = &.{.{ .module = "[export]t:t/e", .field = "[task-cancel]", .params = &.{}, .results = &.{} }} },
        .{ .imports = &.{.{ .module = "[export]t:t/n", .field = "[task-cancel]", .params = &.{}, .results = &.{} }}, .is_simple = true },
        .{
            .is_simple = true,
            .imports = &.{.{ .module = "[export]t:t/n", .field = "[task-cancel]", .params = &.{}, .results = &i32_1 }},
            .message = "the built-in function '[task-cancel]' of '[export]t:t/n' as (func (result i32)), but its type is (func)",
        },
        .{
            .is_simple = true,
            .imports = &.{.{ .module = "[export]t:t/n", .field = "[task-return]number", .params = &i64_1, .results = &.{} }},
            .message = "the built-in function '[task-return]number' of '[export]t:t/n' as (func (param i64)), but its type is (func (param i32))",
        },
        .{
            .imports = &.{.{ .module = "[export]t:t/e", .field = "[task-return]text", .params = &i32_2, .results = &.{} }},
            .message = "the built-in function '[task-return]text' of '[export]t:t/e' as (func (param i32) (param i32)), " ++
                "but its type is (func (param i64) (param i64))",
        },
        // Each declaration counts, also if an earlier one is right.
        .{
            .is_simple = true,
            .imports = &.{
                .{ .module = "[waitable-set]", .field = "new", .params = &.{}, .results = &i32_1 },
                .{ .module = "[waitable-set]", .field = "new", .params = &i32_1, .results = &i32_1 },
            },
            .message = "the built-in function 'new' of '[waitable-set]' as (func (param i32) (result i32)), but its type is (func (result i32))",
        },
        .{
            .imports = &.{
                .{ .module = "t:t/i", .field = "f", .params = &i32_1, .results = &.{} },
                .{ .module = "t:t/i", .field = "f", .params = &i64_1, .results = &.{} },
            },
            .message = "'f' of 't:t/i' as (func (param i64)), but the WIT world declares it as (func (param i32))",
        },
        .{
            .imports = &.{
                .{ .module = "$root", .field = "[thread-index]", .params = &.{}, .results = &i32_1 },
                .{ .module = "$root", .field = "[thread-index]", .params = &i32_1, .results = &i32_1 },
            },
            .message = "'[thread-index]' of '$root' as (func (result i32)) and as (func (param i32) (result i32)), but it can only have one type",
        },
        .{
            .imports = &.{.{ .module = "[export]t:t/e", .field = "[other]", .params = &.{}, .results = &.{} }},
            .message = "'[other]' of '[export]t:t/e', but this is neither in the WIT world nor a known built-in function",
        },
        .{
            .is_simple = true,
            .imports = &.{.{ .module = "env", .field = "f", .params = &.{}, .results = &.{} }},
            .message = "'f' of 'env', but this is neither in the WIT world nor a known built-in function",
        },
    }) |case| {
        const export_name = if (case.is_simple) "[async-lift]t:t/n#number" else "[async-lift]t:t/e#text";
        const core = try buildExportTestCoreWithOptions(arena, wit_source, if (case.is_simple) "numbers" else "w", case.imports, &.{
            .{ .name = export_name, .params = &.{}, .results = &i32_1 },
            .{ .name = try std.mem.concat(arena, u8, &.{ "[callback]", export_name }), .params = &i32_3, .results = &i32_1 },
        }, .{ .export_memory = true, .memory64 = true });
        var message: []const u8 = "";
        const component = buildComponentWithOptions(arena, try normalizeAsyncImportNames(arena, core), .{ .diagnostic = &message });
        if (case.message) |expected| {
            if (component) |_| return error.TestUnexpectedResult else |err| switch (err) {
                error.CoreImportSignatureMismatch, error.UnsupportedImport => {},
                else => return err,
            }
            try testing.expectEqualStrings(expected, std.mem.cutPrefix(u8, message, "the program imports ").?);
            continue;
        }
        const loaded = try loader.load(try component, arena);
        try testing.expectEqual(@as(usize, if (case.is_simple) 1 else 3), loaded.core_modules.len);
    }
}

test "buildComponent: synchronous and asynchronous calls of async functions (#604)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const i32_1 = [_]core_wtypes.ValType{.i32};
    const i32_2: [2]core_wtypes.ValType = @splat(.i32);
    const i32_5: [5]core_wtypes.ValType = @splat(.i32);
    const f_sync: ExportTestImport = .{ .module = "t:t/i", .field = "f", .params = &i32_1, .results = &i32_1 };
    const f_async: ExportTestImport = .{ .module = "t:t/i", .field = "f", .params = &i32_2, .results = &i32_1 };
    const f_lower: ExportTestImport = .{ .module = "t:t/i", .field = "[async-lower]f", .params = &i32_2, .results = &i32_1 };
    const Case = struct {
        imports: []const ExportTestImport,
        /// The names of the imports and the options of their functions, or an error.
        expected: []const u8,
    };
    for ([_]Case{
        .{ .imports = &.{f_sync}, .expected = "f:\n" },
        .{ .imports = &.{f_async}, .expected = "f: memory async_\n" },
        .{ .imports = &.{f_lower}, .expected = "[async-lower]f: memory async_\n" },
        .{ .imports = &.{ f_lower, f_async }, .expected = "[async-lower]f: memory async_\nf: memory async_\n" },
        .{ .imports = &.{ f_lower, f_sync }, .expected = "[async-lower]f: memory async_\nf:\n" },
        .{ .imports = &.{ f_async, f_sync }, .expected = "[async-lower]f: memory async_\nf:\n" },
        .{
            .imports = &.{ f_sync, f_async, f_lower },
            .expected = "f:\n[async-lower][async-lower]f: memory async_\n[async-lower]f: memory async_\n",
        },
        .{
            .imports = &.{
                // The synchronous call has the parameters themselves, and the asynchronous one a pointer.
                .{ .module = "t:t/i", .field = "many", .params = &i32_5, .results = &i32_1 },
                .{ .module = "t:t/i", .field = "many", .params = &i32_2, .results = &i32_1 },
                .{ .module = "t:t/i", .field = "none", .params = &.{}, .results = &.{} },
                .{ .module = "t:t/i", .field = "none", .params = &.{}, .results = &i32_1 },
                .{ .module = "$root", .field = "root", .params = &i32_1, .results = &i32_1 },
                .{ .module = "$root", .field = "root", .params = &i32_1, .results = &.{} },
                .{ .module = "$root", .field = "last", .params = &.{}, .results = &.{} },
            },
            .expected =
            \\many:
            \\[async-lower]many: memory async_
            \\none:
            \\[async-lower]none: async_
            \\[async-lower]root: memory realloc string_encoding async_
            \\root: memory realloc string_encoding
            \\last:
            \\
            ,
        },
        .{
            .imports = &.{.{ .module = "t:t/i", .field = "f", .params = &i32_1, .results = &.{} }},
            .expected = "the program imports 'f' of 't:t/i' as (func (param i32)), but the WIT world declares it as " ++
                "(func (param i32) (result i32)), or for asynchronous calls as (func (param i32) (param i32) (result i32))",
        },
        .{
            .imports = &.{.{ .module = "t:t/i", .field = "[async-lower]f", .params = &i32_1, .results = &i32_1 }},
            .expected = "the program imports '[async-lower]f' of 't:t/i' as (func (param i32) (result i32)), but the WIT world " ++
                "declares it as (func (param i32) (param i32) (result i32))",
        },
    }) |case| {
        const core = try buildExportTestCore(arena,
            \\package t:t;
            \\interface i {
            \\  f: async func(x: u32) -> u32;
            \\  unused: async func() -> string;
            \\  many: async func(a: u32, b: u32, c: u32, d: u32, e: u32) -> u32;
            \\  none: async func();
            \\}
            \\world w { import i; import root: async func() -> string; import last: async func(); }
        , "w", case.imports, &.{
            .{ .name = "cabi_realloc", .params = &@as([4]core_wtypes.ValType, @splat(.i32)), .results = &i32_1 },
        }, true);
        var message: []const u8 = "";
        const bytes = buildComponentWithOptions(arena, core, .{ .diagnostic = &message }) catch |err| {
            try testing.expectEqual(error.CoreImportSignatureMismatch, err);
            try testing.expectEqualStrings(case.expected, message);
            continue;
        };
        const component = try loader.load(bytes, arena);

        // The fixup module gets the functions in the order of their numbers in the shim.
        const main = component.core_instances[component.core_instances.len - 3].instantiate;
        const first_lower = for (component.canons, 0..) |canon, i| {
            if (canon == .lower) break i;
        } else unreachable;
        const core_module_imports = (try core_imports.extract(arena, component.core_modules[0].data)).interface.imports;
        var found: std.Io.Writer.Allocating = .init(arena);
        for (core_module_imports) |import| {
            const bundle = for (main.args) |arg| {
                if (std.mem.eql(u8, arg.name, import.module_name)) break component.core_instances[arg.instance_idx].exports;
            } else return error.TestExpectedEqual;
            const stub = for (bundle) |exp| {
                if (std.mem.eql(u8, exp.name, import.field_name)) break exp.sort_idx.idx;
            } else return error.TestExpectedEqual;
            try found.writer.print("{s}:", .{import.field_name});
            for (component.canons[first_lower + stub].lower.opts) |opt| try found.writer.print(" {t}", .{opt});
            try found.writer.writeByte('\n');
        }
        try testing.expectEqualStrings(case.expected, found.written());
    }
}

test "buildComponent: functions with other string encodings (#619)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const i32_1 = [_]core_wtypes.ValType{.i32};
    const i32_2: [2]core_wtypes.ValType = @splat(.i32);
    const i32_3: [3]core_wtypes.ValType = @splat(.i32);
    const imports = [_]ExportTestImport{
        .{ .module = "t:t/a", .field = "utf16", .params = &i32_2, .results = &.{} },
        .{ .module = "t:t/a", .field = "utf8", .params = &i32_2, .results = &.{} },
        .{ .module = "$root", .field = "[async-lower]root", .params = &i32_1, .results = &i32_1 },
        .{ .module = "t:t/a", .field = "[async-lower][stream-read-0]channels", .params = &i32_3, .results = &i32_1 },
        .{ .module = "t:t/a", .field = "[async-lower][future-write-1]channels", .params = &i32_2, .results = &i32_1 },
        .{ .module = "[stream]stream<string>", .field = "write-async", .params = &i32_3, .results = &i32_1 },
        .{ .module = "[export]t:t/b", .field = "[task-return]f", .params = &i32_2, .results = &.{} },
    };
    const exports = [_]ExportTestFunc{
        .{ .name = "[async-lift]t:t/b#f", .params = &.{}, .results = &i32_1 },
        .{ .name = "[callback][async-lift]t:t/b#f", .params = &i32_3, .results = &i32_1 },
        .{ .name = "t:t/b#g", .params = &i32_2, .results = &.{} },
        .{ .name = "cabi_realloc", .params = &@as([4]core_wtypes.ValType, @splat(.i32)), .results = &i32_1 },
    };
    const core = try buildExportTestCoreWithOptions(arena,
        \\package t:t;
        \\interface a {
        \\  utf16: func(x: string);
        \\  utf8: func(x: string);
        \\  channels: func(x: stream<string>, y: future<u8>);
        \\}
        \\interface b { f: async func() -> string; g: func(x: string); }
        \\world w { import a; import root: async func() -> string; export b; }
    , "w", &imports, &exports, .{ .export_memory = true });

    var encodings: StringEncodings = .{};
    for ([_]struct { bool, []const u8, []const u8, ctypes.StringEncoding }{
        .{ false, "t:t/a", "utf16", .utf16 },
        .{ false, "t:t/a", "channels", .latin1_utf16 },
        .{ false, "$root", "root", .utf16 },
        .{ true, "t:t/b", "f", .utf16 },
        .{ true, "t:t/b", "g", .latin1_utf16 },
    }) |function| {
        const is_export, const interface, const name, const encoding = function;
        try encodings.functions.put(arena, .{ .is_export = is_export, .interface = interface, .name = name }, .{ .value = encoding });
    }
    const component = try buildComponentWithOptions(arena, try normalizeAsyncImportNames(arena, core), .{ .string_encodings = encodings });
    const loaded = try loader.load(component, arena);
    var found: std.Io.Writer.Allocating = .init(arena);
    for (loaded.canons) |canon| {
        const opts = switch (canon) {
            inline .lower, .lift, .stream_read, .stream_write, .future_write, .task_return => |c| c.opts,
            else => continue,
        };
        try found.writer.print("{t}:", .{canon});
        for (opts) |opt| switch (opt) {
            .string_encoding => |encoding| try found.writer.print(" {t}", .{encoding}),
            else => try found.writer.print(" {t}", .{opt}),
        };
        try found.writer.writeByte('\n');
    }
    try testing.expectEqualStrings(
        \\lower: memory utf16
        \\lower: memory utf8
        \\lower:
        \\lower: memory realloc utf16 async_
        \\stream_read: memory realloc latin1_utf16 async_
        \\future_write: memory async_
        \\stream_write: memory async_
        \\task_return: memory utf16
        \\lift: memory utf16 async_ callback
        \\lift: memory realloc latin1_utf16
        \\
    , found.written());
}

test "buildComponent: legacy unmarked channel name falls back to export-only interface" {
    const wit_source =
        \\package test:legacy-export@0.1.0;
        \\interface api { st: async func(input: stream<u8>) -> future<u32>; }
        \\world w { export api; }
    ;
    for ([_]bool{ false, true }) |shim_path| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const ar = arena.allocator();
        var imports = std.ArrayList(ExportTestImport).empty;
        try imports.appendSlice(ar, &.{
            .{
                .module = "[export]test:legacy-export/api@0.1.0",
                .field = "[task-return]st",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "[export]$root",
                .field = "[task-cancel]",
                .params = &.{},
                .results = &.{},
            },
            .{
                .module = "[stream]test:legacy-export/api@0.1.0#st#0",
                .field = "drop-readable",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "[future]test:legacy-export/api@0.1.0#st#1",
                .field = "drop-writable",
                .params = &.{.i32},
                .results = &.{},
            },
        });
        if (shim_path) try imports.append(ar, .{
            .module = "[stream]test:legacy-export/api@0.1.0#st#0",
            .field = "read-async",
            .params = &.{ .i32, .i32, .i32 },
            .results = &.{.i32},
        });
        const funcs = [_]ExportTestFunc{
            .{
                .name = "[async-lift]test:legacy-export/api@0.1.0#st",
                .params = &.{.i32},
                .results = &.{.i32},
            },
            .{
                .name = "[callback][async-lift]test:legacy-export/api@0.1.0#st",
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            },
            .{
                .name = "cabi_realloc",
                .params = &.{ .i32, .i32, .i32, .i32 },
                .results = &.{.i32},
            },
        };
        const core = try buildExportTestCoreWithOptions(
            testing.allocator,
            wit_source,
            "w",
            imports.items,
            &funcs,
            .{ .export_memory = shim_path },
        );
        defer testing.allocator.free(core);
        const component = try buildComponent(testing.allocator, core);
        defer testing.allocator.free(component);
        try expectLiftOpts(component, true, true);
    }
}

test "buildComponent: import and export channel intrinsics stay distinct with resource elements" {
    const wit_source =
        \\package test:both@0.1.0;
        \\interface api {
        \\  resource item {}
        \\  st: async func(input: stream<own<item>>) -> future<own<item>>;
        \\}
        \\world w { import api; export api; }
    ;
    for ([_]bool{ false, true }) |memory64| {
        const imports = [_]ExportTestImport{
            .{
                .module = "test:both/api@0.1.0",
                .field = "[async-lower]st",
                .params = if (memory64) &.{ .i32, .i64 } else &.{ .i32, .i32 },
                .results = &.{.i32},
            },
            .{
                .module = "test:both/api@0.1.0",
                .field = "[stream-drop-readable-0]st",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "[export]test:both/api@0.1.0",
                .field = "[stream-drop-readable-0]st",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "test:both/api@0.1.0",
                .field = "[future-drop-readable-1]st",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "[export]test:both/api@0.1.0",
                .field = "[future-drop-readable-1]st",
                .params = &.{.i32},
                .results = &.{},
            },
            .{
                .module = "$root",
                .field = "[task-cancel]",
                .params = &.{},
                .results = &.{},
            },
            .{
                .module = "[export]$root",
                .field = "[task-cancel]",
                .params = &.{},
                .results = &.{},
            },
            .{
                .module = "[export]test:both/api@0.1.0",
                .field = "[task-return]st",
                .params = &.{.i32},
                .results = &.{},
            },
        };
        const funcs = [_]ExportTestFunc{
            .{
                .name = "[async-lift]test:both/api@0.1.0#st",
                .params = &.{.i32},
                .results = &.{.i32},
            },
            .{
                .name = "[callback][async-lift]test:both/api@0.1.0#st",
                .params = &.{ .i32, .i32, .i32 },
                .results = &.{.i32},
            },
            .{
                .name = "cabi_realloc",
                .params = if (memory64) &.{ .i64, .i64, .i64, .i64 } else &.{ .i32, .i32, .i32, .i32 },
                .results = if (memory64) &.{.i64} else &.{.i32},
            },
        };
        const raw_core = try buildExportTestCoreWithOptions(
            testing.allocator,
            wit_source,
            "w",
            &imports,
            &funcs,
            .{ .export_memory = true, .memory64 = memory64 },
        );
        defer testing.allocator.free(raw_core);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const normalized = try normalizeAsyncImportNames(arena.allocator(), raw_core);
        var owned = try core_imports.extract(testing.allocator, normalized);
        defer owned.deinit();
        var saw_import_stream = false;
        var saw_export_stream = false;
        var saw_import_root = false;
        var saw_export_root = false;
        for (owned.interface.imports) |im| {
            if (std.mem.eql(u8, im.module_name, "[stream]test:both/api@0.1.0#st#0")) saw_import_stream = true;
            if (std.mem.eql(u8, im.module_name, "[stream][export]test:both/api@0.1.0#st#0")) saw_export_stream = true;
            if (std.mem.eql(u8, im.module_name, "$root")) saw_import_root = true;
            if (std.mem.eql(u8, im.module_name, "[export]$root")) saw_export_root = true;
        }
        try testing.expect(saw_import_stream and saw_export_stream and saw_import_root and saw_export_root);

        const metadata = (try metadata_decode.extractFromCoreWasm(normalized)).?;
        const decoded = try metadata_decode.decode(arena.allocator(), metadata.payload);
        const externs = try decoded.externsWithRoot(arena.allocator());
        const import_elem = (try resolveAsyncRef(
            arena.allocator(),
            externs,
            .{},
            "test:both/api@0.1.0#st#0",
        )).?;
        const export_elem = (try resolveAsyncRef(
            arena.allocator(),
            externs,
            .{},
            "[export]test:both/api@0.1.0#st#0",
        )).?;
        try testing.expect(import_elem.slots.ptr != export_elem.slots.ptr);

        const component = try buildComponent(testing.allocator, normalized);
        defer testing.allocator.free(component);
        try expectLiftOpts(component, true, true);
    }
}

test "resolveAsyncRef: streams and futures have the numbers of wit-bindgen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload = try wabt.component.wit.metadata_encode.encodeWorldFromSource(arena,
        \\package t:t;
        \\interface types {
        \\  record r { a: future<u8>, b: list<stream<string>> }
        \\  type optional = option<r>;
        \\}
        \\interface api {
        \\  use types.{r, optional as o};
        \\  variant v { none, a(stream<u16>), b(result<future<char>, stream<bool>>) }
        \\  type alias = v;
        \\  nested: func(x: future<future<u32>>, y: u32) -> stream<u8>;
        \\  compound: func(x: stream<alias>, y: tuple<future<s8>, future<s8>>) -> option<stream<stream>>;
        \\  used: async func(x: future<r>) -> o;
        \\}
        \\world w { import api; export api; }
    , "w");
    const decoded = try metadata_decode.decode(arena, payload);
    const externs = try decoded.externsWithRoot(arena);
    for ([_]struct { []const u8, []const u8 }{
        .{ "nested", "future u32, future type_idx, stream u8" },
        .{ "compound", "stream u16, future char, stream bool, stream type_idx, future s8, future s8, stream, stream type_idx" },
        .{ "used", "future u8, stream string, future type_idx, future u8, stream string" },
    }) |case| for ([_][]const u8{ "", "[export]" }) |side| {
        const func, const expected = case;
        var found: std.Io.Writer.Allocating = .init(arena);
        const w = &found.writer;
        for (0..100) |i| {
            const spec = try std.fmt.allocPrint(arena, "{s}t:t/api#{s}#{d}", .{ side, func, i });
            const ref = try resolveAsyncRef(arena, externs, .{}, spec) orelse break;
            if (i != 0) try w.writeAll(", ");
            try w.writeAll(if (ref.is_future) "future" else "stream");
            if (ref.element) |element| try w.print(" {t}", .{element});
        }
        try testing.expectEqualStrings(expected, found.written());
    };
}

test "resolveAsyncRef: an import of a version that the component does not import" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload = try wabt.component.wit.metadata_encode.encodeWorldFromSource(arena,
        \\package t:t;
        \\world w { import a:b/i@1.1.0; export a:b/i@1.0.0; }
        \\package a:b@1.0.0 { interface i { f: func() -> stream<u8>; } }
        \\package a:b@1.1.0 { interface i { f: func() -> stream<u8>; } }
    , "w");
    const externs = try (try metadata_decode.decode(arena, payload)).externsWithRoot(arena);
    for ([_]struct { []const u8, []const []const u8, []const u8 }{
        .{ "a:b/i@1.1.0#f#0", &.{}, "a:b/i@1.1.0" },
        .{ "[export]a:b/i@1.0.0#f#0", &.{"a:b/i@1.0.0"}, "a:b/i@1.0.0" },
        // A world imports this version, too.
        .{ "a:b/i@1.0.0#f#0", &.{"a:b/i@1.0.0"}, "a:b/i@1.1.0" },
        .{ "a:b/i@1.0.0#f#0", &.{}, "a:b/i@1.0.0" },
        .{ "a:b/i@1.0.5#f#0", &.{}, "a:b/i@1.1.0" },
    }) |case| {
        const spec, const replaced_versions, const owner = case;
        const ref = try resolveAsyncRef(arena, externs, .{ .replaced_versions = replaced_versions }, spec);
        try testing.expectEqualStrings(owner, ref.?.owner);
    }
}

test "validateGuestImportSigs: all-i32 error-code import is rejected (#244)" {
    // The guest declaring `[static]response-outparam.set` with an
    // all-`i32` `error-code` flattening is non-canonical and only
    // links on lenient hosts; wabt must reject it early rather than
    // emit a component that fails to load on wasmtime.
    const I = wabt.types.ValType.i32;
    const L = wabt.types.ValType.i64;
    const module = "wasi:http/types@0.2.6";
    const field = "[static]response-outparam.set";

    // The canonical core sig wabt lowers to (i64 at index 4).
    const canonical = [_]wabt.types.ValType{ I, I, I, I, L, I, I, I, I };
    const expected = [_]ExpectedImportSig{.{
        .module = module,
        .field = field,
        .params = &canonical,
        .results = &.{},
    }};

    // Guest declares all-i32: must be rejected.
    {
        const wrong = [_]wabt.types.ValType{ I, I, I, I, I, I, I, I, I };
        const core = try buildCoreWithFuncImport(testing.allocator, module, field, &wrong);
        defer testing.allocator.free(core);
        var owned = try core_imports.extract(testing.allocator, core);
        defer owned.deinit();
        try testing.expectError(
            error.CoreImportSignatureMismatch,
            validateGuestImportSigs(testing.allocator, .{}, owned.interface, &expected),
        );
    }
    // Guest declares the canonical sig: accepted.
    {
        const core = try buildCoreWithFuncImport(testing.allocator, module, field, &canonical);
        defer testing.allocator.free(core);
        var owned = try core_imports.extract(testing.allocator, core);
        defer owned.deinit();
        try validateGuestImportSigs(testing.allocator, .{}, owned.interface, &expected);
    }
    // Import wabt doesn't wire (absent from `expected`) is ignored.
    {
        const wrong = [_]wabt.types.ValType{ I, I, I, I, I, I, I, I, I };
        const core = try buildCoreWithFuncImport(testing.allocator, module, field, &wrong);
        defer testing.allocator.free(core);
        var owned = try core_imports.extract(testing.allocator, core);
        defer owned.deinit();
        try validateGuestImportSigs(testing.allocator, .{}, owned.interface, &.{});
    }
}

test "probeCoreExports: detects 64-bit linear memory (memory64 / cm64)" {
    const core32 = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // memory section: 1 memory, flags=0x00, initial=1
        0x05, 0x03, 0x01, 0x00, 0x01,
        // export section: 1 export "memory" (kind=2, idx=0)
        0x07, 0x0a, 0x01,
        0x06, 'm',  'e',  'm',  'o',  'r',  'y',  0x02,
        0x00,
    };
    const exp32 = try probeCoreExports(&core32);
    try testing.expectEqualStrings("memory", exp32.memory_name.?);
    try testing.expect(!exp32.is_memory64);

    const core64 = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // memory section: 1 memory, flags=0x04 (is_64), initial=1
        0x05, 0x03, 0x01, 0x04, 0x01,
        // export section: 1 export "memory" (kind=2, idx=0)
        0x07, 0x0a, 0x01,
        0x06, 'm',  'e',  'm',  'o',  'r',  'y',  0x02,
        0x00,
    };
    const exp64 = try probeCoreExports(&core64);
    try testing.expectEqualStrings("memory", exp64.memory_name.?);
    try testing.expect(exp64.is_memory64);
}

test "buildComponent: WASI 0.3.3 [thread] + [context] slot 1 + $root + table32/table64 thread.new-indirect" {
    const wit =
        \\package local:p@0.1.0;
        \\interface run {
        \\    run: async func() -> result;
        \\}
        \\world hello {
        \\    export run;
        \\}
    ;
    const ct_payload = try metadata_encode.encodeWorldFromSource(testing.allocator, wit, "hello");
    defer testing.allocator.free(ct_payload);

    const Helpers = struct {
        fn appendSection(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, body: []const u8) !void {
            try out.append(a, id);
            try writeU32Leb(a, out, @intCast(body.len));
            try out.appendSlice(a, body);
        }
        fn appendComponentType(out: *std.ArrayList(u8), a: std.mem.Allocator, payload: []const u8) !void {
            var b = std.ArrayList(u8).empty;
            defer b.deinit(a);
            const name = "component-type:hello";
            try writeU32Leb(a, &b, @intCast(name.len));
            try b.appendSlice(a, name);
            try b.appendSlice(a, payload);
            try appendSection(out, a, 0, b.items);
        }
        fn appendFuncImport(b: *std.ArrayList(u8), a: std.mem.Allocator, mod: []const u8, field: []const u8, ty_idx: u32) !void {
            try writeU32Leb(a, b, @intCast(mod.len));
            try b.appendSlice(a, mod);
            try writeU32Leb(a, b, @intCast(field.len));
            try b.appendSlice(a, field);
            try b.append(a, 0x00);
            try writeU32Leb(a, b, ty_idx);
        }
    };

    // Case 1: `[thread]` + `[context]` slot 1 without `thread.new-indirect` -> fast path (1 core module).
    {
        var core = std.ArrayList(u8).empty;
        defer core.deinit(testing.allocator);
        try core.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
        // Types: 0: (i32)->(), 1: ()->(i32), 2: (i32)->(i32), 3: ()->()
        try Helpers.appendSection(&core, testing.allocator, 1, &.{
            4,
            0x60,
            1,
            0x7f,
            0,
            0x60,
            0,
            1,
            0x7f,
            0x60,
            1,
            0x7f,
            1,
            0x7f,
            0x60,
            0,
            0,
        });
        var imps = std.ArrayList(u8).empty;
        defer imps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &imps, 11);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[task-return]local:p/run@0.1.0#run", "task-return", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[context]", "get-i32-1", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[context]", "set-i32-1", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "index", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "resume-later", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "suspend", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "yield", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "suspend-then-resume", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "yield-then-resume", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "suspend-then-promote", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "yield-then-promote", 2);
        try Helpers.appendSection(&core, testing.allocator, 2, imps.items);
        try Helpers.appendSection(&core, testing.allocator, 3, &.{ 1, 3 });
        var exps = std.ArrayList(u8).empty;
        defer exps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &exps, 1);
        const run_name = "[async-lift-stackful]local:p/run@0.1.0#run";
        try writeU32Leb(testing.allocator, &exps, @intCast(run_name.len));
        try exps.appendSlice(testing.allocator, run_name);
        try exps.appendSlice(testing.allocator, &.{ 0x00, 11 });
        try Helpers.appendSection(&core, testing.allocator, 7, exps.items);
        try Helpers.appendSection(&core, testing.allocator, 10, &.{ 1, 6, 0, 0x41, 0x00, 0x10, 0x00, 0x0b });
        try Helpers.appendComponentType(&core, testing.allocator, ct_payload);

        const comp_bytes = try buildComponent(testing.allocator, core.items);
        defer testing.allocator.free(comp_bytes);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const loaded = try loader.load(comp_bytes, arena.allocator());
        try testing.expectEqual(@as(usize, 1), loaded.core_modules.len);
        var saw: u16 = 0;
        for (loaded.canons) |c| switch (c) {
            .thread_index => saw |= 1 << 0,
            .thread_resume_later => saw |= 1 << 1,
            .thread_suspend => saw |= 1 << 2,
            .thread_yield => |canc| {
                try testing.expect(!canc);
                saw |= 1 << 3;
            },
            .thread_suspend_then_resume => saw |= 1 << 4,
            .thread_yield_then_resume => saw |= 1 << 5,
            .thread_suspend_then_promote => saw |= 1 << 6,
            .thread_yield_then_promote => saw |= 1 << 7,
            .context_get => |cx| if (cx.ty == .i32 and cx.slot == 1) {
                saw |= 1 << 8;
            },
            .context_set => |cx| if (cx.ty == .i32 and cx.slot == 1) {
                saw |= 1 << 9;
            },
            else => {},
        };
        try testing.expectEqual(@as(u16, (1 << 10) - 1), saw);
    }

    // Case 2: `$root` + `thread.new-indirect` on table64 with i64 closure (memory64/cm64) + `[future]future<u8>` read-async/write-async.
    {
        var core = std.ArrayList(u8).empty;
        defer core.deinit(testing.allocator);
        try core.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
        // Types: 0: (i32)->(), 1: (i64, i64)->(i32), 2: (i32, i64)->(i32), 3: ()->()
        try Helpers.appendSection(&core, testing.allocator, 1, &.{
            4,
            0x60,
            1,
            0x7f,
            0,
            0x60,
            2,
            0x7e,
            0x7e,
            1,
            0x7f,
            0x60,
            2,
            0x7f,
            0x7e,
            1,
            0x7f,
            0x60,
            0,
            0,
        });
        var imps = std.ArrayList(u8).empty;
        defer imps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &imps, 4);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[task-return]local:p/run@0.1.0#run", "task-return", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "$root", "[thread-new-indirect-v0]", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[future]future<u8>", "read-async", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[future]future<u8>", "write-async", 2);
        try Helpers.appendSection(&core, testing.allocator, 2, imps.items);
        try Helpers.appendSection(&core, testing.allocator, 3, &.{ 1, 3 });
        // Table 0: funcref, flags=0x05 (has_max | is_64), min=2, max=2
        try Helpers.appendSection(&core, testing.allocator, 4, &.{ 1, 0x70, 0x05, 2, 2 });
        // Memory 0: memory64 (flags=0x04), min=1
        try Helpers.appendSection(&core, testing.allocator, 5, &.{ 1, 0x04, 1 });
        var exps = std.ArrayList(u8).empty;
        defer exps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &exps, 3);
        const run_name = "[async-lift-stackful]local:p/run@0.1.0#run";
        try writeU32Leb(testing.allocator, &exps, @intCast(run_name.len));
        try exps.appendSlice(testing.allocator, run_name);
        try exps.appendSlice(testing.allocator, &.{ 0x00, 4 });
        const tbl_name = "__indirect_function_table";
        try writeU32Leb(testing.allocator, &exps, @intCast(tbl_name.len));
        try exps.appendSlice(testing.allocator, tbl_name);
        try exps.appendSlice(testing.allocator, &.{ 0x01, 0 });
        try writeU32Leb(testing.allocator, &exps, 6);
        try exps.appendSlice(testing.allocator, "memory");
        try exps.appendSlice(testing.allocator, &.{ 0x02, 0 });
        try Helpers.appendSection(&core, testing.allocator, 7, exps.items);
        try Helpers.appendSection(&core, testing.allocator, 10, &.{ 1, 6, 0, 0x41, 0x00, 0x10, 0x00, 0x0b });
        try Helpers.appendComponentType(&core, testing.allocator, ct_payload);

        const comp_bytes = try buildComponent(testing.allocator, core.items);
        defer testing.allocator.free(comp_bytes);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const loaded = try loader.load(comp_bytes, arena.allocator());
        try testing.expectEqual(@as(usize, 3), loaded.core_modules.len);
        try testing.expectEqual(@as(usize, 1), loaded.core_types.len);
        try testing.expectEqual(ctypes.CoreValType.i64, loaded.core_types[0].func.params[0]);
        var saw_tni = false;
        var saw_async_read = false;
        var saw_async_write = false;
        for (loaded.canons) |c| switch (c) {
            .thread_new_indirect => |tni| {
                saw_tni = true;
                try testing.expectEqual(@as(u32, 0), tni.func_ty_idx);
                try testing.expectEqual(@as(u32, 1), tni.table_idx);
            },
            .future_read => |rw| {
                for (rw.opts) |o| if (o == .async_) {
                    saw_async_read = true;
                };
            },
            .future_write => |rw| {
                for (rw.opts) |o| if (o == .async_) {
                    saw_async_write = true;
                };
            },
            else => {},
        };
        try testing.expect(saw_tni and saw_async_read and saw_async_write);
    }

    // Case 3: `thread.new-indirect` without `__indirect_function_table` fails cleanly.
    {
        var core = std.ArrayList(u8).empty;
        defer core.deinit(testing.allocator);
        try core.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
        try Helpers.appendSection(&core, testing.allocator, 1, &.{
            3,
            0x60,
            1,
            0x7f,
            0,
            0x60,
            2,
            0x7f,
            0x7f,
            1,
            0x7f,
            0x60,
            0,
            0,
        });
        var imps = std.ArrayList(u8).empty;
        defer imps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &imps, 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[task-return]local:p/run@0.1.0#run", "task-return", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[thread]", "new-indirect", 1);
        try Helpers.appendSection(&core, testing.allocator, 2, imps.items);
        try Helpers.appendSection(&core, testing.allocator, 3, &.{ 1, 2 });
        var exps = std.ArrayList(u8).empty;
        defer exps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &exps, 1);
        const run_name = "[async-lift-stackful]local:p/run@0.1.0#run";
        try writeU32Leb(testing.allocator, &exps, @intCast(run_name.len));
        try exps.appendSlice(testing.allocator, run_name);
        try exps.appendSlice(testing.allocator, &.{ 0x00, 2 });
        try Helpers.appendSection(&core, testing.allocator, 7, exps.items);
        try Helpers.appendSection(&core, testing.allocator, 10, &.{ 1, 6, 0, 0x41, 0x00, 0x10, 0x00, 0x0b });
        try Helpers.appendComponentType(&core, testing.allocator, ct_payload);

        try testing.expectError(error.MissingIndirectFunctionTable, buildComponent(testing.allocator, core.items));
    }

    // Case 4: `$root` unit-future + `[waitable-set-wait]` + `[stream]stream<u8>` `read-async`/`write-async`.
    {
        var core = std.ArrayList(u8).empty;
        defer core.deinit(testing.allocator);
        try core.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
        // Types: 0: (i32)->(), 1: ()->(i64), 2: (i32, i32)->(i32), 3: (i32, i32, i32)->(i32), 4: ()->()
        try Helpers.appendSection(&core, testing.allocator, 1, &.{
            5,
            0x60,
            1,
            0x7f,
            0,
            0x60,
            0,
            1,
            0x7e,
            0x60,
            2,
            0x7f,
            0x7f,
            1,
            0x7f,
            0x60,
            3,
            0x7f,
            0x7f,
            0x7f,
            1,
            0x7f,
            0x60,
            0,
            0,
        });
        var imps = std.ArrayList(u8).empty;
        defer imps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &imps, 7);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[task-return]local:p/run@0.1.0#run", "task-return", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "$root", "[future-new-unit]", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "$root", "[future-drop-readable-unit]", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "$root", "[async-lower][future-read-unit]", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "$root", "[waitable-set-wait]", 2);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[stream]stream<u8>", "read-async", 3);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[stream]stream<u8>", "write-async", 3);
        try Helpers.appendSection(&core, testing.allocator, 2, imps.items);
        try Helpers.appendSection(&core, testing.allocator, 3, &.{ 1, 4 });
        try Helpers.appendSection(&core, testing.allocator, 5, &.{ 1, 0x00, 1 });
        var exps = std.ArrayList(u8).empty;
        defer exps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &exps, 2);
        try writeU32Leb(testing.allocator, &exps, 6);
        try exps.appendSlice(testing.allocator, "memory");
        try exps.appendSlice(testing.allocator, &.{ 0x02, 0 });
        const run_name = "[async-lift-stackful]local:p/run@0.1.0#run";
        try writeU32Leb(testing.allocator, &exps, @intCast(run_name.len));
        try exps.appendSlice(testing.allocator, run_name);
        try exps.appendSlice(testing.allocator, &.{ 0x00, 7 });
        try Helpers.appendSection(&core, testing.allocator, 7, exps.items);
        try Helpers.appendSection(&core, testing.allocator, 10, &.{ 1, 6, 0, 0x41, 0x00, 0x10, 0x00, 0x0b });
        try Helpers.appendComponentType(&core, testing.allocator, ct_payload);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const comp_bytes = try buildComponent(testing.allocator, try normalizeAsyncImportNames(arena.allocator(), core.items));
        defer testing.allocator.free(comp_bytes);
        const loaded = try loader.load(comp_bytes, arena.allocator());
        var saw_unit_new = false;
        var saw_unit_read = false;
        var saw_ws_wait = false;
        var saw_stream_read_async = false;
        var saw_stream_write_async = false;
        for (loaded.canons) |c| switch (c) {
            .future_new => saw_unit_new = true,
            .future_read => |rw| for (rw.opts) |o| if (o == .async_) {
                saw_unit_read = true;
            },
            .waitable_set_wait => saw_ws_wait = true,
            .stream_read => |rw| for (rw.opts) |o| if (o == .async_) {
                saw_stream_read_async = true;
            },
            .stream_write => |rw| for (rw.opts) |o| if (o == .async_) {
                saw_stream_write_async = true;
            },
            else => {},
        };
        try testing.expect(saw_unit_new and saw_unit_read and saw_ws_wait and saw_stream_read_async and saw_stream_write_async);
    }

    // Case 5: Mixed i32/i64 context slot widths are rejected cleanly.
    {
        var core = std.ArrayList(u8).empty;
        defer core.deinit(testing.allocator);
        try core.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
        try Helpers.appendSection(&core, testing.allocator, 1, &.{
            4,
            0x60,
            1,
            0x7f,
            0,
            0x60,
            0,
            1,
            0x7f,
            0x60,
            0,
            1,
            0x7e,
            0x60,
            0,
            0,
        });
        var imps = std.ArrayList(u8).empty;
        defer imps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &imps, 3);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[task-return]local:p/run@0.1.0#run", "task-return", 0);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[context]", "get-i32-0", 1);
        try Helpers.appendFuncImport(&imps, testing.allocator, "[context]", "get-i64-1", 2);
        try Helpers.appendSection(&core, testing.allocator, 2, imps.items);
        try Helpers.appendSection(&core, testing.allocator, 3, &.{ 1, 3 });
        var exps = std.ArrayList(u8).empty;
        defer exps.deinit(testing.allocator);
        try writeU32Leb(testing.allocator, &exps, 1);
        const run_name = "[async-lift-stackful]local:p/run@0.1.0#run";
        try writeU32Leb(testing.allocator, &exps, @intCast(run_name.len));
        try exps.appendSlice(testing.allocator, run_name);
        try exps.appendSlice(testing.allocator, &.{ 0x00, 3 });
        try Helpers.appendSection(&core, testing.allocator, 7, exps.items);
        try Helpers.appendSection(&core, testing.allocator, 10, &.{ 1, 6, 0, 0x41, 0x00, 0x10, 0x00, 0x0b });
        try Helpers.appendComponentType(&core, testing.allocator, ct_payload);

        try testing.expectError(error.UnsupportedAsyncIntrinsic, buildComponent(testing.allocator, core.items));
    }
}

// ── #248: resource built-in intrinsic import wiring tests ───────────
