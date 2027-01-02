//! WebAssembly Component Model library for Zig's Wasm linker (`wasm32-wasip2`).
//!
//! Vendored from `wazig-dev/zabt`, formerly `cataggar/wabt` (`src/component/` and `src/tools/component_new.zig`),
//! licensed under the Apache License, Version 2.0 (see `NOTICE`).
//!
//! Provides an in-process, purely in-memory (`[]const u8` -> `[]u8`) pipeline for:
//! - Encoding WIT worlds (including bundled `wasi-canon/` 0.2.x packages) into
//!   `component-type:<world>` custom section payloads (`encodeWorldFromSource`)
//!   and splicing them onto core `.wasm` modules (`embed`, `embedWorldFromSource`).
//! - Wrapping core `.wasm` modules importing `wasi:*` directly (or via preview1)
//!   into WASI 0.2 components (`buildComponent`).
//! - Adding a preview1->preview2 adapter module to such a component
//!   (`adapter`, `wasi_preview1_command_wasm`, `wasi_preview1_reactor_wasm`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Feature = @import("Feature.zig");
pub const Opcode = @import("Opcode.zig");
pub const leb128 = @import("leb128.zig");
pub const core_types = @import("core_types.zig");
pub const Module = @import("Module.zig").Module;
pub const binary = struct {
    pub const instr = @import("binary/instr.zig");
    pub const reader = @import("binary/reader.zig");
    pub const shorten = @import("binary/shorten.zig");
    pub const writer = @import("binary/writer.zig");
};

pub const types = @import("types.zig");
pub const writer = @import("writer.zig");
pub const loader = @import("loader.zig");
pub const compose = @import("compose.zig");
pub const extern_name = @import("extern_name.zig");
pub const rewrite_extern_names = @import("rewrite_extern_names.zig");
pub const resource_intrinsics = @import("resource_intrinsics.zig");
pub const type_walk = @import("type_walk.zig");
pub const interface_types = @import("interface_types.zig");
pub const build_component = @import("build_component.zig");
pub const StringEncodings = @import("StringEncodings.zig");
pub const WorldComparison = @import("WorldComparison.zig");
const WorldUnion = @import("WorldUnion.zig");
pub const Optimizer = @import("Optimizer.zig");
pub const optimizeCoreModule = Optimizer.optimize;

pub const wit = struct {
    pub const ast = @import("wit/ast.zig");
    pub const lexer = @import("wit/lexer.zig");
    pub const parser = @import("wit/parser.zig");
    pub const embed = @import("wit/embed.zig");
    pub const metadata_decode = @import("wit/metadata_decode.zig");
    pub const metadata_encode = @import("wit/metadata_encode.zig");
    pub const resolver = @import("wit/resolver.zig");
    pub const wasi_canon = @import("wit/wasi_canon.zig");
};

pub const adapter = struct {
    pub const abi = @import("adapter/abi.zig");
    pub const adapter = @import("adapter/adapter.zig");
    pub const core_imports = @import("adapter/core_imports.zig");
    pub const decode = @import("adapter/decode.zig");
    pub const fixup = @import("adapter/fixup.zig");
    pub const gc = @import("adapter/gc.zig");
    pub const shim = @import("adapter/shim.zig");
    pub const stack_init = @import("adapter/stack_init.zig");
    pub const world_gc = @import("adapter/world_gc.zig");

    pub const wasi_preview1_command_wasm = build_component.builtin_adapter.wasi_preview1_command_wasm;
    pub const wasi_preview1_reactor_wasm = build_component.builtin_adapter.wasi_preview1_reactor_wasm;
};

// ── Top-level post-link API ────────────────────────────────────────────────

pub const encodeWorldFromSource = wit.metadata_encode.encodeWorldFromSource;
pub const encodeWorld = wit.metadata_encode.encodeWorld;
pub const encodeWorldFromResolver = wit.metadata_encode.encodeWorldFromResolver;
pub const encodeWorldFromResolverWithDiag = wit.metadata_encode.encodeWorldFromResolverWithDiag;
pub const embedCustomSection = wit.embed.embedCustomSection;
const root_name = wit.metadata_decode.root_name;

pub const buildComponent = build_component.buildComponent;
pub const coreImportsModule = build_component.coreImportsModule;
pub const probeStartExport = build_component.probeStartExport;
/// The linkers export this function if something defines it.
pub const task_hook_name = @import("task_hooks.zig").hook_name;
pub const pickBuiltinAdapter = build_component.pickBuiltinAdapter;
pub const StartExportProbe = build_component.StartExportProbe;
pub const builtin_adapter = build_component.builtin_adapter;

pub const wasi_preview1_command_wasm: []const u8 = build_component.builtin_adapter.wasi_preview1_command_wasm;
pub const wasi_preview1_reactor_wasm: []const u8 = build_component.builtin_adapter.wasi_preview1_reactor_wasm;

pub const wasi_canon = wit.wasi_canon;

/// Canonical bundled WIT sources for standard WASI 0.2 and 0.3 worlds.
pub const bundled_wit = struct {
    pub const cli_command_0_2_6: []const u8 = @embedFile("wit/wasi-canon/0.2.6/cli/command.wit");
    pub const cli_command_0_2_12: []const u8 = @embedFile("wit/wasi-canon/0.2.12/cli/command.wit");
    pub const cli_command_0_3_0: []const u8 = @embedFile("wit/wasi-canon/0.3.0/cli/command.wit");
    pub const cli_imports_0_2_6: []const u8 = @embedFile("wit/wasi-canon/0.2.6/cli/imports.wit");
    pub const cli_imports_0_2_12: []const u8 = @embedFile("wit/wasi-canon/0.2.12/cli/imports.wit");
    pub const cli_imports_0_3_0: []const u8 = @embedFile("wit/wasi-canon/0.3.0/cli/imports.wit");
    pub const http_proxy_0_2_6: []const u8 = @embedFile("wit/wasi-canon/0.2.6/http/proxy.wit");
    pub const http_proxy_0_2_12: []const u8 = @embedFile("wit/wasi-canon/0.2.12/http/proxy.wit");
    pub const http_worlds_0_3_0: []const u8 = @embedFile("wit/wasi-canon/0.3.0/http/worlds.wit");
    pub const cli_command: []const u8 = cli_command_0_2_6;
    pub const cli_imports: []const u8 = cli_imports_0_2_6;
    pub const http_proxy: []const u8 = http_proxy_0_2_6;
};

pub const WasiVersion = enum { p2, p3 };

/// A function of WASI that a program imports, by the names of its module and field.
pub const WasiImport = struct {
    interface: []const u8,
    name: []const u8,
    /// Zig code can be that of libc and the standard library, which use UTF-8. Bindings can use another
    /// encoding.
    is_from_zig: bool,
};

pub const LinkComponentOptions = struct {
    exec_model: std.builtin.WasiExecModel = .command,
    /// Without one, a WIT world decides whether a command has `wasi:cli/run`.
    has_entry: bool = true,
    wasi_version: WasiVersion = .p2,
    wit_source: ?[]const u8 = null,
    wit_world: ?[]const u8 = null,
    /// WIT sources that each declare a package with one world. The worlds are added to the one that
    /// the options above select, like `wasm-component-ld` does for `--component-type`.
    component_types: []const []const u8 = &.{},
    /// The packages that the sources above need.
    wit_deps: []const wit.resolver.WitSource = &.{},
    /// How the program encodes strings for the worlds that the options above select. Objects have it in the
    /// metadata for their own world.
    string_encoding: types.StringEncoding = .utf8,
    /// Whether to leave out functions, types, and interfaces of the worlds that nothing uses, like wit-component.
    /// Otherwise, the component can import them, for example if the world is from an object.
    prune: bool = false,
    /// The functions of WASI that the code of the program imports. If two parts of it import the same
    /// function, both are in here, while the module has only one import. Null if the linker does not say.
    wasi_imports: ?[]const WasiImport = null,
    /// Whether the program can have code of libc or the standard library.
    has_libc_or_std: bool = false,
    custom_adapter_bytes: ?[]const u8 = null,
    /// When `linkComponent` fails with `error.MissingWorldExport`, set to the name of the
    /// function that the world exports and the core module does not. Allocated with `gpa`.
    missing_export: ?*[]const u8 = null,
    /// When `linkComponent` fails with `error.InvalidWorldExport`, `error.UnsupportedImport`,
    /// `error.CoreImportSignatureMismatch` or `error.IncompleteWit`, set to an actionable explanation.
    /// Allocated with `gpa`. `worldExportSymbols` does the same for `error.IncompleteWit`.
    component_error: ?*[]const u8 = null,
};

/// Explains why a world lacks something that the program needs.
const WorldDiagnostic = struct {
    gpa: Allocator,
    opts: LinkComponentOptions,
    encoder: wit.metadata_encode.EncodeDiagnostic = .{},
    /// Set if the program needs interfaces of WASI.
    resolver: ?wit.resolver.Resolver = null,
    /// See `BuildComponentOptions`. Set by `joinWorlds`.
    replaced_versions: std.ArrayList([]const u8) = .empty,

    fn fail(diag: *const WorldDiagnostic, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, IncompleteWit } {
        if (diag.opts.component_error) |out| out.* = try std.fmt.allocPrint(diag.gpa, fmt, args);
        return error.IncompleteWit;
    }

    /// Like `fail`, but starts with the position of `part` if it is a part of the WIT files.
    fn failAt(
        diag: *const WorldDiagnostic,
        part: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) error{ OutOfMemory, IncompleteWit } {
        const location = diag.locate(part) orelse return diag.fail(fmt, args);
        return diag.fail("{s}:{d}:{d}: " ++ fmt, .{ location.path, location.line, location.column } ++ args);
    }

    fn locate(diag: *const WorldDiagnostic, part: []const u8) ?wit.resolver.Location {
        if (diag.opts.wit_source) |source| if (wit.resolver.locate(source, part)) |location| return location;
        for (diag.opts.component_types) |source| if (wit.resolver.locate(source, part)) |location| return location;
        for (diag.opts.wit_deps) |source| if (wit.resolver.locate(source.text, part)) |location| return location;
        return null;
    }

    /// Parses one of the WIT sources of `opts`, or a bundled one.
    fn parse(diag: *const WorldDiagnostic, arena: Allocator, source: []const u8) !wit.ast.Document {
        var syntax: wit.parser.ParseDiagnostic = .{};
        const doc = wit.parser.parse(arena, source, &syntax) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return diag.failAt(syntax.at, "{s}", .{syntax.msg}),
        };
        if (doc.package == null and doc.items.len != 0) {
            const name = switch (doc.items[0]) {
                .interface => |interface| interface.name,
                .world => |world| world.name,
                .use => |use| use.from.name,
            };
            return diag.failAt(name, "the WIT needs `package <namespace>:<name>;` at the start", .{});
        }
        return doc;
    }

    /// Where a world or an interface is that was not found.
    fn searched(diag: *const WorldDiagnostic) []const u8 {
        return if (diag.opts.wit_source == null and diag.opts.component_types.len == 0)
            "not in the bundled WASI packages"
        else
            "neither in the WIT files nor in the bundled WASI packages";
    }

    fn failUnusableType(
        diag: *const WorldDiagnostic,
        unusable: wit.metadata_encode.UnusableType,
    ) error{ OutOfMemory, IncompleteWit } {
        if (unusable.consumer_is_world) return diag.failAt(
            unusable.at,
            "the world '{s}' uses the type '{s}' of '{s}', but that interface does not have it",
            .{ unusable.consumer, unusable.name, unusable.source },
        );
        if (!unusable.consumer_is_bundled) return diag.failAt(
            unusable.at,
            "the interface '{s}' uses the type '{s}' of '{s}', but that interface does not have it",
            .{ unusable.consumer, unusable.name, unusable.source },
        );
        return diag.failAt(
            unusable.at,
            "the program needs the bundled interface '{s}', which uses the type '{s}' of '{s}', but the WIT files define {s}",
            .{ unusable.consumer, unusable.name, unusable.source, switch (unusable.problem) {
                .missing => "that interface without it",
                .different => "it differently",
                .no_version => "that package without a version",
            } },
        );
    }

    fn failMissingImport(
        diag: *const WorldDiagnostic,
        interface: []const u8,
        name: []const u8,
        is_in_world: bool,
    ) error{ OutOfMemory, IncompleteWit } {
        if (std.mem.eql(u8, interface, root_name)) return diag.fail(
            "the program imports '{s}' from the WIT world, but the world does not have it",
            .{name},
        );
        const ref = parseQualifiedInterfaceRef(interface).?;
        const found = if (diag.resolver) |resolver| resolver.findInterfaceWithPkg(ref) else null;
        if (!is_in_world) {
            if (diag.resolver != null and found == null) return diag.fail(
                "the program needs '{s}' of '{s}', but this interface is {s}",
                .{ name, interface, diag.searched() },
            );
            return diag.fail(
                "the program needs '{s}' of '{s}', but the WIT world does not import this interface",
                .{ name, interface },
            );
        }
        if (found) |lookup| if (!lookup.is_bundled and diag.resolver.?.findBundledInterface(ref, ref.package.?) != null)
            return diag.fail(
                "the program needs '{s}' of '{s}', but the WIT files define this interface without it; if they do not define the interface, the bundled one is used",
                .{ name, interface },
            );
        return diag.fail(
            "the program needs '{s}' of '{s}', but this interface does not have it in the WIT world",
            .{ name, interface },
        );
    }
};

/// Encode `world_name` from `wit_source` (resolving against bundled `wasi-canon/`
/// packages when needed) and append the `component-type:<world>` custom section
/// onto `core_wasm`. Caller owns the returned slice.
pub fn embedWorldFromSource(
    allocator: Allocator,
    core_wasm: []const u8,
    wit_source: []const u8,
    world_name: []const u8,
) ![]u8 {
    const payload = try encodeWorldFromSource(allocator, wit_source, world_name);
    defer allocator.free(payload);
    const short_name = shortWorldName(world_name);
    const section_name = try std.fmt.allocPrint(allocator, "component-type:{s}", .{short_name});
    defer allocator.free(section_name);
    return embedCustomSection(allocator, core_wasm, section_name, payload);
}

fn shortWorldName(world_name: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, world_name, '/')) |slash|
        if (std.mem.indexOfScalar(u8, world_name[slash + 1 ..], '@')) |at|
            world_name[slash + 1 ..][0..at]
        else
            world_name[slash + 1 ..]
    else
        world_name;
}

fn selectWorldNameFromSource(
    arena: Allocator,
    wit_source: []const u8,
    requested_world: ?[]const u8,
    exec_model: std.builtin.WasiExecModel,
) ![]const u8 {
    if (requested_world) |w| return w;
    const doc = wit.parser.parse(arena, wit_source, null) catch return switch (exec_model) {
        .command => "command",
        .reactor => "imports",
    };
    var first_world: ?[]const u8 = null;
    const preferred = switch (exec_model) {
        .command => "command",
        .reactor => "reactor",
    };
    for (doc.items) |item| {
        switch (item) {
            .world => |w| {
                if (first_world == null) first_world = w.name;
                if (std.mem.eql(u8, w.name, preferred)) return w.name;
            },
            else => {},
        }
    }
    return first_world orelse switch (exec_model) {
        .command => "command",
        .reactor => "imports",
    };
}

const SelectedWorld = struct {
    wit_source: []const u8,
    /// Whether `wit_source` is one of `bundled_wit`.
    is_bundled: bool = true,
    name: []const u8,
    wit_deps: []const wit.resolver.WitSource = &.{},
    /// Other WIT files with packages that `wit_source` can use.
    other_sources: []const []const u8 = &.{},
};

/// The world that `opts` names, or the default one for its execution model.
fn selectWorld(arena: Allocator, opts: LinkComponentOptions, is_p3: bool) !SelectedWorld {
    if (opts.wit_source) |src| return .{
        .wit_source = src,
        .is_bundled = false,
        .name = try selectWorldNameFromSource(arena, src, opts.wit_world, opts.exec_model),
        .wit_deps = opts.wit_deps,
    };
    if (opts.wit_world) |w| {
        const world_is_p3 = is_p3 or std.mem.indexOf(u8, w, "0.3.") != null;
        if (std.mem.indexOf(u8, w, "proxy") != null or
            std.mem.indexOf(u8, w, "http") != null or
            std.mem.indexOf(u8, w, "service") != null or
            std.mem.indexOf(u8, w, "middleware") != null)
        {
            if (world_is_p3 or std.mem.indexOf(u8, w, "service") != null or std.mem.indexOf(u8, w, "middleware") != null) {
                const effective_w = if (std.mem.eql(u8, w, "proxy") or std.mem.eql(u8, w, "http")) "service" else w;
                return .{ .wit_source = bundled_wit.http_worlds_0_3_0, .name = effective_w };
            }
            return .{ .wit_source = bundled_wit.http_proxy, .name = w };
        } else if (std.mem.eql(u8, w, "imports") or std.mem.startsWith(u8, w, "wasi:cli/imports")) {
            return .{ .wit_source = if (world_is_p3) bundled_wit.cli_imports_0_3_0 else bundled_wit.cli_imports, .name = w };
        } else {
            return .{ .wit_source = if (world_is_p3) bundled_wit.cli_command_0_3_0 else bundled_wit.cli_command, .name = w };
        }
    }
    return switch (opts.exec_model) {
        .command => .{ .wit_source = if (is_p3) bundled_wit.cli_command_0_3_0 else bundled_wit.cli_command, .name = "command" },
        .reactor => .{ .wit_source = if (is_p3) bundled_wit.cli_imports_0_3_0 else bundled_wit.cli_imports, .name = "imports" },
    };
}

/// The symbols that a linker has to export so that `linkComponent` can lift the exports of the
/// world that `opts` selects. Destructors and post-return functions are optional, so export only
/// the symbols that are defined.
pub fn worldExportSymbols(arena: Allocator, opts: LinkComponentOptions) ![]const []const u8 {
    var diag: WorldDiagnostic = .{ .gpa = arena, .opts = opts };
    const payload = try encodeWorldOfOptions(arena, opts, opts.wasi_version == .p3, &diag);
    const decoded = try wit.metadata_decode.decode(arena, payload);

    var symbols: std.ArrayList([]const u8) = .empty;
    for (decoded.externs) |ext| {
        if (!ext.is_export) continue;
        for (ext.funcs) |func| {
            const name = try std.fmt.allocPrint(arena, "{s}#{s}", .{ ext.qualified_name, func.name });
            try symbols.append(arena, name);
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift]{s}", .{name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[callback][async-lift]{s}", .{name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift-stackful]{s}", .{name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "cabi_post_{s}", .{name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift]cabi_post_{s}", .{name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift-stackful]cabi_post_{s}", .{name}));
        }
        for (ext.type_slots) |slot| switch (slot) {
            .sub_resource => |name| try symbols.append(
                arena,
                try std.fmt.allocPrint(arena, "{s}#[dtor]{s}", .{ ext.qualified_name, name }),
            ),
            else => {},
        };
    }
    for (decoded.func_externs) |func| {
        if (func.is_export) {
            try symbols.append(arena, func.name);
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift]{s}", .{func.name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[callback][async-lift]{s}", .{func.name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift-stackful]{s}", .{func.name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "cabi_post_{s}", .{func.name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift]cabi_post_{s}", .{func.name}));
            try symbols.append(arena, try std.fmt.allocPrint(arena, "[async-lift-stackful]cabi_post_{s}", .{func.name}));
        }
    }
    return symbols.items;
}

fn exportsLiftedFunc(
    arena: Allocator,
    core_iface: *const adapter.core_imports.CoreInterface,
    name: []const u8,
) !bool {
    if (exportsFunc(core_iface, name)) return true;
    for ([_][]const u8{ "[async-lift]", "[async-lift-stackful]" }) |prefix| {
        const candidate = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, name });
        if (exportsFunc(core_iface, candidate)) return true;
    }
    return false;
}

/// Whether the module has the start of a command for this version of WASI.
fn exportsRun(arena: Allocator, core_iface: *const adapter.core_imports.CoreInterface, version: WasiVersion) !bool {
    return exportsLiftedFunc(arena, core_iface, switch (version) {
        .p2 => "wasi:cli/run@0.2.6#run",
        .p3 => "wasi:cli/run@0.3.0#run",
    });
}

/// Name of a function that the encoded world exports and the module does not.
fn findMissingExport(
    arena: Allocator,
    encoded_world: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
) !?[]const u8 {
    const decoded = try wit.metadata_decode.decode(arena, encoded_world);
    for (decoded.externs) |ext| {
        if (!ext.is_export) continue;
        for (ext.funcs) |func| {
            const name = try std.fmt.allocPrint(arena, "{s}#{s}", .{ ext.qualified_name, func.name });
            if (!try exportsLiftedFunc(arena, core_iface, name)) return name;
        }
    }
    for (decoded.func_externs) |func| {
        if (func.is_export and !try exportsLiftedFunc(arena, core_iface, func.name)) return func.name;
    }
    return null;
}

fn exportsFunc(core_iface: *const adapter.core_imports.CoreInterface, name: []const u8) bool {
    for (core_iface.exports) |exp| {
        if (exp.kind == .func and std.mem.eql(u8, exp.name, name)) return true;
    }
    return false;
}

fn appendUniqueString(arena: Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(arena, value);
}

fn extractResourceName(field_name: []const u8) ?[]const u8 {
    if (field_name.len == 0 or field_name[0] != '[') return null;
    const close = std.mem.indexOfScalar(u8, field_name, ']') orelse return null;
    const tag = field_name[1..close];
    const rest = field_name[close + 1 ..];
    if (std.mem.eql(u8, tag, "method") or std.mem.eql(u8, tag, "static")) {
        const label = std.mem.cutPrefix(u8, rest, "[get]") orelse std.mem.cutPrefix(u8, rest, "[set]") orelse rest;
        const dot = std.mem.indexOfScalar(u8, label, '.') orelse return null;
        return label[0..dot];
    }
    if (std.mem.eql(u8, tag, "constructor") or
        std.mem.eql(u8, tag, "resource-drop") or
        std.mem.eql(u8, tag, "resource-new") or
        std.mem.eql(u8, tag, "resource-rep"))
    {
        return if (rest.len > 0) rest else null;
    }
    return null;
}

fn parseAsyncChannelFuncRef(module_name: []const u8) ?struct {
    iface: []const u8,
    func_name: []const u8,
    is_export: bool,
} {
    const raw_spec = if (std.mem.startsWith(u8, module_name, "[stream]"))
        module_name["[stream]".len..]
    else if (std.mem.startsWith(u8, module_name, "[future]"))
        module_name["[future]".len..]
    else
        return null;
    const is_export = std.mem.startsWith(u8, raw_spec, "[export]");
    const spec = if (is_export) raw_spec["[export]".len..] else raw_spec;
    const h1 = std.mem.indexOfScalar(u8, spec, '#') orelse return null;
    const tail = spec[h1 + 1 ..];
    const h2 = std.mem.lastIndexOfScalar(u8, tail, '#') orelse return null;
    if (h1 == 0 or h2 == 0) return null;
    return .{
        .iface = spec[0..h1],
        .func_name = tail[0..h2],
        .is_export = is_export,
    };
}

/// The getter that has to be in front of a setter, such as `[method][get]r.x` for `[method][set]r.x`.
fn getterName(arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    const set = std.mem.find(u8, name, "[set]") orelse return null;
    return try std.mem.concat(arena, u8, &.{ name[0..set], "[get]", name[set + "[set]".len ..] });
}

/// Returns the imports of a module as if it imported the versions of the interfaces that a world imports.
fn withVersionsOf(
    arena: Allocator,
    world_imports: []const adapter.decode.ImportEntry,
    imports: []const adapter.core_imports.ImportEntry,
) Allocator.Error![]const adapter.core_imports.ImportEntry {
    const result = try arena.dupe(adapter.core_imports.ImportEntry, imports);
    for (result) |*imp| {
        const interface = if (parseAsyncChannelFuncRef(imp.module_name)) |ref| ref.iface else imp.module_name;
        const other_version = for (world_imports) |known| {
            if (std.mem.eql(u8, known.name, interface)) break null;
        } else for (world_imports) |known| {
            if (extern_name.isCompatible(known.name, interface)) break known.name;
        } else null;
        if (other_version) |name| {
            const start = interface.ptr - imp.module_name.ptr;
            imp.module_name = try std.mem.concat(arena, u8, &.{
                imp.module_name[0..start], name, imp.module_name[start + interface.len ..],
            });
        }
    }
    return result;
}

/// Returns what a world with `world_imports` needs to have for a module.
fn collectLiveMethodsForCore(
    arena: Allocator,
    world_imports: []const adapter.decode.ImportEntry,
    core_iface: *const adapter.core_imports.CoreInterface,
) !struct {
    namespaces: []const []const u8,
    methods_by_namespace: []const adapter.world_gc.LiveMethodSet,
} {
    const imports = try withVersionsOf(arena, world_imports, core_iface.imports);
    var ns_list: std.ArrayList([]const u8) = .empty;
    var sets: std.ArrayList(adapter.world_gc.LiveMethodSet) = .empty;

    for (imports) |imp| {
        if (std.mem.eql(u8, imp.module_name, "env") or
            std.mem.eql(u8, imp.module_name, "__main_module__") or
            std.mem.eql(u8, imp.module_name, "wasi_snapshot_preview1"))
        {
            continue;
        }
        if (std.mem.startsWith(u8, imp.module_name, "[")) {
            if (parseAsyncChannelFuncRef(imp.module_name)) |ref| {
                if (ref.is_export) continue;
                // The type of a stream or a future is that of a function, so this keeps the function, also if the
                // module does not call it. wit-component leaves it out then.
                if (std.mem.eql(u8, ref.iface, root_name)) {
                    try appendUniqueString(arena, &ns_list, ref.func_name);
                    if (try getterName(arena, ref.func_name)) |getter| try appendUniqueString(arena, &ns_list, getter);
                } else try appendUniqueString(arena, &ns_list, ref.iface);
            }
            continue;
        }
        if (std.mem.eql(u8, imp.module_name, root_name)) {
            // The world itself has the function, so there is no interface to prune.
            const name = std.mem.cutPrefix(u8, imp.field_name, "[async-lower]") orelse imp.field_name;
            try appendUniqueString(arena, &ns_list, name);
            if (try getterName(arena, name)) |getter| try appendUniqueString(arena, &ns_list, getter);
            continue;
        }
        try appendUniqueString(arena, &ns_list, imp.module_name);
    }

    for (ns_list.items) |ns| {
        var methods: std.ArrayList([]const u8) = .empty;
        var type_exports: std.ArrayList([]const u8) = .empty;

        for (imports) |imp| {
            if (std.mem.startsWith(u8, imp.module_name, "[")) {
                if (parseAsyncChannelFuncRef(imp.module_name)) |ref| {
                    if (ref.is_export) continue;
                    if (std.mem.eql(u8, ref.iface, ns)) {
                        try appendUniqueString(arena, &methods, ref.func_name);
                        if (try getterName(arena, ref.func_name)) |getter| try appendUniqueString(arena, &methods, getter);
                        if (extractResourceName(ref.func_name)) |rname| {
                            try appendUniqueString(arena, &type_exports, rname);
                        }
                    }
                }
                continue;
            }
            if (!std.mem.eql(u8, imp.module_name, ns)) continue;
            const canonical_field = if (std.mem.startsWith(u8, imp.field_name, "[async-lower]"))
                imp.field_name["[async-lower]".len..]
            else
                imp.field_name;
            try appendUniqueString(arena, &methods, canonical_field);
            if (try getterName(arena, canonical_field)) |getter| try appendUniqueString(arena, &methods, getter);
            if (extractResourceName(canonical_field)) |rname| {
                try appendUniqueString(arena, &type_exports, rname);
            }
        }

        try sets.append(arena, .{
            .namespace = ns,
            .methods = try methods.toOwnedSlice(arena),
            .type_exports = try type_exports.toOwnedSlice(arena),
        });
    }

    if (sets.items.len == 0) {
        // Provide a dummy entry so `world_gc.gcWorld` runs `pruneInstanceBodies`
        // rather than falling back to legacy no-method-filter mode.
        try sets.append(arena, .{
            .namespace = "",
            .methods = &.{},
            .type_exports = &.{},
        });
    }

    return .{
        .namespaces = try ns_list.toOwnedSlice(arena),
        .methods_by_namespace = try sets.toOwnedSlice(arena),
    };
}

fn parseQualifiedInterfaceRef(qualified: []const u8) ?wit.ast.InterfaceRef {
    const slash = std.mem.indexOfScalar(u8, qualified, '/') orelse return null;
    const pkg_part = qualified[0..slash];
    const colon = std.mem.indexOfScalar(u8, pkg_part, ':') orelse return null;
    const ns = pkg_part[0..colon];
    const pkg_name = pkg_part[colon + 1 ..];
    const rest = qualified[slash + 1 ..];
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

/// The name of an exported function, without that of its kind.
fn withoutLiftPrefix(name: []const u8) []const u8 {
    return for ([_][]const u8{ "[async-lift]", "[async-lift-stackful]" }) |prefix| {
        if (std.mem.cutPrefix(u8, name, prefix)) |rest| break rest;
    } else name;
}

fn coreExportsInterface(
    core_iface: *const adapter.core_imports.CoreInterface,
    iface: []const u8,
) bool {
    for (core_iface.exports) |exp| {
        if (exp.kind != .func) continue;
        const name = withoutLiftPrefix(exp.name);
        if (std.mem.startsWith(u8, name, iface) and
            name.len > iface.len and name[iface.len] == '#')
            return true;
    }
    return false;
}

fn encodeWorldForCore(
    arena: Allocator,
    world: SelectedWorld,
    core_iface: *const adapter.core_imports.CoreInterface,
    diag: *WorldDiagnostic,
) ![]u8 {
    var wasi_imports: std.ArrayList([]const u8) = .empty;
    for (core_iface.imports) |imp| {
        if (std.mem.startsWith(u8, imp.module_name, "wasi:")) {
            try appendUniqueString(arena, &wasi_imports, imp.module_name);
        } else if (parseAsyncChannelFuncRef(imp.module_name)) |ref| {
            if (!ref.is_export and std.mem.startsWith(u8, ref.iface, "wasi:")) {
                if (!coreExportsInterface(core_iface, ref.iface)) {
                    try appendUniqueString(arena, &wasi_imports, ref.iface);
                }
            }
        }
    }
    return encodeSelectedWorld(arena, world, wasi_imports.items, diag);
}

/// Encodes `world` with `extra_imports`, which are qualified interface names.
fn encodeSelectedWorld(
    arena: Allocator,
    world: SelectedWorld,
    extra_imports: []const []const u8,
    diag: *WorldDiagnostic,
) ![]u8 {
    return encodeWorldWithImports(arena, world, extra_imports, diag) catch |err| switch (err) {
        error.UnknownWorld => diag.failAt(diag.encoder.at, "the world '{s}' is {s}", .{
            diag.encoder.world.?, diag.searched(),
        }),
        error.UnknownInterface => diag.failAt(diag.encoder.at, "the interface '{s}', which {s} needs, is {s}", .{
            diag.encoder.interface.?, diag.encoder.referenced_by.?, diag.searched(),
        }),
        error.InvalidWit, error.IncludeCycle => |e| diag.failAt(diag.encoder.at, "{s}", .{diag.encoder.message orelse return e}),
        else => |e| e,
    };
}

fn encodeWorldWithImports(
    arena: Allocator,
    world: SelectedWorld,
    extra_imports: []const []const u8,
    diag: *WorldDiagnostic,
) ![]u8 {
    const encode = wit.metadata_encode;
    var doc = try diag.parse(arena, world.wit_source);
    if (extra_imports.len == 0 and world.wit_deps.len == 0 and world.other_sources.len == 0) {
        return encode.encodeWorldFromDocument(arena, doc, world.name, &diag.encoder);
    }

    var packages: std.ArrayList(wit.ast.Document) = .empty;
    for (world.wit_deps) |source| {
        const package = try diag.parse(arena, source.text);
        try packages.append(arena, package);
        try packages.appendSlice(arena, package.nested);
    }
    const others_start = doc.nested.len + packages.items.len;
    for (world.other_sources) |source| {
        const other = try diag.parse(arena, source);
        try packages.append(arena, other);
        try packages.appendSlice(arena, other.nested);
    }
    const others_end = doc.nested.len + packages.items.len;

    doc.is_bundled = world.is_bundled;
    var resolver = wit.resolver.finishWithEmbedded(arena, doc, packages.items) catch return error.InvalidWit;
    const deps = try arena.dupe(wit.ast.Document, resolver.deps);
    for (deps[others_start..others_end]) |*package| package.* = try withoutBundled(arena, package.*, resolver);
    resolver.deps = deps;
    diag.resolver = resolver;

    var selected = try encode.findWorldWithDiag(arena, resolver, world.name, &diag.encoder);
    var items: std.ArrayList(wit.ast.WorldItem) = .empty;
    for (extra_imports) |name| {
        const ref = parseQualifiedInterfaceRef(name) orelse continue;
        // `checkWorld` says which function needs an interface that does not exist.
        if (resolver.findInterface(ref) == null) continue;
        try items.append(arena, .{ .import = .{ .interface_ref = .{ .ref = ref } } });
    }
    try items.appendSlice(arena, selected.world.items);
    selected.world.items = items.items;
    return encode.encodeResolvedWorld(arena, resolver, selected, &diag.encoder);
}

/// Returns a package without the interfaces that bundled packages have. A WIT file can define a part of them for its
/// own world, and the worlds of other files can need more.
fn withoutBundled(
    arena: Allocator,
    package: wit.ast.Document,
    resolver: wit.resolver.Resolver,
) Allocator.Error!wit.ast.Document {
    const id = package.package orelse return package;
    var items: std.ArrayList(wit.ast.TopLevelItem) = .empty;
    for (package.items) |item| {
        if (item == .interface and resolver.findBundledInterface(.{ .name = item.interface.name }, id) != null) continue;
        try items.append(arena, item);
    }
    var result = package;
    result.items = items.items;
    return result;
}

/// The name of the world in a source of `LinkComponentOptions.component_types`.
fn onlyWorldName(component_type: wit.ast.Document) error{ComponentTypeNeedsOneWorld}![]const u8 {
    var name: ?[]const u8 = null;
    for (component_type.items) |item| {
        if (item != .world) continue;
        if (name != null) return error.ComponentTypeNeedsOneWorld;
        name = item.world.name;
    }
    return name orelse error.ComponentTypeNeedsOneWorld;
}

/// Fails if the world lacks something that the module imports from an interface. The component would be
/// invalid.
fn checkWorld(
    arena: Allocator,
    encoded_world: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
    diag: *const WorldDiagnostic,
) !void {
    const externs = try (try wit.metadata_decode.decode(arena, encoded_world)).externsWithRoot(arena);

    for (diag.encoder.unusable_types.items) |unusable| {
        const consumer = if (unusable.consumer_is_world) root_name else unusable.consumer;
        // The component can have a newer version of it.
        const import_idx = wit.metadata_decode.findImport(externs, consumer);
        for (externs, 0..) |ext, i| {
            const is_consumer = i == import_idx or std.mem.eql(u8, ext.qualified_name, consumer);
            if (is_consumer and hasType(ext, unusable.visible_name)) return diag.failUnusableType(unusable);
        }
    }

    imports: for (core_iface.imports) |imp| {
        if (imp.kind != .func) continue;
        const channel = parseAsyncChannelFuncRef(imp.module_name);
        if (channel != null and channel.?.is_export) continue;
        const interface = if (channel) |ref| ref.iface else imp.module_name;
        const field = if (channel) |ref| ref.func_name else imp.field_name;
        if (std.mem.eql(u8, interface, root_name)) {
            // An intrinsic, such as `[context-get-0]`.
            if (std.mem.endsWith(u8, field, "]")) continue;
        } else if (std.mem.startsWith(u8, interface, "[") or parseQualifiedInterfaceRef(interface) == null) continue;

        const name = std.mem.cutPrefix(u8, field, "[async-lower]") orelse field;
        const import_idx = wit.metadata_decode.findImport(externs, interface);
        var is_in_world = false;
        for (externs, 0..) |ext, i| {
            // Without `[export]`, a channel can still belong to an exported function.
            const is_interface = if (ext.is_export)
                channel != null and std.mem.eql(u8, ext.qualified_name, interface)
            else
                i == import_idx;
            if (!is_interface) continue;
            if (resource_intrinsics.classify(name)) |intrinsic| {
                if (hasType(ext, intrinsic.resource)) {
                    if (intrinsic.kind == .drop) continue :imports;
                    return diag.fail(
                        "the program imports '{s}' of '{s}', but only a program that exports the resource can use it, from '[export]{s}'",
                        .{ name, interface, interface },
                    );
                }
            } else for (ext.funcs) |func| {
                if (!std.mem.eql(u8, func.name, name)) continue;
                if (name.len != field.len and !func.sig.is_async) return diag.fail(
                    "the program calls '{s}' of '{s}' asynchronously, but the WIT world declares it without 'async'",
                    .{ name, interface },
                );
                continue :imports;
            }
            is_in_world = true;
        }
        return diag.failMissingImport(interface, name, is_in_world);
    }
}

/// Lets libc and the standard library use UTF-8 for functions that are also in a world with another
/// encoding. Fails if the program uses a function with two encodings, because linkers join its imports.
fn checkStringEncodings(
    arena: Allocator,
    core_wasm: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
    encodings: *StringEncodings,
    diag: *const WorldDiagnostic,
) !void {
    if (encodings.functions.count() == 0) return;
    const meta = (try wit.metadata_decode.extractFromCoreWasm(core_wasm)) orelse return;
    const world = try wit.metadata_decode.decode(arena, meta.payload);
    const externs = try world.externsWithRoot(arena);
    // The versions of each interface that the module imports. Each one can have another encoding.
    const versions = try arena.alloc(std.ArrayList([]const u8), externs.len);
    for (versions, externs) |*names, ext| {
        names.* = .empty;
        if (ext.is_export) try names.append(arena, ext.qualified_name);
    }
    for (core_iface.imports) |imp| {
        const interface = if (parseAsyncChannelFuncRef(imp.module_name)) |ref| ref.iface else imp.module_name;
        const ext_idx = wit.metadata_decode.findImport(externs, interface) orelse continue;
        try appendUniqueString(arena, &versions[ext_idx], interface);
    }
    for (externs, versions, 0..) |ext, interfaces, ext_idx| for (ext.funcs) |func| for (interfaces.items) |interface| {
        const importers: WasiImporters = if (ext.is_export) .{} else .find(diag.opts, interface, func.name);
        if (importers.libc and !importers.bindings) {
            encodings.useUtf8(interface, func.name);
            continue;
        }
        if (!ext.is_export and !importers.libc) try encodings.addVersion(arena, interface, ext.qualified_name, func.name);
        const encoding = encodings.get(ext.is_export, interface, func.name);
        if (encoding.other == null and (encoding.value == .utf8 or !importers.libc)) continue;
        if (!ext.is_export and !importsFunc(core_iface, interface, func.name)) continue;
        if (!try build_component.usesStrings(arena, externs, world.world_decls, ext_idx, func)) continue;
        if (encoding.other) |other| return diag.fail(
            "two WIT worlds have '{s}' of '{s}', but the program uses {s} strings for one and {s} strings for the other",
            .{ func.name, interface, encodingName(encoding.value), encodingName(other) },
        );
        return diag.fail(
            "the program uses {s} strings for the WIT world, which has '{s}' of '{s}', but libc and the standard " ++
                "library use UTF-8 strings for it; remove this interface from the world, or use UTF-8",
            .{ encodingName(encoding.value), func.name, interface },
        );
    };
}

fn encodingName(encoding: types.StringEncoding) []const u8 {
    return switch (encoding) {
        .utf8 => "UTF-8",
        .utf16 => "UTF-16",
        .latin1_utf16 => "Latin-1 or UTF-16",
    };
}

/// The parts of the program that can import a function of WASI.
const WasiImporters = struct {
    /// Or the standard library.
    libc: bool = false,
    bindings: bool = false,

    fn find(opts: LinkComponentOptions, interface: []const u8, name: []const u8) WasiImporters {
        const wasi_imports = opts.wasi_imports orelse return .{
            .libc = opts.has_libc_or_std and isUsedByLibc(interface),
            .bindings = true,
        };
        var importers: WasiImporters = .{};
        for (wasi_imports) |imp| {
            if (!std.mem.eql(u8, imp.interface, interface)) continue;
            if (!std.mem.eql(u8, std.mem.cutPrefix(u8, imp.name, "[async-lower]") orelse imp.name, name)) continue;
            // Other interfaces are only used by code of the program, whose encoding is that of its world.
            if (imp.is_from_zig and isUsedByLibc(interface)) importers.libc = true else importers.bindings = true;
        }
        return importers;
    }

    /// Whether libc or the standard library have code that imports functions of `interface`.
    fn isUsedByLibc(interface: []const u8) bool {
        if (!std.mem.endsWith(u8, interface, "@0.2.6") and !std.mem.endsWith(u8, interface, "@0.3.0")) return false;
        return for ([_][]const u8{ "wasi:cli/", "wasi:filesystem/", "wasi:io/", "wasi:sockets/" }) |package| {
            if (std.mem.startsWith(u8, interface, package)) break true;
        } else false;
    }
};

/// Whether the module calls a function of an interface, or uses the streams and futures in its type.
fn importsFunc(core_iface: *const adapter.core_imports.CoreInterface, interface: []const u8, name: []const u8) bool {
    return for (core_iface.imports) |imp| {
        const channel = parseAsyncChannelFuncRef(imp.module_name);
        const imported = if (channel) |ref| ref.func_name else imp.field_name;
        if (std.mem.eql(u8, if (channel) |ref| ref.iface else imp.module_name, interface) and
            std.mem.eql(u8, std.mem.cutPrefix(u8, imported, "[async-lower]") orelse imported, name)) break true;
    } else false;
}

fn hasType(ext: wit.metadata_decode.WorldExtern, name: []const u8) bool {
    for (ext.type_slots) |slot| switch (slot) {
        .sub_resource => |resource| if (std.mem.eql(u8, resource, name)) return true,
        .export_eq => |alias| if (std.mem.eql(u8, alias.name, name)) return true,
        else => {},
    };
    return false;
}

fn pruneEncodedWorldForCore(
    arena: Allocator,
    raw_payload: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
) []const u8 {
    const pristine_world = adapter.decode.parse(arena, raw_payload) catch return raw_payload;

    var live_export_names: std.ArrayList([]const u8) = .empty;
    for (pristine_world.exports) |exp_entry| {
        live_export_names.append(arena, exp_entry.name) catch return raw_payload;
    }

    const live = collectLiveMethodsForCore(arena, pristine_world.imports, core_iface) catch return raw_payload;
    const gc_res = adapter.world_gc.gcWorld(
        arena,
        pristine_world,
        live.namespaces,
        live.methods_by_namespace,
        live_export_names.items,
    ) catch return raw_payload;
    return gc_res.payload_bytes;
}

/// A world that the component gets.
const ComponentWorld = struct {
    decoded: wit.metadata_decode.DecodedWorld,
    encoding: types.StringEncoding,
    is_from_object: bool,

    fn init(arena: Allocator, payload: []const u8, encoding: types.StringEncoding, is_from_object: bool) !ComponentWorld {
        return .{
            .decoded = try wit.metadata_decode.decode(arena, payload),
            .encoding = encoding,
            .is_from_object = is_from_object,
        };
    }

    fn hasSeveralVersions(world: ComponentWorld, arena: Allocator) Allocator.Error!bool {
        return (try WorldUnion.init(arena, &.{world.decoded})).has_several_versions;
    }

    fn origin(world: ComponentWorld) []const u8 {
        return if (world.is_from_object) "an object file" else "the options";
    }
};

/// Appends the world that the options select, if they name one or its file, and that of each component type.
fn appendWorldsOfOptions(
    arena: Allocator,
    worlds: *std.ArrayList(ComponentWorld),
    opts: LinkComponentOptions,
    is_p3: bool,
    diag: *WorldDiagnostic,
) !void {
    var selected: std.ArrayList(SelectedWorld) = .empty;
    if (opts.wit_source != null or opts.wit_world != null) try selected.append(arena, try selectWorld(arena, opts, is_p3));
    for (opts.component_types) |source| try selected.append(arena, .{
        .wit_source = source,
        .is_bundled = false,
        .name = try onlyWorldName(try diag.parse(arena, source)),
        .wit_deps = opts.wit_deps,
    });
    for (selected.items, 0..) |*world, i| {
        var other_sources: std.ArrayList([]const u8) = .empty;
        for (selected.items, 0..) |other, j| {
            if (i != j and !other.is_bundled) try other_sources.append(arena, other.wit_source);
        }
        world.other_sources = other_sources.items;
        const payload = try encodeSelectedWorld(arena, world.*, &.{}, diag);
        try worlds.append(arena, try .init(arena, payload, opts.string_encoding, false));
    }
}

/// Encodes a world with everything that the worlds of the options have. If they only are those of component types,
/// this includes the default world.
fn encodeWorldOfOptions(arena: Allocator, opts: LinkComponentOptions, is_p3: bool, diag: *WorldDiagnostic) ![]const u8 {
    var worlds: std.ArrayList(ComponentWorld) = .empty;
    try appendWorldsOfOptions(arena, &worlds, opts, is_p3, diag);
    try checkConflicts(arena, worlds.items, diag);
    if (opts.wit_source == null and opts.wit_world == null) {
        // A component type can have another definition of an interface than the default world, so that is the last one.
        const payload = try encodeSelectedWorld(arena, try selectWorld(arena, opts, is_p3), &.{}, diag);
        try worlds.append(arena, try .init(arena, payload, .utf8, false));
    }
    return joinWorlds(arena, worlds.items, diag);
}

/// Adds the functions of the worlds that the options ask for, but not those of the default world.
fn addSelectedEncodings(
    arena: Allocator,
    encodings: *StringEncodings,
    opts: LinkComponentOptions,
    is_p3: bool,
    gpa: Allocator,
) !void {
    var diag: WorldDiagnostic = .{ .gpa = gpa, .opts = opts };
    var worlds: std.ArrayList(ComponentWorld) = .empty;
    try appendWorldsOfOptions(arena, &worlds, opts, is_p3, &diag);
    for (worlds.items) |world| try encodings.add(arena, world.decoded, world.encoding);
}

/// Fails if two worlds define the same thing differently.
fn checkConflicts(arena: Allocator, worlds: []const ComponentWorld, diag: *const WorldDiagnostic) !void {
    for (worlds, 0..) |a, i| for (worlds[i + 1 ..]) |b| {
        var comparison: WorldComparison = try .init(arena, a.decoded, b.decoded);
        const item = try comparison.findConflict(.same) orelse continue;
        const interface = item.interfaces[0];
        const is_root = std.mem.eql(u8, interface, root_name);
        return diag.fail("the WIT worlds '{s}' of {s} and '{s}' of {s} define '{s}'{s}{s}{s} differently", .{
            a.decoded.qualified_name,
            a.origin(),
            b.decoded.qualified_name,
            b.origin(),
            item.name,
            if (is_root) "" else " of '",
            if (is_root) "" else interface,
            if (is_root) "" else "'",
        });
    };
}

/// Fails if the worlds import something from compatible versions of an interface that is not the same in both.
fn checkVersions(
    arena: Allocator,
    worlds: []const wit.metadata_decode.DecodedWorld,
    diag: *const WorldDiagnostic,
) !void {
    for (worlds, 0..) |a, i| for (worlds[i..]) |b| {
        var comparison: WorldComparison = try .init(arena, a, b);
        const item = try comparison.findConflict(.other_compatible) orelse continue;
        return diag.fail(
            "'{s}' is different in '{s}' of the WIT world '{s}' and in '{s}' of the WIT world '{s}', " ++
                "but the component can only import one of these versions",
            .{ item.name, item.interfaces[0], a.qualified_name, item.interfaces[1], b.qualified_name },
        );
    };
}

/// Returns the encoded world with only the newest one of compatible versions of an interface that it imports.
fn joinVersions(arena: Allocator, payload: []const u8, diag: *WorldDiagnostic) ![]const u8 {
    const world: ComponentWorld = try .init(arena, payload, .utf8, false);
    const needs_join = world.decoded.has_changed_types or try world.hasSeveralVersions(arena);
    return if (needs_join) joinWorlds(arena, &.{world}, diag) else payload;
}

/// Returns a world with everything that one of `worlds` has. It only imports the newest one of compatible versions
/// of an interface.
fn joinWorlds(arena: Allocator, worlds: []const ComponentWorld, diag: *WorldDiagnostic) ![]const u8 {
    const decoded = try arena.alloc(wit.metadata_decode.DecodedWorld, worlds.len);
    for (decoded, worlds) |*world, source| world.* = source.decoded;
    var joined: WorldUnion = try .init(arena, decoded);
    if (joined.has_several_versions) {
        try checkVersions(arena, decoded, diag);
        try joined.appendReplaced(&diag.replaced_versions);
    }
    return joined.encode() catch |err| switch (err) {
        error.InterfaceCycle => diag.fail(
            "the WIT worlds of the program cannot be joined, because their interface '{s}' would use itself",
            .{joined.cycle},
        ),
        else => |e| e,
    };
}

/// Objects can have metadata for their own world. That of wit-bindgen has the name of the world, but
/// that of WASI SDK does not, and linkers join sections of the same name. Returns the module with one
/// section for all worlds, without imports that the module does not use. This includes the worlds that
/// the options ask for, as in `wasm-component-ld`. Adds the functions of all these worlds to `encodings`
/// if one of them does not use UTF-8.
fn joinComponentTypes(
    arena: Allocator,
    core_wasm: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
    opts: LinkComponentOptions,
    is_p3: bool,
    encodings: *StringEncodings,
    diag: *WorldDiagnostic,
) ![]const u8 {
    const prefix = "component-type:";
    const header_len = 8;
    var world_name: ?[]const u8 = null;
    var payloads: std.ArrayList([]const u8) = .empty;
    var other_sections: std.ArrayList(u8) = .empty;
    try other_sections.appendSlice(arena, core_wasm[0..header_len]);
    var r: std.Io.Reader = .fixed(core_wasm);
    r.toss(header_len);
    while (r.seek < r.end) {
        const start = r.seek;
        const id = try r.takeByte();
        const body = try r.take(try r.takeLeb128(u32));
        if (id == 0) {
            var body_r: std.Io.Reader = .fixed(body);
            const name = try body_r.take(try body_r.takeLeb128(u32));
            if (std.mem.eql(u8, name, prefix[0 .. prefix.len - 1]) or std.mem.startsWith(u8, name, prefix)) {
                if (world_name == null) world_name = std.mem.cutPrefix(u8, name, prefix);
                try splitComponents(arena, &payloads, body_r.buffered());
                continue;
            }
        }
        try other_sections.appendSlice(arena, core_wasm[start..r.seek]);
    }

    var worlds: std.ArrayList(ComponentWorld) = .empty;
    for (payloads.items) |payload| {
        try worlds.append(arena, try .init(arena, payload, try wit.metadata_decode.stringEncoding(payload), true));
    }
    if (worlds.items.len == 0) return core_wasm;
    try appendWorldsOfOptions(arena, &worlds, opts, is_p3, diag);
    try checkConflicts(arena, worlds.items, diag);

    const all_use_utf8 = for (worlds.items) |world| {
        if (world.encoding != .utf8) break false;
    } else true;
    if (!all_use_utf8) for (worlds.items) |world| {
        // UTF-8 is also the default of the option, so for a world that an object has too, the object decides.
        const is_known = !world.is_from_object and world.encoding == .utf8 and for (worlds.items) |known| {
            if (known.is_from_object and std.mem.eql(u8, known.decoded.qualified_name, world.decoded.qualified_name)) break true;
        } else false;
        if (!is_known) try encodings.add(arena, world.decoded, world.encoding);
    };
    const is_single = worlds.items.len == 1 and world_name != null and !try worlds.items[0].hasSeveralVersions(arena);
    if (is_single and !worlds.items[0].decoded.has_changed_types) return core_wasm;

    var world = try joinWorlds(arena, worlds.items, diag);
    // Changed types alone are not a reason to leave out what nothing uses.
    if (!is_single) world = pruneEncodedWorldForCore(arena, world, core_iface);
    const section_name = try std.fmt.allocPrint(arena, prefix ++ "{s}", .{world_name orelse "root"});
    return embedCustomSection(arena, other_sections.items, section_name, world);
}

const component_magic = "\x00asm\x0d\x00\x01\x00";

fn splitComponents(arena: Allocator, components: *std.ArrayList([]const u8), bytes: []const u8) !void {
    var start: usize = 0;
    var r: std.Io.Reader = .fixed(bytes);
    while (r.seek < r.end) {
        // This can't be the start of a section, because its name would be longer than the section.
        if (std.mem.startsWith(u8, r.buffered(), component_magic)) {
            if (r.seek != start) try components.append(arena, bytes[start..r.seek]);
            start = r.seek;
            r.toss(component_magic.len);
            continue;
        }
        _ = try r.takeByte();
        try r.discardAll(try r.takeLeb128(u32));
    }
    try components.append(arena, bytes[start..]);
}

/// The worlds of objects and component types are for bindings, for example from wit-bindgen. Adds what libc and the
/// standard library need to such a world: functions of WASI that the module imports, and `wasi:cli/run`.
fn addMissingWasi(
    arena: Allocator,
    core_wasm: []const u8,
    core_iface: *const adapter.core_imports.CoreInterface,
    world_name: []const u8,
    payload: []const u8,
    is_p3: bool,
    diag: *WorldDiagnostic,
) ![]const u8 {
    const world: ComponentWorld = try .init(arena, payload, .utf8, true);
    var missing: std.ArrayList(adapter.core_imports.ImportEntry) = .empty;
    for (core_iface.imports) |imp| {
        const name = if (parseAsyncChannelFuncRef(imp.module_name)) |ref| name: {
            if (ref.is_export or coreExportsInterface(core_iface, ref.iface)) continue;
            break :name ref.iface;
        } else imp.module_name;
        if (!std.mem.startsWith(u8, name, "wasi:")) continue;
        if (wit.metadata_decode.findImport(world.decoded.externs, name)) |i| {
            if (hasImported(world.decoded.externs[i], imp)) continue;
        }
        try missing.append(arena, imp);
    }
    // The version of WASI whose `wasi:cli/run` the module exports. If the world exports one, also of another version,
    // the program starts with that.
    const run_version: ?WasiVersion = for (world.decoded.externs) |ext| {
        if (ext.is_export and std.mem.startsWith(u8, ext.qualified_name, "wasi:cli/run@")) break null;
    } else for ([_]WasiVersion{ diag.opts.wasi_version, .p2, .p3 }) |version| {
        if (try exportsRun(arena, core_iface, version)) break version;
    } else null;
    if (missing.items.len == 0 and run_version == null) return core_wasm;

    const missing_iface: adapter.core_imports.CoreInterface = .{ .imports = missing.items, .exports = &.{} };
    var wasi_world = try selectWorld(
        arena,
        .{ .exec_model = if (run_version == null) .reactor else .command },
        if (run_version) |version| version == .p3 else is_p3,
    );
    if (missing.items.len != 0) {
        // For versions of WASI that are not bundled.
        var sources: std.ArrayList([]const u8) = .empty;
        if (diag.opts.wit_source) |source| try sources.append(arena, source);
        try sources.appendSlice(arena, diag.opts.component_types);
        for (diag.opts.wit_deps) |source| try sources.append(arena, source.text);
        wasi_world.other_sources = sources.items;
    }
    const wasi_payload = try encodeWorldForCore(arena, wasi_world, &missing_iface, diag);
    const extra: ComponentWorld = try .init(arena, pruneEncodedWorldForCore(arena, wasi_payload, &missing_iface), .utf8, false);
    const section_name = try std.fmt.allocPrint(arena, "component-type:{s}", .{world_name});
    return embedCustomSection(
        arena,
        try adapter.adapter.stripComponentTypeSections(arena, core_wasm),
        section_name,
        try joinWorlds(arena, &.{ world, extra }, diag),
    );
}

/// Whether an interface has the function or the resource that an import is for.
fn hasImported(ext: wit.metadata_decode.WorldExtern, imp: adapter.core_imports.ImportEntry) bool {
    const field = if (parseAsyncChannelFuncRef(imp.module_name)) |ref| ref.func_name else imp.field_name;
    const name = std.mem.cutPrefix(u8, field, "[async-lower]") orelse field;
    if (resource_intrinsics.classify(name)) |intrinsic| return hasType(ext, intrinsic.resource);
    return for (ext.funcs) |func| {
        if (std.mem.eql(u8, func.name, name)) break true;
    } else false;
}

/// The world of a component with an adapter: that of the adapter, and that of the program if it has one.
/// Leaves out what `modules`, which has the imports of both modules, does not use.
fn addAdapterWorld(
    arena: Allocator,
    adapter_world: []const u8,
    program_world: ?[]const u8,
    modules: *const adapter.core_imports.CoreInterface,
    /// Without what the program does not need.
    adapter_iface: *const adapter.core_imports.CoreInterface,
    diag: *WorldDiagnostic,
) ![]const u8 {
    const base: ComponentWorld = try .init(arena, adapter_world, .utf8, false);
    const program: ?ComponentWorld = if (program_world) |payload| try .init(arena, payload, .utf8, false) else null;
    const world = try adapter.decode.parse(arena, if (program) |p|
        try joinWorlds(arena, &.{ base, p }, diag)
    else
        try joinVersions(arena, adapter_world, diag));

    const run = "wasi:cli/run@";
    const adapter_run = for (base.decoded.externs) |ext| {
        if (ext.is_export and std.mem.startsWith(u8, ext.qualified_name, run)) break ext.qualified_name;
    } else null;
    var exports: std.ArrayList([]const u8) = .empty;
    for (world.exports) |item| {
        if (adapter_run) |name| if (std.mem.startsWith(u8, item.name, run)) {
            // A command starts with that of the adapter, also if its own world has another version. If the program
            // starts itself, the adapter does not have it any more.
            const is_used = if (coreExportsInterface(adapter_iface, name))
                std.mem.eql(u8, item.name, name)
            else for (if (program) |p| p.decoded.externs else &.{}) |ext| {
                if (ext.is_export and std.mem.eql(u8, ext.qualified_name, item.name)) break true;
            } else false;
            if (!is_used) continue;
        };
        try exports.append(arena, item.name);
    }
    return pruneWorld(arena, world, exports.items, modules);
}

/// Returns the encoded world with only these exports, and without the types, functions, and interfaces that neither
/// they nor `modules` use.
fn pruneWorld(
    arena: Allocator,
    original: adapter.decode.AdapterWorld,
    exports: []const []const u8,
    modules: *const adapter.core_imports.CoreInterface,
) ![]const u8 {
    const live = try collectLiveMethodsForCore(arena, original.imports, modules);
    // If this leaves out an interface, the types that only that one uses are left out the next time.
    var world = original;
    while (true) {
        const used = try adapter.world_gc.gcWorld(arena, world, live.namespaces, live.methods_by_namespace, exports);
        if (used.world.body_type_count == world.body_type_count) return used.payload_bytes;
        world = used.world;
    }
}

/// High-level post-link entry point for Zig's Wasm linker (`wasm32-wasip2`).
/// Takes a linked core WebAssembly module (`\x00asm\x01\x00\x00\x00`) and wraps
/// it into a WebAssembly Component (`\x00asm\x0d\x00\x01\x00`), with automatic WIT
/// world embedding and unused-import pruning (`world_gc`). The component also has
/// the preview1->preview2 adapter when the module imports `wasi_snapshot_preview1`,
/// a custom adapter is supplied, or a command module only exports preview1 `_start`.
/// Caller owns the returned slice (allocated with `gpa`).
pub fn linkComponent(
    gpa: Allocator,
    linked_core: []const u8,
    opts: LinkComponentOptions,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();

    const normalized_core = try build_component.normalizeAsyncImportNames(ar, linked_core);
    var core_owned = try adapter.core_imports.extract(gpa, normalized_core);
    defer core_owned.deinit();
    const core_iface = &core_owned.interface;

    var imports_preview1 = false;
    var imports_other = false;
    var imports_p3 = false;
    for (core_iface.imports) |imp| {
        if (std.mem.eql(u8, imp.module_name, "wasi_snapshot_preview1")) {
            imports_preview1 = true;
        } else if (!std.mem.eql(u8, imp.module_name, "env") and
            !std.mem.eql(u8, imp.module_name, "__main_module__") and
            !std.mem.eql(u8, imp.module_name, "$root"))
        {
            imports_other = true;
            if (std.mem.indexOf(u8, imp.module_name, "@0.3.") != null) {
                imports_p3 = true;
            }
        }
    }

    var exports_wasi_run = false;
    var exports_wasi_run_p3 = false;
    var exports_start = false;
    for (core_iface.exports) |exp| {
        if (exp.kind != .func) continue;
        const name = withoutLiftPrefix(exp.name);
        if (std.mem.startsWith(u8, name, "wasi:cli/run@")) {
            exports_wasi_run = true;
            if (std.mem.startsWith(u8, name, "wasi:cli/run@0.3.")) {
                exports_wasi_run_p3 = true;
            }
        } else if (std.mem.eql(u8, exp.name, "_start")) {
            exports_start = true;
        }
    }

    const is_p3 = (opts.wasi_version == .p3) or exports_wasi_run_p3 or imports_p3;

    var diag: WorldDiagnostic = .{ .gpa = gpa, .opts = opts };
    var string_encodings: StringEncodings = .{};
    const core_wasm = try joinComponentTypes(ar, normalized_core, core_iface, opts, is_p3, &string_encodings, &diag);
    const existing_meta = try wit.metadata_decode.extractFromCoreWasm(core_wasm);
    const has_embedded_world = (existing_meta != null);

    const use_adapter = (opts.custom_adapter_bytes != null) or
        imports_preview1 or
        (!is_p3 and
            opts.exec_model == .command and
            opts.wit_source == null and
            opts.wit_world == null and
            !has_embedded_world and
            !exports_wasi_run and
            exports_start);

    var working_core: []const u8 = core_wasm;
    // Without `wasi:cli/run` of the adapter, which calls `_start`. On Preview 3, libc does not have `_start`.
    const starts_itself = exports_wasi_run_p3 or (exports_wasi_run and !exports_start);
    const has_world_options = opts.wit_source != null or opts.wit_world != null or opts.component_types.len != 0;
    const needs_embedded_world = !has_embedded_world and
        (!use_adapter or has_world_options or imports_other or starts_itself);

    if (needs_embedded_world) {
        const world = try selectWorld(ar, opts, is_p3);
        const has_component_types = opts.component_types.len != 0;
        const raw_payload = if (has_component_types)
            try encodeWorldOfOptions(ar, opts, is_p3, &diag)
        else
            try joinVersions(ar, try encodeWorldForCore(ar, world, core_iface, &diag), &diag);
        const final_payload = pruneEncodedWorldForCore(ar, raw_payload, core_iface);
        const world_name = shortWorldName(world.name);
        const section_name = try std.fmt.allocPrint(ar, "component-type:{s}", .{world_name});
        working_core = try embedCustomSection(ar, core_wasm, section_name, final_payload);
        if (has_component_types) {
            working_core = try addMissingWasi(ar, working_core, core_iface, world_name, final_payload, is_p3, &diag);
        } else if (opts.exec_model == .command and opts.has_entry and try exportsRun(ar, core_iface, opts.wasi_version)) {
            // `encodeWorldForCore` added the imports already. If the WIT files have only a part of an interface, that is a mistake.
            const only_exports: adapter.core_imports.CoreInterface = .{ .imports = &.{}, .exports = core_iface.exports };
            working_core = try addMissingWasi(ar, working_core, &only_exports, world_name, final_payload, is_p3, &diag);
        }
        if (opts.string_encoding != .utf8) try addSelectedEncodings(ar, &string_encodings, opts, is_p3, gpa);
    } else if (existing_meta) |meta| {
        working_core = try addMissingWasi(ar, core_wasm, core_iface, meta.world_name, meta.payload, is_p3, &diag);
    }
    const program_world = if (try wit.metadata_decode.extractFromCoreWasm(working_core)) |meta| meta.payload else null;
    if (program_world) |encoded_world| try checkWorld(ar, encoded_world, core_iface, &diag);
    try checkStringEncodings(ar, working_core, core_iface, &string_encodings, &diag);

    var build_options: build_component.BuildComponentOptions = .{
        .diagnostic = opts.component_error,
        .string_encodings = string_encodings,
        .replaced_versions = diag.replaced_versions.items,
    };
    if (!use_adapter) {
        if (try findMissingExport(ar, program_world.?, core_iface)) |name| return missingExport(gpa, opts, name);
        if (opts.prune) {
            const world = try adapter.decode.parse(ar, program_world.?);
            const exports = try ar.alloc([]const u8, world.exports.len);
            for (exports, world.exports) |*name, item| name.* = item.name;
            build_options.world = try pruneWorld(ar, world, exports, core_iface);
        }
        return build_component.buildComponentWithOptions(gpa, working_core, build_options);
    }

    const adapter_model = if (starts_itself) .reactor else opts.exec_model;
    const adapter_bytes = opts.custom_adapter_bytes orelse switch (adapter_model) {
        .command => wasi_preview1_command_wasm,
        .reactor => wasi_preview1_reactor_wasm,
    };
    var preview1 = adapter.adapter.Adapter.init(ar, "wasi_snapshot_preview1", adapter_bytes, core_iface.*, !starts_itself) catch |err| switch (err) {
        error.MissingRequiredExport => {
            const adapter_core = try adapter.core_imports.extract(ar, adapter_bytes);
            for (core_iface.imports) |import| {
                if (import.kind != .func or !std.mem.eql(u8, import.module_name, "wasi_snapshot_preview1")) continue;
                if (exportsFunc(&adapter_core.interface, import.field_name)) continue;
                if (opts.component_error) |out| out.* = try std.fmt.allocPrint(
                    gpa,
                    "the program needs '{s}' of WASI Preview 1, but the adapter for WASI 0.2 does not have it",
                    .{import.field_name},
                );
                return error.UnsupportedImport;
            }
            return err;
        },
        else => return err,
    };
    const ImportEntry = adapter.core_imports.ImportEntry;
    const ExportEntry = adapter.core_imports.ExportEntry;
    const modules: adapter.core_imports.CoreInterface = .{
        .imports = try std.mem.concat(ar, ImportEntry, &.{ core_iface.imports, preview1.core.interface.imports }),
        .exports = try std.mem.concat(ar, ExportEntry, &.{ core_iface.exports, preview1.core.interface.exports }),
    };
    // The world in our adapters has all functions, but lacks types such as `duration`.
    const adapter_world = if (opts.custom_adapter_bytes != null)
        preview1.world
    else
        try encodeSelectedWorld(ar, try selectWorld(ar, .{ .exec_model = adapter_model }, false), &.{}, &diag);
    const world = try addAdapterWorld(ar, adapter_world, program_world, &modules, &preview1.core.interface, &diag);
    if (try findMissingExport(ar, world, &modules)) |name| return missingExport(gpa, opts, name);
    build_options.world = world;
    build_options.replaced_versions = diag.replaced_versions.items;
    build_options.adapter = &preview1;
    return build_component.buildComponentWithOptions(gpa, working_core, build_options);
}

fn missingExport(gpa: Allocator, opts: LinkComponentOptions, name: []const u8) error{ OutOfMemory, MissingWorldExport } {
    if (opts.missing_export) |out| out.* = try gpa.dupe(u8, name);
    return error.MissingWorldExport;
}

test {
    _ = Feature;
    _ = Opcode;
    _ = leb128;
    _ = core_types;
    _ = Module;
    _ = binary.instr;
    _ = binary.reader;
    _ = binary.shorten;
    _ = binary.writer;
    _ = types;
    _ = writer;
    _ = loader;
    _ = compose;
    _ = extern_name;
    _ = rewrite_extern_names;
    _ = resource_intrinsics;
    _ = type_walk;
    _ = interface_types;
    _ = build_component;
    _ = @import("task_hooks.zig");
    _ = StringEncodings;
    _ = WorldComparison;
    _ = WorldUnion;
    _ = Optimizer;
    _ = wit.ast;
    _ = wit.lexer;
    _ = wit.parser;
    _ = wit.embed;
    _ = wit.metadata_decode;
    _ = wit.metadata_encode;
    _ = wit.resolver;
    _ = wit.wasi_canon;
    _ = adapter.abi;
    _ = adapter.adapter;
    _ = adapter.core_imports;
    _ = adapter.decode;
    _ = adapter.fixup;
    _ = adapter.gc;
    _ = adapter.shim;
    _ = adapter.stack_init;
    _ = adapter.world_gc;
}

test "encodeWorldFromSource: bundled wasi:cli/command and wasi:http/proxy worlds (cataggar/wabt#234)" {
    const testing = std.testing;

    // 1. Encode bundled `wasi:cli/command` (both short and qualified world names).
    const cli_payload = try encodeWorldFromSource(
        testing.allocator,
        bundled_wit.cli_command,
        "command",
    );
    defer testing.allocator.free(cli_payload);
    try testing.expect(cli_payload.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", cli_payload[0..8]);

    var cli_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer cli_arena.deinit();
    const cli_meta = try wit.metadata_decode.decode(cli_arena.allocator(), cli_payload);
    try testing.expect(cli_meta.externs.len >= 2);

    const cli_qual_payload = try encodeWorldFromSource(
        testing.allocator,
        bundled_wit.cli_command,
        "wasi:cli/command",
    );
    defer testing.allocator.free(cli_qual_payload);
    try testing.expectEqualSlices(u8, cli_payload, cli_qual_payload);

    // 2. Encode bundled `wasi:http/proxy` and a custom world importing
    // `wasi:http/outgoing-handler` (cataggar/wabt#234 regression check).
    const http_payload = try encodeWorldFromSource(
        testing.allocator,
        bundled_wit.http_proxy,
        "proxy",
    );
    defer testing.allocator.free(http_payload);
    try testing.expect(http_payload.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", http_payload[0..8]);

    var http_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer http_arena.deinit();
    const http_meta = try wit.metadata_decode.decode(http_arena.allocator(), http_payload);
    try testing.expect(http_meta.externs.len >= 2);

    const http_client_wit =
        \\package test:http-client@0.1.0;
        \\
        \\world client {
        \\  import wasi:http/types@0.2.6;
        \\  import wasi:http/outgoing-handler@0.2.6;
        \\}
    ;
    const client_payload = try encodeWorldFromSource(
        testing.allocator,
        http_client_wit,
        "client",
    );
    defer testing.allocator.free(client_payload);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", client_payload[0..8]);
}

test "linkComponent: the worlds of objects and of the options are joined (#629)" {
    const gpa = std.testing.allocator;
    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // Exports these functions as (i32, i32) -> i32.
    const exports = [_][]const u8{ "docs:math/add@0.1.0#add", "docs:math/sub@0.1.0#sub", "both" };
    var export_section: std.Io.Writer.Allocating = .init(arena);
    try export_section.writer.writeByte(exports.len);
    for (exports) |name| try export_section.writer.print("{c}{s}\x00\x00", .{ @as(u8, @intCast(name.len)), name });
    const core = try std.fmt.allocPrint(arena, "{s}\x07{c}{s}{s}", .{
        "\x00asm\x01\x00\x00\x00\x01\x07\x01\x60\x02\x7f\x7f\x01\x7f\x03\x02\x01\x00",
        @as(u8, @intCast(export_section.written().len)),
        export_section.written(),
        "\x0a\x09\x01\x07\x00\x20\x00\x20\x01\x6a\x0b",
    });
    const wit_source =
        \\package docs:math@0.1.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
        \\interface sub { sub: func(x: u32, y: u32) -> u32; }
        \\interface unused { print: func(x: u32); }
        \\world first { import unused; export add; export both: func(x: u32, y: u32) -> u32; }
        \\world second { export sub; export both: func(x: u32, y: u32) -> u32; }
    ;
    // A package with one world, as `--component-type` needs it.
    const first_source =
        \\package docs:math@0.1.0;
        \\interface add { add: func(x: u32, y: u32) -> u32; }
        \\world first { export add; export both: func(x: u32, y: u32) -> u32; }
    ;
    const first = try encodeWorldFromSource(arena, wit_source, "first");
    const second = try encodeWorldFromSource(arena, wit_source, "second");

    const joined = try embedCustomSection(arena, core, "component-type", try std.mem.concat(arena, u8, &.{ first, second }));
    const named = try embedCustomSection(
        arena,
        try embedCustomSection(arena, core, "component-type:first", first),
        "component-type:second",
        second,
    );
    const only_second = try embedCustomSection(arena, core, "component-type", second);
    const named_second = try embedCustomSection(arena, core, "component-type:second", second);
    for ([_]struct { []const u8, LinkComponentOptions }{
        .{ joined, .{ .exec_model = .reactor } },
        .{ named, .{ .exec_model = .reactor } },
        .{ only_second, .{ .exec_model = .reactor, .wit_source = wit_source, .wit_world = "first" } },
        .{ named_second, .{ .exec_model = .reactor, .wit_source = wit_source, .wit_world = "first" } },
        .{ named_second, .{ .exec_model = .reactor, .wit_source = first_source } },
        .{ named_second, .{ .exec_model = .reactor, .component_types = &.{first_source} } },
        // The options can also have the world of an object.
        .{ named, .{ .exec_model = .reactor, .wit_source = wit_source, .wit_world = "docs:math/second" } },
        .{ named, .{ .exec_model = .reactor, .component_types = &.{first_source} } },
    }) |case| {
        const linked, const opts = case;
        const bytes = try linkComponent(gpa, linked, opts);
        defer gpa.free(bytes);
        const component = try loader.load(bytes, arena);
        try std.testing.expectEqual(0, component.imports.len);
        for ([_][]const u8{ "docs:math/add@0.1.0", "docs:math/sub@0.1.0", "both" }) |name| {
            for (component.exports) |exp| {
                if (std.mem.eql(u8, exp.name, name)) break;
            } else return error.MissingExport;
        }
        try std.testing.expectEqual(3, component.exports.len);
    }
}

test "linkComponent: worlds that define the same interface or function (#629)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct {
        /// The world `one` of an object, and the world `two` of the options.
        one: []const u8,
        two: []const u8,
        /// The module exports these functions as () -> i32.
        exports: []const []const u8 = &.{"t:t/i#f"},
        /// Whether `two` is from `--component-type`, or else from `-fwit-path` without `-fwit-world`.
        is_component_type: bool = false,
        /// Null if the component has all functions.
        message: ?[]const u8 = null,
    };
    const differs = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define 'f' of 't:t/i' differently";
    const i_differs = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define 't' of 't:t/i' differently";
    const f_differs = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define 'f' differently";
    for ([_]Case{
        .{
            .one = "interface i { f: func() -> u32; } world one { export i; }",
            .two = "interface i { f: func() -> u32; } world two { export i; }",
        },
        // The name of a type does not count.
        .{
            .one = "interface i { type t = u32; f: func() -> t; } world one { export i; }",
            .two = "interface i { f: func() -> u32; } world two { export i; }",
        },
        .{
            .one = "interface i { f: func(); } world one { export i; }",
            .two = "interface i { f: func() -> u32; } world two { export i; }",
            .message = differs,
        },
        .{
            .one = "interface i { f: func() -> u32; } world one { export i; }",
            .two = "interface i { f: func() -> char; } world two { export i; }",
            .is_component_type = true,
            .message = differs,
        },
        .{
            .one = "interface i { f: func(x: u32) -> u32; } world one { import i; }",
            .two = "interface i { f: func(y: u32) -> u32; } world two { import i; }",
            .exports = &.{},
            .message = differs,
        },
        .{
            .one = "interface i { f: func() -> u32; } world one { export i; }",
            .two = "interface i { f: async func() -> u32; } world two { export i; }",
            .message = differs,
        },
        .{
            .one = "interface i { record t { x: option<list<u8>> } f: func() -> t; } world one { export i; }",
            .two = "interface i { record t { x: option<list<s8>> } f: func() -> t; } world two { export i; }",
            .message = differs,
        },
        .{
            .one = "interface i { enum t { a, b } } world one { import i; }",
            .two = "interface i { enum t { b, a } } world two { import i; }",
            .exports = &.{},
            .message = i_differs,
        },
        // Through `use` from another interface.
        .{
            .one = "interface j { flags t { a } } interface i { use j.{t}; f: func() -> t; } world one { export i; }",
            .two = "interface j { flags t { b } } interface i { use j.{t}; f: func() -> t; } world two { export i; }",
            .message = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define 't' of 't:t/j' differently",
        },
        .{
            .one = "interface i { resource t { m: func() -> option<t>; } } world one { import i; }",
            .two = "interface i { resource t { m: func() -> option<t>; } } world two { import i; }",
            .exports = &.{},
        },
        .{
            .one = "interface i { resource t; f: func(x: t); } world one { import i; }",
            .two = "interface i { resource t; f: func(x: borrow<t>); } world two { import i; }",
            .exports = &.{},
            .message = differs,
        },
        .{
            .one = "world one { export f: func() -> u32; }",
            .two = "world two { export f: func() -> u32; }",
            .exports = &.{"f"},
        },
        .{
            .one = "world one { export f: func(); }",
            .two = "world two { export f: func() -> u32; }",
            .exports = &.{"f"},
            .message = f_differs,
        },
        .{
            .one = "world one { export f: func(); }",
            .two = "world two { export f: interface { g: func(); } }",
            .exports = &.{"f"},
            .message = f_differs,
        },
        // Each of the worlds can have a part of the interface.
        .{
            .one = "interface i { f: func() -> u32; } world one { export i; }",
            .two = "interface i { f: func() -> u32; g: func() -> u32; } world two { export i; }",
            .exports = &.{ "t:t/i#f", "t:t/i#g" },
        },
        .{
            .one = "interface i { f: func() -> u32; g: func() -> u32; } world one { export i; }",
            .two = "interface i { f: func() -> u32; } world two { export i; }",
            .exports = &.{ "t:t/i#f", "t:t/i#g" },
        },
        .{
            .one = "interface i { f: func() -> u32; g: func() -> u32; } world one { export i; }",
            .two = "interface i { f: func() -> u32; h: func() -> u32; } world two { export i; }",
            .exports = &.{ "t:t/i#f", "t:t/i#g", "t:t/i#h" },
        },
        // Functions and types share their names.
        .{
            .one = "interface i { resource t; f: func() -> u32; } world one { export i; }",
            .two = "interface i { t: func(); } world two { export i; }",
            .message = i_differs,
        },
        .{
            .one = "interface i { t: func(); } world one { import i; }",
            .two = "interface i { type t = u32; } world two { import i; }",
            .exports = &.{},
            .message = i_differs,
        },
        .{
            .one = "interface i { t: func(); } world one { import i; }",
            .two = "interface i { T: func(); } world two { import i; }",
            .exports = &.{},
            .message = i_differs,
        },
        .{
            .one = "interface i { resource r { t: func(); } } world one { import i; }",
            .two = "interface i { resource r { t: static func(); } } world two { import i; }",
            .exports = &.{},
            .message = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define '[method]r.t' of 't:t/i' differently",
        },
        .{
            .one = "world one { import f: get() -> u32; }",
            .two = "world two { import f: get() -> u32; import f: set(x: u32); }",
            .exports = &.{},
        },
        .{
            .one = "world one { import f: get() -> u32; }",
            .two = "world two { import f: func() -> u32; }",
            .exports = &.{},
            .message = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define '[get]f' differently",
        },
        .{
            .one = "world one { import f: get() -> u32; }",
            .two = "world two { import f: interface { g: func(); } }",
            .exports = &.{},
            .message = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define '[get]f' differently",
        },
        .{
            .one = "interface i { t: get() -> u32; } world one { import i; }",
            .two = "interface i { type t = u32; } world two { import i; }",
            .exports = &.{},
            .message = "the WIT worlds 't:t/one' of an object file and 't:t/two' of the options define '[get]t' of 't:t/i' differently",
        },
        .{
            .one = "world one { resource f; }",
            .two = "world two { import f: func(); }",
            .exports = &.{},
            .message = f_differs,
        },
        // A WIT file can only use types of an interface that the file itself defines there, or bundled ones.
        .{
            .one = "interface j { resource r; } world one { import j; }",
            .two = "interface j { } interface i { use j.{r}; f: func() -> r; } world two { export i; }",
            .message = "the interface 't:t/i' uses the type 'r' of 't:t/j', but that interface does not have it",
        },
        // The program doesn't need the interface that uses a missing type.
        .{
            .one = "world one { import wasi:http/client@0.3.0; export f: func() -> u32; }",
            .two = "world two { import wasi:http/client@0.3.0; } package wasi:http@0.3.0 { interface types { type status-code = u16; } }",
            .exports = &.{"f"},
        },
        // An import does not add functions to an export.
        .{
            .one = "interface i { f: func() -> u32; g: func() -> u32; } world one { import i; }",
            .two = "interface i { f: func() -> u32; } world two { export i; }",
        },
        // The options select a world as if there were no object, here the first one or `reactor`.
        .{
            .one = "world one { }",
            .two = "world one { } world reactor { export f: func() -> u32; }",
            .exports = &.{"f"},
        },
        .{
            .one = "world one { }",
            .two = "world one { } world reactor { export missing: func() -> u32; }",
            .exports = &.{},
            .message = "missing export: missing",
        },
        .{
            .one = "world one { export f: func() -> u32; }",
            .two = "world two { export missing: func() -> u32; } world one { export f: func() -> u32; }",
            .exports = &.{"f"},
            .message = "missing export: missing",
        },
        // The world of the object, but with another content.
        .{
            .one = "world one { export f: func() -> u32; }",
            .two = "world one { export missing: func() -> u32; }",
            .exports = &.{"f"},
            .message = "missing export: missing",
        },
    }) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case.one, case.two });
        const funcs = try arena.alloc(build_component.ExportTestFunc, case.exports.len);
        for (funcs, case.exports) |*func, name| func.* = .{ .name = name, .params = &.{}, .results = &.{.i32} };
        const core = try build_component.buildExportTestCoreWithOptions(
            arena,
            try std.fmt.allocPrint(arena, "package t:t; {s}", .{case.one}),
            "one",
            &.{},
            funcs,
            .{ .export_memory = true },
        );
        const two = try std.fmt.allocPrint(arena, "package t:t; {s}", .{case.two});
        var message: []const u8 = undefined;
        var missing_export: []const u8 = undefined;
        const bytes = linkComponent(arena, core, .{
            .exec_model = .reactor,
            .wasi_version = .p3,
            .wit_source = if (case.is_component_type) null else two,
            .component_types = if (case.is_component_type) &.{two} else &.{},
            .component_error = &message,
            .missing_export = &missing_export,
        }) catch |err| {
            switch (err) {
                error.IncompleteWit => {},
                error.MissingWorldExport => message = try std.fmt.allocPrint(arena, "missing export: {s}", .{missing_export}),
                else => return err,
            }
            try std.testing.expectEqualStrings(case.message orelse "", message);
            continue;
        };
        try std.testing.expectEqual(null, case.message);
        const component = try loader.load(bytes, arena);
        var lift_count: usize = 0;
        for (component.canons) |canon| {
            if (canon == .lift) lift_count += 1;
        }
        try std.testing.expectEqual(case.exports.len, lift_count);
    }
}

test "linkComponent: no WIT file hides that another one uses a type that does not exist (#629)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const right = "package t:t; interface j { resource r; } world right { import j; }";
    const wrong = "package t:t; interface j { } interface i { use j.{r}; f: func() -> r; } world wrong { export i; }";
    const wrong_world = "package t:t; interface j { } world wrong { use j.{r}; export f: func() -> r; }";
    // This one needs the bundled packages.
    const wasi = "package t:u; world u { import wasi:random/random@0.3.0; }";
    const wrong_dep: wit.resolver.WitSource = .{ .path = "", .text = wrong };
    for ([_]LinkComponentOptions{
        .{ .component_types = &.{wrong} },
        .{ .component_types = &.{ right, wrong } },
        .{ .component_types = &.{ wrong, right } },
        .{ .component_types = &.{ wrong, wasi } },
        .{ .component_types = &.{ right, wrong_world } },
        .{ .component_types = &.{ wrong_world, right } },
        .{ .wit_source = right, .component_types = &.{wrong} },
        .{ .wit_source = wrong, .component_types = &.{right} },
        .{ .wit_source = wrong, .component_types = &.{wasi} },
        .{ .wit_world = "wasi:cli/imports@0.3.0", .component_types = &.{ wrong, right } },
        .{ .wit_source = "package a:a; world a { export t:t/i; }", .wit_deps = &.{wrong_dep} },
        .{ .component_types = &.{ "package a:a; world a { export t:t/i; }", wasi }, .wit_deps = &.{wrong_dep} },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const core = try adapter.adapter.stripComponentTypeSections(arena, try build_component.buildExportTestCoreWithOptions(
            arena,
            "package t:t; world w { }",
            "w",
            &.{},
            &.{
                .{ .name = "t:t/i#f", .params = &.{}, .results = &.{.i32} },
                .{ .name = "f", .params = &.{}, .results = &.{.i32} },
            },
            .{ .export_memory = true },
        ));
        var message: []const u8 = "";
        var opts = case;
        opts.exec_model = .reactor;
        opts.wasi_version = .p3;
        opts.component_error = &message;
        try std.testing.expectError(error.IncompleteWit, linkComponent(arena, core, opts));
        try std.testing.expect(std.mem.endsWith(u8, message, " uses the type 'r' of 't:t/j', but that interface does not have it"));
    }
}

test "linkComponent: worlds with parts of the same interfaces (#629)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sources = [_][]const u8{
        \\package a:a;
        \\world a { import wasi:http/types@0.3.0; import wasi:clocks/monotonic-clock@0.3.0; }
        \\package wasi:http@0.3.0 { interface types { resource fields { constructor(); } type status-code = u16; } }
        \\package wasi:clocks@0.3.0 { interface monotonic-clock { now: func() -> u64; } }
        ,
        \\package b:b;
        \\world b { import wasi:http/types@0.3.0; }
        \\package wasi:http@0.3.0 { interface types { resource fields { clone: func() -> fields; } type field-name = string; } }
        ,
        // The interfaces are the bundled ones.
        "package c:c; world c { import wasi:http/types@0.3.0; import wasi:http/client@0.3.0; }",
    };
    const imports = [_]build_component.ExportTestImport{
        .{ .module = "wasi:http/types@0.3.0", .field = "[constructor]fields", .params = &.{}, .results = &.{.i32} },
        .{ .module = "wasi:http/types@0.3.0", .field = "[method]fields.clone", .params = &.{.i32}, .results = &.{.i32} },
        .{ .module = "wasi:http/client@0.3.0", .field = "send", .params = &.{ .i32, .i32 }, .results = &.{} },
        // Only the bundled interface has this function.
        .{ .module = "wasi:clocks/monotonic-clock@0.3.0", .field = "get-resolution", .params = &.{}, .results = &.{.i64} },
    };
    const core = try adapter.adapter.stripComponentTypeSections(arena, try build_component.buildExportTestCoreWithOptions(
        arena,
        "package t:t; world w { }",
        "w",
        &imports,
        &.{.{ .name = "cabi_realloc", .params = &@as([4]core_types.ValType, @splat(.i32)), .results = &.{.i32} }},
        .{ .export_memory = true },
    ));
    for (0..sources.len) |rotation| for (0..sources.len + 1) |object_count| {
        errdefer std.debug.print("rotated by {d}, {d} worlds of objects\n", .{ rotation, object_count });
        var rotated = sources;
        std.mem.rotate([]const u8, &rotated, rotation);
        var linked: []const u8 = core;
        for (rotated[0..object_count]) |source| {
            const name = source["package ".len..][0..1];
            const payload = try encodeWorldFromSource(arena, source, name);
            linked = try embedCustomSection(arena, linked, try std.fmt.allocPrint(arena, "component-type:{s}", .{name}), payload);
        }
        const component = try loader.load(try linkComponent(arena, linked, .{
            .exec_model = .reactor,
            .wasi_version = .p3,
            .component_types = rotated[object_count..],
        }), arena);
        var lower_count: usize = 0;
        for (component.canons) |canon| {
            if (canon == .lower) lower_count += 1;
        }
        try std.testing.expectEqual(imports.len, lower_count);
    };
}

test "linkComponent: joins compatible versions of an interface (#692)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct {
        /// Each one has a package and its world `w`. The worlds are from objects or from the options.
        worlds: []const []const u8,
        /// Objects can't have such worlds.
        only_options: bool = false,
        /// The program imports these functions, with parameters and results in the order of `signatures`.
        imports: []const [2][]const u8,
        signatures: []const [2][]const core_types.ValType = &.{},
        exports: []const []const u8 = &.{},
        /// What the component imports and exports, and what the program gets for each module that it imports from.
        expected: []const u8 = "",
        message: ?[]const u8 = null,
    };
    const old = "package t:old; world w { import a:b/i@1.0.0; } " ++
        "package a:b@1.0.0 { interface i { resource r { m: func(); } make: func() -> r; } }";
    const new = "package t:new; world w { import a:b/i@1.2.0; } " ++
        "package a:b@1.2.0 { interface i { resource r { m: func(); } make: func() -> r; } }";
    const old_names = "package t:old; world w { import a:b/i@1.0.0; } " ++
        "package a:b@1.0.0 { interface i { resource r { name: func() -> string; } } }";
    const both = "package t:both; world w { import a:b/i@1.0.0; import a:b/i@1.2.0; } " ++
        "package a:b@1.0.0 { interface i { f: func() -> u32; } } " ++
        "package a:b@1.2.0 { interface i { f: func() -> u32; g: func() -> u32; } }";
    for ([_]Case{
        .{
            .worlds = &.{ old, new },
            .imports = &.{ .{ "a:b/i@1.0.0", "make" }, .{ "a:b/i@1.0.0", "[resource-drop]r" }, .{ "a:b/i@1.2.0", "[method]r.m" } },
            .signatures = &.{ .{ &.{}, &.{.i32} }, .{ &.{.i32}, &.{} }, .{ &.{.i32}, &.{} } },
            .expected =
            \\import a:b/i@1.2.0
            \\a:b/i@1.2.0: [method]r.m
            \\a:b/i@1.0.0: make [resource-drop]r
            \\
            ,
        },
        // Each of the versions has something that the other one lacks, and a string needs memory.
        .{
            .worlds = &.{ old_names, new },
            .imports = &.{ .{ "a:b/i@1.2.0", "make" }, .{ "a:b/i@1.0.0", "[method]r.name" } },
            .signatures = &.{ .{ &.{}, &.{.i32} }, .{ &.{ .i32, .i32 }, &.{} } },
            .expected =
            \\import a:b/i@1.2.0
            \\a:b/i@1.2.0: make
            \\a:b/i@1.0.0: [method]r.name
            \\
            ,
        },
        // One world has both versions, and both parts of the program import the same function.
        .{
            .worlds = &.{both},
            .imports = &.{ .{ "a:b/i@1.0.0", "f" }, .{ "a:b/i@1.2.0", "f" }, .{ "a:b/i@1.2.0", "g" } },
            .expected =
            \\import a:b/i@1.2.0
            \\a:b/i@1.2.0: f g
            \\a:b/i@1.0.0: f
            \\
            ,
        },
        // No world has this version.
        .{
            .worlds = &.{"package a:b@1.2.0; interface i { f: func() -> u32; } world w { import i; }"},
            .imports = &.{.{ "a:b/i@1.3.0", "f" }},
            .expected =
            \\import a:b/i@1.2.0
            \\a:b/i@1.3.0: f
            \\
            ,
        },
        // These are not compatible.
        .{
            .worlds = &.{
                "package a:b@0.2.0; interface i { f: func() -> u32; } world w { import i; }",
                "package a:b@0.3.0; interface i { f: func() -> u32; } world w { import i; }",
                "package a:b@1.0.0; interface i { f: func() -> u32; } world w { import i; }",
                "package a:b@1.0.0-rc; interface i { f: func() -> u32; } world w { import i; }",
            },
            .imports = &.{ .{ "a:b/i@0.2.0", "f" }, .{ "a:b/i@0.3.0", "f" }, .{ "a:b/i@1.0.0", "f" }, .{ "a:b/i@1.0.0-rc", "f" } },
            .expected =
            \\import a:b/i@0.2.0
            \\import a:b/i@0.3.0
            \\import a:b/i@1.0.0
            \\import a:b/i@1.0.0-rc
            \\a:b/i@0.2.0: f
            \\a:b/i@0.3.0: f
            \\a:b/i@1.0.0: f
            \\a:b/i@1.0.0-rc: f
            \\
            ,
        },
        // The component keeps all versions that it exports. An import is never joined with an export.
        .{
            .worlds = &.{
                "package c:d@1.0.0; interface i { use a:b/t@1.0.0.{t}; f: func() -> t; } world w { export i; } " ++
                    "package a:b@1.0.0 { interface t { enum t { x } } }",
                "package c:d@1.1.0; interface i { use a:b/t@1.1.0.{t}; f: func() -> t; } world w { export i; } " ++
                    "package a:b@1.1.0 { interface t { enum t { x } } }",
                "package c:d@1.2.0; interface i { f: func() -> u32; } world w { import i; }",
            },
            .imports = &.{.{ "c:d/i@1.2.0", "f" }},
            .exports = &.{ "c:d/i@1.0.0#f", "c:d/i@1.1.0#f" },
            .expected =
            \\import a:b/t@1.1.0
            \\import c:d/i@1.2.0
            \\export c:d/i@1.0.0
            \\export c:d/i@1.1.0
            \\c:d/i@1.2.0: f
            \\
            ,
        },
        // The built-in functions of a stream, and both kinds of calls of an async function.
        .{
            .worlds = &.{
                "package a:b@1.0.0; interface i { f: func() -> stream<u8>; g: async func() -> u32; } world w { import i; }",
                "package a:b@1.1.0; interface i { f: func() -> stream<u8>; g: async func() -> u32; } world w { import i; }",
            },
            .imports = &.{
                .{ "a:b/i@1.0.0", "f" },
                .{ "[stream]a:b/i@1.0.0#f#0", "read" },
                .{ "a:b/i@1.1.0", "[stream-drop-readable-0]f" },
                .{ "a:b/i@1.1.0", "g" },
                .{ "a:b/i@1.0.0", "[async-lower]g" },
            },
            .signatures = &.{
                .{ &.{}, &.{.i32} },
                .{ &.{ .i32, .i32, .i32 }, &.{.i32} },
                .{ &.{.i32}, &.{} },
                .{ &.{}, &.{.i32} },
                .{ &.{.i32}, &.{.i32} },
            },
            .expected =
            \\import a:b/i@1.1.0
            \\a:b/i@1.1.0: g
            \\a:b/i@1.0.0: f [async-lower]g
            \\[stream]a:b/i@1.0.0#f#0: read
            \\[stream]a:b/i@1.1.0#f#0: drop-readable
            \\
            ,
        },
        // libc uses WASI 0.2.6.
        .{
            .worlds = &.{"package t:t; world w { import wasi:io/poll@0.2.8; } " ++
                "package wasi:io@0.2.8 { interface poll { resource pollable { ready: func() -> bool; } } }"},
            .imports = &.{
                .{ "wasi:io/poll@0.2.8", "[method]pollable.ready" },
                .{ "wasi:clocks/monotonic-clock@0.2.6", "now" },
                .{ "wasi:io/poll@0.2.6", "[method]pollable.block" },
            },
            .signatures = &.{ .{ &.{.i32}, &.{.i32} }, .{ &.{}, &.{.i64} }, .{ &.{.i32}, &.{} } },
            .expected =
            \\import wasi:io/poll@0.2.8
            \\import wasi:clocks/monotonic-clock@0.2.6
            \\wasi:io/poll@0.2.8: [method]pollable.ready
            \\wasi:clocks/monotonic-clock@0.2.6: now
            \\wasi:io/poll@0.2.6: [method]pollable.block
            \\
            ,
        },
        // So does the adapter.
        .{
            .worlds = &.{"package t:t; world w { import wasi:clocks/monotonic-clock@0.2.8; } " ++
                "package wasi:clocks@0.2.8 { interface monotonic-clock { type instant = u64; now: func() -> instant; } }"},
            .imports = &.{ .{ "wasi:clocks/monotonic-clock@0.2.8", "now" }, .{ "wasi_snapshot_preview1", "clock_time_get" } },
            .signatures = &.{ .{ &.{}, &.{.i64} }, .{ &.{ .i32, .i64, .i32 }, &.{.i32} } },
            .expected =
            \\import wasi:clocks/monotonic-clock@0.2.8
            \\import wasi:clocks/wall-clock@0.2.6
            \\wasi:clocks/monotonic-clock@0.2.8: now
            \\wasi_snapshot_preview1: clock_time_get
            \\
            ,
        },
        // Each version has to be complete, also if another one has the type that is missing.
        .{
            .worlds = &.{
                "package a:b@1.0.0; interface t { } interface i { use t.{r}; f: func() -> r; } world w { import i; }",
                "package a:b@1.1.0; interface t { resource r; } world w { import t; }",
            },
            .only_options = true,
            .imports = &.{.{ "a:b/i@1.0.0", "f" }},
            .message = "the interface 'a:b/i@1.0.0' uses the type 'r' of 'a:b/t@1.0.0', but that interface does not have it",
        },
        .{
            .worlds = &.{
                "package a:b@1.0.0; interface t { } interface i { use t.{r}; f: func() -> r; } world w { import i; }",
                "package a:b@1.1.0; interface t { resource r; } interface i { use t.{r}; } world w { import i; }",
            },
            .only_options = true,
            .imports = &.{.{ "a:b/i@1.0.0", "f" }},
            .message = "the interface 'a:b/i@1.0.0' uses the type 'r' of 'a:b/t@1.0.0', but that interface does not have it",
        },
        // Both versions have to be the same.
        .{
            .worlds = &.{
                "package a:b@1.0.0; interface t { record r { a: u32 } } interface i { use t.{r}; f: func(x: r); } world w { import i; }",
                "package a:b@1.1.0; interface t { record r { a: u32, b: u32 } } interface i { use t.{r}; f: func(x: r); } world w { import i; }",
            },
            .imports = &.{},
            .message = "'r' is different in 'a:b/t@1.0.0' of the WIT world 'a:b/w@1.0.0' and in 'a:b/t@1.1.0' of the WIT world " ++
                "'a:b/w@1.1.0', but the component can only import one of these versions",
        },
    }) |case| for (0..if (case.only_options) 1 else case.worlds.len + 1) |object_count| {
        errdefer std.debug.print("{d} worlds of objects: {s}\n", .{ object_count, case.worlds[0] });
        const imports = try arena.alloc(build_component.ExportTestImport, case.imports.len);
        for (imports, case.imports, 0..) |*import, names, i| {
            const Signature = [2][]const core_types.ValType;
            const params, const results = if (case.signatures.len == 0) Signature{ &.{}, &.{.i32} } else case.signatures[i];
            import.* = .{ .module = names[0], .field = names[1], .params = params, .results = results };
        }
        const exports = try arena.alloc(build_component.ExportTestFunc, case.exports.len + 1);
        for (exports[1..], case.exports) |*func, name| func.* = .{ .name = name, .params = &.{}, .results = &.{.i32} };
        exports[0] = .{ .name = "cabi_realloc", .params = &@as([4]core_types.ValType, @splat(.i32)), .results = &.{.i32} };
        var core: []const u8 = try adapter.adapter.stripComponentTypeSections(arena, try build_component.buildExportTestCoreWithOptions(
            arena,
            "package t:t; world w { }",
            "w",
            imports,
            exports,
            .{ .export_memory = true },
        ));
        for (case.worlds[0..object_count], 0..) |source, i| {
            const name = try std.fmt.allocPrint(arena, "component-type:{d}", .{i});
            core = try embedCustomSection(arena, core, name, try encodeWorldFromSource(arena, source, "w"));
        }
        var message: []const u8 = undefined;
        const bytes = linkComponent(arena, core, .{
            .exec_model = .reactor,
            .component_types = case.worlds[object_count..],
            .component_error = &message,
        }) catch |err| {
            if (err != error.IncompleteWit) return err;
            try std.testing.expectEqualStrings(case.message orelse "", message);
            continue;
        };
        try std.testing.expectEqual(null, case.message);

        const component = try loader.load(bytes, arena);
        var found: std.Io.Writer.Allocating = .init(arena);
        for (component.imports) |import| try found.writer.print("import {s}\n", .{import.name});
        for (component.exports) |exp| try found.writer.print("export {s}\n", .{exp.name});
        const args = for (component.core_instances) |instance| {
            if (instance == .instantiate and instance.instantiate.module_idx == 0) break instance.instantiate.args;
        } else unreachable;
        for (args) |arg| {
            try found.writer.print("{s}:", .{arg.name});
            for (component.core_instances[arg.instance_idx].exports) |exp| try found.writer.print(" {s}", .{exp.name});
            try found.writer.writeByte('\n');
        }
        try std.testing.expectEqualStrings(case.expected, found.written());
    };
}

test "linkComponent: leaves out what nothing uses (#637)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\package a:b;
        \\interface shapes { record point { x: u32, y: u32 } resource shape; }
        \\interface base {
        \\  resource r { m: func(); }
        \\  resource other { m: func() -> point; }
        \\  type id = u32;
        \\  record point { x: u32, y: u32 }
        \\  type exported = u32;
        \\}
        \\// The function of the program only uses this through `i`.
        \\interface between { use base.{id as number}; record pair { a: number, b: number } g: func(); }
        \\interface i {
        \\  use base.{r, point};
        \\  use between.{pair};
        \\  use shapes.{point as unused};
        \\  f: func(x: borrow<r>) -> option<pair>;
        \\  g: func(x: point) -> unused;
        \\}
        \\interface e { use base.{exported}; type kept = exported; h: func(); }
        \\world w { import shapes; import i; export e; import top: func(x: u32); }
    ;
    const core = try build_component.buildExportTestCoreWithOptions(
        arena,
        "package t:t; world w { }",
        "w",
        &.{.{ .module = "a:b/i", .field = "f", .params = &.{ .i32, .i32 }, .results = &.{} }},
        &.{.{ .name = "a:b/e#h", .params = &.{}, .results = &.{} }},
        .{ .export_memory = true },
    );
    const without_world = try adapter.adapter.stripComponentTypeSections(arena, core);
    const with_world = try embedCustomSection(
        arena,
        without_world,
        "component-type:w",
        try encodeWorldFromSource(arena, source, "w"),
    );
    for ([_]struct { []const u8, LinkComponentOptions }{
        .{ with_world, .{} },
        .{ with_world, .{ .prune = true } },
        .{ without_world, .{ .prune = true, .wit_source = source } },
        .{ without_world, .{ .prune = true, .component_types = &.{source} } },
    }) |case| {
        const linked, var opts = case;
        errdefer std.debug.print("{}\n", .{opts});
        opts.exec_model = .reactor;
        const component = try loader.load(try linkComponent(arena, linked, opts), arena);
        var found: std.Io.Writer.Allocating = .init(arena);
        var import_idx: usize = 0;
        // Each interface is imported after its type.
        for (component.types) |def| if (def == .instance) {
            try found.writer.print("{s}:", .{component.imports[import_idx].name});
            for (def.instance.decls) |decl| if (decl == .@"export") try found.writer.print(" {s}", .{decl.@"export".name});
            try found.writer.writeByte('\n');
            import_idx += 1;
        };
        for (component.imports[import_idx..]) |import| try found.writer.print("{s}\n", .{import.name});
        try std.testing.expectEqualStrings(if (opts.prune)
            \\a:b/base: r exported id
            \\a:b/between: number pair
            \\a:b/i: r pair f
            \\
        else
            \\a:b/shapes: point shape
            \\a:b/base: r [method]r.m exported point id other [method]other.m
            \\a:b/between: number pair g
            \\a:b/i: r point pair unused f g
            \\top
            \\
        , found.written());
    }
}

test "linkComponent: an exported interface uses types of another export" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\package a:b;
        \\interface types { resource r; }
        \\interface api { use types.{r}; f: func(x: borrow<r>); }
        \\interface unrelated { g: func(); h: func(); type t = u32; }
        \\world w { import types; import api; import unrelated; export types; export api; }
    ;
    const core = try build_component.buildExportTestCoreWithOptions(
        arena,
        source,
        "w",
        &.{.{ .module = "a:b/unrelated", .field = "g", .params = &.{}, .results = &.{} }},
        &.{.{ .name = "a:b/api#f", .params = &.{.i32}, .results = &.{} }},
        .{ .export_memory = true },
    );
    const without_world = try adapter.adapter.stripComponentTypeSections(arena, core);
    const world = try encodeWorldFromSource(arena, source, "w");
    const with_world = try embedCustomSection(arena, without_world, "component-type:w", world);
    const expected = try linkComponent(arena, with_world, .{ .exec_model = .reactor });
    try std.testing.expectEqual(3, (try loader.load(expected, arena)).imports.len);
    const expected_pruned = try linkComponent(arena, with_world, .{ .exec_model = .reactor, .prune = true });
    try std.testing.expectEqual(1, (try loader.load(expected_pruned, arena)).imports.len);

    // `wasm-tools component embed` gives the exported `api` the type of the imported one, which has the import `types`.
    const decoded = try wit.metadata_decode.decode(arena, world);
    try std.testing.expect(!decoded.has_changed_types);
    const decls = try arena.dupe(types.Decl, decoded.world_decls);
    var api_types: std.ArrayList(*types.Decl) = .empty;
    for (decls) |*decl| {
        if (decl.* == .type and decl.type == .instance and decl.type.instance.decls[0] == .alias) try api_types.append(arena, decl);
    }
    try std.testing.expectEqual(2, api_types.items.len);
    api_types.items[1].* = api_types.items[0].*;
    const other_world = try wit.metadata_encode.encodeWorldBody(arena, arena, decoded.name, decoded.qualified_name, decls, null);
    for ([_][]const u8{ "component-type:w", "component-type" }) |section_name| for ([_]bool{ false, true }) |prune| {
        const actual = try linkComponent(
            arena,
            try embedCustomSection(arena, without_world, section_name, other_world),
            .{ .exec_model = .reactor, .prune = prune },
        );
        // A section without a name can have several worlds, so this always leaves out what nothing uses.
        const is_pruned = prune or std.mem.eql(u8, section_name, "component-type");
        try std.testing.expectEqualSlices(u8, if (is_pruned) expected_pruned else expected, actual);
    };
}

test "buildComponent: round-trip core wasm with embedded WIT metadata into component binary" {
    const testing = std.testing;

    const wit_src =
        \\package docs:adder@0.1.0;
        \\
        \\interface add {
        \\  add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world adder {
        \\  export add;
        \\}
    ;

    // Minimal core module exporting `docs:adder/add@0.1.0#add` ((i32, i32) -> i32).
    const core_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 28,   0x01,
        24,   'd',  'o',  'c',  's',  ':',  'a',  'd',
        'd',  'e',  'r',  '/',  'a',  'd',  'd',  '@',
        '0',  '.',  '1',  '.',  '0',  '#',  'a',  'd',
        'd',  0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b,
    };

    const embedded_core = try embedWorldFromSource(
        testing.allocator,
        &core_bytes,
        wit_src,
        "adder",
    );
    defer testing.allocator.free(embedded_core);

    const comp_bytes = try buildComponent(testing.allocator, embedded_core);
    defer testing.allocator.free(comp_bytes);

    try testing.expect(comp_bytes.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", comp_bytes[0..8]);

    var loaded_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer loaded_arena.deinit();
    const loaded = try loader.load(comp_bytes, loaded_arena.allocator());
    try testing.expect(loaded.core_modules.len >= 1);
}

test "linkComponent: pure P2 command, custom WIT reactor, and preview1 fallback" {
    const testing = std.testing;

    // 1. Pure P2 command core module exporting `wasi:cli/run@0.2.6#run` (() -> i32) with zero imports.
    const pure_p2_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: () -> i32
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
        // function section: 1 func (type 0)
        0x03,
        0x02, 0x01, 0x00,
        // memory section: 1 memory (min 1 page)
        0x05, 0x03, 0x01, 0x00, 0x01,
        // export section: "memory" (mem 0) + "wasi:cli/run@0.2.6#run" (func 0)
        0x07, 35,   0x02, 6,    'm',  'e',  'm',  'o',
        'r',  'y',  0x02, 0x00, 22,   'w',  'a',  's',
        'i',  ':',  'c',  'l',  'i',  '/',  'r',  'u',
        'n',  '@',  '0',  '.',  '2',  '.',  '6',  '#',
        'r',  'u',  'n',  0x00, 0x00,
        // code section: i32.const 0; end
        0x0a, 0x06, 0x01,
        0x04, 0x00, 0x41, 0x00, 0x0b,
    };

    const p2_comp = try linkComponent(testing.allocator, &pure_p2_core, .{
        .exec_model = .command,
    });
    defer testing.allocator.free(p2_comp);
    try testing.expect(p2_comp.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", p2_comp[0..8]);
    var p2_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer p2_arena.deinit();
    const p2_loaded = try loader.load(p2_comp, p2_arena.allocator());
    try testing.expectEqual(@as(usize, 0), p2_loaded.imports.len);
    try testing.expectEqual(@as(usize, 1), p2_loaded.exports.len);

    // 2. Custom WIT reactor (`docs:adder/adder@0.1.0`) without explicit world name.
    const wit_src =
        \\package docs:adder@0.1.0;
        \\
        \\interface add {
        \\  add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world adder {
        \\  export add;
        \\}
    ;
    const adder_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 28,   0x01,
        24,   'd',  'o',  'c',  's',  ':',  'a',  'd',
        'd',  'e',  'r',  '/',  'a',  'd',  'd',  '@',
        '0',  '.',  '1',  '.',  '0',  '#',  'a',  'd',
        'd',  0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b,
    };
    const adder_comp = try linkComponent(testing.allocator, &adder_core, .{
        .exec_model = .reactor,
        .wit_source = wit_src,
    });
    defer testing.allocator.free(adder_comp);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", adder_comp[0..8]);

    // 3. Custom WIT world with top-level `export add: func(a: s32, b: s32) -> s32;`
    //    where the core module also imports `wasi:io/poll@0.2.6#[resource-drop]pollable`
    //    (e.g. from Zig's Debug panic handler). Exercises `encodeWorldForCore`
    //    auto-importing `wasi:*` interfaces into custom worlds.
    const top_func_wit =
        \\package example:math@0.1.0;
        \\
        \\world adder {
        \\  export add: func(a: s32, b: s32) -> s32;
        \\}
    ;
    const top_func_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: 2 types: 0 = (i32) -> (), 1 = (i32, i32) -> i32
        0x01, 0x0b, 0x02, 0x60, 0x01, 0x7f, 0x00, 0x60,
        0x02, 0x7f, 0x7f, 0x01, 0x7f,
        // import section: 1 import: "wasi:io/poll@0.2.6" "[resource-drop]pollable" (func type 0)
        0x02, 46,   0x01,
        18,   'w',  'a',  's',  'i',  ':',  'i',  'o',
        '/',  'p',  'o',  'l',  'l',  '@',  '0',  '.',
        '2',  '.',  '6',  23,   '[',  'r',  'e',  's',
        'o',  'u',  'r',  'c',  'e',  '-',  'd',  'r',
        'o',  'p',  ']',  'p',  'o',  'l',  'l',  'a',
        'b',  'l',  'e',  0x00, 0x00,
        // function section: 1 defined func (type 1)
        0x03, 0x02, 0x01,
        0x01,
        // memory section: 1 memory (min 1 page)
        0x05, 0x03, 0x01, 0x00, 0x01,
        // export section: "memory" (mem 0) + "add" (func 1)
        0x07, 16,
        0x02, 6,    'm',  'e',  'm',  'o',  'r',  'y',
        0x02, 0x00, 3,    'a',  'd',  'd',  0x00, 0x01,
        // code section: local.get 0; local.get 1; i32.add; end
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20,
        0x01, 0x6a, 0x0b,
    };
    const top_func_comp = try linkComponent(testing.allocator, &top_func_core, .{
        .exec_model = .reactor,
        .wit_source = top_func_wit,
        .wit_world = "adder",
    });
    defer testing.allocator.free(top_func_comp);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", top_func_comp[0..8]);

    // 4. Preview1 command fallback via `linkComponent`.
    const p1_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x02, 0x60, 0x01, 0x7f, 0x00, 0x60,
        0x00, 0x00, 0x02, 36,   0x01, 22,   'w',  'a',
        's',  'i',  '_',  's',  'n',  'a',  'p',  's',
        'h',  'o',  't',  '_',  'p',  'r',  'e',  'v',
        'i',  'e',  'w',  '1',  9,    'p',  'r',  'o',
        'c',  '_',  'e',  'x',  'i',  't',  0x00, 0x00,
        0x03, 0x02, 0x01, 0x01, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x07, 19,   0x02, 6,    'm',  'e',  'm',
        'o',  'r',  'y',  0x02, 0x00, 6,    '_',  's',
        't',  'a',  'r',  't',  0x00, 0x01, 0x0a, 0x08,
        0x01, 0x06, 0x00, 0x41, 0x00, 0x10, 0x00, 0x0b,
    };
    const p1_comp = try linkComponent(testing.allocator, &p1_core, .{
        .exec_model = .command,
    });
    defer testing.allocator.free(p1_comp);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", p1_comp[0..8]);
}

test "worldExportSymbols: functions, destructors, and post-return functions" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const symbols = try worldExportSymbols(arena.allocator(), .{
        .exec_model = .reactor,
        .wit_source =
        \\package docs:shop@0.1.0;
        \\
        \\interface carts {
        \\  resource cart {
        \\    add: func(id: u32);
        \\  }
        \\  describe: func() -> string;
        \\}
        \\
        \\world shop {
        \\  export carts;
        \\  export ping: func() -> u32;
        \\}
        ,
    });
    const expected = [_][]const u8{
        "docs:shop/carts@0.1.0#[method]cart.add",
        "[async-lift]docs:shop/carts@0.1.0#[method]cart.add",
        "[callback][async-lift]docs:shop/carts@0.1.0#[method]cart.add",
        "[async-lift-stackful]docs:shop/carts@0.1.0#[method]cart.add",
        "docs:shop/carts@0.1.0#describe",
        "cabi_post_docs:shop/carts@0.1.0#describe",
        "[async-lift]cabi_post_docs:shop/carts@0.1.0#describe",
        "[async-lift-stackful]cabi_post_docs:shop/carts@0.1.0#describe",
        "docs:shop/carts@0.1.0#[dtor]cart",
        "ping",
        "[async-lift]ping",
        "[callback][async-lift]ping",
        "[async-lift-stackful]ping",
        "cabi_post_ping",
        "[async-lift]cabi_post_ping",
        "[async-lift-stackful]cabi_post_ping",
    };
    for (expected) |name| {
        for (symbols) |symbol| {
            if (std.mem.eql(u8, symbol, name)) break;
        } else {
            std.debug.print("missing {s}\n", .{name});
            return error.TestExpectedSymbol;
        }
    }
}

test "async channel export names count as exported interfaces" {
    const testing = std.testing;
    const iface_name = "wasi:foo/api@0.3.0";
    for ([_][]const u8{
        "wasi:foo/api@0.3.0#st",
        "[async-lift]wasi:foo/api@0.3.0#st",
        "[async-lift-stackful]wasi:foo/api@0.3.0#st",
    }) |export_name| {
        const exports = [_]adapter.core_imports.ExportEntry{.{
            .name = export_name,
            .kind = .func,
            .sig = null,
        }};
        const core_iface = adapter.core_imports.CoreInterface{
            .imports = &.{},
            .exports = &exports,
        };
        try testing.expect(coreExportsInterface(&core_iface, iface_name));
    }

    const export_ref = parseAsyncChannelFuncRef(
        "[stream][export]wasi:foo/api@0.3.0#st#0",
    ).?;
    try testing.expect(export_ref.is_export);
    try testing.expectEqualStrings(iface_name, export_ref.iface);
}

test "export-side async channel references do not keep imports alive" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const export_only_imports = [_]adapter.core_imports.ImportEntry{.{
        .module_name = "[stream][export]test:both/api@0.1.0#st#0",
        .field_name = "drop-readable",
        .kind = .func,
        .sig = null,
    }};
    const export_only = adapter.core_imports.CoreInterface{
        .imports = &export_only_imports,
        .exports = &.{},
    };
    const no_live_imports = try collectLiveMethodsForCore(arena, &.{}, &export_only);
    try testing.expectEqual(@as(usize, 0), no_live_imports.namespaces.len);

    const both_imports = [_]adapter.core_imports.ImportEntry{
        .{
            .module_name = "[stream]test:both/api@0.1.0#st#0",
            .field_name = "drop-readable",
            .kind = .func,
            .sig = null,
        },
        .{
            .module_name = "[stream][export]test:both/api@0.1.0#st#0",
            .field_name = "drop-readable",
            .kind = .func,
            .sig = null,
        },
    };
    const both = adapter.core_imports.CoreInterface{
        .imports = &both_imports,
        .exports = &.{},
    };
    const one_live_import = try collectLiveMethodsForCore(arena, &.{}, &both);
    try testing.expectEqual(@as(usize, 1), one_live_import.namespaces.len);
    try testing.expectEqualStrings("test:both/api@0.1.0", one_live_import.namespaces[0]);
    try testing.expectEqual(@as(usize, 1), one_live_import.methods_by_namespace[0].methods.len);
    try testing.expectEqualStrings("st", one_live_import.methods_by_namespace[0].methods[0]);
}

test "linkComponent: each world has its own string encoding (#619)" {
    const gpa = std.testing.allocator;
    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const source =
        \\package t:t;
        \\interface a { f: func(x: string); }
        \\interface b { f: func(x: string); }
        \\interface c { f: func(x: string); }
        \\world first { import c; import wasi:cli/environment@0.3.0; export a; }
        \\world second { import c; export b; }
        \\world third { import c; }
        \\world old { import t:v/c@1.0.0; }
        \\world new { import t:v/c@1.1.0; }
        \\package t:v@1.0.0 { interface c { f: func(x: string); } }
        \\package t:v@1.1.0 { interface c { f: func(x: string); } }
    ;
    const wasi_import: WasiImport = .{
        .interface = "wasi:cli/environment@0.3.0",
        .name = "get-arguments",
        .is_from_zig = true,
    };
    const libc_error = "the program uses UTF-16 strings for the WIT world, which has 'get-arguments' of " ++
        "'wasi:cli/environment@0.3.0', but libc and the standard library use UTF-8 strings for it; " ++
        "remove this interface from the world, or use UTF-8";
    const Case = struct {
        /// Imports `f` of `t:t/c`.
        import: bool = false,
        /// Imports `get-arguments` of `wasi:cli/environment@0.3.0`.
        import_wasi: bool = false,
        /// Imports `f` of both versions of `t:v/c`.
        import_versions: bool = false,
        /// Named sections for these worlds, with these encodings.
        sections: []const struct { []const u8, types.StringEncoding } = &.{},
        opts: LinkComponentOptions = .{},
        expected: []const u8 = "",
        expected_error: ?[]const u8 = null,
    };
    for ([_]Case{
        .{
            .sections = &.{ .{ "first", .utf16 }, .{ "second", .utf8 } },
            .expected = "lift utf16, lift utf8, ",
        },
        .{
            .import = true,
            .sections = &.{ .{ "first", .latin1_utf16 }, .{ "second", .latin1_utf16 } },
            .expected = "lower latin1_utf16, lift latin1_utf16, lift latin1_utf16, ",
        },
        // Only the functions that the program uses count.
        .{
            .sections = &.{ .{ "first", .utf16 }, .{ "third", .utf8 } },
            .expected = "lift utf16, ",
        },
        .{
            .import = true,
            .sections = &.{ .{ "first", .utf8 }, .{ "third", .utf16 } },
            .expected_error = "two WIT worlds have 'f' of 't:t/c', but the program uses UTF-8 strings for one and UTF-16 strings for the other",
        },
        .{
            .opts = .{ .wit_source = source, .wit_world = "first", .string_encoding = .utf16 },
            .expected = "lift utf16, ",
        },
        // Libc uses the function of WASI, and the bindings for the first world do not.
        .{
            .import_wasi = true,
            .sections = &.{ .{ "first", .utf16 }, .{ "second", .utf8 } },
            .opts = .{ .wasi_imports = &.{wasi_import} },
            .expected = "lower utf8, lift utf16, lift utf8, ",
        },
        .{
            .import_wasi = true,
            .sections = &.{ .{ "first", .utf16 }, .{ "second", .utf8 } },
            .opts = .{ .wasi_imports = &.{ wasi_import, .{
                .interface = wasi_import.interface,
                .name = wasi_import.name,
                .is_from_zig = false,
            } } },
            .expected_error = libc_error,
        },
        // Libc and the standard library don't have this function, so other Zig code imports it (#633).
        .{
            .import = true,
            .sections = &.{.{ "third", .utf16 }},
            .opts = .{ .wasi_imports = &.{.{ .interface = "t:t/c", .name = "f", .is_from_zig = true }} },
            .expected = "lower utf16, ",
        },
        // The function of WASI is only in the default world.
        .{
            .import_wasi = true,
            .opts = .{
                .component_types = &.{"package t:t; interface a { f: func(x: string); } world w { export a; }"},
                .string_encoding = .utf16,
                .has_libc_or_std = true,
            },
            .expected = "lower utf8, lift utf16, ",
        },
        .{
            .import_wasi = true,
            .sections = &.{.{ "first", .utf16 }},
            // Also functions that are not used.
            .expected = "lower utf16, lower utf16, lower utf16, lower utf16, lift utf16, ",
        },
        .{
            .import_wasi = true,
            .sections = &.{.{ "first", .utf16 }},
            .opts = .{ .has_libc_or_std = true },
            .expected_error = libc_error,
        },
        // The component only imports one of the versions, but each part of the program has its encoding.
        .{
            .import_versions = true,
            .sections = &.{ .{ "old", .utf16 }, .{ "new", .utf8 } },
            .expected = "lower utf8, lower utf16, ",
        },
        // No world has the old version. This also has `f` of `t:t/c`, which is not used.
        .{
            .import_versions = true,
            .sections = &.{.{ "new", .utf16 }},
            .expected = "lower utf16, lower utf16, lower utf16, ",
        },
    }) |case| {
        const i32_2: []const core_types.ValType = &@as([2]core_types.ValType, @splat(.i32));
        const i32_4: []const core_types.ValType = &@as([4]core_types.ValType, @splat(.i32));
        const has_b = case.sections.len == 2 and std.mem.eql(u8, case.sections[1][0], "second");
        const all_imports = [_]build_component.ExportTestImport{
            .{ .module = "t:t/c", .field = "f", .params = i32_2, .results = &.{} },
            .{ .module = "wasi:cli/environment@0.3.0", .field = "get-arguments", .params = &.{.i32}, .results = &.{} },
            .{ .module = "t:v/c@1.0.0", .field = "f", .params = i32_2, .results = &.{} },
            .{ .module = "t:v/c@1.1.0", .field = "f", .params = i32_2, .results = &.{} },
        };
        const all_exports = [_]build_component.ExportTestFunc{
            .{ .name = "cabi_realloc", .params = i32_4, .results = &.{.i32} },
            .{ .name = "t:t/a#f", .params = i32_2, .results = &.{} },
            .{ .name = "t:t/b#f", .params = i32_2, .results = &.{} },
        };
        var core: []const u8 = try build_component.buildExportTestCoreWithOptions(
            arena,
            "package t:t; world w {}",
            "w",
            if (case.import) all_imports[0..1] else if (case.import_wasi) all_imports[1..2] else if (case.import_versions) all_imports[2..] else &.{},
            all_exports[0..if (has_b) 3 else 2],
            .{ .export_memory = true },
        );
        core = try adapter.adapter.stripComponentTypeSections(arena, core);
        for (case.sections) |section| {
            const world, const encoding = section;
            const opts: LinkComponentOptions = .{ .wit_source = source, .wit_world = world };
            var diag: WorldDiagnostic = .{ .gpa = arena, .opts = opts };
            const payload = try encodeSelectedWorld(arena, try selectWorld(arena, opts, true), &.{"t:t/c"}, &diag);
            const marker = "wit-component-encoding\x04";
            payload[std.mem.indexOf(u8, payload, marker).? + marker.len] = @backingInt(encoding);
            core = try embedCustomSection(arena, core, try std.fmt.allocPrint(arena, "component-type:{s}", .{world}), payload);
        }

        var opts = case.opts;
        var message: []const u8 = undefined;
        opts.exec_model = .reactor;
        opts.wasi_version = .p3;
        opts.component_error = &message;
        const linked = linkComponent(gpa, core, opts);
        if (case.expected_error) |expected| {
            try std.testing.expectError(error.IncompleteWit, linked);
            defer gpa.free(message);
            try std.testing.expectEqualStrings(expected, message);
            continue;
        }
        const bytes = try linked;
        defer gpa.free(bytes);
        var found: std.Io.Writer.Allocating = .init(arena);
        for ((try loader.load(bytes, arena)).canons) |canon| switch (canon) {
            inline .lower, .lift => |function| for (function.opts) |opt| if (opt == .string_encoding) {
                try found.writer.print("{t} {t}, ", .{ canon, opt.string_encoding });
            },
            else => {},
        };
        try std.testing.expectEqualStrings(case.expected, found.written());
    }
}

test "linkComponent: names the export that a core module is missing" {
    const testing = std.testing;
    const empty_core = "\x00asm\x01\x00\x00\x00";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "world w { export add: func(a: s32, b: s32) -> s32; }", "add" },
        .{ "interface math { add: func(a: s32) -> s32; } world w { export math; }", "docs:adder/math@0.1.0#add" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(testing.allocator, "package docs:adder@0.1.0;\n{s}", .{case[0]});
        defer testing.allocator.free(source);
        var missing: []const u8 = undefined;
        try testing.expectError(error.MissingWorldExport, linkComponent(testing.allocator, empty_core, .{
            .exec_model = .reactor,
            .wit_source = source,
            .missing_export = &missing,
        }));
        defer testing.allocator.free(missing);
        try testing.expectEqualStrings(case[1], missing);
    }
}

test "encodeWorldOfOptions: adds the worlds of component types to the default world" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var options: LinkComponentOptions = .{
        .wasi_version = .p3,
        .component_types = &.{
            \\package docs:logger@1.2.0;
            \\interface sink { use docs:levels/types@0.1.0.{level}; write: func(l: level) -> string; }
            \\world logger { import sink; }
            \\package docs:levels@0.1.0 { interface types { enum level { low, high } } }
            ,
            \\package docs:adder@0.1.0;
            \\world adder { export add: func(a: s32, b: s32) -> s32; }
        },
    };
    var diag: WorldDiagnostic = .{ .gpa = arena, .opts = options };
    const payload = try encodeWorldOfOptions(arena, options, true, &diag);
    const decoded = try wit.metadata_decode.decode(arena, payload);
    const Extern = struct { name: []const u8, is_export: bool };
    for ([_]Extern{
        .{ .name = "wasi:cli/run@0.3.0", .is_export = true },
        .{ .name = "wasi:cli/environment@0.3.0", .is_export = false },
        .{ .name = "docs:logger/sink@1.2.0", .is_export = false },
        .{ .name = "docs:levels/types@0.1.0", .is_export = false },
    }) |expected| {
        for (decoded.externs) |ext| {
            if (std.mem.eql(u8, ext.qualified_name, expected.name)) {
                try testing.expectEqual(expected.is_export, ext.is_export);
                break;
            }
        } else {
            std.debug.print("missing {s}\n", .{expected.name});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(1, decoded.func_externs.len);
    try testing.expectEqualStrings("add", decoded.func_externs[0].name);

    options.component_types = &.{"package docs:adder@0.1.0;\nworld a {}\nworld b {}"};
    try testing.expectError(error.ComponentTypeNeedsOneWorld, worldExportSymbols(arena, options));
}

test "worldExportSymbols: packages that a world needs" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const deps = [_]wit.resolver.WitSource{
        .{ .path = "deps/b-1", .text = "package a:b@1.0.0; interface i { first: func(); }" },
        .{ .path = "deps/b-2", .text = "package a:b@2.0.0; interface i { second: func(); }" },
        .{ .path = "deps/c.wit", .text = "package a:c; package a:nested { interface i { third: func(); } }" },
    };
    const source = "package a:d; world w { export a:b/i@1.0.0; export a:b/i@2.0.0; export a:nested/i; }";
    for ([_]LinkComponentOptions{
        .{ .wit_source = source, .wit_deps = &deps },
        .{ .component_types = &.{source}, .wit_deps = &deps },
    }) |options| {
        const symbols = try worldExportSymbols(arena, options);
        next: for ([_][]const u8{ "a:b/i@1.0.0#first", "a:b/i@2.0.0#second", "a:nested/i#third" }) |expected| {
            for (symbols) |symbol| if (std.mem.eql(u8, symbol, expected)) continue :next;
            return error.TestExpectedEqual;
        }
    }

    const wrong_file: wit.resolver.WitSource = .{ .path = "deps/b.wit", .text = "package a:b@1.0.0; interface i { f }" };
    var message: []const u8 = undefined;
    try std.testing.expectError(error.IncompleteWit, worldExportSymbols(arena, .{
        .wit_source = source,
        .wit_deps = &.{.{ .path = wrong_file.path, .text = try wit.resolver.combineWitSources(arena, &.{wrong_file}) }},
        .component_error = &message,
    }));
    try std.testing.expectEqualStrings("deps/b.wit:1:36: expected `:`, found `}`", message);
}

test "worldExportSymbols: says where a mistake in the WIT is" {
    const testing = std.testing;
    var arena_allocator: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var message: []const u8 = "";
    try testing.expectError(error.IncompleteWit, worldExportSymbols(arena, .{
        .wit_source = try wit.resolver.combineWitSources(arena, &.{.{ .path = "w.wit", .text = "world w { }" }}),
        .component_error = &message,
    }));
    try testing.expectEqualStrings("w.wit:1:7: the WIT needs `package <namespace>:<name>;` at the start", message);

    for ([_]struct { []const u8, []const u8 }{
        .{ "world w { export f: func( -> s32; }", "w.wit:1:27: expected the name of a parameter or `)`, found `->`" },
        .{ "package a:c;", "w.wit:1:9: the package is 'a:c', but in 'a.wit', it is 'a:b'" },
        .{ "world w { export i; import f: func(x: r); }", "w.wit:1:39: the type 'r' does not exist" },
        .{ "world w { record a { b: b } record b { c: c } }", "w.wit:1:43: the type 'c' does not exist" },
        .{ "world w { record a { b: b } record b { a: a } }", "w.wit:1:25: the type 'b' contains itself" },
        .{ "world w { type t = u8; import f: func(x: borrow<t>); }", "w.wit:1:49: the type 't' is not a resource" },
        .{ "world w { type t = u8; type t = u8; }", "w.wit:1:29: the world imports or defines more than one 't'" },
        .{ "world w { import f: func(); import F: func(); }", "w.wit:1:36: the world imports or defines more than one 'F' (upper and lower case are the same)" },
        .{ "world w { type f = u8; import f: func(); }", "w.wit:1:31: the world imports or defines more than one 'f'" },
        .{ "world w { import f: i; import f: interface { } }", "w.wit:1:31: the world imports or defines more than one 'f'" },
        .{ "world w { export f: func(); export f: i; }", "w.wit:1:36: the world exports more than one 'f'" },
        .{ "world w { import j: interface { a: func(); a: func(); } }", "w.wit:1:44: the interface has more than one 'a'" },
        .{ "world w { resource r { a: func(); a: static func(); } }", "w.wit:1:35: the world imports or defines more than one 'a'" },
        .{ "world w { import f: func(); import f: get() -> u8; }", "w.wit:1:36: the world imports or defines more than one 'f'" },
        .{ "world w { resource r { a: get() -> u8; a: static func(); } }", "w.wit:1:40: the world imports or defines more than one 'a'" },
        .{ "world w { resource r { r: get() -> u8; } }", "w.wit:1:24: the world imports or defines more than one 'r'" },
        .{ "world w { import f: get() -> u8; export f: set(a: u8); }", "w.wit:1:41: the setter 'f' needs a getter with the same name" },
        .{ "world w { import f: get() -> u8; import F: set(a: u8); }", "w.wit:1:41: the setter 'F' needs a getter with the same name" },
        .{ "world w { resource r { a: get() -> u8; a: static set(a: u8); } }", "w.wit:1:40: the static setter 'a' needs a static getter with the same name" },
        .{ "world w { import f: set(a: u8); import f: get() -> u16; }", "w.wit:1:25: the setter 'f' takes another type than its getter returns" },
        .{ "world w { type t = result<u8>; import f: get() -> t; import f: set(a: t); }", "w.wit:1:68: the setter 'f' takes another type than its getter returns" },
        .{ "world w { resource r { a: get() -> r; a: set(b: borrow<r>); } }", "w.wit:1:46: the setter 'a' takes another type than its getter returns" },
        .{ "world w { type t = result; import f: get() -> t; }", "w.wit:1:47: a `result` that a getter returns needs a type for its value" },
        .{ "world w { type t = u8; import f: get() -> t; import f: set(a: t) -> t; }", "w.wit:1:69: a setter can only return nothing, or a `result` without a type for its value" },
        .{ "world w { import f: get() -> t; import f: set(a: t); }", "w.wit:1:30: the type 't' does not exist" },
        .{ "world w { import f: get() -> list<t>; import f: set(a: list<t>); }", "w.wit:1:35: the type 't' does not exist" },
        .{ "world w { record r { a: t } import f: get() -> result<option<r>>; import f: set(a: option<r>); }", "w.wit:1:25: the type 't' does not exist" },
        .{ "world w { import f: get() -> list<u8>; import f: set(a: list<s8>); }", "w.wit:1:54: the setter 'f' takes another type than its getter returns" },
        .{ "world w { import f: func(a: u8, a: u8); }", "w.wit:1:33: there is more than one 'a'" },
        .{ "world w { record r { a: u8, A: u8 } }", "w.wit:1:29: there is more than one 'A' (upper and lower case are the same)" },
        .{ "world w { enum e { } }", "w.wit:1:16: the type 'e' is empty" },
        .{ "world w { flags f { a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16, a17, a18, a19, a20, a21, a22, a23, a24, a25, a26, a27, a28, a29, a30, a31, a32 } }", "w.wit:1:171: flags can only have 32 members" },
        .{ "world w { record r { a: u8 b: u8 } }", "w.wit:1:28: expected `,` or `}`, found `b`" },
        .{ "interface i { } world w { }", "w.wit:1:11: there is more than one interface or world 'i'" },
        .{ "world w { resource r; import f: func() -> borrow<r>; }", "w.wit:1:30: the result of the function 'f' has a `borrow`" },
        .{ "world w { include w; }", "w.wit:1:19: the world 'w' includes itself" },
        .{ "world w { include v; }", "w.wit:1:19: the world 'a:b/v' is neither in the WIT files nor in the bundled WASI packages" },
    }) |case| {
        const text, const expected = case;
        errdefer std.debug.print("{s}\n", .{text});
        const source = try wit.resolver.combineWitSources(arena, &.{
            .{ .path = "a.wit", .text = "package a:b; interface i { }" },
            .{ .path = "w.wit", .text = text },
        });
        for ([_]LinkComponentOptions{
            .{ .wit_source = source, .wit_world = "w" },
            .{ .component_types = &.{source} },
        }) |options| {
            message = "";
            var with_message = options;
            with_message.component_error = &message;
            try testing.expectError(error.IncompleteWit, worldExportSymbols(arena, with_message));
            try testing.expectEqualStrings(expected, message);
        }
    }
}

test "linkComponent: worlds of programs that need the adapter" {
    const testing = std.testing;
    // Imports `proc_exit` from preview1, which selects the adapter, and exports `add`.
    const core = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0b\x02\x60\x01\x7f\x00\x60\x02\x7f\x7f\x01\x7f" ++
        "\x02\x24\x01\x16wasi_snapshot_preview1\x09proc_exit\x00\x00" ++
        "\x03\x02\x01\x01" ++
        "\x05\x03\x01\x00\x01" ++
        "\x07\x10\x02\x06memory\x02\x00\x03add\x00\x01" ++
        "\x0a\x09\x01\x07\x00\x20\x00\x20\x01\x6a\x0b";
    for ([_]struct {
        /// Follows `package a:b; interface t { type n = s32; } world w {`.
        wit: []const u8 = "export add: func(a: s32, b: s32) -> s32; }",
        exec_model: std.builtin.WasiExecModel = .reactor,
        exports: []const []const u8 = &.{"add"},
    }{
        .{},
        .{ .wit = "}", .exports = &.{} },
        .{ .wit = "import t; }", .exports = &.{} },
        .{ .wit = "use t.{n}; export add: func(a: n, b: n) -> n; }" },
        .{ .wit = "enum e { a, b } export add: func(a: e, b: e) -> e; }" },
        .{ .wit = "use t.{n}; type a = n; resource r; export add: func(a: borrow<r>, b: a) -> own<r>; }" },
        // The adapter needs the same interface, but without this type.
        .{ .wit = "use wasi:clocks/monotonic-clock@0.2.6.{duration}; export add: func(a: s32, b: s32) -> s32; }" },
        // A command starts with `wasi:cli/run` of the adapter.
        .{ .exec_model = .command, .exports = &.{ "wasi:cli/run@0.2.6", "add" } },
        .{
            .wit = "export wasi:cli/run@0.2.6; }",
            .exec_model = .command,
            .exports = &.{"wasi:cli/run@0.2.6"},
        },
        .{
            .wit = "export wasi:cli/run@0.2.0; } package wasi:cli@0.2.0 { interface run { run: func() -> result; } }",
            .exec_model = .command,
            .exports = &.{"wasi:cli/run@0.2.6"},
        },
    }) |case| for ([_]bool{ false, true }) |is_component_type| {
        errdefer std.debug.print("{s}, from --component-type: {}\n", .{ case.wit, is_component_type });
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const source = try std.fmt.allocPrint(
            arena,
            "package a:b; interface t {{ type n = s32; }} world w {{ {s}",
            .{case.wit},
        );
        var options: LinkComponentOptions = .{ .exec_model = case.exec_model };
        if (is_component_type) options.component_types = &.{source} else {
            options.wit_source = source;
            options.wit_world = "w";
        }
        const bytes = try linkComponent(testing.allocator, core, options);
        defer testing.allocator.free(bytes);
        const component = try loader.load(bytes, arena);
        try testing.expectEqual(case.exports.len, component.exports.len);
        for (case.exports, component.exports) |name, item| try testing.expectEqualStrings(name, item.name);
    };
}

test "linkComponent: a program with the adapter and its own `wasi:cli/run`" {
    const testing = std.testing;
    for ([_]struct {
        version: WasiVersion = .p3,
        run: []const u8 = "wasi:cli/run@0.3.0",
        /// An export of the program with the same function.
        other: []const u8 = "another",
        adapter: ?[]const u8 = null,
    }{
        .{},
        .{ .other = "_start" },
        .{ .adapter = wasi_preview1_command_wasm },
        .{ .adapter = wasi_preview1_command_wasm, .other = "_start" },
        // The world of the program does not have this one.
        .{ .other = "wasi:cli/run@0.2.6#run" },
        .{ .adapter = wasi_preview1_command_wasm, .other = "wasi:cli/run@0.2.6#run" },
        .{ .version = .p2, .run = "wasi:cli/run@0.2.6" },
        .{ .version = .p2, .run = "wasi:cli/run@0.2.6", .adapter = wasi_preview1_command_wasm },
    }) |case| {
        errdefer std.debug.print("{t}, {s}, adapter of the user: {}\n", .{ case.version, case.other, case.adapter != null });
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Imports `proc_exit` from preview1, which selects the adapter.
        const core = try std.fmt.allocPrint(arena, "\x00asm\x01\x00\x00\x00" ++
            "\x01\x09\x02\x60\x01\x7f\x00\x60\x00\x01\x7f" ++
            "\x02\x24\x01\x16wasi_snapshot_preview1\x09proc_exit\x00\x00" ++
            "\x03\x02\x01\x01" ++
            "\x05\x03\x01\x00\x01" ++
            "\x07{c}\x03\x06memory\x02\x00\x16{s}#run\x00\x01{c}{s}\x00\x01" ++
            "\x0a\x06\x01\x04\x00\x41\x00\x0b", .{
            @as(u8, @intCast(38 + case.other.len)), case.run, @as(u8, @intCast(case.other.len)), case.other,
        });
        const component = try loader.load(try linkComponent(arena, core, .{
            .wasi_version = case.version,
            .custom_adapter_bytes = case.adapter,
        }), arena);
        try testing.expectEqual(1, component.exports.len);
        try testing.expectEqualStrings(case.run, component.exports[0].name);
        // `wasi:cli/run` of the adapter would call it.
        for (component.core_modules[1..]) |module| try testing.expect(std.mem.find(u8, module.data, "_start") == null);
    }
}

test "linkComponent: a command starts if its WIT world does not export `wasi:cli/run` (#711)" {
    const testing = std.testing;
    const app = "import store; }";
    const run_p2 = "wasi:cli/run@0.2.6";
    const run_p3 = "wasi:cli/run@0.3.0";
    const old_run = "export wasi:cli/run@0.2.0; } package wasi:cli@0.2.0 { interface run { run: func() -> result; } }";
    for ([_]struct {
        version: WasiVersion = .p3,
        exec_model: std.builtin.WasiExecModel = .command,
        /// Follows `package a:b; interface store { f: func() -> u32; } world w {`.
        wit: []const u8 = app,
        /// Functions of the program.
        runs: []const []const u8 = &.{run_p3 ++ "#run"},
        has_entry: bool = true,
        needs_adapter: bool = false,
        /// Whether the world can also be from `--component-type`.
        has_component_type: bool = true,
        /// Of the component.
        exports: []const []const u8 = &.{run_p3},
        imports_store: bool = true,
    }{
        .{},
        .{ .needs_adapter = true },
        .{ .runs = &.{"[async-lift-stackful]" ++ run_p3 ++ "#run"} },
        .{ .version = .p2, .runs = &.{run_p2 ++ "#run"}, .exports = &.{run_p2} },
        .{ .version = .p2, .runs = &.{run_p2 ++ "#run"}, .exports = &.{run_p2}, .needs_adapter = true },
        // The version of the target comes first.
        .{ .runs = &.{ run_p2 ++ "#run", run_p3 ++ "#run" } },
        .{ .version = .p2, .runs = &.{ run_p3 ++ "#run", run_p2 ++ "#run" }, .exports = &.{run_p2} },
        // Another function.
        .{ .runs = &.{run_p3 ++ "#runner"}, .exports = &.{} },
        // Only what the program has for the target.
        .{ .version = .p2, .runs = &.{run_p3 ++ "#run"}, .exports = &.{}, .has_component_type = false },
        .{ .wit = "import store; export wasi:cli/run@0.3.0; }" },
        .{ .wit = "import store; include wasi:cli/command@0.3.0; }" },
        // An import is not enough.
        .{ .wit = "import store; import wasi:cli/run@0.3.0; }" },
        // The program starts with the version of its world.
        .{
            .version = .p2,
            .wit = old_run,
            .runs = &.{ run_p2 ++ "#run", "wasi:cli/run@0.2.0#run" },
            .exports = &.{"wasi:cli/run@0.2.0"},
            .imports_store = false,
        },
        .{ .exec_model = .reactor, .runs = &.{}, .exports = &.{} },
        .{ .exec_model = .reactor, .runs = &.{}, .exports = &.{}, .needs_adapter = true },
        // The world decides.
        .{ .exec_model = .reactor, .exports = &.{}, .has_component_type = false },
        .{ .has_entry = false, .exports = &.{}, .has_component_type = false },
    }) |case| for ([_]bool{ false, true }) |is_component_type| {
        if (is_component_type and !case.has_component_type) continue;
        errdefer std.debug.print("{t}, {s}, from --component-type: {}\n", .{ case.version, case.wit, is_component_type });
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var imports: std.ArrayList(build_component.ExportTestImport) = .empty;
        if (case.imports_store) try imports.append(arena, .{
            .module = "a:b/store",
            .field = "f",
            .params = &.{},
            .results = &.{.i32},
        });
        if (case.needs_adapter) try imports.append(arena, .{
            .module = "wasi_snapshot_preview1",
            .field = "proc_exit",
            .params = &.{.i32},
            .results = &.{},
        });
        const funcs = try arena.alloc(build_component.ExportTestFunc, case.runs.len);
        for (funcs, case.runs) |*func, run| func.* = .{
            .name = run,
            .params = &.{},
            .results = if (run[0] == '[') &.{} else &.{.i32},
        };
        const core = try adapter.adapter.stripComponentTypeSections(arena, try build_component.buildExportTestCoreWithOptions(
            arena,
            "package a:b; world w { }",
            "w",
            imports.items,
            funcs,
            .{ .export_memory = true },
        ));

        const source = try std.fmt.allocPrint(
            arena,
            "package a:b; interface store {{ f: func() -> u32; }} world w {{ {s}",
            .{case.wit},
        );
        var options: LinkComponentOptions = .{
            .exec_model = case.exec_model,
            .has_entry = case.has_entry,
            .wasi_version = case.version,
        };
        // A command always has the world `command` if only `--component-type` adds one.
        if (is_component_type) {
            options.component_types = &.{source};
            options.wit_source = "package a:c; world empty { }";
        } else options.wit_source = source;
        const component = try loader.load(try linkComponent(arena, core, options), arena);
        try testing.expectEqual(case.exports.len, component.exports.len);
        for (case.exports, component.exports) |name, item| try testing.expectEqualStrings(name, item.name);
        for (component.imports) |item| {
            if (std.mem.eql(u8, item.name, "a:b/store")) break;
        } else try testing.expect(!case.imports_store);
    };
}

test "linkComponent: an adapter of the user with a post-return function" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = "wasi:cli/run@0.2.6#run";
    var module = try binary.reader.readModule(arena, wasi_preview1_command_wasm);
    const proc_exit = for (module.exports.items) |item| {
        if (std.mem.eql(u8, item.name, "proc_exit")) break item;
    } else unreachable;
    try module.exports.append(arena, .{ .name = "cabi_post_" ++ run, .kind = .func, .var_ = proc_exit.var_ });

    const core = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x03\x02\x01\x00" ++
        "\x05\x03\x01\x00\x01" ++
        "\x07\x13\x02\x06memory\x02\x00\x06_start\x00\x00" ++
        "\x0a\x04\x01\x02\x00\x0b";
    const component = try loader.load(try linkComponent(arena, core, .{
        .custom_adapter_bytes = try binary.writer.writeModule(arena, &module),
    }), arena);
    var instances: [2]?u32 = @splat(null);
    for (component.aliases) |item| {
        if (item != .instance_export) continue;
        for (&instances, [_][]const u8{ run, "cabi_post_" ++ run }) |*instance, name| {
            if (std.mem.eql(u8, item.instance_export.name, name)) instance.* = item.instance_export.instance_idx;
        }
    }
    try testing.expect(instances[0] != null);
    try testing.expectEqual(instances[0], instances[1]);
}

test "linkComponent: an adapter that imports another version than its world has (#667)" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The adapter of Wasmtime 52 imports version 0.2.6 of one interface, while its world has 0.2.12 of all of them.
    var module = try binary.reader.readModule(arena, wasi_preview1_command_wasm);
    for (module.imports.items) |*import| {
        if (std.mem.eql(u8, import.module_name, "wasi:filesystem/preopens@0.2.6")) import.module_name = "wasi:filesystem/preopens@0.2.0";
    }
    const core = try build_component.buildExportTestCoreWithOptions(
        arena,
        "package t:t; world w { }",
        "w",
        &.{.{ .module = "wasi_snapshot_preview1", .field = "fd_prestat_get", .params = &.{ .i32, .i32 }, .results = &.{.i32} }},
        &.{.{ .name = "_start", .params = &.{}, .results = &.{} }},
        .{ .export_memory = true },
    );
    const component = try loader.load(try linkComponent(arena, core, .{
        .custom_adapter_bytes = try binary.writer.writeModule(arena, &module),
    }), arena);
    for (component.imports) |import| {
        if (std.mem.eql(u8, import.name, "wasi:filesystem/preopens@0.2.6")) break;
    } else return error.MissingImport;
    for (component.core_instances) |instance| {
        if (instance != .instantiate) continue;
        for (instance.instantiate.args) |arg| if (std.mem.eql(u8, arg.name, "wasi:filesystem/preopens@0.2.0")) return;
    }
    return error.MissingArgument;
}

test "collectLiveMethodsForCore: a setter keeps its getter" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const live = try collectLiveMethodsForCore(arena_state.allocator(), &.{}, &.{
        .imports = &.{
            .{ .module_name = "t:t/i", .field_name = "[method][set]blob.position", .kind = .func, .sig = null },
            .{ .module_name = root_name, .field_name = "[set]counter", .kind = .func, .sig = null },
        },
        .exports = &.{},
    });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "t:t/i", "[set]counter", "[get]counter" }), live.namespaces);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "[method][set]blob.position", "[method][get]blob.position" }),
        live.methods_by_namespace[0].methods,
    );
    try testing.expectEqualDeep(@as([]const []const u8, &.{"blob"}), live.methods_by_namespace[0].type_exports);

    // The program only makes the streams of the setters (#780).
    const streams = try collectLiveMethodsForCore(arena_state.allocator(), &.{}, &.{
        .imports = &.{
            .{ .module_name = "[stream]t:t/i#[method][set]blob.data#0", .field_name = "new", .kind = .func, .sig = null },
            .{ .module_name = "[stream]" ++ root_name ++ "#[set]data#0", .field_name = "new", .kind = .func, .sig = null },
        },
        .exports = &.{},
    });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "t:t/i", "[set]data", "[get]data" }), streams.namespaces);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "[method][set]blob.data", "[method][get]blob.data" }),
        streams.methods_by_namespace[0].methods,
    );
}

test "linkComponent: runs `_initialize` last" {
    const testing = std.testing;
    // `_initialize` and `add`, with and without an import that selects the preview1 adapter.
    const plain = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0a\x02\x60\x00\x00\x60\x02\x7f\x7f\x01\x7f" ++
        "\x03\x03\x02\x00\x01" ++
        "\x07\x15\x02\x0b_initialize\x00\x00\x03add\x00\x01" ++
        "\x0a\x0c\x02\x02\x00\x0b\x07\x00\x20\x00\x20\x01\x6a\x0b";
    const preview1 = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0e\x03\x60\x00\x00\x60\x02\x7f\x7f\x01\x7f\x60\x01\x7f\x00" ++
        "\x02\x24\x01\x16wasi_snapshot_preview1\x09proc_exit\x00\x02" ++
        "\x03\x03\x02\x00\x01" ++
        "\x05\x03\x01\x00\x01" ++
        "\x07\x1e\x03\x06memory\x02\x00\x0b_initialize\x00\x01\x03add\x00\x02" ++
        "\x0a\x0c\x02\x02\x00\x0b\x07\x00\x20\x00\x20\x01\x6a\x0b";
    for ([_][]const u8{ plain, preview1 }) |core| {
        const bytes = try linkComponent(testing.allocator, core, .{
            .exec_model = .reactor,
            .wit_source =
            \\package docs:adder@0.1.0;
            \\world adder { export add: func(a: s32, b: s32) -> s32; }
            ,
        });
        defer testing.allocator.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const component = try loader.load(bytes, arena.allocator());
        const last = component.core_instances[component.core_instances.len - 1].instantiate;
        try testing.expectEqual(component.core_modules.len - 1, last.module_idx);
        try testing.expectEqualStrings("_initialize", component.aliases[component.aliases.len - 1].instance_export.name);
    }
}

test "linkComponent: provides imports with compound types that do not need memory" {
    const testing = std.testing;
    const core = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x07\x01\x60\x03\x7f\x7f\x7f\x00" ++
        "\x02\x0b\x01\x05t:t/i\x01g\x00\x00";
    const bytes = try linkComponent(testing.allocator, core, .{
        .exec_model = .reactor,
        .wit_source =
        \\package t:t;
        \\interface i { g: func(a: option<tuple<u8, char>>); }
        \\world w { import i; }
        ,
    });
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(bytes, arena.allocator());
    for (component.core_instances) |instance| {
        if (instance == .instantiate and instance.instantiate.module_idx == 0) {
            try testing.expectEqual(1, instance.instantiate.args.len);
            try testing.expectEqualStrings("t:t/i", instance.instantiate.args[0].name);
        }
    }
}

test "linkComponent: functions of the world itself that cannot be linked" {
    const testing = std.testing;
    // Imports a function `f` from `$root`, and `proc_exit` from preview1, which selects the adapter.
    const root_import = "\x05$root\x01f\x00\x00";
    const preview1_import = "\x16wasi_snapshot_preview1\x09proc_exit\x00\x00";
    const types_section = "\x00asm\x01\x00\x00\x00" ++ "\x01\x05\x01\x60\x01\x7f\x00";
    for ([_][]const u8{
        types_section ++ "\x02\x0b\x01" ++ root_import,
        types_section ++ "\x02\x2e\x02" ++ root_import ++ preview1_import,
    }) |core| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var component_error: []const u8 = "";
        try testing.expectError(error.IncompleteWit, linkComponent(arena.allocator(), core, .{
            .exec_model = .reactor,
            .wit_source = "package t:t; world w { import g: func(a: u32); }",
            .component_error = &component_error,
        }));
        try testing.expectEqualStrings(
            "the program imports 'f' from the WIT world, but the world does not have it",
            component_error,
        );
    }
}

test "linkComponent: exports an interface with async functions and resources" {
    const testing = std.testing;
    // Imports `[task-return]f` and `[resource-drop]r` from `[export]t:t/e`, and exports `f`.
    const core = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x08\x02\x60\x01\x7f\x00\x60\x00\x00" ++
        "\x02\x41\x02\x0d[export]t:t/e\x0e[task-return]f\x00\x00\x0d[export]t:t/e\x10[resource-drop]r\x00\x00" ++
        "\x03\x02\x01\x01" ++
        "\x07\x20\x01\x1c[async-lift-stackful]t:t/e#f\x00\x02" ++
        "\x0a\x08\x01\x06\x00\x41\x00\x10\x00\x0b";
    const bytes = try linkComponent(testing.allocator, core, .{
        .exec_model = .reactor,
        .wasi_version = .p3,
        .wit_source =
        \\package t:t;
        \\interface e { resource r; f: async func() -> r; }
        \\world w { export e; }
        ,
    });
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(bytes, arena.allocator());
    const main = component.core_instances[component.core_instances.len - 1].instantiate;
    try testing.expectEqual(1, main.args.len);
    try testing.expectEqualStrings("[export]t:t/e", main.args[0].name);
    const funcs = component.core_instances[main.args[0].instance_idx].exports;
    try testing.expectEqual(2, funcs.len);
    try testing.expectEqualStrings("[resource-drop]r", funcs[0].name);
    try testing.expectEqualStrings("[task-return]f", funcs[1].name);
}

test "linkComponent: exports used types of a program that needs the adapter" {
    const testing = std.testing;
    // Imports `proc_exit` from preview1, which selects the adapter, and exports `f`.
    const core = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0a\x02\x60\x01\x7f\x00\x60\x01\x7f\x01\x7f" ++
        "\x02\x24\x01\x16wasi_snapshot_preview1\x09proc_exit\x00\x00" ++
        "\x03\x02\x01\x01" ++
        "\x05\x03\x01\x00\x01" ++
        "\x07\x14\x02\x06memory\x02\x00\x07t:t/e#f\x00\x01" ++
        "\x0a\x06\x01\x04\x00\x20\x00\x0b";
    const bytes = try linkComponent(testing.allocator, core, .{
        .exec_model = .reactor,
        .wit_source =
        \\package t:t;
        \\interface s { record p { x: s32 } type q = p; }
        \\interface e { use s.{q as r}; f: func(a: r) -> r; }
        \\world w { export e; }
        ,
    });
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const component = try loader.load(bytes, arena.allocator());
    const exports = component.components[component.components.len - 1].exports;
    try testing.expectEqual(2, exports.len);
    try testing.expectEqualStrings("r", exports[0].name);
    try testing.expectEqualStrings("f", exports[1].name);
}

test "linkComponent: imports of a program with the adapter for Preview 1 (#620)" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unknown = ", but this is neither in the WIT world nor a known built-in function";
    const wrong_type = " as (func (result i32)), but its type is (func (param i32))";
    const wrong_builtin = " as (func (result i32)), but its type is (func (param i32) (param i32))";
    const other_type = " as (func (result i32)), but the WIT world declares it as (func)";
    const wit_source = "package t:t; interface i { f: func(); } world w { import i; }";
    for ([_]struct { []const u8, []const u8, ?[]const u8, ?[]const u8 }{
        .{ "env", "foo", null, unknown },
        .{ "env", "foo", wit_source, unknown },
        .{ "[waitable-set]", "new", null, null },
        .{ "$root", "[waitable-set-new]", null, null },
        .{ "[waitable]", "join", null, wrong_builtin },
        .{ "wasi_snapshot_preview1", "proc_exit", null, wrong_type },
        .{ "t:t/i", "f", wit_source, other_type },
    }) |case| {
        const module, const name, const source, const message = case;
        const imports = [_]build_component.ExportTestImport{
            .{ .module = "t:t/i", .field = "f", .params = &.{}, .results = &.{} },
            .{ .module = "wasi_snapshot_preview1", .field = "proc_exit", .params = &.{.i32}, .results = &.{} },
            .{ .module = module, .field = name, .params = &.{}, .results = &.{.i32} },
        };
        const used_imports = if (source == null) imports[1..] else &imports;
        var core: []const u8 = try build_component.buildExportTestCoreWithOptions(arena, "package t:t; world w { }", "w", used_imports, &.{
            .{ .name = "cabi_realloc", .params = &@as([4]core_types.ValType, @splat(.i32)), .results = &.{.i32} },
        }, .{ .export_memory = true });
        core = try adapter.adapter.stripComponentTypeSections(arena, core);
        var actual: []const u8 = undefined;
        _ = linkComponent(arena, core, .{
            .exec_model = .reactor,
            .wit_source = source,
            .component_error = &actual,
        }) catch |err| switch (err) {
            error.UnsupportedImport, error.CoreImportSignatureMismatch => {
                const expected = try std.fmt.allocPrint(arena, "the program imports {s}'{s}' of '{s}'{s}", .{
                    if (module[0] == '[') "the built-in function " else "", name, module, message.?,
                });
                try testing.expectEqualStrings(expected, actual);
                continue;
            },
            else => return err,
        };
        try testing.expectEqual(null, message);
    }
}

test "linkComponent: WIT files that define a part of a WASI package" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct {
        /// Follows `package t:t;`.
        wit: []const u8,
        interface: []const u8 = "wasi:clocks/monotonic-clock@0.3.0",
        func: []const u8 = "get-resolution",
        world: []const u8 = "w",
        /// `linkComponent` succeeds if it is null.
        message: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .wit = "package wasi:clocks@0.3.0 { interface system-clock { } } world w { }" },
        .{ .wit = "package wasi:clocks@0.3.0 { interface types { type t = u64; type duration = t; } } world w { }" },
        .{ .wit = "package wasi:clocks@0.2.6 { interface monotonic-clock { } } world w { }" },
        .{ .wit = "package wasi:clocks { interface system-clock { } } world w { }" },
        .{ .wit = "package wasi:clocks@0.3.0 { interface system-clock { } } world w { include wasi:clocks/imports@0.3.0; }" },
        .{ .wit = "package wasi:clocks@0.3.0 { interface system-clock { } }", .world = "wasi:clocks/imports@0.3.0" },
        .{ .wit = "package t:u { interface i { } world v { import i; } }", .world = "t:u/v" },
        // Only other functions of the interface use the type.
        .{ .wit = "package wasi:clocks@0.3.0 { interface types { } } world w { }", .func = "now" },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface monotonic-clock { now: func() -> u64; } } world w { }",
            .message = "the program needs 'get-resolution' of 'wasi:clocks/monotonic-clock@0.3.0', but the WIT files define this interface without it; if they do not define the interface, the bundled one is used",
        },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface monotonic-clock { get-resolution: func() -> u32; } } world w { }",
            .message = "the program imports 'get-resolution' of 'wasi:clocks/monotonic-clock@0.3.0' as (func (result i64)), but the WIT world declares it as (func (result i32))",
        },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface types { } } world w { }",
            .message = "the program needs the bundled interface 'wasi:clocks/monotonic-clock@0.3.0', which uses the type 'duration' of 'wasi:clocks/types@0.3.0', but the WIT files define that interface without it",
        },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface types { type duration = u32; } } world w { }",
            .message = "the program needs the bundled interface 'wasi:clocks/monotonic-clock@0.3.0', which uses the type 'duration' of 'wasi:clocks/types@0.3.0', but the WIT files define it differently",
        },
        .{
            .wit = "package wasi:clocks { interface types { type duration = u64; } } world w { }",
            .message = "the program needs the bundled interface 'wasi:clocks/monotonic-clock@0.3.0', which uses the type 'duration' of 'wasi:clocks/types', but the WIT files define that package without a version",
        },
        .{
            .wit = "package wasi:clocks@0.3.9 { interface types { } } world w { }",
            .interface = "wasi:clocks/monotonic-clock@0.3.9",
            .message = "the program needs 'get-resolution' of 'wasi:clocks/monotonic-clock@0.3.9', but this interface is neither in the WIT files nor in the bundled WASI packages",
        },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface types { } } world w { import wasi:clocks/nope@0.3.0; }",
            .message = "w.wit:1:93: the interface 'wasi:clocks/nope@0.3.0', which world 'w' needs, is neither in the WIT files nor in the bundled WASI packages",
        },
        .{
            .wit = "package wasi:clocks@0.3.0 { interface types { } } world w { include wasi:clocks/nope@0.3.0; }",
            .message = "w.wit:1:94: the world 'wasi:clocks/nope@0.3.0' is neither in the WIT files nor in the bundled WASI packages",
        },
        .{
            .wit = "interface i { } world w { }",
            .interface = "t:t/i",
            .message = "the program needs 'get-resolution' of 't:t/i', but the WIT world does not import this interface",
        },
        .{
            .wit = "interface i { } world w { import i; }",
            .interface = "t:t/i",
            .message = "the program needs 'get-resolution' of 't:t/i', but this interface does not have it in the WIT world",
        },
        .{
            .wit = "interface a { } interface i { use a.{duration}; get-resolution: func() -> duration; } world w { import i; }",
            .interface = "t:t/i",
            .message = "w.wit:1:51: the interface 't:t/i' uses the type 'duration' of 't:t/a', but that interface does not have it",
        },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.wit});
        // The function as () -> i64. The import of preview1 selects the adapter.
        const import = try std.fmt.allocPrint(arena, "{c}{s}{c}{s}\x00\x00", .{
            @as(u8, @intCast(case.interface.len)), case.interface, @as(u8, @intCast(case.func.len)), case.func,
        });
        const preview1_import = "\x16wasi_snapshot_preview1\x09proc_exit\x00\x01";
        for ([_][]const u8{
            try std.fmt.allocPrint(arena, "\x01{s}", .{import}),
            try std.fmt.allocPrint(arena, "\x02{s}{s}", .{ import, preview1_import }),
        }, [_]bool{ false, true }) |imports, uses_adapter| {
            // The adapter needs more than the module has.
            if (uses_adapter and case.message == null) continue;
            const core = try std.fmt.allocPrint(arena, "{s}\x02{c}{s}", .{
                "\x00asm\x01\x00\x00\x00\x01\x09\x02\x60\x00\x01\x7e\x60\x01\x7f\x00",
                @as(u8, @intCast(imports.len)),
                imports,
            });
            var message: []const u8 = undefined;
            const result = linkComponent(arena, core, .{
                .exec_model = .reactor,
                .wasi_version = .p3,
                .wit_source = try wit.resolver.combineWitSources(arena, &.{.{
                    .path = "w.wit",
                    .text = try std.fmt.allocPrint(arena, "package t:t; {s}", .{case.wit}),
                }}),
                .wit_world = case.world,
                .component_error = &message,
            });
            if (case.message) |expected| {
                if (result) |_| return error.TestUnexpectedResult else |err| switch (err) {
                    error.IncompleteWit, error.CoreImportSignatureMismatch => {},
                    else => return err,
                }
                try testing.expectEqualStrings(expected, message);
                continue;
            }
            const component = try loader.load(try result, arena);
            for (component.imports) |item| {
                if (std.mem.eql(u8, item.name, case.interface)) break;
            } else return error.TestExpectedEqual;
        }
    }
}

test "WASI 0.3.0: encodeWorldFromSource and linkComponent P3 command" {
    const testing = std.testing;

    // 1. Encode bundled `wasi:cli/command@0.3.0` (both short and qualified world names).
    const cli_p3_payload = try encodeWorldFromSource(
        testing.allocator,
        bundled_wit.cli_command_0_3_0,
        "command",
    );
    defer testing.allocator.free(cli_p3_payload);
    try testing.expect(cli_p3_payload.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", cli_p3_payload[0..8]);

    var cli_p3_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer cli_p3_arena.deinit();
    const cli_p3_meta = try wit.metadata_decode.decode(cli_p3_arena.allocator(), cli_p3_payload);
    try testing.expect(cli_p3_meta.externs.len >= 2);

    const cli_p3_qual_payload = try encodeWorldFromSource(
        testing.allocator,
        bundled_wit.cli_command_0_3_0,
        "wasi:cli/command",
    );
    defer testing.allocator.free(cli_p3_qual_payload);
    try testing.expectEqualSlices(u8, cli_p3_payload, cli_p3_qual_payload);

    // 2. Minimal P3 command core module exporting `"memory"` (mem 0) +
    // `"wasi:cli/run@0.3.0#run"` (() -> i32).
    const pure_p3_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: () -> i32
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
        // function section: 1 defined func (type 0)
        0x03,
        0x02, 0x01, 0x00,
        // memory section: 1 memory (min 1 page)
        0x05, 0x03, 0x01, 0x00, 0x01,
        // export section: "memory" (mem 0) + "wasi:cli/run@0.3.0#run" (func 1)
        0x07, 35,   0x02, 6,    'm',  'e',  'm',  'o',
        'r',  'y',  0x02, 0x00, 22,   'w',  'a',  's',
        'i',  ':',  'c',  'l',  'i',  '/',  'r',  'u',
        'n',  '@',  '0',  '.',  '3',  '.',  '0',  '#',
        'r',  'u',  'n',  0x00, 0x00,
        // code section: i32.const 0; end
        0x0a, 0x06, 0x01,
        0x04, 0x00, 0x41, 0x00, 0x0b,
    };

    const p3_comp = try linkComponent(testing.allocator, &pure_p3_core, .{
        .wasi_version = .p3,
        .exec_model = .command,
    });
    defer testing.allocator.free(p3_comp);
    try testing.expect(p3_comp.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", p3_comp[0..8]);

    var p3_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer p3_arena.deinit();
    const p3_loaded = try loader.load(p3_comp, p3_arena.allocator());
    try testing.expectEqual(@as(usize, 0), p3_loaded.imports.len);
    try testing.expectEqual(@as(usize, 1), p3_loaded.exports.len);
}

test "WASI 0.3.0: custom WIT async world with record/variant/result, multi-task-return, and export param spill" {
    const testing = std.testing;

    const custom_wit =
        \\package example:custom-p3@0.1.0;
        \\
        \\interface host-ops {
        \\  record point {
        \\    x: s32,
        \\    y: s32,
        \\  }
        \\  variant op {
        \\    translate(point),
        \\    scale(s32),
        \\    negate,
        \\  }
        \\  async-combine6: async func(a: u32, b: u32, c: u32, d: u32, e: u32, f: u32) -> u32;
        \\}
        \\
        \\interface calc {
        \\  use host-ops.{point, op};
        \\  sync-add: func(a: u32, b: u32) -> u32;
        \\  async-add: async func(a: u32, b: u32) -> u32;
        \\  async-eval: async func(p: point, action: op) -> result<point, s32>;
        \\  async-sum17: async func(
        \\    p1: u32, p2: u32, p3: u32, p4: u32,
        \\    p5: u32, p6: u32, p7: u32, p8: u32,
        \\    p9: u32, p10: u32, p11: u32, p12: u32,
        \\    p13: u32, p14: u32, p15: u32, p16: u32,
        \\    p17: u32
        \\  ) -> u32;
        \\}
        \\
        \\world custom-p3 {
        \\  export calc;
        \\  import host-ops;
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    // Build a synthetic core module that imports:
    //   - "example:custom-p3/host-ops@0.1.0" "[async-lower]async-combine6": (i32) -> i32
    //   - "[export]example:custom-p3/calc@0.1.0" "[task-return]async-add": (i32) -> ()
    //   - "[export]example:custom-p3/calc@0.1.0" "[task-return]async-eval": (i32, i32, i32) -> ()
    //   - "[export]example:custom-p3/calc@0.1.0" "[task-return]async-sum17": (i32) -> ()
    // and exports:
    //   - "memory", "cabi_realloc"
    //   - "example:custom-p3/calc@0.1.0#sync-add": (i32, i32) -> i32
    //   - "example:custom-p3/calc@0.1.0#async-add": (i32, i32) -> i32
    //   - "example:custom-p3/calc@0.1.0#async-eval": (i32, i32, i32, i32, i32) -> i32
    //   - "example:custom-p3/calc@0.1.0#async-sum17": (i32) -> i32
    const H = struct {
        fn appendU32(a: Allocator, buf: *std.ArrayList(u8), v: u32) !void {
            var val = v;
            while (true) {
                var byte: u8 = @intCast(val & 0x7f);
                val >>= 7;
                if (val != 0) byte |= 0x80;
                try buf.append(a, byte);
                if (val == 0) break;
            }
        }
        fn appendStr(a: Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
            try appendU32(a, buf, @intCast(s.len));
            try buf.appendSlice(a, s);
        }
        fn appendSec(a: Allocator, out: *std.ArrayList(u8), id: u8, body: []const u8) !void {
            try out.append(a, id);
            try appendU32(a, out, @intCast(body.len));
            try out.appendSlice(a, body);
        }
    };

    var core = std.ArrayList(u8).empty;
    try core.appendSlice(ar, "\x00asm\x01\x00\x00\x00");

    // Section 1: Type section (8 func types)
    {
        var sec = std.ArrayList(u8).empty;
        try sec.appendSlice(ar, &.{
            8,
            0x60, 1, 0x7f, 1, 0x7f, // 0: (i32) -> i32
            0x60, 1, 0x7f, 0, // 1: (i32) -> ()
            0x60, 3, 0x7f, 0x7f, 0x7f, 0, // 2: (i32, i32, i32) -> ()
            0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f, // 3: (i32x4) -> i32
            0x60, 2, 0x7f, 0x7f, 1, 0x7f, // 4: (i32, i32) -> i32
            0x60, 2, 0x7f, 0x7f, 0, // 5: (i32, i32) -> ()
            0x60, 5, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0, // 6: (i32x5) -> ()
            0x60, 1, 0x7f, 0, // 7: (i32) -> ()
        });
        try H.appendSec(ar, &core, 1, sec.items);
    }

    // Section 2: Import section (4 func imports)
    {
        var sec = std.ArrayList(u8).empty;
        try H.appendU32(ar, &sec, 4);
        const imps = [_]struct { m: []const u8, f: []const u8, ty: u8 }{
            .{ .m = "example:custom-p3/host-ops@0.1.0", .f = "[async-lower]async-combine6", .ty = 4 },
            .{ .m = "[export]example:custom-p3/calc@0.1.0", .f = "[task-return]async-add", .ty = 1 },
            .{ .m = "[export]example:custom-p3/calc@0.1.0", .f = "[task-return]async-eval", .ty = 2 },
            .{ .m = "[export]example:custom-p3/calc@0.1.0", .f = "[task-return]async-sum17", .ty = 1 },
        };
        for (imps) |im| {
            try H.appendStr(ar, &sec, im.m);
            try H.appendStr(ar, &sec, im.f);
            try sec.appendSlice(ar, &.{ 0x00, im.ty });
        }
        try H.appendSec(ar, &core, 2, sec.items);
    }

    // Section 3: Function section (5 defined funcs: indices 4..8)
    try H.appendSec(ar, &core, 3, &.{ 5, 3, 4, 5, 6, 7 });

    // Section 5: Memory section (1 memory, min 1 page)
    try H.appendSec(ar, &core, 5, &.{ 1, 0x00, 1 });

    // Section 7: Export section
    {
        var sec = std.ArrayList(u8).empty;
        try H.appendU32(ar, &sec, 6);
        try H.appendStr(ar, &sec, "memory");
        try sec.appendSlice(ar, &.{ 0x02, 0 });
        const exps = [_]struct { n: []const u8, idx: u8 }{
            .{ .n = "cabi_realloc", .idx = 4 },
            .{ .n = "example:custom-p3/calc@0.1.0#sync-add", .idx = 5 },
            .{ .n = "[async-lift-stackful]example:custom-p3/calc@0.1.0#async-add", .idx = 6 },
            .{ .n = "[async-lift-stackful]example:custom-p3/calc@0.1.0#async-eval", .idx = 7 },
            .{ .n = "[async-lift-stackful]example:custom-p3/calc@0.1.0#async-sum17", .idx = 8 },
        };
        for (exps) |ex| {
            try H.appendStr(ar, &sec, ex.n);
            try sec.appendSlice(ar, &.{ 0x00, ex.idx });
        }
        try H.appendSec(ar, &core, 7, sec.items);
    }

    // Section 10: realloc + sync result, then three stackful bodies that call task.return.
    {
        var sec = std.ArrayList(u8).empty;
        try H.appendU32(ar, &sec, 5);
        try sec.appendSlice(ar, &.{ 4, 0, 0x41, 0x00, 0x0b });
        try sec.appendSlice(ar, &.{ 4, 0, 0x41, 0x00, 0x0b });
        try sec.appendSlice(ar, &.{ 6, 0, 0x41, 0x00, 0x10, 0x01, 0x0b });
        try sec.appendSlice(ar, &.{ 10, 0, 0x41, 0x00, 0x41, 0x00, 0x41, 0x00, 0x10, 0x02, 0x0b });
        try sec.appendSlice(ar, &.{ 6, 0, 0x41, 0x00, 0x10, 0x03, 0x0b });
        try H.appendSec(ar, &core, 10, sec.items);
    }

    const comp_bytes = try linkComponent(testing.allocator, core.items, .{
        .wasi_version = .p3,
        .exec_model = .reactor,
        .wit_source = custom_wit,
        .wit_world = "custom-p3",
    });
    defer testing.allocator.free(comp_bytes);

    try testing.expect(comp_bytes.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", comp_bytes[0..8]);

    const loaded = try loader.load(comp_bytes, ar);
    try testing.expectEqual(@as(usize, 1), loaded.imports.len);
    try testing.expectEqualStrings("example:custom-p3/host-ops@0.1.0", loaded.imports[0].name);
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try testing.expectEqualStrings("example:custom-p3/calc@0.1.0", loaded.exports[0].name);
}

test "optimizeCoreModule + linkComponent: prunes dead stubs and folds constants in WASI P2 component" {
    const testing = std.testing;

    // Core P2 command module with 6 dead `(func unreachable)` stubs (indices 0..5)
    // and exported `wasi:cli/run@0.2.6#run` at index 6 containing foldable constants:
    // `(i32.sub (i32.add (i32.const 10) (i32.const 20)) (i32.const 30))` -> `i32.const 0`.
    const unopt_core = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: 2 types: 0 = () -> (), 1 = () -> i32
        0x01, 0x08, 0x02, 0x60, 0x00, 0x00, 0x60, 0x00,
        0x01, 0x7f,
        // function section: 7 funcs (types 0x6, 1)
        0x03, 0x08, 0x07, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x01,
        // memory section: 1 memory (min 1 page)
        0x05, 0x03, 0x01, 0x00,
        0x01,
        // export section: "memory" (mem 0) + "wasi:cli/run@0.2.6#run" (func 6)
        0x07, 35,   0x02, 6,    'm',  'e',  'm',
        'o',  'r',  'y',  0x02, 0x00, 22,   'w',  'a',
        's',  'i',  ':',  'c',  'l',  'i',  '/',  'r',
        'u',  'n',  '@',  '0',  '.',  '2',  '.',  '6',
        '#',  'r',  'u',  'n',  0x00, 0x06,
        // code section: 6 dead unreachable bodies + 1 foldable body
        0x0a, 36,
        0x07,
        0x03, 0x00, 0x00, 0x0b, // func 0: unreachable; end
        0x03, 0x00, 0x00, 0x0b, // func 1: unreachable; end
        0x03, 0x00, 0x00, 0x0b, // func 2: unreachable; end
        0x03, 0x00, 0x00, 0x0b, // func 3: unreachable; end
        0x03, 0x00, 0x00, 0x0b, // func 4: unreachable; end
        0x03, 0x00, 0x00, 0x0b, // func 5: unreachable; end
        0x0a, 0x00, 0x41, 10,
        0x41, 20,   0x6a, 0x41,
        30, 0x6b, 0x0b, // func 6: (10 + 20) - 30
    };

    const unopt_comp = try linkComponent(testing.allocator, &unopt_core, .{
        .exec_model = .command,
    });
    defer testing.allocator.free(unopt_comp);

    const opt_core = try optimizeCoreModule(testing.allocator, &unopt_core, .{
        .custom_sections = .preserve,
    });
    defer testing.allocator.free(opt_core);
    try testing.expect(opt_core.len < unopt_core.len);

    var opt_mod = try binary.reader.readModule(testing.allocator, opt_core);
    defer opt_mod.deinit();
    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 0x00, 0x0b }, opt_mod.funcs.items[0].code_bytes);

    const opt_comp = try linkComponent(testing.allocator, opt_core, .{
        .exec_model = .command,
    });
    defer testing.allocator.free(opt_comp);

    try testing.expect(opt_comp.len > 8);
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", opt_comp[0..8]);
    try testing.expect(opt_comp.len < unopt_comp.len);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try loader.load(opt_comp, arena.allocator());
    try testing.expectEqual(@as(usize, 0), loaded.imports.len);
    try testing.expectEqual(@as(usize, 1), loaded.exports.len);
}
