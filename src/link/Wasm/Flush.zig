//! Temporary, dynamically allocated structures used only during flush.
//! Could be constructed fresh each time, or kept around between updates to reduce heap allocations.

const Flush = @This();
const Wasm = @import("../Wasm.zig");
const Lto = @import("Lto.zig");
const Object = @import("Object.zig");
const Report = @import("Report.zig");
const CustomSections = @import("CustomSections.zig");
const Optimizer = Wasm.component.Optimizer;
const MergedStrings = @import("MergedStrings.zig");
const Compilation = @import("../../Compilation.zig");
const Zcu = @import("../../Zcu.zig");
const Alignment = Wasm.Alignment;
const String = Wasm.String;
const InternPool = @import("../../InternPool.zig");
const Mir = @import("../../codegen/wasm/Mir.zig");

const build_options = @import("build_options");

const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const leb = std.leb;
const log = std.log.scoped(.link);
const assert = std.debug.assert;
const ArrayList = std.ArrayList;

/// Ordered list of data segments that will appear in the final binary.
/// When sorted, to-be-merged segments will be made adjacent.
/// Values are virtual address.
data_segments: std.array_hash_map.Auto(Wasm.DataSegmentId, u64) = .empty,
/// Each time a `data_segment` offset equals zero it indicates a new group, and
/// the next element in this array will contain the total merged segment size.
/// Value is the virtual memory address of the end of the segment.
data_segment_groups: ArrayList(DataSegmentGroup) = .empty,

binary_bytes: ArrayList(u8) = .empty,
missing_exports: std.array_hash_map.Auto(String, void) = .empty,
function_imports: std.array_hash_map.Auto(String, Wasm.FunctionImportId) = .empty,
intrinsic_function_imports: std.array_hash_map.Auto(String, Wasm.FunctionType.Index) = .empty,
/// Symbols that are not in the table of their imports, because the symbol in the value is the same import.
merged_imports: std.array_hash_map.Auto(String, String) = .empty,
/// Function aliases emitted after function symbols.
function_export_symbols: std.array_hash_map.Auto(String, FunctionExportSymbol) = .empty,
global_imports: std.array_hash_map.Auto(String, Wasm.GlobalImportId) = .empty,
tag_imports: std.array_hash_map.Auto(String, Wasm.TagImport.Index) = .empty,
data_imports: std.array_hash_map.Auto(String, Wasm.DataImportId) = .empty,
/// Data aliases emitted after data symbols.
data_exports: std.array_hash_map.Auto(String, DataExportSymbol) = .empty,

indirect_function_table: std.array_hash_map.Auto(Wasm.OutputFunctionIndex, void) = .empty,
/// The addresses that position-independent code gets from the dynamic linker. In the output, these
/// imports follow after `global_imports`.
got_imports: std.array_hash_map.Auto(Wasm.GotGlobal, void) = .empty,
/// Functions that are exported with a wrapper that runs constructors and destructors. The
/// wrappers follow after `Wasm.functions` in the output, in this order.
command_exports: std.array_hash_map.Auto(Wasm.FunctionIndex, void) = .empty,
called_intrinsics: std.EnumSet(Mir.Intrinsic) = .empty,
sorted_init_funcs: std.ArrayList(Wasm.InitFunc) = .empty,
/// Calls that objects make with another type than that of the function, and what they call instead.
mismatched_calls: std.array_hash_map.Auto(ObjectCall, Wasm.FunctionImport.Resolution) = .empty,
/// The same for calls of externs in the Zcu.
mismatched_externs: std.array_hash_map.Auto(InternPool.Nav.Index, Wasm.FunctionImport.Resolution) = .empty,
/// Features that the objects in the output use and that are not CPU features that wazig knows.
other_features: std.array_hash_map.Auto(String, void) = .empty,

/// A subset of the full interned function type list created only during flush.
func_types: std.array_hash_map.Auto(Wasm.FunctionType.Index, void) = .empty,

enum_tag_name_table: std.array_hash_map.Auto(InternPool.Index, u32) = .empty,

code_relocs: std.ArrayList(Relocation) = .empty,
data_relocs: std.ArrayList(Relocation) = .empty,

custom_sections: CustomSections = .{},
merged_strings: MergedStrings = .{},
/// Functions with more locals than engines accept. `compactLastFunction` changed their code.
large_functions: std.ArrayList(Wasm.FunctionIndex) = .empty,

/// For debug purposes only.
memory_layout_finished: bool = false,

virtual_addrs: VirtualAddrs = undefined,
/// The largest alignment of all data.
max_alignment: Alignment = .@"1",
/// In a position-independent module, all data from this address on is zero.
zero_start: u64 = 0,
zero_end: u64 = 0,

/// An object calls a function always with the same type.
const ObjectCall = extern struct {
    object: Wasm.ObjectIndex,
    symbol_name: String,
};

/// Index into `func_types`.
pub const FuncTypeIndex = enum(u32) {
    _,

    pub fn fromTypeIndex(i: Wasm.FunctionType.Index, f: *const Flush) FuncTypeIndex {
        return @fromBackingInt(@intCast(f.func_types.getIndex(i).?));
    }
};

/// Index into SYMTAB_FUNCTION.
const FunctionSymbolIndex = enum(u32) {
    _,

    fn fromOutputFunctionIndex(i: Wasm.OutputFunctionIndex) FunctionSymbolIndex {
        return @fromBackingInt(@backingInt(i));
    }

    fn fromObjectFunctionHandlingWeak(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromObjectFunctionHandlingWeak(wasm, index));
    }

    fn fromObjectFunction(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromObjectFunction(wasm, index));
    }

    fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromIpNav(wasm, nav_index));
    }

    fn fromTagIndexType(wasm: *const Wasm, ip_index: InternPool.Index) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromTagIndexType(wasm, ip_index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) FunctionSymbolIndex {
        const f = &wasm.flush_buffer;
        if (f.function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (f.intrinsic_function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.function_imports.entries.len + i,
        ));
        if (f.function_export_symbols.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                wasm.functions.entries.len + i,
        ));
        return fromOutputFunctionIndex(.fromSymbolName(wasm, name));
    }

    fn outputFunction(i: FunctionSymbolIndex, wasm: *const Wasm) Wasm.OutputFunctionIndex {
        const f = &wasm.flush_buffer;
        const first_export = f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
            wasm.functions.entries.len;
        if (@backingInt(i) < first_export) return @fromBackingInt(@backingInt(i));
        return .fromFunctionIndex(wasm, f.function_export_symbols.values()[@backingInt(i) - first_export].function_index);
    }
};

/// Index into SYMTAB_DATA.
pub const DataSymbolIndex = enum(u32) {
    _,

    fn fromOutputDataIndex(i: Wasm.OutputDataIndex) DataSymbolIndex {
        return @fromBackingInt(@backingInt(i));
    }

    fn fromResolution(wasm: *const Wasm, resolution: Wasm.ObjectDataImport.Resolution) DataSymbolIndex {
        return fromOutputDataIndex(Wasm.OutputDataIndex.fromResolution(wasm, resolution).?);
    }

    fn fromObjectData(wasm: *const Wasm, index: Wasm.ObjectData.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromObjectData(wasm, index));
    }

    fn fromUav(wasm: *const Wasm, ip_index: InternPool.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromUav(wasm, ip_index));
    }

    fn fromNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromNav(wasm, nav_index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) DataSymbolIndex {
        return fromSymbolNameOptional(wasm, name).?;
    }

    pub fn fromSymbolNameOptional(wasm: *const Wasm, name: String) ?DataSymbolIndex {
        const f = &wasm.flush_buffer;
        if (f.data_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (f.data_exports.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.data_imports.entries.len + wasm.datas.entries.len + i,
        ));
        const resolution = wasm.dataResolutionByName(name) orelse return null;
        return fromOutputDataIndex(Wasm.OutputDataIndex.fromResolution(wasm, resolution) orelse return null);
    }

    /// Returns null if the symbol is undefined.
    fn address(i: DataSymbolIndex, wasm: *const Wasm) ?u64 {
        const f = &wasm.flush_buffer;
        const datas = wasm.datas.keys();
        const defined = std.math.sub(u32, @backingInt(i), @intCast(f.data_imports.entries.len)) catch return null;
        return dataAddress(wasm, if (defined < datas.len)
            datas[defined]
        else
            f.data_exports.values()[defined - datas.len].resolution);
    }
};

/// Index into `indirect_function_table`.
const IndirectFunctionTableIndex = enum(u32) {
    _,

    fn fromObjectFunctionHandlingWeak(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromObjectFunctionHandlingWeak(wasm, index));
    }

    fn fromObjectFunction(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromObjectFunction(wasm, index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromSymbolName(wasm, name));
    }

    fn fromOutputFunctionIndex(f: *const Flush, i: Wasm.OutputFunctionIndex) IndirectFunctionTableIndex {
        return @fromBackingInt(@intCast(f.indirect_function_table.getIndex(i).?));
    }

    fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromIpNav(wasm, nav_index));
    }

    fn toAbi(i: IndirectFunctionTableIndex, wasm: *const Wasm) u32 {
        return wasm.functionTableBase() + @backingInt(i);
    }
};

/// The index of the first symbol of each kind.
pub const SymbolTableOffsets = struct {
    function: u32,
    data: u32,
    global: u32,
    tag: u32,
    section: u32,
    table: u32,

    pub const zero: SymbolTableOffsets = .{
        .function = 0,
        .data = 0,
        .global = 0,
        .tag = 0,
        .section = 0,
        .table = 0,
    };
};

const FunctionExportSymbol = struct {
    function_index: Wasm.FunctionIndex,
    flags: Wasm.SymbolFlags,
};

const DataExportSymbol = struct {
    resolution: Wasm.ObjectDataImport.Resolution,
    flags: Wasm.SymbolFlags,
};

const Relocation = struct {
    tag: Object.RelocationType,
    offset: u32,
    pointee: Pointee,
    addend: i64,

    const Pointee = union(enum) {
        data: DataSymbolIndex,
        type_index: FuncTypeIndex,
        section: Wasm.ObjectSectionIndex,
        function: FunctionSymbolIndex,
        function_symbol: String,
        global: Wasm.GlobalIndex,
        got_data: struct { symbol: DataSymbolIndex, import: Wasm.GlobalIndex },
        got_function: struct { symbol: FunctionSymbolIndex, import: Wasm.GlobalIndex },
        tag: Wasm.TagIndex,
        table: Wasm.TableIndex,
    };

    fn outputFunction(r: Relocation, wasm: *const Wasm) Wasm.OutputFunctionIndex {
        const symbol: FunctionSymbolIndex = switch (r.pointee) {
            .function => |symbol| symbol,
            .function_symbol => |name| .fromSymbolName(wasm, name),
            else => unreachable,
        };
        return symbol.outputFunction(wasm);
    }

    /// Returns null if the function is weak and undefined.
    fn tableIndex(r: Relocation, wasm: *const Wasm) ?IndirectFunctionTableIndex {
        const i = wasm.flush_buffer.indirect_function_table.getIndex(r.outputFunction(wasm)) orelse return null;
        return @fromBackingInt(@intCast(i));
    }
};

const DataSegmentGroup = struct {
    first_segment: Wasm.DataSegmentId,
    end_addr: u64,
};

pub fn clear(f: *Flush) void {
    f.data_segments.clearRetainingCapacity();
    f.merged_strings.clear();
    f.data_segment_groups.clearRetainingCapacity();
    f.binary_bytes.clearRetainingCapacity();
    f.intrinsic_function_imports.clearRetainingCapacity();
    f.merged_imports.clearRetainingCapacity();
    f.function_export_symbols.clearRetainingCapacity();
    f.data_exports.clearRetainingCapacity();
    f.indirect_function_table.clearRetainingCapacity();
    f.got_imports.clearRetainingCapacity();
    f.command_exports.clearRetainingCapacity();
    f.called_intrinsics = .empty;
    f.sorted_init_funcs.clearRetainingCapacity();
    f.mismatched_calls.clearRetainingCapacity();
    f.mismatched_externs.clearRetainingCapacity();
    f.other_features.clearRetainingCapacity();
    f.func_types.clearRetainingCapacity();
    f.enum_tag_name_table.clearRetainingCapacity();
    f.code_relocs.clearRetainingCapacity();
    f.data_relocs.clearRetainingCapacity();
    f.large_functions.clearRetainingCapacity();
    f.memory_layout_finished = false;
    f.virtual_addrs = undefined;
    f.max_alignment = .@"1";
    f.zero_start = 0;
    f.zero_end = 0;
}

pub fn deinit(f: *Flush, gpa: Allocator) void {
    f.data_segments.deinit(gpa);
    f.data_segment_groups.deinit(gpa);
    f.binary_bytes.deinit(gpa);
    f.missing_exports.deinit(gpa);
    f.function_imports.deinit(gpa);
    f.intrinsic_function_imports.deinit(gpa);
    f.merged_imports.deinit(gpa);
    f.function_export_symbols.deinit(gpa);
    f.global_imports.deinit(gpa);
    f.tag_imports.deinit(gpa);
    f.data_imports.deinit(gpa);
    f.data_exports.deinit(gpa);
    f.indirect_function_table.deinit(gpa);
    f.got_imports.deinit(gpa);
    f.command_exports.deinit(gpa);
    f.sorted_init_funcs.deinit(gpa);
    f.mismatched_calls.deinit(gpa);
    f.mismatched_externs.deinit(gpa);
    f.other_features.deinit(gpa);
    f.func_types.deinit(gpa);
    f.enum_tag_name_table.deinit(gpa);
    f.code_relocs.deinit(gpa);
    f.data_relocs.deinit(gpa);
    f.custom_sections.deinit(gpa);
    f.merged_strings.deinit(gpa);
    f.large_functions.deinit(gpa);
    f.* = undefined;
}

pub fn globalImportsLen(f: *const Flush) usize {
    return f.global_imports.entries.len + f.got_imports.entries.len;
}

pub fn finish(f: *Flush, wasm: *Wasm) !void {
    const comp = wasm.base.comp;
    const io = comp.io;
    const shared_memory = comp.config.shared_memory;
    const diags = &comp.link_diags;
    const gpa = comp.gpa;
    const import_memory = wasm.importsMemory();
    const export_memory = comp.config.export_memory;
    const target = &comp.root_mod.resolved_target.result;
    const is64 = switch (target.cpu.arch) {
        .wasm32 => false,
        .wasm64 => true,
        else => unreachable,
    };
    const is_obj = wasm.base.isRelocatable();
    const allow_undefined = is_obj or wasm.import_symbols or
        (wasm.pic != .none and wasm.options.unresolved_symbols == .import_dynamic);
    const import_functions = allow_undefined or wasm.options.importsUndefinedFunctions();
    const has_tls = comp.config.shared_memory or wasm.hasCooperativeTls();
    const zcu_references = if (comp.zcu) |zcu| try zcu.resolveReferences() else null;

    if (wasm.table_base) |table_base| {
        if (table_base > std.math.maxInt(u32)) {
            diags.addError("table base value {d} exceeds maximum {d}", .{
                table_base, std.math.maxInt(u32),
            });
            return error.AlreadyReported;
        }
    }

    const entry_name = if (wasm.entry_resolution == .unresolved) wasm.entry_name else .none;
    var has_indirect_call = false;

    if (comp.zcu) |zcu| {
        const ip: *const InternPool = &zcu.intern_pool; // No mutations allowed!
        const function_imports_start = wasm.function_imports.entries.len;
        const global_imports_start = wasm.global_imports.entries.len;
        const tag_imports_start = wasm.tag_imports.entries.len;
        const data_imports_start = wasm.data_imports.entries.len;
        const zcu_funcs_end: usize = wasm.zcu_funcs.entries.len;

        for (zcu.global_assembly.values()) |asm_source| {
            var line_it = mem.tokenizeAny(u8, asm_source, "\r\n");
            while (line_it.next()) |raw_line| {
                const uncommented = if (mem.findScalar(u8, raw_line, '#')) |idx| raw_line[0..idx] else raw_line;
                const line = mem.trim(u8, uncommented, " \t");
                const prefix = ".globaltype";
                if (!mem.startsWith(u8, line, prefix)) continue;
                const after_prefix = line[prefix.len..];
                if (after_prefix.len == 0 or (after_prefix[0] != ' ' and after_prefix[0] != '\t')) continue;
                var part_it = mem.splitScalar(u8, after_prefix, ',');
                const sym_part = mem.trim(u8, part_it.next() orelse continue, " \t");
                const type_part = mem.trim(u8, part_it.next() orelse continue, " \t");
                if (sym_part.len == 0 or type_part.len == 0) continue;
                const valtype = std.meta.stringToEnum(Wasm.Valtype3, type_part) orelse continue;
                const mut_part = if (part_it.next()) |p| mem.trim(u8, p, " \t") else "";
                const mutable = !mem.eql(u8, mut_part, "immutable");
                const sym_name = try wasm.internString(sym_part);
                try wasm.asm_globals.put(gpa, sym_name, .{
                    .valtype = valtype,
                    .mutable = mutable,
                });
            }
        }

        log.debug("total MIR instructions: {d}", .{wasm.mir_instructions.len});

        try wasm.functions.ensureUnusedCapacity(gpa, zcu_funcs_end);
        for (wasm.zcu_funcs.keys()[0..zcu_funcs_end], 0..) |ip_index, i| {
            if (is_obj or zcu_references.?.contains(.wrap(.{ .func = ip_index }))) {
                wasm.functions.putAssumeCapacity(.pack(wasm, .{ .zcu_func = @fromBackingInt(@intCast(i)) }), {});
            }
        }

        for (wasm.nav_exports.keys(), wasm.nav_exports.values()) |*nav_export, export_index| {
            if (wasm.zcu_overridden.contains(nav_export.name)) continue;
            if (ip.isFunctionType(ip.getNav(nav_export.nav_index).resolved.?.type)) {
                log.debug("flush export '{s}' nav={d}", .{ nav_export.name.slice(wasm), nav_export.nav_index });
                const function_index = Wasm.FunctionIndex.fromIpNav(wasm, nav_export.nav_index).?;
                const explicit = f.missing_exports.swapRemove(nav_export.name);
                const opts = export_index.ptr(zcu).opts;
                const is_hidden = !explicit and wasm.defaultExports() != .all and switch (opts.visibility) {
                    .hidden => true,
                    .default, .protected => false,
                };
                if (is_obj) try f.function_export_symbols.put(gpa, nav_export.name, .{
                    .function_index = function_index,
                    .flags = .{
                        .binding = switch (opts.linkage) {
                            .strong => .strong,
                            .weak => .weak,
                        },
                        .visibility_hidden = is_hidden,
                        .exported = !is_hidden,
                    },
                });
                if (is_hidden) {
                    try wasm.hidden_function_exports.put(gpa, nav_export.name, function_index);
                } else {
                    try wasm.function_exports.put(gpa, nav_export.name, function_index);
                }
                _ = f.function_imports.swapRemove(nav_export.name);

                if (nav_export.name.toOptional() == entry_name or
                    (entry_name == wasm.preloaded_strings.@"wasi:cli/run@0.2.6#run".toOptional() and
                        nav_export.name == wasm.preloaded_strings._start))
                {
                    wasm.entry_resolution = .fromIpNav(wasm, nav_export.nav_index);
                }
            } else {
                // data exports are linker symbols
                // explicit exports become address globals
                const explicit = f.missing_exports.swapRemove(nav_export.name);
                const opts = export_index.ptr(zcu).opts;
                const resolution: Wasm.ObjectDataImport.Resolution = .fromIpNav(wasm, nav_export.nav_index);
                try f.data_exports.put(gpa, nav_export.name, .{
                    .resolution = resolution,
                    .flags = .{
                        .binding = switch (opts.linkage) {
                            .strong => .strong,
                            .weak => .weak,
                        },
                        .visibility_hidden = !explicit and switch (opts.visibility) {
                            .default => false,
                            .hidden => true,
                            .protected => false,
                        },
                        .exported = explicit,
                        .tls = comp.config.any_non_single_threaded and
                            ip.getNav(nav_export.nav_index).resolved.?.@"threadlocal",
                    },
                });
                _ = f.data_imports.swapRemove(nav_export.name);
                const is_dynamic = wasm.defaultExports().contains(opts.visibility != .default);
                if ((explicit or is_dynamic) and !is_obj) {
                    const global_resolution: Wasm.GlobalImport.Resolution = .fromIpNav(
                        wasm,
                        nav_export.nav_index,
                    );
                    try wasm.globals.put(gpa, global_resolution, {});
                    try wasm.appendGlobalExportUnique(gpa, .{
                        .name = nav_export.name,
                        .resolution = global_resolution,
                    });
                }
            }
        }
        // handle exported values without navs
        for (wasm.uav_exports.keys(), wasm.uav_exports.values()) |uav_export, export_index| {
            assert(!ip.isFunctionType(ip.typeOf(uav_export.uav_index)));
            if (wasm.zcu_overridden.contains(uav_export.name)) continue;
            const explicit = f.missing_exports.swapRemove(uav_export.name);
            const opts = export_index.ptr(zcu).opts;
            const resolution: Wasm.ObjectDataImport.Resolution = .fromIpIndex(wasm, uav_export.uav_index);
            try f.data_exports.put(gpa, uav_export.name, .{
                .resolution = resolution,
                .flags = .{
                    .binding = switch (opts.linkage) {
                        .strong => .strong,
                        .weak => .weak,
                    },
                    .visibility_hidden = !explicit and switch (opts.visibility) {
                        .default => false,
                        .hidden => true,
                        .protected => false,
                    },
                    .exported = explicit,
                },
            });
            _ = f.data_imports.swapRemove(uav_export.name);
            const is_dynamic = wasm.defaultExports().contains(opts.visibility != .default);
            if ((explicit or is_dynamic) and !is_obj) {
                const global_resolution: Wasm.GlobalImport.Resolution = .fromIpIndex(
                    wasm,
                    uav_export.uav_index,
                );
                try wasm.globals.put(gpa, global_resolution, {});
                try wasm.appendGlobalExportUnique(gpa, .{
                    .name = uav_export.name,
                    .resolution = global_resolution,
                });
            }
        }

        {
            var i: usize = 0;
            while (i < f.function_imports.entries.len) {
                const symbol_name = f.function_imports.keys()[i];
                if (wasm.object_function_imports.getIndex(symbol_name)) |import_index_usize| {
                    const import_index: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(import_index_usize));
                    const import = import_index.value(wasm);
                    try wasm.markFunctionImport(symbol_name, import, import_index);
                    if (import.resolution != .unresolved) {
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    }
                }
                if (!is_obj) {
                    if (symbol_name == wasm.preloaded_strings.__wasm_init_memory) {
                        try wasm.functions.ensureUnusedCapacity(gpa, 1);
                        try wasm.addFunction(.__wasm_init_memory, &.{}, &.{});
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    } else if (symbol_name == wasm.preloaded_strings.__wasm_apply_global_tls_relocs) {
                        try wasm.functions.ensureUnusedCapacity(gpa, 1);
                        try wasm.addFunction(.__wasm_apply_global_tls_relocs, &.{}, &.{});
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    } else if (symbol_name == wasm.preloaded_strings.__wasm_call_ctors) {
                        try wasm.functions.ensureUnusedCapacity(gpa, 1);
                        try wasm.addFunction(.__wasm_call_ctors, &.{}, &.{});
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    } else if (symbol_name == wasm.preloaded_strings.__wasm_init_tls) {
                        try wasm.functions.ensureUnusedCapacity(gpa, 1);
                        try wasm.addFunction(.__wasm_init_tls, &.{if (is64) .i64 else .i32}, &.{});
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    }
                }
                i += 1;
            }
        }

        {
            var i: usize = 0;
            while (i < f.data_imports.entries.len) {
                const symbol_name = f.data_imports.keys()[i];
                if (wasm.object_data_imports.getIndex(symbol_name)) |import_index_usize| {
                    const import_index: Wasm.ObjectDataImport.Index = @fromBackingInt(@intCast(import_index_usize));
                    const import = import_index.value(wasm);
                    try wasm.markDataImport(symbol_name, import, import_index);
                    if (import.resolution != .unresolved) {
                        f.data_imports.swapRemoveAt(i);
                        continue;
                    }
                }
                if (!is_obj) if (try wasm.resolveSyntheticData(symbol_name)) |resolution| {
                    if (wasm.object_data_imports.getPtr(symbol_name)) |import| import.resolution = resolution;
                    f.data_imports.swapRemoveAt(i);
                    continue;
                };
                i += 1;
            }
        }

        if (wasm.error_name_table_ref_count > 0) {
            // Ensure Zcu error name structures are populated.
            const full_error_names = ip.global_error_set.getNamesFromMainThread();
            try wasm.error_name_offs.ensureTotalCapacity(gpa, full_error_names.len + 1);
            if (wasm.error_name_offs.items.len == 0) {
                // Dummy entry at index 0 to avoid a sub instruction at `@errorName` sites.
                wasm.error_name_offs.appendAssumeCapacity(0);
            }
            const new_error_names = full_error_names[wasm.error_name_offs.items.len - 1 ..];
            for (new_error_names) |error_name| {
                wasm.error_name_offs.appendAssumeCapacity(@intCast(wasm.error_name_bytes.items.len));
                const s: [:0]const u8 = error_name.toSlice(ip);
                try wasm.error_name_bytes.appendSlice(gpa, s[0 .. s.len + 1]);
            }
        }

        // Detect any intrinsics that were called; they need to have dependencies on the symbols marked.
        // Likewise detect `@tagName` calls so those functions can be included in the output and synthesized.
        // Note: `.call_tag_index` may append to `wasm.zcu_funcs` and reallocate its backing storage,
        // so index by integer rather than iterating over a pre-sliced `keys()`/`values()`.
        for (0..zcu_funcs_end) |func_idx| {
            const func_ip_index = wasm.zcu_funcs.keys()[func_idx];
            const zcu_func = wasm.zcu_funcs.values()[func_idx];
            if (!zcu_references.?.contains(.wrap(.{ .func = func_ip_index }))) continue;
            const func = zcu_func.function;
            const insts = wasm.mir_instructions.slice().subslice(func.instructions_off, func.instructions_len);
            for (insts.items(.tag), insts.items(.data)) |tag, *data| switch (tag) {
                .call_intrinsic => {
                    f.called_intrinsics.insert(data.intrinsic);
                    const symbol_name = try wasm.internString(@tagName(data.intrinsic));
                    if (Wasm.FunctionIndex.fromSymbolName(wasm, symbol_name) == null and
                        !f.function_imports.contains(symbol_name))
                    {
                        if (wasm.object_function_imports.getIndex(symbol_name)) |object_import_index| {
                            const i: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(object_import_index));
                            try wasm.markFunctionImport(symbol_name, i.value(wasm), i);
                            if (Wasm.FunctionIndex.fromSymbolName(wasm, symbol_name) == null) {
                                try f.function_imports.put(gpa, symbol_name, .fromObject(i, wasm));
                            }
                        } else if (is_obj) {
                            const gop = try f.intrinsic_function_imports.getOrPut(gpa, symbol_name);
                            if (!gop.found_existing) gop.value_ptr.* = try wasm.intrinsicFunctionType(data.intrinsic);
                        } else {
                            return diags.fail("missing compiler runtime intrinsic '{t}' (undefined linker symbol)", .{
                                data.intrinsic,
                            });
                        }
                    }
                },
                .call_indirect, .return_call_indirect => {
                    const fn_info = zcu.typeToFunc(.fromInterned(data.ip_index)).?;
                    const type_index = wasm.getExistingFunctionType(
                        fn_info.cc,
                        fn_info.param_types.get(ip),
                        .fromInterned(fn_info.return_type),
                        fn_info.is_var_args,
                    ).?;
                    try f.func_types.put(gpa, type_index, {});
                    has_indirect_call = true;
                },
                .call_tag_index => {
                    assert(ip.indexToKey(data.ip_index) == .enum_type);
                    const gop = try wasm.zcu_funcs.getOrPut(gpa, data.ip_index);
                    if (!gop.found_existing) {
                        const int_tag_ty = Zcu.Type.fromInterned(data.ip_index).backingIntType(zcu);
                        gop.value_ptr.* = .{ .tag_name = .{
                            .symbol_name = try wasm.internStringFmt("__zig_tag_index_{d}", .{data.ip_index}),
                            .type_index = try wasm.internFunctionType(.auto, &.{int_tag_ty.ip_index}, .u32, false),
                        } };
                    }
                    try wasm.functions.put(gpa, .fromZcuFunc(wasm, @fromBackingInt(@intCast(gop.index))), {});
                },
                .enum_tag_name_table_ref => {
                    assert(ip.indexToKey(data.ip_index) == .enum_type);
                    const gop = try f.enum_tag_name_table.getOrPut(gpa, data.ip_index);
                    if (!gop.found_existing) {
                        wasm.tag_name_table_ref_count += 1;
                        gop.value_ptr.* = @intCast(wasm.tag_name_offs.items.len);
                        const tag_names = ip.loadEnumType(data.ip_index).field_names;
                        for (tag_names.get(ip)) |tag_name| {
                            const slice = tag_name.toSlice(ip);
                            try wasm.tag_name_offs.append(gpa, @intCast(wasm.tag_name_bytes.items.len));
                            try wasm.tag_name_bytes.appendSlice(gpa, slice[0 .. slice.len + 1]);
                        }
                    }
                },
                .global_get, .global_set => {
                    const symbol_name = try wasm.internString(data.str.toSlice(ip));
                    if (symbol_name == wasm.preloaded_strings.__heap_base) {
                        if (is_obj) try f.global_imports.put(gpa, symbol_name, .__heap_base) else try wasm.globals.put(gpa, .__heap_base, {});
                    } else if (symbol_name == wasm.preloaded_strings.__heap_end) {
                        if (is_obj) try f.global_imports.put(gpa, symbol_name, .__heap_end) else try wasm.globals.put(gpa, .__heap_end, {});
                    } else if (symbol_name == wasm.preloaded_strings.__stack_pointer) {
                        if (is_obj or wasm.pic != .none) try f.global_imports.put(gpa, symbol_name, .__stack_pointer) else try wasm.globals.put(gpa, .__stack_pointer, {});
                    } else if (symbol_name == wasm.preloaded_strings.__tls_align) {
                        if (is_obj) try f.global_imports.put(gpa, symbol_name, .__tls_align) else try wasm.globals.put(gpa, .__tls_align, {});
                    } else if (symbol_name == wasm.preloaded_strings.__tls_base) {
                        if (is_obj) try f.global_imports.put(gpa, symbol_name, .__tls_base) else try wasm.globals.put(gpa, .__tls_base, {});
                    } else if (symbol_name == wasm.preloaded_strings.__tls_size) {
                        if (is_obj) try f.global_imports.put(gpa, symbol_name, .__tls_size) else try wasm.globals.put(gpa, .__tls_size, {});
                    } else if (wasm.asm_globals.getIndex(symbol_name)) |asm_global_index| {
                        const res: Wasm.GlobalImport.Resolution = .pack(wasm, .{
                            .asm_global = @fromBackingInt(@intCast(asm_global_index)),
                        });
                        try wasm.globals.put(gpa, res, {});
                    } else if (wasm.object_global_imports.getIndex(symbol_name)) |object_import_index| {
                        const i: Wasm.GlobalImport.Index = @fromBackingInt(@intCast(object_import_index));
                        try wasm.markGlobalImport(symbol_name, i.value(wasm), i);
                        if (i.value(wasm).resolution == .unresolved) {
                            try f.global_imports.put(gpa, symbol_name, .fromObject(i, wasm));
                        }
                    } else {
                        return diags.fail("undefined global symbol '{s}'", .{symbol_name.slice(wasm)});
                    }
                },
                else => continue,
            };
        }

        // marking above may discover additional imports
        try f.function_imports.ensureUnusedCapacity(gpa, wasm.function_imports.entries.len - function_imports_start);
        for (
            wasm.function_imports.keys()[function_imports_start..],
            wasm.function_imports.values()[function_imports_start..],
        ) |name, id| {
            if (!f.function_imports.contains(name) and Wasm.FunctionIndex.fromSymbolName(wasm, name) == null) {
                f.function_imports.putAssumeCapacity(name, id);
            }
        }

        try f.global_imports.ensureUnusedCapacity(gpa, wasm.global_imports.entries.len - global_imports_start);
        for (
            wasm.global_imports.keys()[global_imports_start..],
            wasm.global_imports.values()[global_imports_start..],
        ) |name, id| {
            if (!f.global_imports.contains(name)) f.global_imports.putAssumeCapacity(name, id);
        }

        try f.tag_imports.ensureUnusedCapacity(gpa, wasm.tag_imports.entries.len - tag_imports_start);
        for (
            wasm.tag_imports.keys()[tag_imports_start..],
            wasm.tag_imports.values()[tag_imports_start..],
        ) |name, id| {
            if (!f.tag_imports.contains(name)) f.tag_imports.putAssumeCapacity(name, id);
        }

        try f.data_imports.ensureUnusedCapacity(gpa, wasm.data_imports.entries.len - data_imports_start);
        for (
            wasm.data_imports.keys()[data_imports_start..],
            wasm.data_imports.values()[data_imports_start..],
        ) |name, id| {
            if (!f.data_imports.contains(name) and !f.data_exports.contains(name)) {
                f.data_imports.putAssumeCapacity(name, id);
            }
        }
    }

    try f.chooseImportTypes(wasm);
    try f.checkIntrinsicTypes(wasm);

    if (!is_obj) {
        if (!import_functions and wasm.pic == .none and wasm.options.unresolved_symbols != .report) {
            // Calls of these functions trap, and their address is null, as if they were weak. In a
            // position-independent module, the dynamic linker can still define them.
            for (wasm.object_function_imports.keys(), wasm.object_function_imports.values()) |name, *import| {
                if (!import.flags.alive or import.flags.binding == .weak or import.resolution != .unresolved) continue;
                const id = f.function_imports.get(name) orelse continue; // Zig code defines it.
                if (id.undefinedAllowed(wasm) or wasm.isAllowedUndefined(name)) continue;
                reportUndefined(wasm, import.source_location, "function", name);
                import.flags.binding = .weak;
                _ = f.function_imports.swapRemove(name);
            }
        }
        for (wasm.object_function_imports.keys(), wasm.object_function_imports.values(), 0..) |name, *import, i| {
            if (!import.flags.alive or import.flags.binding != .weak) continue;
            if (wasm.isDynamicSymbol(.{ .function_import = name })) continue;
            const has_export = wasm.function_exports.contains(name) or wasm.hidden_function_exports.contains(name);
            const has_strong_import = if (f.function_imports.get(name)) |id|
                id.flags(wasm).binding == .strong
            else
                false;
            if (has_export or has_strong_import) continue;
            if (import.resolution == .unresolved) {
                const import_index: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(i));
                try wasm.markFunctionImport(name, import, import_index);
                if (import.resolution == .unresolved) {
                    try wasm.resolveWeakFunctionStub(import);
                    if (import.flags.exported) {
                        try wasm.function_exports.put(
                            gpa,
                            name,
                            Wasm.FunctionIndex.fromResolution(wasm, import.resolution).?,
                        );
                    }
                }
            }
        }
    }

    if (wasm.pic != .none or wasm.importsData()) try f.resolveDynamicSymbols(wasm);
    if (is_obj) {
        for (wasm.got_globals.keys()) |got| try f.got_imports.put(gpa, got, {});
        if (comp.zcu != null and comp.root_mod.pic) for (wasm.zcu_externs.keys(), wasm.zcu_externs.values()) |nav_index, use| {
            const got = wasm.externGot(nav_index).?;
            if (got == .data_import or use.needs_address) try f.got_imports.put(gpa, got, {});
        };
    }

    // Everything is marked now, so this has the features of all objects in the output.
    const cpu_features = wasm.cpuFeatures();
    const has_mutable_globals = wasm.canShareMutableGlobals(cpu_features);

    if (!is_obj) {
        const stack_pointer = wasm.preloaded_strings.__stack_pointer;
        if (!has_mutable_globals and !wasm.isExportedByName(stack_pointer)) {
            // `--export-all` leaves it out, as with `wasm-ld`.
            _ = f.missing_exports.swapRemove(stack_pointer);
            if (wasm.object_global_imports.getPtr(stack_pointer)) |import| import.flags.exported = false;
        }

        // `markInputs` made a global for the address of each of these variables.
        var data_i: usize = 0;
        while (data_i < f.missing_exports.entries.len) {
            const name = f.missing_exports.keys()[data_i];
            if (wasm.got_globals.contains(.{ .data_export = name }) and wasm.dataResolutionByName(name) != null) {
                try exportObjectDataAddress(wasm, name);
                f.missing_exports.swapRemoveAt(data_i);
            } else data_i += 1;
        }

        if (wasm.pic == .none) try wasm.exportSyntheticObjectGlobals(gpa, &f.missing_exports);

        if (wasm.shouldExportStackPointer() and has_mutable_globals) {
            const sp_defined_by_object = if (wasm.object_global_imports.get(wasm.preloaded_strings.__stack_pointer)) |imp|
                imp.resolution != .unresolved and imp.resolution.unpack(wasm) == .object_global
            else
                false;
            if (!sp_defined_by_object) {
                try wasm.globals.put(gpa, .__stack_pointer, {});
                try wasm.appendGlobalExportUnique(gpa, .{
                    .name = wasm.preloaded_strings.__stack_pointer,
                    .resolution = .__stack_pointer,
                });
            }
        }

        var exp_i: usize = 0;
        while (exp_i < f.missing_exports.entries.len) {
            const exp_name = f.missing_exports.keys()[exp_i];

            const maybe_global_res: ?Wasm.GlobalImport.Resolution = if (exp_name == wasm.preloaded_strings.__tls_align)
                .__tls_align
            else if (exp_name == wasm.preloaded_strings.__tls_base)
                .__tls_base
            else if (exp_name == wasm.preloaded_strings.__tls_size)
                .__tls_size
            else if (wasm.pic != .none)
                null
            else if (exp_name == wasm.preloaded_strings.__heap_base)
                .__heap_base
            else if (exp_name == wasm.preloaded_strings.__heap_end)
                .__heap_end
            else if (exp_name == wasm.preloaded_strings.__stack_pointer)
                .__stack_pointer
            else if (wasm.asm_globals.getIndex(exp_name)) |asm_global_index|
                .pack(wasm, .{ .asm_global = @fromBackingInt(@intCast(asm_global_index)) })
            else
                null;

            if (maybe_global_res) |global_res| {
                try wasm.globals.put(gpa, global_res, {});
                try wasm.appendGlobalExportUnique(gpa, .{
                    .name = exp_name,
                    .resolution = global_res,
                });
                f.missing_exports.swapRemoveAt(exp_i);
                continue;
            }

            if (exp_name == wasm.preloaded_strings.__wasm_call_ctors) {
                try wasm.addFunction(.__wasm_call_ctors, &.{}, &.{});
                try wasm.function_exports.put(gpa, exp_name, Wasm.FunctionIndex.fromResolution(wasm, .__wasm_call_ctors).?);
                f.missing_exports.swapRemoveAt(exp_i);
                continue;
            } else if (exp_name == wasm.preloaded_strings.__wasm_init_memory) {
                try wasm.addFunction(.__wasm_init_memory, &.{}, &.{});
                try wasm.function_exports.put(gpa, exp_name, Wasm.FunctionIndex.fromResolution(wasm, .__wasm_init_memory).?);
                f.missing_exports.swapRemoveAt(exp_i);
                continue;
            } else if (has_tls and exp_name == wasm.preloaded_strings.__wasm_apply_global_tls_relocs) {
                try wasm.addFunction(.__wasm_apply_global_tls_relocs, &.{}, &.{});
                try wasm.function_exports.put(gpa, exp_name, Wasm.FunctionIndex.fromResolution(wasm, .__wasm_apply_global_tls_relocs).?);
                f.missing_exports.swapRemoveAt(exp_i);
                continue;
            } else if (has_tls and exp_name == wasm.preloaded_strings.__wasm_init_tls) {
                try wasm.addFunction(.__wasm_init_tls, &.{if (is64) .i64 else .i32}, &.{});
                try wasm.function_exports.put(gpa, exp_name, Wasm.FunctionIndex.fromResolution(wasm, .__wasm_init_tls).?);
                f.missing_exports.swapRemoveAt(exp_i);
                continue;
            }

            exp_i += 1;
        }
    }

    for (f.missing_exports.keys()) |exp_name| {
        if (wasm.exports_if_defined.contains(exp_name)) continue;
        // As in `wasm-ld`, the options for undefined symbols decide.
        if (is_obj) continue;
        switch (wasm.options.unresolved_symbols) {
            .report => {},
            .warn => if (!wasm.fatal_warnings) {
                std.log.warn("manually specified export name '{s}' undefined", .{exp_name.slice(wasm)});
                continue;
            },
            .ignore, .import_dynamic => continue,
        }
        diags.addError("manually specified export name '{s}' undefined", .{exp_name.slice(wasm)});
    }

    if (entry_name.unwrap()) |name| {
        if (wasm.entry_resolution == .unresolved and !is_obj and name == wasm.preloaded_strings.__wasm_call_ctors) {
            // A library that only has constructors to run.
            try wasm.addFunction(.__wasm_call_ctors, &.{}, &.{});
            try wasm.function_exports.put(gpa, name, Wasm.FunctionIndex.fromResolution(wasm, .__wasm_call_ctors).?);
            wasm.entry_resolution = .__wasm_call_ctors;
        }
        if (wasm.entry_resolution == .unresolved) {
            const is_optional = (target.os.tag == .wasip2 or target.os.tag == .wasip3) and
                comp.config.wasi_exec_model == .reactor and name == wasm.preloaded_strings._initialize;
            if (!is_optional and !wasm.hasOtherComponentEntry(name)) {
                var err = try diags.addErrorWithNotes(1);
                try err.addMsg("entry symbol '{s}' missing", .{name.slice(wasm)});
                err.addNote("'-fno-entry' suppresses this error", .{});
            }
        }
    }

    for (wasm.objects.items) |*object| {
        if (!object.is_included) continue;
        for (object.linking.unknown_features.items) |feature| {
            if (feature.prefix != .@"-") try f.other_features.put(gpa, feature.name, {});
        }
    }
    for ([_]Wasm.Feature.Tag{ .memory64, .@"shared-mem" }) |tag| {
        const is_used = for (wasm.objects.items) |*object| {
            if (!object.is_included) continue;
            const uses = for (object.features.slice(wasm)) |feature| {
                if (feature.tag == tag and feature.prefix != .@"-") break true;
            } else false;
            if (uses) break true;
        } else false;
        if (is_used) try f.other_features.put(gpa, try wasm.internString(@tagName(tag)), {});
    }
    for (wasm.objects.items) |*object| {
        if (object.is_included) object.checkFeatures(wasm, cpu_features, f.other_features.keys());
    }
    if (target.os.tag == .wasip3 and !is_obj) try f.reportSharedThreadLocals(wasm);

    try f.redirectMismatchedCalls(wasm);

    if (!import_functions) {
        for (f.function_imports.keys(), f.function_imports.values()) |name, function_import_id| {
            if (function_import_id.undefinedAllowed(wasm) or wasm.sharedFunction(name) != null) continue;
            if (wasm.isDynamicSymbol(.{ .function_import = name }) and function_import_id.flags(wasm).binding == .weak) continue;
            const src_loc = function_import_id.sourceLocation(wasm);
            reportUndefined(wasm, src_loc, "function", name);
        }
        for (f.got_imports.keys()) |got| switch (got) {
            .function_import => |name| {
                // The host may define all functions that only Zig code needs.
                const import_index = wasm.object_function_imports.getIndex(name) orelse continue;
                const id: Wasm.FunctionImportId = .fromObject(@fromBackingInt(@intCast(import_index)), wasm);
                if (id.undefinedAllowed(wasm) or id.flags(wasm).binding == .weak) continue;
                if (f.function_imports.contains(name)) continue; // Already reported.
                if (Wasm.FunctionIndex.fromSymbolName(wasm, name) != null or wasm.sharedFunction(name) != null) continue;
                reportUndefined(wasm, id.sourceLocation(wasm), "function", name);
            },
            else => {},
        };
    }
    if (!allow_undefined) {
        // A component can only import functions.
        const has_host = target.os.tag != .wasip2 and target.os.tag != .wasip3;
        for (f.global_imports.keys(), f.global_imports.values()) |name, global_import_id| {
            if (wasm.pic != .none and Wasm.GlobalImportId.fromDynamicLinker(wasm, name) != null) continue;
            if (has_host and wasm.isFromHost(global_import_id.flags(wasm), global_import_id.moduleName(wasm))) continue;
            const src_loc = global_import_id.sourceLocation(wasm);
            reportUndefined(wasm, src_loc, "global", name);
        }
        for (f.tag_imports.keys(), f.tag_imports.values()) |name, tag_import_id| {
            const import = tag_import_id.value(wasm);
            if (has_host and wasm.isFromHost(import.flags, import.module_name)) continue;
            reportUndefined(wasm, import.source_location, "tag", name);
        }
        for (wasm.table_imports.keys(), wasm.table_imports.values()) |name, table_import_id| {
            if (wasm.import_table and name == wasm.preloaded_strings.__indirect_function_table) continue;
            const import = table_import_id.value(wasm);
            if (has_host and wasm.isFromHost(import.flags, import.module_name.toOptional())) continue;
            reportUndefined(wasm, import.source_location, "table", name);
        }
        for (f.data_imports.keys(), f.data_imports.values()) |name, data_import_id| {
            if (wasm.definesSharedData(name) or f.got_imports.contains(.{ .data_import = name })) continue;
            const src_loc = data_import_id.sourceLocation(wasm);
            // Something else can define it, but this code expects to know the address already.
            if (wasm.importsData()) switch (data_import_id.unpack(wasm)) {
                .object_data_import => src_loc.addError(wasm, "undefined data: {f}; recompile with -fPIC to import it", .{name.fmtSymbol(wasm)}),
                .zcu_import => src_loc.addUndefinedError(wasm, "data", name),
            } else reportUndefined(wasm, src_loc, "data", name);
        }
    }

    if (!is_obj) {
        try f.checkTlsAccesses(wasm, allow_undefined);
        if (!has_mutable_globals and wasm.options.check_features) f.reportMutableGlobals(wasm);
    }
    checkRelativeAccesses(wasm);

    var object_exports = try ObjectExports.init(gpa, wasm);
    defer object_exports.deinit(gpa);
    var function_exports = try mergeFunctionExports(wasm, &object_exports);
    defer function_exports.deinit(gpa);

    if (diags.hasErrors()) return error.AlreadyReported;

    if (!is_obj) try f.mergeImports(wasm);

    if (is_obj) {
        var primary_names: std.StringHashMapUnmanaged(void) = .empty;
        defer primary_names.deinit(gpa);
        for (wasm.functions.keys()) |resolution| {
            // A local function can have the same name as a global one.
            if (resolution.flags(wasm).binding == .local) continue;
            if (resolution.name(wasm)) |name| try primary_names.put(gpa, name, {});
        }
        for (wasm.object_function_imports.keys(), wasm.object_function_imports.values()) |name, import| {
            if (import.resolution == .unresolved or import.resolution.unpack(wasm) != .object_function) continue;
            const function_index = Wasm.FunctionIndex.fromResolution(wasm, import.resolution) orelse continue;
            if (primary_names.contains(name.slice(wasm))) continue;
            try f.function_export_symbols.put(gpa, name, .{
                .function_index = function_index,
                .flags = import.flags,
            });
        }
    }

    // Merge indirect function tables.
    try f.indirect_function_table.ensureUnusedCapacity(gpa, wasm.zcu_indirect_function_set.entries.len +
        wasm.object_indirect_function_import_set.entries.len + wasm.object_indirect_function_set.entries.len);
    // This one goes first so the indexes can be stable for MIR lowering.
    for (wasm.zcu_indirect_function_set.keys()) |nav_index| {
        if (wasm.isNullFunctionNav(nav_index)) continue;
        if (wasm.navGotImport(nav_index) != null) continue;
        const out_index = Wasm.OutputFunctionIndex.fromIpNavOptional(wasm, nav_index) orelse continue;
        f.indirect_function_table.putAssumeCapacity(out_index, {});
    }
    for (wasm.object_indirect_function_import_set.keys()) |symbol_name| {
        if (wasm.isUndefinedWeakFunction(symbol_name)) continue;
        const got: Wasm.GotGlobal = .{ .function_import = symbol_name };
        if (wasm.isDynamicSymbol(got) and !wasm.relative_accesses.contains(got)) continue;
        f.indirect_function_table.putAssumeCapacity(.fromSymbolName(wasm, symbol_name), {});
    }
    for (wasm.object_indirect_function_set.keys()) |object_function_index|
        f.indirect_function_table.putAssumeCapacity(.fromObjectFunction(wasm, object_function_index), {});

    try f.sorted_init_funcs.ensureUnusedCapacity(gpa, wasm.object_init_funcs.items.len);
    for (wasm.linked_objects.items) |index| {
        const object = index.ptr(wasm);
        if (!object.is_included) continue;
        for (wasm.object_init_funcs.items[object.init_funcs.off..][0..object.init_funcs.len]) |init_func| {
            if (init_func.isDiscarded(wasm)) continue;
            if (init_func.functionType(wasm).params.slice(wasm).len != 0) return diags.fail(
                "constructor function '{s}' has non-empty parameter list",
                .{init_func.symbol_name.slice(wasm) orelse "(unnamed)"},
            );
            f.sorted_init_funcs.appendAssumeCapacity(init_func);
        }
    }
    if (wasm.pic != .none and !wasm.objectCallsConstructors() and f.sorted_init_funcs.items.len > 0) {
        // The dynamic linker calls it. `wasm-ld` leaves it out, and then nothing runs the constructors.
        try wasm.functions.put(gpa, .__wasm_call_ctors, {});
        try function_exports.put(gpa, wasm.preloaded_strings.__wasm_call_ctors, .{
            .function_index = Wasm.FunctionIndex.fromResolution(wasm, .__wasm_call_ctors).?,
            .automatic = true,
            .is_symbol = true,
        });
    } else if (!is_obj and wasm.pic == .none and !wasm.objectCallsConstructors() and
        !wasm.functions.contains(.__wasm_call_ctors))
    {
        // Nothing runs the constructors, so each export does it, as with `wasm-ld`.
        if (f.sorted_init_funcs.items.len > 0 or commandDestructors(wasm) != null) {
            for (function_exports.values()) |exp| switch (exp.function_index.ptr(wasm).unpack(wasm)) {
                .object_function, .zcu_func => try f.command_exports.put(gpa, exp.function_index, {}),
                else => {},
            };
        }
    }
    if (f.sorted_init_funcs.items.len > 0) {
        // Zig has no constructors so these are only for object file inputs. Those of the same
        // priority run in link order.
        mem.sort(Wasm.InitFunc, f.sorted_init_funcs.items, {}, Wasm.InitFunc.lessThan);
        if (!is_obj) try wasm.functions.put(gpa, .__wasm_call_ctors, {});
    }

    if (is_obj) {
        try wasm.datas.ensureUnusedCapacity(gpa, wasm.uavs_obj.entries.len + wasm.navs_obj.entries.len + 4);
        for (0..wasm.uavs_obj.entries.len) |i| wasm.datas.putAssumeCapacity(
            .pack(wasm, .{ .uav_obj = @fromBackingInt(@intCast(i)) }),
            {},
        );
        for (0..wasm.navs_obj.entries.len) |i| wasm.datas.putAssumeCapacity(
            .pack(wasm, .{ .nav_obj = @fromBackingInt(@intCast(i)) }),
            {},
        );
        if (wasm.error_name_table_ref_count > 0) {
            wasm.datas.putAssumeCapacity(.__zig_error_names, {});
            wasm.datas.putAssumeCapacity(.__zig_error_name_table, {});
        }
        if (wasm.tag_name_table_ref_count > 0) {
            wasm.datas.putAssumeCapacity(.__zig_tag_names, {});
            wasm.datas.putAssumeCapacity(.__zig_tag_name_table, {});
        }
    }

    // Merge and order the data segments. Depends on garbage collection so that
    // unused segments can be omitted.
    try f.data_segments.ensureUnusedCapacity(gpa, wasm.data_segments.entries.len +
        wasm.uavs_obj.entries.len + wasm.navs_obj.entries.len +
        wasm.uavs_exe.entries.len + wasm.navs_exe.entries.len + 5);
    if (is_obj) assert(wasm.uavs_exe.entries.len == 0);
    if (is_obj) assert(wasm.navs_exe.entries.len == 0);
    if (!is_obj) assert(wasm.uavs_obj.entries.len == 0);
    if (!is_obj) assert(wasm.navs_obj.entries.len == 0);
    for (0..wasm.uavs_obj.entries.len) |uavs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .uav_obj = @fromBackingInt(@intCast(uavs_index)),
    }), @as(u32, undefined));
    for (0..wasm.navs_obj.entries.len) |navs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .nav_obj = @fromBackingInt(@intCast(navs_index)),
    }), @as(u32, undefined));
    for (0..wasm.uavs_exe.entries.len) |uavs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .uav_exe = @fromBackingInt(@intCast(uavs_index)),
    }), @as(u32, undefined));
    for (wasm.navs_exe.keys(), 0..) |nav_index, navs_index| {
        if (wasm.isInArraySection(nav_index) and !zcu_references.?.contains(.wrap(.{ .nav_val = nav_index }))) {
            continue; // Of an earlier update.
        }
        f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
            .nav_exe = @fromBackingInt(@intCast(navs_index)),
        }), @as(u32, undefined));
    }
    if (wasm.error_name_table_ref_count > 0) {
        f.data_segments.putAssumeCapacity(.__zig_error_names, @as(u32, undefined));
        f.data_segments.putAssumeCapacity(.__zig_error_name_table, @as(u32, undefined));
    }
    if (wasm.tag_name_table_ref_count > 0) {
        f.data_segments.putAssumeCapacity(.__zig_tag_names, @as(u32, undefined));
        f.data_segments.putAssumeCapacity(.__zig_tag_name_table, @as(u32, undefined));
    }
    // The next linker does it for a relocatable output.
    if (!is_obj) try f.merged_strings.collect(wasm, wasm.data_segments.keys());
    if (f.merged_strings.bytes.items.len != 0) f.data_segments.putAssumeCapacity(.__merged_strings, @as(u32, undefined));
    for (wasm.data_segments.keys()) |data_id| {
        if (f.merged_strings.segments.contains(data_id)) continue;
        f.data_segments.putAssumeCapacity(data_id, @as(u32, undefined));
    }

    try wasm.functions.ensureUnusedCapacity(gpa, 3);

    try wasm.tables.ensureUnusedCapacity(gpa, 1);

    // An indirect call and the options need the table even if it has no function.
    const uses_first_table = for (wasm.objects.items) |*object| {
        if (object.is_included and object.uses_first_table) break true;
    } else wasm.pic != .none and marked: {
        // An object that was linked from one without relocations and one with them.
        const import = wasm.object_table_imports.getPtr(wasm.preloaded_strings.__indirect_function_table);
        break :marked if (import) |i| i.flags.no_strip else false;
    };
    if (f.indirect_function_table.entries.len > 0 or has_indirect_call or
        (!is_obj and (uses_first_table or wasm.keeps_table or
            wasm.table_imports.contains(wasm.preloaded_strings.__indirect_function_table))))
    {
        const table_size = std.math.add(
            u32,
            wasm.functionTableBase(),
            @intCast(f.indirect_function_table.entries.len),
        ) catch {
            diags.addError("table base value {d} leaves insufficient room for {d} function(s)", .{
                wasm.functionTableBase(), f.indirect_function_table.entries.len,
            });
            return error.AlreadyReported;
        };
        const name = wasm.preloaded_strings.__indirect_function_table;
        if (is_obj or wasm.import_table) {
            const gop = try wasm.object_table_imports.getOrPut(gpa, name);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{
                    .flags = .{
                        .undefined = true,
                        .no_strip = true,
                    },
                    .module_name = wasm.object_host_name.unwrap() orelse wasm.preloaded_strings.env,
                    .name = name,
                    .source_location = .zig_object_nofile,
                    .resolution = .unresolved,
                    .limits_min = table_size,
                    .limits_max = 0,
                };
            } else {
                gop.value_ptr.limits_min = table_size;
                gop.value_ptr.limits_max = 0;
                gop.value_ptr.flags.limits_has_max = false;
            }
            const import_index: Wasm.TableImport.Index = @fromBackingInt(@intCast(gop.index));
            try wasm.markTableImport(name, gop.value_ptr, import_index);
        } else {
            wasm.tables.putAssumeCapacity(.__indirect_function_table, {});
        }
        // Objects without relocations for tables use the first one.
        if (wasm.table_imports.getIndex(name)) |i| {
            mem.swap(String, &wasm.table_imports.keys()[0], &wasm.table_imports.keys()[i]);
            mem.swap(Wasm.TableImport.Index, &wasm.table_imports.values()[0], &wasm.table_imports.values()[i]);
            try wasm.table_imports.reIndex(gpa);
        } else if (wasm.tables.getIndex(.__indirect_function_table)) |i| {
            mem.swap(Wasm.TableImport.Resolution, &wasm.tables.keys()[0], &wasm.tables.keys()[i]);
            try wasm.tables.reIndex(gpa);
            if (wasm.table_imports.entries.len > 0) for (wasm.objects.items) |*object| {
                if (!object.is_included or !object.uses_first_table) continue;
                diags.addParseError(
                    object.path,
                    "object uses the first table for function pointers, but the output imports other tables: compile it with -mreference-types or link with --import-table",
                    .{},
                );
            };
        }
    }

    // Sort order:
    // 0. Segment category (tls, data, zero)
    // 1. Segment name prefix
    // 2. Segment alignment
    // 3. Reference count, descending (optimize for LEB encoding)
    // 4. Segment name suffix
    // 5. Segment ID interpreted as an integer (for determinism)
    //
    // TLS segments are intended to be merged with each other, and segments
    // with a common prefix name are intended to be merged with each other.
    // Sorting ensures the segments intended to be merged will be adjacent.
    //
    // Each Zcu Nav and Cau has an independent data segment ID in this logic.
    // For the purposes of sorting, they are implicitly all named ".data".
    const Sort = struct {
        wasm: *const Wasm,
        segments: []const Wasm.DataSegmentId,
        pub fn lessThan(ctx: @This(), lhs: usize, rhs: usize) bool {
            const lhs_segment = ctx.segments[lhs];
            const rhs_segment = ctx.segments[rhs];
            const lhs_category = @backingInt(lhs_segment.category(ctx.wasm));
            const rhs_category = @backingInt(rhs_segment.category(ctx.wasm));
            switch (std.math.order(lhs_category, rhs_category)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            const lhs_segment_name = lhs_segment.name(ctx.wasm);
            const rhs_segment_name = rhs_segment.name(ctx.wasm);
            const lhs_prefix, const lhs_suffix = splitSegmentName(lhs_segment_name);
            const rhs_prefix, const rhs_suffix = splitSegmentName(rhs_segment_name);
            switch (mem.order(u8, lhs_prefix, rhs_prefix)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            // Programs use the section `x` as an array, so keep the order, and don't mix it with `x.y`.
            const lhs_is_array = Wasm.isCIdentifier(lhs_segment_name);
            const rhs_is_array = Wasm.isCIdentifier(rhs_segment_name);
            if (lhs_is_array != rhs_is_array) return lhs_is_array;
            if (lhs_is_array) return lhs_segment.linkedBefore(rhs_segment, ctx.wasm);
            const lhs_alignment = lhs_segment.alignment(ctx.wasm);
            const rhs_alignment = rhs_segment.alignment(ctx.wasm);
            switch (lhs_alignment.order(rhs_alignment)) {
                .lt => return false,
                .gt => return true,
                .eq => {},
            }
            switch (std.math.order(lhs_segment.refCount(ctx.wasm), rhs_segment.refCount(ctx.wasm))) {
                .lt => return false,
                .gt => return true,
                .eq => {},
            }
            switch (mem.order(u8, lhs_suffix, rhs_suffix)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            return @backingInt(lhs_segment) < @backingInt(rhs_segment);
        }
    };
    f.data_segments.sortUnstable(@as(Sort, .{
        .wasm = wasm,
        .segments = f.data_segments.keys(),
    }));

    const page_size: u64 = if (is_obj) std.wasm.page_size else wasm.options.page_size;
    const max_memory_size: u64 = if (is64)
        std.math.maxInt(u64) - (page_size - 1)
    else
        // The number of pages has to be a 32-bit number, too.
        @min(@as(u64, std.math.maxInt(u32)) + 1, std.math.maxInt(u32) * page_size);
    const stack_alignment: Alignment = .@"16"; // wasm's stack alignment as specified by tool-convention
    const heap_alignment: Alignment = .@"16"; // wasm's heap alignment as specified by tool-convention
    const pointer_alignment: Alignment = .@"4";
    // Always place the stack at the start by default unless the user specified the global-base flag.
    const place_stack_first = wasm.global_base == null or wasm.options.stack_first;
    // In a position-independent module, all addresses are relative to `__memory_base`.
    const has_stack = !is_obj and wasm.pic == .none;
    var memory_ptr: u64 = if (place_stack_first and has_stack) 0 else wasm.global_base orelse 0;

    if (has_stack and !stack_alignment.check(wasm.base.stack_size)) {
        diags.addError("stack size {d} is not {d}-byte aligned", .{ wasm.base.stack_size, stack_alignment.toByteUnits().? });
        return error.AlreadyReported;
    }

    const virtual_addrs = &f.virtual_addrs;
    virtual_addrs.* = .{
        .global_base = undefined,
        .data_end = undefined,
        .stack_low = undefined,
        .stack_pointer = undefined,
        .heap_base = undefined,
        .heap_end = undefined,
        .wasm_first_page_end = page_size,
        .tls_base = null,
        .tls_align = .none,
        .tls_size = null,
        .init_memory_flag = null,
    };

    if (place_stack_first and has_stack) {
        memory_ptr = stack_alignment.forward(memory_ptr);
        virtual_addrs.stack_low = memory_ptr;
        memory_ptr = std.math.add(u64, memory_ptr, wasm.base.stack_size) catch {
            diags.addError("stack size {d} overflows the memory address space", .{wasm.base.stack_size});
            return error.AlreadyReported;
        };
        if (!is64 and memory_ptr > std.math.maxInt(u32)) {
            diags.addError("stack end address {d} exceeds the 32-bit address space", .{memory_ptr});
            return error.AlreadyReported;
        }
        virtual_addrs.stack_pointer = memory_ptr;
        // As with `wasm-ld`, zero is no global base then.
        if (wasm.global_base) |global_base| if (global_base != 0) {
            if (global_base < memory_ptr) {
                diags.addError("global base value {d} is less than {d}, the end of the stack, which --stack-first puts before the data", .{
                    global_base, memory_ptr,
                });
                return error.AlreadyReported;
            }
            memory_ptr = global_base;
        };
    }

    if (!is64 and memory_ptr > std.math.maxInt(u32)) {
        diags.addError("memory layout address {d} exceeds 32-bit address space", .{memory_ptr});
        return error.AlreadyReported;
    }
    const data_vaddr = memory_ptr;
    virtual_addrs.global_base = data_vaddr;

    const segment_ids = f.data_segments.keys();
    const segment_vaddrs = f.data_segments.values();
    assert(f.data_segment_groups.items.len == 0);
    if (segment_ids.len > 0) {
        var seen_tls: enum { before, during, after } = .before;
        var tls_start_addr: u64 = 0;
        var category: Wasm.DataSegmentId.Category = undefined;
        var first_segment: Wasm.DataSegmentId = segment_ids[0];
        for (segment_ids, segment_vaddrs, 0..) |segment_id, *segment_vaddr, i| {
            const alignment = segment_id.alignment(wasm);
            category = segment_id.category(wasm);
            const start_addr = alignment.forward(memory_ptr);

            f.max_alignment = f.max_alignment.maxStrict(alignment);

            const want_new_segment = b: {
                if (is_obj) break :b i != 0;
                // Without `extended_const`, only one segment can be at `__memory_base`.
                if (wasm.pic != .none and !shared_memory) break :b false;
                switch (seen_tls) {
                    .before => switch (category) {
                        .tls => {
                            tls_start_addr = start_addr;
                            virtual_addrs.tls_base = if (shared_memory) 0 else start_addr;
                            virtual_addrs.tls_align = alignment;
                            seen_tls = .during;
                            break :b f.data_segment_groups.items.len > 0;
                        },
                        else => {},
                    },
                    .during => switch (category) {
                        .tls => {
                            virtual_addrs.tls_align = virtual_addrs.tls_align.maxStrict(alignment);
                            virtual_addrs.tls_size = memory_ptr - tls_start_addr;
                            break :b false;
                        },
                        else => {
                            virtual_addrs.tls_size = memory_ptr - tls_start_addr;
                            seen_tls = .after;
                            break :b true;
                        },
                    },
                    .after => {},
                }
                break :b i >= 1 and !wantSegmentMerge(wasm, segment_ids[i - 1], segment_id, category);
            };
            if (want_new_segment) {
                log.debug("new segment group at 0x{x} {} {s} {}", .{ start_addr, segment_id, segment_id.name(wasm), category });
                try f.data_segment_groups.append(gpa, .{
                    .end_addr = memory_ptr,
                    .first_segment = first_segment,
                });
                first_segment = segment_id;
            }

            const size = segment_id.size(wasm);
            segment_vaddr.* = start_addr;
            log.debug("0x{x} {d} {s}", .{ start_addr, @backingInt(segment_id), segment_id.name(wasm) });
            memory_ptr = std.math.add(u64, start_addr, size) catch {
                diags.addError("data segment '{s}' overflows the memory address space", .{segment_id.name(wasm)});
                return error.AlreadyReported;
            };
        }
        // Imported memory can contain anything. The dynamic linker should provide zeroed memory, but
        // `wasm-ld` doesn't rely on it.
        const can_omit_zeros = !import_memory or for ([_]std.Target.wasm.Feature{ .bulk_memory, .bulk_memory_opt }) |feature| {
            if (cpu_features.isEnabled(@backingInt(feature))) break true;
        } else false;
        if (!is_obj and (wasm.pic != .none or import_memory)) {
            f.zero_start = for (segment_ids, segment_vaddrs) |segment_id, segment_vaddr| {
                if (can_omit_zeros and segment_id.category(wasm) == .zero) break segment_vaddr;
            } else memory_ptr;
            f.zero_end = memory_ptr;
        }
        if (wasm.pic != .none and !shared_memory) {
            if (f.zero_start > 0) try f.data_segment_groups.append(gpa, .{
                .first_segment = first_segment,
                .end_addr = f.zero_start,
            });
        } else if (is_obj or category != .zero or !can_omit_zeros) try f.data_segment_groups.append(gpa, .{
            .first_segment = first_segment,
            .end_addr = memory_ptr,
        });
        if (seen_tls == .during) {
            virtual_addrs.tls_size = memory_ptr - tls_start_addr;
        }
    }

    for (wasm.section_bounds.values(), 0..) |*bound, bound_index| {
        const section = Wasm.SectionBound.Index.sectionName(@fromBackingInt(@intCast(bound_index)), wasm);
        bound.addr = data_vaddr;
        for (segment_ids, segment_vaddrs) |segment_id, segment_vaddr| {
            if (segment_id.isTls(wasm) or !mem.eql(u8, segment_id.name(wasm), section)) continue;
            switch (bound.end) {
                .start => {
                    bound.addr = segment_vaddr;
                    break;
                },
                .stop => bound.addr = segment_vaddr + segment_id.size(wasm),
            }
        }
    }

    if (has_tls and virtual_addrs.tls_base == null) {
        virtual_addrs.tls_base = 0;
        virtual_addrs.tls_size = 0;
        virtual_addrs.tls_align = .@"1";
    }

    wasm.any_passive_inits = wasm.any_passive_inits or blk: {
        for (f.data_segment_groups.items) |group| {
            if (group.first_segment.isPassive(wasm)) break :blk true;
        }
        break :blk (shared_memory or wasm.pic == .none) and f.zero_start < f.zero_end;
    };

    // Passive segments are used to avoid memory being reinitialized on each
    // thread's instantiation. These passive segments are initialized and
    // dropped in __wasm_init_memory, which is registered as the start function
    // We also initialize bss segments (using memory.fill) as part of this
    // function.
    if (!is_obj and wasm.any_passive_inits) {
        try wasm.addFunction(.__wasm_init_memory, &.{}, &.{});
    }

    if (shared_memory and wasm.any_passive_inits) {
        f.max_alignment = f.max_alignment.maxStrict(pointer_alignment);
        memory_ptr = pointer_alignment.forward(memory_ptr);
        virtual_addrs.init_memory_flag = memory_ptr;
        memory_ptr = std.math.add(u64, memory_ptr, 4) catch {
            diags.addError("memory initialization flag overflows the memory address space", .{});
            return error.AlreadyReported;
        };
    }

    virtual_addrs.data_end = memory_ptr;

    if (!place_stack_first and has_stack) {
        memory_ptr = stack_alignment.forward(memory_ptr);
        virtual_addrs.stack_low = memory_ptr;
        memory_ptr = std.math.add(u64, memory_ptr, wasm.base.stack_size) catch {
            diags.addError("stack size {d} overflows the memory address space", .{wasm.base.stack_size});
            return error.AlreadyReported;
        };
        if (!is64 and memory_ptr > std.math.maxInt(u32)) {
            diags.addError("stack end address {d} exceeds the 32-bit address space", .{memory_ptr});
            return error.AlreadyReported;
        }
        virtual_addrs.stack_pointer = memory_ptr;
    }

    memory_ptr = heap_alignment.forward(memory_ptr);
    if (!is64 and memory_ptr > std.math.maxInt(u32)) {
        diags.addError("memory layout address {d} exceeds 32-bit address space", .{memory_ptr});
        return error.AlreadyReported;
    }
    virtual_addrs.heap_base = memory_ptr;

    if (wasm.options.initial_heap) |initial_heap| {
        if (!mem.isAlignedGeneric(u64, initial_heap, page_size)) {
            diags.addError("initial heap value {d} is not {d}-byte aligned", .{ initial_heap, page_size });
        } else if (initial_heap > max_memory_size -| memory_ptr) {
            diags.addError("initial heap value {d} exceeds maximum {d}", .{ initial_heap, max_memory_size -| memory_ptr });
        }
        if (diags.hasErrors()) return error.AlreadyReported;
        memory_ptr += initial_heap;
    }

    if (wasm.initial_memory) |initial_memory| {
        if (!mem.isAlignedGeneric(u64, initial_memory, page_size)) {
            diags.addError("initial memory value {d} is not {d}-byte aligned", .{ initial_memory, page_size });
        }
        if (memory_ptr > initial_memory) {
            diags.addError("initial memory value {d} insufficient; minimum {d}", .{ initial_memory, memory_ptr });
        }
        if (initial_memory > max_memory_size) {
            diags.addError("initial memory value {d} exceeds maximum {d}", .{ initial_memory, max_memory_size });
        }
        if (diags.hasErrors()) return error.AlreadyReported;
        memory_ptr = initial_memory;
    } else {
        memory_ptr = mem.alignForward(u64, memory_ptr, page_size);
    }
    virtual_addrs.heap_end = memory_ptr;

    // In case we do not import memory, but define it ourselves, set the
    // minimum amount of pages on the memory section.
    wasm.memories.limits.min = memory_ptr / page_size;
    wasm.memories.limits.flags.is_64 = is64;
    wasm.memories.limits.flags.has_page_size = page_size != std.wasm.page_size;
    log.debug("total memory pages: {d}", .{wasm.memories.limits.min});

    if (wasm.options.no_growable_memory and wasm.max_memory != null) {
        return diags.fail("--max-memory and --no-growable-memory cannot be used together", .{});
    }
    const fixed_size = if (wasm.options.no_growable_memory) memory_ptr else null;
    if (wasm.max_memory orelse fixed_size) |max_memory| {
        if (!mem.isAlignedGeneric(u64, max_memory, page_size)) {
            diags.addError("maximum memory value {d} is not {d}-byte aligned", .{ max_memory, page_size });
        }
        if (memory_ptr > max_memory) {
            diags.addError("maximum memory value {d} insufficient; minimum {d}", .{ max_memory, memory_ptr });
        }
        if (max_memory > max_memory_size) {
            diags.addError("maximum memory value {d} exceeds maximum {d}", .{ max_memory, max_memory_size });
        }
        if (diags.hasErrors()) return error.AlreadyReported;
        wasm.memories.limits.max = max_memory / page_size;
        wasm.memories.limits.flags.has_max = true;
        if (shared_memory) wasm.memories.limits.flags.is_shared = true;
        log.debug("maximum memory pages: {d}", .{wasm.memories.limits.max});
    } else if (shared_memory) {
        const max_pages = @min((1 << 32) / page_size, std.math.maxInt(u32));
        wasm.memories.limits.max = @max(wasm.memories.limits.min, max_pages);
        wasm.memories.limits.flags.has_max = true;
        wasm.memories.limits.flags.is_shared = true;
    }
    f.memory_layout_finished = true;

    // When we have TLS GOT entries and TLS is active (shared memory or
    // cooperative wasip3 threading), emit `__wasm_init_tls` and the TLS
    // globals so spawned threads can initialize their per-thread TLS block.
    if (!is_obj and has_tls and virtual_addrs.tls_base != null) {
        for (wasm.globals.keys()) |resolution| if (tlsGlobalOffset(wasm, resolution) != null) {
            try wasm.addFunction(.__wasm_apply_global_tls_relocs, &.{}, &.{});
            break;
        };
        try wasm.addFunction(.__wasm_init_tls, &.{if (is64) .i64 else .i32}, &.{});
        try wasm.globals.ensureUnusedCapacity(gpa, 3);
        wasm.globals.putAssumeCapacity(.__tls_base, {});
        wasm.globals.putAssumeCapacity(.__tls_size, {});
        wasm.globals.putAssumeCapacity(.__tls_align, {});
        if (wasm.hasCooperativeTls()) checkSharedTlsGlobals(wasm);
    }

    if (wasm.pic != .none and f.needsStart(wasm)) try wasm.addFunction(.__wasm_start, &.{}, &.{});

    var section_index: u32 = 0;
    // Index of the code section. Used to tell relocation table where the section lives.
    var code_section_index: ?u32 = null;
    // Index of the data section. Used to tell relocation table where the section lives.
    var data_section_index: ?u32 = null;

    const binary_bytes = &f.binary_bytes;
    assert(binary_bytes.items.len == 0);

    try binary_bytes.appendSlice(gpa, &std.wasm.magic ++ &std.wasm.version);
    assert(binary_bytes.items.len == 8);

    // Type section.
    for (f.function_imports.values()) |id| {
        try f.func_types.put(gpa, id.functionType(wasm), {});
    }
    for (f.intrinsic_function_imports.values()) |type_index| {
        try f.func_types.put(gpa, type_index, {});
    }
    for (f.tag_imports.values()) |id| {
        try f.func_types.put(gpa, id.typeIndex(wasm), {});
    }
    for (wasm.tags.keys()) |tag| {
        try f.func_types.put(gpa, tag.typeIndex(wasm), {});
    }
    for (wasm.functions.keys()) |function| {
        try f.func_types.put(gpa, function.typeIndex(wasm), {});
        switch (function.unpack(wasm)) {
            .object_function => |of_idx| {
                const relocs = of_idx.ptr(wasm).relocations(wasm);
                for (relocs.slice.tags(wasm), relocs.slice.pointees(wasm), relocs.slice.offsets(wasm)) |tag, pointee, offset| {
                    if (offset >= relocs.end) break;
                    if (tag == .type_index_leb) {
                        try f.func_types.put(gpa, pointee.type_index, {});
                    }
                }
            },
            else => {},
        }
    }
    if (f.func_types.entries.len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (f.func_types.keys()) |func_type_index| {
            const func_type = func_type_index.ptr(wasm);
            try appendLeb128(gpa, binary_bytes, std.wasm.function_type);
            const params = func_type.params.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(params.len)));
            for (params) |param_ty| {
                try appendLeb128(gpa, binary_bytes, @backingInt(param_ty));
            }
            const returns = func_type.returns.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(returns.len)));
            for (returns) |ret_ty| {
                try appendLeb128(gpa, binary_bytes, @backingInt(ret_ty));
            }
        }
        replaceVecSectionHeader(binary_bytes, header_offset, .type, @intCast(f.func_types.entries.len));
        section_index += 1;
    }

    if (!is_obj) {
        // TODO: sort function_imports by ref count descending for optimal LEB encodings
        // TODO: sort   global_imports by ref count descending for optimal LEB encodings
        // TODO: sort output functions by ref count descending for optimal LEB encodings
    }

    // Import section
    {
        var total_imports: usize = 0;
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (f.function_imports.values()) |id| {
            const module_name = (id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = id.importName(wasm).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            const type_index: FuncTypeIndex = .fromTypeIndex(id.functionType(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(type_index));
        }
        total_imports += f.function_imports.entries.len;

        for (f.intrinsic_function_imports.keys(), f.intrinsic_function_imports.values()) |name_string, type_index| {
            const module_name = wasm.preloaded_strings.env.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = name_string.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            try appendLeb128(gpa, binary_bytes, @backingInt(FuncTypeIndex.fromTypeIndex(type_index, f)));
        }
        total_imports += f.intrinsic_function_imports.entries.len;

        for (wasm.table_imports.values()) |id| {
            const table_import = id.value(wasm);
            const module_name = table_import.module_name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = table_import.name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.table));
            try appendLeb128(gpa, binary_bytes, @backingInt(@as(std.wasm.RefType, table_import.flags.ref_type.to())));
            try emitLimits(gpa, binary_bytes, table_import.limits(wasm));
        }
        total_imports += wasm.table_imports.entries.len;

        if (import_memory) {
            const name = if (is_obj)
                wasm.preloaded_strings.__linear_memory
            else if (wasm.options.memory_import) |import|
                try wasm.internString(import.name)
            else
                wasm.preloaded_strings.memory;
            const module_name = if (is_obj)
                wasm.preloaded_strings.env
            else if (wasm.options.memory_import) |import|
                try wasm.internString(import.module)
            else
                wasm.object_host_name.unwrap() orelse wasm.preloaded_strings.env;
            try emitMemoryImport(wasm, binary_bytes, name, &.{
                .module_name = module_name,
                .limits_min = wasm.memories.limits.min,
                .limits_max = wasm.memories.limits.max,
                .limits_has_max = wasm.memories.limits.flags.has_max,
                .limits_is_shared = wasm.memories.limits.flags.is_shared,
                .limits_is_64 = wasm.memories.limits.flags.is_64,
                .limits_has_page_size = wasm.memories.limits.flags.has_page_size,
                .source_location = .none,
            });
            total_imports += 1;
        }

        for (f.global_imports.values()) |id| {
            const module_name = (id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = id.importName(wasm).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.global));
            const global_type = id.globalType(wasm);
            try binary_bytes.append(gpa, @backingInt(global_type.valtype));
            try binary_bytes.append(gpa, @intFromBool(global_type.mutable));
        }
        for (f.got_imports.keys()) |got| {
            const module_name: []const u8, const name = switch (got) {
                .data_import => |name| .{ "GOT.mem", name.slice(wasm) },
                .function_import => |name| .{ "GOT.func", name.slice(wasm) },
                .data => |i| .{ "GOT.mem", i.ptr(wasm).name.slice(wasm) },
                .function => |i| .{ "GOT.func", i.ptr(wasm).name.slice(wasm).? },
                .data_export => unreachable,
            };
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.appendSlice(gpa, &.{
                @backingInt(std.wasm.ExternalKind.global),
                @backingInt(@as(std.wasm.Valtype, if (is64) .i64 else .i32)),
                1, // The dynamic linker can set it later.
            });
        }
        total_imports += f.globalImportsLen();

        for (f.tag_imports.values()) |id| {
            const module_name = (id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = id.importName(wasm).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.tag));
            try binary_bytes.append(gpa, 0);
            const type_index: FuncTypeIndex = .fromTypeIndex(id.typeIndex(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(type_index));
        }
        total_imports += f.tag_imports.entries.len;

        if (total_imports > 0) {
            replaceVecSectionHeader(binary_bytes, header_offset, .import, @intCast(total_imports));
            section_index += 1;
        } else {
            binary_bytes.shrinkRetainingCapacity(header_offset);
        }
    }

    // Function section
    const functions_len = wasm.functions.entries.len + f.command_exports.entries.len;
    if (functions_len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (wasm.functions.keys()) |function| {
            const index: FuncTypeIndex = .fromTypeIndex(function.typeIndex(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(index));
        }
        for (f.command_exports.keys()) |function_index| {
            const index: FuncTypeIndex = .fromTypeIndex(function_index.ptr(wasm).typeIndex(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(index));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .function, @intCast(functions_len));
        section_index += 1;
    }

    // Table section
    if (wasm.tables.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (wasm.tables.keys()) |table| {
            try appendLeb128(gpa, binary_bytes, @backingInt(@as(std.wasm.RefType, table.refType(wasm))));
            try emitLimits(gpa, binary_bytes, table.limits(wasm));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .table, @intCast(wasm.tables.entries.len));
        section_index += 1;
    }

    // Memory section. wasm currently only supports 1 linear memory segment.
    if (!import_memory) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        try emitLimits(gpa, binary_bytes, wasm.memories.limits);
        replaceVecSectionHeader(binary_bytes, header_offset, .memory, 1);
        section_index += 1;
    }

    // Tag section.
    if (wasm.tags.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (wasm.tags.keys()) |tag| {
            try binary_bytes.append(gpa, 0);
            const type_index: FuncTypeIndex = .fromTypeIndex(tag.typeIndex(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(type_index));
        }
        replaceVecSectionHeader(binary_bytes, header_offset, .tag, @intCast(wasm.tags.entries.len));
        section_index += 1;
    }

    // Global section.
    const globals_len: u32 = @intCast(wasm.globals.entries.len);
    if (globals_len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (wasm.globals.keys()) |global_resolution| {
            // `__wasm_start` or `__wasm_apply_global_tls_relocs` adds the base to these globals.
            const got_mutability: u8 = @intFromBool(wasm.pic != .none or tlsGlobalOffset(wasm, global_resolution) != null);
            switch (global_resolution.unpack(wasm)) {
                .unresolved => unreachable,
                .__heap_base => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.heap_base, is64),
                .__heap_end => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.heap_end, is64),
                .__memory_base => try appendGlobal(gpa, binary_bytes, 0, 0, is64),
                .__stack_pointer => try appendGlobal(gpa, binary_bytes, 1, virtual_addrs.stack_pointer, is64),
                .__table_base => try appendGlobal(gpa, binary_bytes, 0, wasm.functionTableBase(), is64),
                .__tls_align => try appendGlobal(gpa, binary_bytes, 0, @intCast(virtual_addrs.tls_align.toByteUnits() orelse 1), is64),
                .__tls_base => try appendGlobal(gpa, binary_bytes, 1, virtual_addrs.tls_base orelse 0, is64),
                .__tls_size => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.tls_size orelse 0, is64),
                .asm_global => |i| {
                    const global_type = i.value(wasm).*;
                    const valtype = global_type.valtype.to();
                    try binary_bytes.appendSlice(gpa, &.{
                        @backingInt(valtype),
                        @intFromBool(global_type.mutable),
                    });
                    switch (valtype) {
                        .funcref, .externref, .exnref => try binary_bytes.appendSlice(gpa, &.{
                            Object.ref_null, @backingInt(valtype), @backingInt(std.wasm.Opcode.end),
                        }),
                        .v128 => {
                            try binary_bytes.appendSlice(gpa, &[_]u8{
                                @backingInt(std.wasm.Opcode.simd_prefix),
                                @intCast(@backingInt(std.wasm.SimdOpcode.v128_const)),
                            } ++ &@as([16]u8, @splat(0)) ++ &[_]u8{
                                @backingInt(std.wasm.Opcode.end),
                            });
                        },
                        inline .i32, .i64, .f32, .f64 => {
                            var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, binary_bytes);
                            defer binary_bytes.* = aw.toArrayList();
                            try emitInit(&aw.writer, switch (valtype) {
                                .i32 => .{ .i32_const = 0 },
                                .i64 => .{ .i64_const = 0 },
                                .f32 => .{ .f32_const = 0 },
                                .f64 => .{ .f64_const = 0 },
                                else => unreachable,
                            });
                        },
                    }
                },
                .got_global => |i| switch (i.value(wasm)) {
                    .data => |data| try appendGlobal(
                        gpa,
                        binary_bytes,
                        got_mutability,
                        dataAddress(wasm, .fromObjectDataIndex(wasm, data)),
                        is64,
                    ),
                    .data_import => |name| try appendGlobal(
                        gpa,
                        binary_bytes,
                        got_mutability,
                        dataAddressByName(wasm, name) orelse 0,
                        is64,
                    ),
                    .data_export => |name| try appendGlobal(
                        gpa,
                        binary_bytes,
                        0,
                        if (dataSymbolIsTls(wasm, name))
                            RelocAddr.fromSymbolNameTls(wasm, name, 0).addr
                        else
                            dataAddressByName(wasm, name) orelse 0,
                        is64,
                    ),
                    .function => |function| try appendGlobal(
                        gpa,
                        binary_bytes,
                        got_mutability,
                        IndirectFunctionTableIndex.fromObjectFunction(wasm, function).toAbi(wasm),
                        is64,
                    ),
                    .function_import => |name| try appendGlobal(
                        gpa,
                        binary_bytes,
                        got_mutability,
                        if (wasm.isUndefinedWeakFunction(name))
                            0
                        else
                            IndirectFunctionTableIndex.fromSymbolName(wasm, name).toAbi(wasm),
                        is64,
                    ),
                },
                .object_global => |i| {
                    const global = i.ptr(wasm);
                    try binary_bytes.appendSlice(gpa, &.{
                        @backingInt(global.flags.global_type.valtype.to()),
                        @intFromBool(global.flags.global_type.mutable),
                    });
                    try emitExpr(wasm, binary_bytes, global.expr);
                },
                .uav_exe => |i| try appendGlobal(gpa, binary_bytes, 0, wasm.uavAddr(i.key(wasm).*), is64),
                .nav_exe => |i| try appendGlobal(
                    gpa,
                    binary_bytes,
                    0,
                    // Without threads, there is one copy, whose address does not change.
                    if (has_tls and i.isTls(wasm)) wasm.navTlsOffset(i.key(wasm).*) else wasm.navAddr(i.key(wasm).*),
                    is64,
                ),
                .uav_obj, .nav_obj => unreachable,
            }
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .global, globals_len);
        section_index += 1;
    }

    if (!is_obj) {
        try checkExportNames(wasm, &function_exports);
        if (diags.hasErrors()) return error.AlreadyReported;
    }

    // Export section
    {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        var exports_len: usize = 0;

        // The flags of a symbol already export it. `wasm-ld` keeps only one name per function from
        // this section, and uses it for all symbols of the function. So an object needs the section
        // only for functions that have another name too.
        var named_functions: std.AutoHashMapUnmanaged(Wasm.FunctionIndex, void) = .empty;
        defer named_functions.deinit(gpa);
        for (function_exports.values()) |exp| {
            if (!is_obj or !exp.is_symbol) try named_functions.put(gpa, exp.function_index, {});
        }

        for (function_exports.keys(), function_exports.values()) |exp_name, exp| {
            if (!named_functions.contains(exp.function_index)) continue;
            const name = exp_name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            const wrapper_index = f.command_exports.getIndex(exp.function_index);
            const func_index: Wasm.OutputFunctionIndex = .fromFunctionIndex(
                wasm,
                if (wrapper_index) |i|
                    @fromBackingInt(@intCast(wasm.functions.entries.len + i))
                else
                    exp.function_index,
            );
            try appendLeb128(gpa, binary_bytes, @backingInt(func_index));
            exports_len += 1;
        }

        if (exportsTable(wasm)) {
            const name = "__indirect_function_table";
            const index = @backingInt(wasm.functionTableIndex().?);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.table));
            try appendLeb128(gpa, binary_bytes, index);
            exports_len += 1;
        }

        if (export_memory) {
            const name = wasm.options.memory_export_name;
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.memory));
            try appendLeb128(gpa, binary_bytes, @as(u32, 0));
            exports_len += 1;
        }

        for (wasm.global_exports.items) |exp| {
            const name = exp.name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.global));
            try appendLeb128(gpa, binary_bytes, @backingInt(Wasm.GlobalIndex.fromResolution(wasm, exp.resolution).?));
        }
        exports_len += wasm.global_exports.items.len;

        for (wasm.tag_exports.items) |exp| {
            const name = exp.name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.tag));
            try appendLeb128(gpa, binary_bytes, @backingInt(Wasm.TagIndex.fromResolution(wasm, exp.resolution).?));
        }
        exports_len += wasm.tag_exports.items.len;

        if (exports_len > 0) {
            replaceVecSectionHeader(binary_bytes, header_offset, .@"export", @intCast(exports_len));
            section_index += 1;
        } else {
            binary_bytes.shrinkRetainingCapacity(header_offset);
        }
    }

    // start section
    if (wasm.functions.getIndex(.__wasm_start) orelse wasm.functions.getIndex(.__wasm_init_memory)) |func_index| {
        try emitStartSection(gpa, binary_bytes, .fromFunctionIndex(wasm, @fromBackingInt(@intCast(func_index))));
        section_index += 1;
    }

    // element section
    if (f.indirect_function_table.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        // indirect function table elements
        const table_index = @backingInt(wasm.functionTableIndex().?);
        // passive with implicit 0-index table or set table index manually
        const flags: u32 = if (table_index == 0) 0x0 else 0x02;
        try appendLeb128(gpa, binary_bytes, flags);
        if (flags == 0x02) {
            try appendLeb128(gpa, binary_bytes, table_index);
        }
        // By default we start at index 1, so unresolved function pointers are invalid.
        {
            var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, binary_bytes);
            defer binary_bytes.* = aw.toArrayList();
            try emitInit(&aw.writer, if (wasm.pic != .none)
                .{ .global_get = @backingInt(Wasm.GlobalIndex.fromSymbolName(wasm, wasm.preloaded_strings.__table_base)) }
            else if (is64)
                .{ .i64_const = wasm.functionTableBase() }
            else
                .{ .i32_const = @bitCast(wasm.functionTableBase()) });
        }
        if (flags == 0x02) {
            try appendLeb128(gpa, binary_bytes, @as(u8, 0)); // represents funcref
        }
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(f.indirect_function_table.entries.len)));
        for (f.indirect_function_table.keys()) |func_index| {
            try appendLeb128(gpa, binary_bytes, @backingInt(func_index));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .element, 1);
        section_index += 1;
    }

    if (f.needsDataCount(wasm)) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        replaceVecSectionHeader(binary_bytes, header_offset, .data_count, @intCast(f.data_segment_groups.items.len));
        section_index += 1;
    }

    // They decide whether code can move.
    f.custom_sections.clear(gpa);
    if (!wasm.base.isStaticLib()) try f.custom_sections.collect(wasm);

    // The optimizer is for the code of our own backend. Other compilers have optimized their code
    // already, and inlining more of it only makes the output larger.
    const keeps_code = try gpa.alloc(bool, functions_len);
    defer gpa.free(keeps_code);
    @memset(keeps_code, false);
    var has_own_code = false;
    for (keeps_code[0..wasm.functions.count()], wasm.functions.keys()) |*keeps, resolution| {
        switch (resolution.unpack(wasm)) {
            .object_function => |i| {
                keeps.* = !i.ptr(wasm).object_index.ptr(wasm).is_from_own_backend;
                if (!keeps.*) has_own_code = true;
            },
            .zcu_func => has_own_code = true,
            else => {}, // Too small to start the optimizer for them.
        }
    }
    // The optimizer moves code, and removes functions.
    const optimize = !is_obj and has_own_code and !wasm.any_function_index_in_data and
        !f.custom_sections.has_indexes and !f.custom_sections.has_code_positions;
    // Objects have 5 or 10 bytes for each number that depends on the link. Most need less, which
    // makes programs smaller, but moves code. The optimizer does this at the end, because it decides
    // by the size of the code.
    const short_numbers = !is_obj and !f.custom_sections.has_code_positions;

    // Code section.
    if (functions_len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        const section_offset = binary_bytes.items.len - uleb128size(@intCast(functions_len));

        for (wasm.functions.keys(), 0..) |resolution, function_index| switch (resolution.unpack(wasm)) {
            .unresolved => unreachable,
            .__wasm_apply_global_tls_relocs => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try f.emitApplyGlobalTlsRelocsFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .__wasm_apply_data_relocs => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try f.emitApplyDataRelocsFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .__wasm_start => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try f.emitStartFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .__wasm_call_ctors => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitCallCtorsFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .__wasm_init_memory => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitInitMemoryFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .__wasm_init_tls => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitInitTlsFunction(wasm, binary_bytes);
                if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
            },
            .weak_function, .mismatch_function => {
                try appendLeb128(gpa, binary_bytes, @as(u32, 3));
                try binary_bytes.appendSlice(gpa, &.{
                    0, // no locals
                    @backingInt(std.wasm.Opcode.@"unreachable"),
                    @backingInt(std.wasm.Opcode.end),
                });
            },
            .object_function => |i| {
                const ptr = i.ptr(wasm);
                const code = ptr.code.slice(wasm);
                const size_start = binary_bytes.items.len;
                try appendLeb128(gpa, binary_bytes, code.len);
                const code_start = binary_bytes.items.len;
                const output_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
                try binary_bytes.appendSlice(gpa, code);
                if (is_obj) {
                    try processRelocs(
                        wasm,
                        &f.code_relocs,
                        output_offset,
                        ptr.offset,
                        ptr.relocations(wasm),
                        ptr.object_index,
                    );
                } else {
                    applyRelocs(binary_bytes.items[code_start..], ptr.offset, null, ptr.relocations(wasm), ptr.object_index, wasm);
                    if (short_numbers and (!optimize or keeps_code[function_index])) {
                        const new_len = shortenRelocs(binary_bytes.items[code_start..], ptr.offset, ptr.relocations(wasm), wasm);
                        var w: std.Io.Writer = .fixed(binary_bytes.items[size_start..code_start]);
                        w.writeUleb128(new_len) catch unreachable; // It is not longer than the old one.
                        const new_start = size_start + w.end;
                        @memmove(binary_bytes.items[new_start..][0..new_len], binary_bytes.items[code_start..][0..new_len]);
                        binary_bytes.shrinkRetainingCapacity(new_start + new_len);
                    }
                    const params = ptr.type_index.ptr(wasm).params.slice(wasm);
                    if (params.len + localsLen(code) > Optimizer.max_function_locals and (!optimize or keeps_code[function_index])) {
                        if (try compactLastFunction(gpa, binary_bytes, size_start, params, is64)) {
                            try f.large_functions.append(gpa, @fromBackingInt(@intCast(function_index)));
                        }
                    }
                }
            },
            .zcu_func => |i| {
                const function_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);

                log.debug("lowering function code for '{s}'", .{resolution.name(wasm).?});

                const zcu = comp.zcu.?;
                const ip = &zcu.intern_pool;
                const ip_index = i.key(wasm).*;
                switch (ip.indexToKey(ip_index)) {
                    .enum_type => {
                        try emitTagIndexFunction(wasm, binary_bytes, ip_index);
                    },
                    else => {
                        if (!zcu_references.?.contains(.wrap(.{ .func = ip_index }))) {
                            assert(is_obj);
                            try binary_bytes.appendSlice(gpa, &.{
                                0, // no locals
                                @backingInt(std.wasm.Opcode.@"unreachable"),
                                @backingInt(std.wasm.Opcode.end),
                            });
                            continue;
                        }
                        const func = i.value(wasm).function;
                        const mir: Mir = .{
                            .instructions = wasm.mir_instructions.slice().subslice(func.instructions_off, func.instructions_len),
                            .extra = wasm.mir_extra.items[func.extra_off..][0..func.extra_len],
                            .locals = wasm.mir_locals.items[func.locals_off..][0..func.locals_len],
                            .prologue = func.prologue,
                            // These fields are unused by `lower`.
                            .uavs = undefined,
                            .indirect_function_set = undefined,
                            .func_tys = undefined,
                            .error_name_table_ref_count = undefined,
                        };
                        const body_start: u32 = @intCast(binary_bytes.items.len);
                        const relocs_start: u32 = @intCast(wasm.zcu_relocations.len);
                        defer wasm.zcu_relocations.shrinkRetainingCapacity(relocs_start);
                        try mir.lower(wasm, binary_bytes);
                        const relocs_len: u32 = @intCast(wasm.zcu_relocations.len - relocs_start);
                        if (is_obj) {
                            const body_len: u32 = @intCast(binary_bytes.items.len - @as(usize, body_start));
                            const output_offset = function_offset + uleb128size(body_len);
                            try processZcuRelocs(
                                wasm,
                                &f.code_relocs,
                                output_offset,
                                body_start,
                                .{ .off = relocs_start, .len = relocs_len },
                            );
                        }
                    },
                }
            },
        };

        for (f.command_exports.keys()) |function_index| {
            const code_start = try reserveSize(gpa, binary_bytes);
            defer replaceSize(binary_bytes, code_start);
            try emitCommandExportFunction(wasm, binary_bytes, function_index);
            if (short_numbers and !optimize) shortenFunction(binary_bytes, code_start + max_size_encoding);
        }

        if (is_obj) writeRelocValues(wasm, binary_bytes.items[section_offset..], 0, f.code_relocs.items);

        replaceVecSectionHeader(binary_bytes, header_offset, .code, @intCast(functions_len));
        code_section_index = section_index;
        section_index += 1;
    }

    // Position-independent modules do this in `__wasm_apply_data_relocs`.
    if (!is_obj and wasm.pic == .none) {
        for (wasm.uav_fixups.items) |uav_fixup| {
            const ds_id: Wasm.DataSegmentId = .pack(wasm, .{ .uav_exe = uav_fixup.uavs_exe_index });
            const vaddr = f.data_segments.get(ds_id).? +% uav_fixup.addend;
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[uav_fixup.offset..][0..4], @truncate(vaddr), .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[uav_fixup.offset..][0..8], vaddr, .little);
            }
        }
        for (wasm.nav_fixups.items) |nav_fixup| {
            const vaddr = wasm.navAddr(nav_fixup.nav_index) +% nav_fixup.addend;
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[nav_fixup.offset..][0..4], @truncate(vaddr), .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[nav_fixup.offset..][0..8], vaddr, .little);
            }
        }
        for (wasm.func_table_fixups.items) |fixup| {
            const out_index = if (wasm.isNullFunctionNav(fixup.nav_index))
                null
            else
                Wasm.OutputFunctionIndex.fromIpNavOptional(wasm, fixup.nav_index);
            const table_index: u32 = if (out_index) |index|
                IndirectFunctionTableIndex.fromOutputFunctionIndex(&wasm.flush_buffer, index).toAbi(wasm)
            else
                0;
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[fixup.offset..][0..4], table_index, .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[fixup.offset..][0..8], table_index, .little);
            }
        }
    }

    // Data section.
    if (f.data_segment_groups.items.len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        const section_offset = binary_bytes.items.len - uleb128size(@intCast(f.data_segment_groups.items.len));

        var group_index: u32 = 0;
        var segment_offset: u64 = 0;
        var group_start_addr: u64 = segment_vaddrs[0];
        var group_end_addr = f.data_segment_groups.items[group_index].end_addr;
        var first_segment_in_group = true;
        for (segment_ids, segment_vaddrs) |segment_id, segment_vaddr| {
            // Segments and groups can be empty, so the address does not tell where a group starts.
            const is_last_group = group_index + 1 == f.data_segment_groups.items.len;
            const is_after_group = if (is_last_group)
                !first_segment_in_group and segment_vaddr >= group_end_addr
            else
                f.data_segment_groups.items[group_index + 1].first_segment == segment_id;
            if (is_after_group) {
                if (is_last_group) break; // All remaining segments are zero.
                try binary_bytes.appendNTimes(gpa, 0, @intCast(group_end_addr - group_start_addr - segment_offset));
                group_index += 1;
                group_start_addr = segment_vaddr;
                group_end_addr = f.data_segment_groups.items[group_index].end_addr;
                segment_offset = 0;
                first_segment_in_group = true;
            }
            if (first_segment_in_group) {
                first_segment_in_group = false;
                const group_size = group_end_addr - group_start_addr;
                log.debug("emit data section group, {d} bytes", .{group_size});
                const flags: Object.DataSegmentFlags = if (segment_id.isPassive(wasm)) .passive else .active;
                try appendLeb128(gpa, binary_bytes, @backingInt(flags));
                // Passive segments are initialized at runtime.
                if (flags != .passive) {
                    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, binary_bytes);
                    defer binary_bytes.* = aw.toArrayList();
                    try emitInit(&aw.writer, if (wasm.pic != .none)
                        .{ .global_get = @backingInt(Wasm.GlobalIndex.fromSymbolName(wasm, wasm.preloaded_strings.__memory_base)) }
                    else if (is64)
                        .{ .i64_const = @bitCast(group_start_addr) }
                    else
                        .{ .i32_const = @bitCast(@as(u32, @intCast(group_start_addr))) });
                }
                try appendLeb128(gpa, binary_bytes, group_size);
            }
            if (segment_id.isEmpty(wasm)) {
                if (is_obj) {
                    const group_size = group_end_addr - group_start_addr;
                    try binary_bytes.appendNTimes(gpa, 0, @intCast(group_size - segment_offset));
                    segment_offset = group_size;
                }
                continue;
            }

            // Padding for alignment.
            const needed_offset = segment_vaddr - group_start_addr;
            try binary_bytes.appendNTimes(gpa, 0, @intCast(needed_offset - segment_offset));
            segment_offset = needed_offset;

            const code_start = binary_bytes.items.len;
            const output_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
            const first_reloc = f.data_relocs.items.len;
            append: {
                const code = switch (segment_id.unpack(wasm)) {
                    .__zig_error_names => {
                        try binary_bytes.appendSlice(gpa, wasm.error_name_bytes.items);
                        break :append;
                    },
                    .__zig_error_name_table => {
                        if (is_obj) {
                            try emitRelocatableNameTable(
                                wasm,
                                binary_bytes,
                                &f.data_relocs,
                                output_offset,
                                wasm.error_name_offs.items,
                                wasm.error_name_bytes.items,
                                .__zig_error_names,
                            );
                        } else {
                            const base = f.data_segments.get(.__zig_error_names).?;
                            try emitTagNameTable(wasm, binary_bytes, wasm.error_name_offs.items, wasm.error_name_bytes.items, base, is64);
                        }
                        break :append;
                    },
                    .__zig_tag_names => {
                        try binary_bytes.appendSlice(gpa, wasm.tag_name_bytes.items);
                        break :append;
                    },
                    .__zig_tag_name_table => {
                        if (is_obj) {
                            try emitRelocatableNameTable(
                                wasm,
                                binary_bytes,
                                &f.data_relocs,
                                output_offset,
                                wasm.tag_name_offs.items,
                                wasm.tag_name_bytes.items,
                                .__zig_tag_names,
                            );
                        } else {
                            const base = f.data_segments.get(.__zig_tag_names).?;
                            try emitTagNameTable(wasm, binary_bytes, wasm.tag_name_offs.items, wasm.tag_name_bytes.items, base, is64);
                        }
                        break :append;
                    },
                    .__merged_strings => {
                        try binary_bytes.appendSlice(gpa, f.merged_strings.bytes.items);
                        break :append;
                    },
                    .object => |i| {
                        const ptr = i.ptr(wasm);
                        try binary_bytes.appendSlice(gpa, ptr.payload.slice(wasm));
                        if (is_obj) {
                            try processRelocs(
                                wasm,
                                &f.data_relocs,
                                output_offset,
                                ptr.offset,
                                ptr.relocations(wasm),
                                ptr.object_index,
                            );
                        } else {
                            applyRelocs(binary_bytes.items[code_start..], ptr.offset, segment_vaddr, ptr.relocations(wasm), ptr.object_index, wasm);
                        }
                        break :append;
                    },
                    inline .uav_obj, .nav_obj => |i| {
                        const zcu_data = i.value(wasm);
                        try binary_bytes.appendSlice(gpa, zcu_data.code.slice(wasm));
                        try processZcuRelocs(
                            wasm,
                            &f.data_relocs,
                            output_offset,
                            zcu_data.code.off.unwrap().?,
                            zcu_data.relocs,
                        );
                        break :append;
                    },
                    inline .uav_exe, .nav_exe => |i| i.value(wasm).code,
                };
                try binary_bytes.appendSlice(gpa, code.slice(wasm));
            }
            if (is_obj) writeRelocValues(
                wasm,
                binary_bytes.items[section_offset..],
                segment_vaddr -% output_offset,
                f.data_relocs.items[first_reloc..],
            );
            segment_offset += binary_bytes.items.len - code_start;
        }
        try binary_bytes.appendNTimes(gpa, 0, @intCast(group_end_addr - group_start_addr - segment_offset));

        replaceVecSectionHeader(binary_bytes, header_offset, .data, @intCast(f.data_segment_groups.items.len));
        data_section_index = section_index;
        section_index += 1;
    }

    if (is_obj) {
        const first_custom_section = section_index;
        try f.custom_sections.write(wasm, binary_bytes, &.{});

        var symbol_table_offsets: SymbolTableOffsets = undefined;
        {
            const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
            defer writeCustomSectionHeader(binary_bytes, header_offset);

            const linking_name = "linking";
            try appendLeb128(gpa, binary_bytes, @as(u32, linking_name.len));
            try binary_bytes.appendSlice(gpa, linking_name);

            try appendLeb128(gpa, binary_bytes, @as(u32, 2));

            // WASM_SEGMENT_INFO
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.segment_info));

                const total_data_segments: u32 = @intCast(f.data_segment_groups.items.len);
                try appendLeb128(gpa, binary_bytes, total_data_segments);

                for (f.data_segment_groups.items) |group| {
                    const segment = group.first_segment;
                    const full_name = segment.name(wasm);
                    const prefix, _ = splitSegmentName(full_name);
                    // `__start_x` is for the section `x`, and not for `x.y`.
                    const name = if (Wasm.isCIdentifier(prefix)) full_name else prefix;
                    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                    try binary_bytes.appendSlice(gpa, name);

                    try appendLeb128(gpa, binary_bytes, @as(u32, segment.alignment(wasm).toLog2Units()));

                    var flags: u32 = 0;
                    if (segment.isStrings(wasm)) flags |= 1;
                    if (segment.isTls(wasm)) flags |= 2;
                    if (segment.isRetain(wasm)) flags |= 4;
                    try appendLeb128(gpa, binary_bytes, flags);
                }
            }

            // WASM_SYMBOL_TABLE
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.symbol_table));

                const total_symbols: u32 = @intCast(
                    f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                        wasm.functions.entries.len +
                        f.function_export_symbols.entries.len +
                        f.data_imports.entries.len + wasm.datas.entries.len + f.data_exports.entries.len +
                        f.global_imports.entries.len + wasm.globals.entries.len +
                        f.tag_imports.entries.len + wasm.tags.entries.len +
                        f.custom_sections.sections.entries.len +
                        wasm.table_imports.entries.len + wasm.tables.entries.len,
                );
                try appendLeb128(gpa, binary_bytes, total_symbols);
                var symbol_count: u32 = 0;

                // SYMTAB_FUNCTION
                {
                    symbol_table_offsets.function = symbol_count;
                    for (f.function_imports.keys(), f.function_imports.values(), 0..) |symbol_name, i, function_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        const flags = i.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        if (flags.explicit_name) {
                            const name = symbol_name.slice(wasm);
                            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                            try binary_bytes.appendSlice(gpa, name);
                        }
                        symbol_count += 1;
                    }
                    const intrinsic_flags: Wasm.SymbolFlags = .{ .undefined = true };
                    for (f.intrinsic_function_imports.keys(), f.function_imports.entries.len..) |_, function_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        try appendLeb128(gpa, binary_bytes, intrinsic_flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        symbol_count += 1;
                    }
                    for (
                        wasm.functions.keys(),
                        f.function_imports.entries.len + f.intrinsic_function_imports.entries.len..,
                    ) |resolution, function_index| {
                        const name = resolution.name(wasm).?;
                        var flags = resolution.flags(wasm);
                        if (is_obj) {
                            if (wasm.getExistingString(name)) |name_string| {
                                if (object_exports.marksSymbol(
                                    name_string,
                                    Wasm.FunctionIndex.fromResolution(wasm, resolution).?,
                                )) flags.exported = true;
                            }
                        }
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                    for (
                        f.function_export_symbols.keys(),
                        f.function_export_symbols.values(),
                    ) |name_string, symbol| {
                        const name = name_string.slice(wasm);
                        const function_index: Wasm.OutputFunctionIndex = .fromFunctionIndex(
                            wasm,
                            symbol.function_index,
                        );
                        var flags = symbol.flags;
                        if (object_exports.marksSymbol(name_string, symbol.function_index)) {
                            flags.exported = true;
                        }
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @backingInt(function_index));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_DATA
                {
                    symbol_table_offsets.data = symbol_count;
                    for (f.data_imports.keys(), f.data_imports.values()) |name_string, data_index| {
                        const name = name_string.slice(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        const flags = data_index.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                    for (wasm.datas.keys()) |resolution| {
                        var buf: [32]u8 = undefined;
                        const name = resolution.name(wasm, &buf);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());

                        const data_loc = resolution.dataLoc(wasm);
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);

                        const segment_index = f.data_segments.getIndex(data_loc.segment).?;
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(segment_index)));
                        try appendLeb128(gpa, binary_bytes, data_loc.offset);
                        try appendLeb128(gpa, binary_bytes, resolution.size(wasm));
                        symbol_count += 1;
                    }
                    for (f.data_exports.keys(), f.data_exports.values()) |name_string, symbol| {
                        const name = name_string.slice(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        try appendLeb128(gpa, binary_bytes, symbol.flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);

                        const data_loc = symbol.resolution.dataLoc(wasm);
                        const segment_index = f.data_segments.getIndex(data_loc.segment).?;
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(segment_index)));
                        try appendLeb128(gpa, binary_bytes, data_loc.offset);
                        try appendLeb128(gpa, binary_bytes, symbol.resolution.size(wasm));
                        symbol_count += 1;
                    }
                }

                // SYMTAB_GLOBAL
                {
                    symbol_table_offsets.global = symbol_count;
                    for (f.global_imports.keys(), f.global_imports.values(), 0..) |name, i, global_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.global));
                        const flags = i.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
                        if (flags.explicit_name) try appendName(gpa, binary_bytes, name.slice(wasm));
                        symbol_count += 1;
                    }
                    for (wasm.globals.keys(), f.globalImportsLen()..) |resolution, global_index| {
                        var buf: [32]u8 = undefined;
                        const name = resolution.name(wasm, &buf).?;
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.global));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_TAG
                {
                    symbol_table_offsets.tag = symbol_count;
                    for (f.tag_imports.values(), 0..) |id, tag_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.tag));
                        const flags = id.value(wasm).flags;
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
                        if (flags.explicit_name) {
                            const name = id.symbolName(wasm).slice(wasm);
                            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                            try binary_bytes.appendSlice(gpa, name);
                        }
                        symbol_count += 1;
                    }
                    for (wasm.tags.keys(), f.tag_imports.entries.len..) |resolution, tag_index| {
                        const name = (resolution.name(wasm).unwrap() orelse unreachable).slice(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.tag));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_SECTION
                {
                    symbol_table_offsets.section = symbol_count;
                    const flags: Wasm.SymbolFlags = .{ .binding = .local };
                    for (first_custom_section..first_custom_section + f.custom_sections.sections.count()) |section| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.section));
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(section)));
                        symbol_count += 1;
                    }
                }

                // SYMTAB_TABLE
                {
                    symbol_table_offsets.table = symbol_count;
                    for (wasm.table_imports.keys(), wasm.table_imports.values(), 0..) |name, i, table_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.table));
                        const flags = i.value(wasm).flags;
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(table_index)));
                        if (flags.explicit_name) try appendName(gpa, binary_bytes, name.slice(wasm));
                        symbol_count += 1;
                    }
                    for (wasm.tables.keys(), wasm.table_imports.entries.len..) |resolution, table_index| {
                        const name = resolution.name(wasm).?;
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.table));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(table_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }
                assert(symbol_count == total_symbols);
            }

            // WASM_INIT_FUNCS
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.init_funcs));

                try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(f.sorted_init_funcs.items.len)));

                for (f.sorted_init_funcs.items) |init_func| {
                    try appendLeb128(gpa, binary_bytes, init_func.priority);
                    const symbol_index = if (init_func.symbol_name.unwrap()) |name|
                        functionSymbolTableIndex(wasm, symbol_table_offsets, name).?
                    else
                        symbol_table_offsets.function + @backingInt(init_func.outputFunction(wasm));
                    try appendLeb128(gpa, binary_bytes, symbol_index);
                }
            }

            // WASM_COMDAT_INFO
            {
                var groups = try collectComdats(wasm);
                defer {
                    for (groups.values()) |*symbols| symbols.deinit(gpa);
                    groups.deinit(gpa);
                }
                if (groups.entries.len != 0) {
                    const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                    defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.comdat_info));

                    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(groups.entries.len)));
                    for (groups.keys(), groups.values()) |name, symbols| {
                        try appendName(gpa, binary_bytes, name.slice(wasm));
                        try appendLeb128(gpa, binary_bytes, @as(u32, 0)); // flags
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(symbols.items.len)));
                        for (symbols.items) |symbol| {
                            try binary_bytes.append(gpa, @backingInt(symbol.kind));
                            try appendLeb128(gpa, binary_bytes, symbol.index);
                        }
                    }
                }
            }
        }

        if (f.code_relocs.items.len != 0) try emitRelocSection(
            wasm,
            binary_bytes,
            code_section_index.?,
            "reloc.CODE",
            f.code_relocs.items,
            symbol_table_offsets,
        );
        if (f.data_relocs.items.len != 0) try emitRelocSection(
            wasm,
            binary_bytes,
            data_section_index.?,
            "reloc.DATA",
            f.data_relocs.items,
            symbol_table_offsets,
        );
        try f.custom_sections.writeRelocations(wasm, binary_bytes, first_custom_section, symbol_table_offsets);
    } else if (wasm.keepsSection("name")) {
        try emitNameSection(wasm, f.data_segment_groups.items, binary_bytes);
    }

    // Code of our own backend, if the optimizer does not run.
    var has_long_numbers = short_numbers and has_own_code and !optimize;
    if (optimize) {
        if (Optimizer.optimize(gpa, binary_bytes.items, .{
            .custom_sections = .preserve,
            .optimize_mode = if (comp.root_mod.optimize_mode == .fast) .fast else .small,
            .io = io,
            .cache = if (comp.cache_use == .incremental) &wasm.optimizer_cache else null,
            .keeps_code = keeps_code,
            .short_numbers = true,
        })) |opt_bytes| {
            defer gpa.free(opt_bytes);
            binary_bytes.clearRetainingCapacity();
            try binary_bytes.appendSlice(gpa, opt_bytes);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedFeature,
            error.UnsupportedOpcode,
            error.CustomSectionsPresent,
            error.ComponentNotSupported,
            => has_long_numbers = true,
            error.InvalidInput,
            error.InvalidOutput,
            => |e| return diags.fail("failed to optimize core wasm module: {s}", .{@errorName(e)}),
        }
    }

    if (has_long_numbers) {
        binary_bytes.shrinkRetainingCapacity(Wasm.component.binary.shorten.shortenNumbers(binary_bytes.items));
    }

    if (wasm.pic != .none or wasm.importsData()) {
        // It has to be the first section.
        var dylink: ArrayList(u8) = .empty;
        defer dylink.deinit(gpa);
        try f.emitDylinkSection(wasm, &dylink);
        try binary_bytes.insertSlice(gpa, 8, dylink.items);
    }

    if (!is_obj) try f.custom_sections.write(wasm, binary_bytes, f.large_functions.items);

    const names_own_backend = is_obj and has_own_code;
    if (wasm.keepsSection("producers") or names_own_backend) {
        try emitProducersSection(wasm, binary_bytes, names_own_backend);
    }
    if (wasm.keepsSection("target_features") or is_obj) try emitFeaturesSection(wasm, binary_bytes);

    // An object has none, because a later link would join them.
    if (!is_obj) switch (wasm.base.build_id) {
        .none => {},
        .fast => {
            var id: [16]u8 = undefined;
            std.crypto.hash.sha3.TurboShake128(null).hash(binary_bytes.items, &id, .{});
            try emitBuildIdSection(gpa, binary_bytes, &makeUuid(5, id));
        },
        .uuid => {
            var id: [16]u8 = undefined;
            io.random(&id);
            try emitBuildIdSection(gpa, binary_bytes, &makeUuid(4, id));
        },
        .sha1 => {
            var id: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
            std.crypto.hash.Sha1.hash(binary_bytes.items, &id, .{});
            try emitBuildIdSection(gpa, binary_bytes, &id);
        },
        .hexstring => |hs| try emitBuildIdSection(gpa, binary_bytes, hs.toSlice()),
        .md5 => return diags.fail("build-id 'md5' is not supported for WebAssembly", .{}),
    };

    if (!wasm.base.isStaticLib()) try Report.writeMap(wasm, binary_bytes.items, optimize);

    // Finally, write the entire binary into the file.
    if (wasm.base.isStaticLib()) {
        var builder: Wasm.Archive.Builder = .{};
        defer builder.deinit(gpa);
        for (wasm.inputs.items) |input| switch (input) {
            .member => |member| try builder.appendWithSymbols(gpa, member.name, member.contents, member.symbols.items),
            else => {},
        };

        // TODO: pass ZCU data and symbols to write, so reparsing not needed
        if (comp.zcu != null and comp.zcu.?.llvm_object == null) {
            const name = try std.fmt.allocPrint(gpa, "{s}_zcu.o", .{comp.root_name});
            defer gpa.free(name);
            try builder.append(gpa, name, binary_bytes.items);
        }
        var file_writer = (try wasm.openOutput()).writer(io, &.{});
        builder.write(&file_writer.interface) catch |err| switch (err) {
            error.WriteFailed => return file_writer.err.?,
        };
        file_writer.end() catch |err| switch (err) {
            error.WriteFailed => return file_writer.err.?,
            else => |e| return e,
        };
    } else if (!is_obj and (target.os.tag == .wasip2 or target.os.tag == .wasip3)) {
        var wit_arena_allocator = std.heap.ArenaAllocator.init(gpa);
        defer wit_arena_allocator.deinit();
        const wit_sources = try readWitSources(wasm, wit_arena_allocator.allocator());

        const custom_adapter_bytes = if (wasm.wasi_adapter_path) |adapter_path|
            std.Io.Dir.cwd().readFileAlloc(io, adapter_path, gpa, .unlimited) catch |err|
                return diags.fail("failed to read WASI adapter file '{s}': {s}", .{ adapter_path, @errorName(err) })
        else
            null;
        defer if (custom_adapter_bytes) |b| gpa.free(b);

        var missing_export: []const u8 = undefined;
        var component_error: []const u8 = undefined;
        const component_bytes = Wasm.component.linkComponent(gpa, binary_bytes.items, .{
            .exec_model = wasm.componentExecModel(),
            .wasi_version = if (target.os.tag == .wasip3) .p3 else .p2,
            .wit_source = wit_sources.wit_source,
            .wit_world = wasm.wit_world,
            .component_types = wit_sources.component_types,
            .custom_adapter_bytes = custom_adapter_bytes,
            .missing_export = &missing_export,
            .component_error = &component_error,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingWorldExport => {
                defer gpa.free(missing_export);
                return diags.fail("the WIT world exports '{s}', but the program does not", .{missing_export});
            },
            error.InvalidWorldExport,
            error.UnsupportedImport,
            error.CoreImportSignatureMismatch,
            error.IncompleteWit,
            => {
                defer gpa.free(component_error);
                return diags.fail("{s}", .{component_error});
            },
            else => return diags.fail("failed to build WASI component: {s}", .{@errorName(err)}),
        };
        defer gpa.free(component_bytes);

        try wasm.writeOutput(component_bytes);
    } else {
        try wasm.writeOutput(binary_bytes.items);
    }
}

const VirtualAddrs = struct {
    global_base: u64,
    data_end: u64,
    stack_low: u64,
    /// The initial value, which is the upper end of the stack.
    stack_pointer: u64,
    heap_base: u64,
    heap_end: u64,
    wasm_first_page_end: u64,
    tls_base: ?u64,
    tls_align: Alignment,
    tls_size: ?u64,
    init_memory_flag: ?u64,
};

fn emitNameSection(
    wasm: *Wasm,
    data_segment_groups: []const DataSegmentGroup,
    binary_bytes: *ArrayList(u8),
) !void {
    const f = &wasm.flush_buffer;
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    var export_names: std.AutoHashMapUnmanaged(Wasm.FunctionIndex, String) = .empty;
    defer export_names.deinit(gpa);
    for (wasm.function_exports.keys(), wasm.function_exports.values()) |name, function_index| {
        _ = try export_names.getOrPutValue(gpa, function_index, name);
    }

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    const name_name = "name";
    try appendLeb128(gpa, binary_bytes, @as(u32, name_name.len));
    try binary_bytes.appendSlice(gpa, name_name);

    if (!wasm.base.isRelocatable()) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.module));
        const name = std.fs.path.basename(wasm.base.emit.sub_path);
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
        try binary_bytes.appendSlice(gpa, name);
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.function));

        const total_functions: u32 = @intCast(
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                wasm.functions.entries.len + f.command_exports.entries.len,
        );
        try appendLeb128(gpa, binary_bytes, total_functions);

        for (f.function_imports.keys(), 0..) |name, function_index| {
            try appendFunctionName(gpa, binary_bytes, function_index, name.slice(wasm), "");
        }
        for (f.intrinsic_function_imports.keys(), f.function_imports.entries.len..) |name, function_index| {
            try appendFunctionName(gpa, binary_bytes, function_index, name.slice(wasm), "");
        }
        for (
            wasm.functions.keys(),
            0..,
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len..,
        ) |resolution, def_index, function_index| {
            const func_idx: Wasm.FunctionIndex = @fromBackingInt(@intCast(def_index));
            const name = if (export_names.get(func_idx)) |export_name| export_name.slice(wasm) else resolution.name(wasm).?;
            try appendFunctionName(gpa, binary_bytes, function_index, name, "");
        }
        for (f.command_exports.keys(), total_functions - f.command_exports.entries.len..) |func_idx, function_index| {
            const name = if (export_names.get(func_idx)) |export_name| export_name.slice(wasm) else func_idx.ptr(wasm).name(wasm).?;
            try appendFunctionName(gpa, binary_bytes, function_index, name, ".command_export");
        }
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.global));

        const total_globals: u32 = @intCast(f.globalImportsLen() + wasm.globals.entries.len);
        try appendLeb128(gpa, binary_bytes, total_globals);

        for (f.global_imports.keys(), 0..) |name_index, global_index| {
            const name = name_index.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (f.got_imports.keys(), f.global_imports.entries.len..) |got, global_index| {
            const name = switch (got) {
                .data_import, .function_import => |name| name.slice(wasm),
                else => unreachable,
            };
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (wasm.globals.keys(), f.globalImportsLen()..) |resolution, global_index| {
            var buf: [32]u8 = undefined;
            const name = resolution.name(wasm, &buf).?;
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.data_segment));

        const total_data_segments: u32 = @intCast(data_segment_groups.len);
        try appendLeb128(gpa, binary_bytes, total_data_segments);

        for (data_segment_groups, 0..) |group, i| {
            const name, _ = splitSegmentName(group.first_segment.name(wasm));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(i)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }

    const total_tags: u32 = @intCast(f.tag_imports.entries.len + wasm.tags.entries.len);
    if (total_tags > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.tag));

        try appendLeb128(gpa, binary_bytes, total_tags);

        for (f.tag_imports.keys(), 0..) |name_index, tag_index| {
            const name = name_index.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (wasm.tags.keys(), f.tag_imports.entries.len..) |resolution, tag_index| {
            const name = (resolution.name(wasm).unwrap() orelse unreachable).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }
}

fn appendFunctionName(
    gpa: Allocator,
    binary_bytes: *ArrayList(u8),
    function_index: usize,
    name: []const u8,
    suffix: []const u8,
) !void {
    const demangled: Wasm.DemangledName = .init(name);
    defer demangled.deinit();
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(demangled.name.len + suffix.len)));
    try binary_bytes.appendSlice(gpa, demangled.name);
    try binary_bytes.appendSlice(gpa, suffix);
}

/// Each thread has its own thread-local data, so with threads, an access to other data as
/// thread-local would use a wrong address.
fn checkTlsAccesses(f: *const Flush, wasm: *Wasm, allow_undefined: bool) !void {
    for (wasm.tls_accesses.keys(), wasm.tls_accesses.values()) |name, object_index| {
        try f.checkTlsAccess(wasm, name, .fromObject(object_index, wasm), allow_undefined);
    }

    const zcu = wasm.base.comp.zcu orelse return;
    const ip = &zcu.intern_pool;
    for (wasm.zcu_tls_accesses.keys()) |nav_index| {
        const ext = ip.getNav(nav_index).getExtern(ip) orelse continue;
        try f.checkTlsAccess(wasm, wasm.imports.get(ext.owner_nav).?, .zig_object_nofile, allow_undefined);
    }
}

/// The distance of a symbol from the start of the module only exists if the module defines it.
fn checkRelativeAccesses(wasm: *Wasm) void {
    for (wasm.relative_accesses.keys(), wasm.relative_accesses.values()) |symbol, object_index| {
        const name = switch (symbol) {
            .data_import => |name| name: {
                if (wasm.dataResolutionByName(name) != null) continue;
                break :name name;
            },
            .function_import => |name| name: {
                if (Wasm.FunctionIndex.fromSymbolName(wasm, name)) |index| {
                    if (index.ptr(wasm).unpack(wasm) != .weak_function) continue;
                }
                break :name name;
            },
            .data, .data_export, .function => unreachable,
        };
        Wasm.SourceLocation.fromObject(object_index, wasm).addError(
            wasm,
            "'{f}' has to be defined in the same module; recompile with -fPIC",
            .{name.fmtSymbol(wasm)},
        );
    }
}

fn checkTlsAccess(
    f: *const Flush,
    wasm: *Wasm,
    name: String,
    access: Wasm.SourceLocation,
    allow_undefined: bool,
) !void {
    const resolution = wasm.dataResolutionByName(name) orelse
        Wasm.ObjectDataImport.Resolution.fromSyntheticName(wasm, name) orelse {
        // A strong one is an error like other undefined data, unless an option allows it or a shared
        // library defines it. But it is not in the thread-local data of this module then.
        const is_reported = !allow_undefined and wasm.options.unresolved_symbols != .ignore and
            wasm.options.unresolved_symbols != .warn and !wasm.isAllowedUndefined(name) and
            f.data_imports.contains(name) and !wasm.definesSharedData(name);
        if (!is_reported) {
            access.addError(wasm, "undefined thread-local data: {f}", .{name.fmtSymbol(wasm)});
        }
        return;
    };
    const has_threads = wasm.base.comp.config.shared_memory or wasm.hasCooperativeTls();
    if (!has_threads) return;
    // The flag of the symbol can be wrong in objects of older versions.
    if (!resolution.isSynthetic() and resolution.dataLoc(wasm).segment.isTls(wasm)) return;
    const definition: Wasm.SourceLocation = switch (resolution.unpack(wasm)) {
        .object => |i| .fromObject(i.ptr(wasm).segment.ptr(wasm).object_index, wasm),
        else => if (resolution.isSynthetic()) .none else .zig_object_nofile,
    };
    var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
    try err.addMsg("symbol '{f}' is accessed as thread-local, but it is not", .{name.fmtSymbol(wasm)});
    access.addNote(&err, "accessed here", .{});
    definition.addNote(&err, "defined here", .{});
}

/// The threads of WASI 0.3 only have their own thread-local variables if C code is compiled and linked for that.
fn reportSharedThreadLocals(f: *const Flush, wasm: *Wasm) Allocator.Error!void {
    if (!wasm.options.check_features) return;
    for (f.function_imports.values()) |id| {
        if (id.createsThread(wasm)) break;
    } else return;

    const Culprit = union(enum) {
        compiled_without: Wasm.SourceLocation,
        linked_without: Wasm.SourceLocation,
        bitcode: Lto.File.Index,
    };
    var first: [4]Culprit = undefined;
    var count: usize = 0;
    var bitcode_is_shared = false;
    for (wasm.objects.items, 0..) |*object, i| {
        if (!object.is_included or object.is_runtime) continue;
        const index: Wasm.ObjectIndex = @fromBackingInt(@intCast(i));
        const location: Wasm.SourceLocation = .fromObject(index, wasm);
        // Zig code knows at compile time whether there are threads.
        if (location.unpackForMessage(wasm) == .zig_object_nofile) continue;
        // LLVM adds this if it replaced thread-local variables, or atomic operations, by normal ones.
        const forbids_threads = for (object.features.slice(wasm)) |feature| {
            if (feature.tag == .@"shared-mem" and feature.prefix == .@"-") break true;
        } else false;
        const culprit: Culprit = if (forbids_threads)
            .{ .compiled_without = location }
        else if (object.has_tls and !wasm.hasCooperativeTls())
            .{ .linked_without = location }
        else
            continue;
        if (wasm.lto.isOutput(index)) {
            // It can have code of wazig's libraries too.
            bitcode_is_shared = true;
            continue;
        }
        if (count < first.len) first[count] = culprit;
        count += 1;
    }
    if (bitcode_is_shared) for (wasm.lto.linked.items) |file| {
        if (!file.ptr(&wasm.lto).has_tls) continue;
        if (count < first.len) first[count] = .{ .bitcode = file };
        count += 1;
    };
    if (count == 0) return;

    const shown = @min(count, first.len);
    var err = try wasm.base.comp.link_diags.addErrorWithNotes(shown + @intFromBool(count > shown));
    try err.addMsg("threads could share thread-local variables; compile and link with -pthread, or with -fno-single-threaded if it is not zig cc", .{});
    for (first[0..shown]) |culprit| switch (culprit) {
        .compiled_without => |location| location.addNote(&err, "compiled without the option", .{}),
        .linked_without => |location| location.addNote(&err, "has thread-local variables, but the program is linked without the option", .{}),
        .bitcode => |index| {
            const file = index.ptr(&wasm.lto);
            const member_name = file.member_name orelse "";
            const open, const close = if (file.member_name == null) .{ "", "" } else .{ "(", ")" };
            err.addNote("{f}{s}{s}{s}: has thread-local variables, but not all LLVM bitcode is compiled and linked with the option", .{
                file.path, open, member_name, close,
            });
        },
    };
    if (count > shown) err.addNote("and {d} more", .{count - shown});
}

/// Engines without `mutable_globals` refuse modules that import or export a mutable global.
fn reportMutableGlobals(f: *const Flush, wasm: *Wasm) void {
    const diags = &wasm.base.comp.link_diags;
    const message = "{f}: cannot {s} the mutable global '{f}', because the target CPU does not have mutable_globals";
    for (f.global_imports.keys(), f.global_imports.values()) |name, id| {
        if (!id.globalType(wasm).mutable) continue;
        diags.addError(message, .{ id.sourceLocation(wasm).fmt(wasm), "import", name.fmtSymbol(wasm) });
    }
    for (wasm.global_exports.items) |exp| {
        const is_mutable, const location: Wasm.SourceLocation = switch (exp.resolution.unpack(wasm)) {
            .__stack_pointer, .__tls_base => .{ true, .none },
            .asm_global => |i| .{ i.value(wasm).mutable, .zig_object_nofile },
            .object_global => |i| .{ i.ptr(wasm).flags.global_type.mutable, .fromObject(i.ptr(wasm).object_index, wasm) },
            else => continue, // The address of a variable is constant.
        };
        if (is_mutable) diags.addError(message, .{ location.fmt(wasm), "export", exp.name.fmtSymbol(wasm) });
    }
}

/// The functions and symbols of the selected entries in `Wasm.object_function_exports`.
const ObjectExports = struct {
    functions: std.AutoHashMapUnmanaged(Wasm.FunctionIndex, void) = .empty,
    symbols: std.AutoHashMapUnmanaged(Symbol, void) = .empty,

    const Symbol = struct { name: String, function_index: Wasm.FunctionIndex };

    fn init(gpa: Allocator, wasm: *const Wasm) Allocator.Error!ObjectExports {
        var result: ObjectExports = .{};
        errdefer result.deinit(gpa);
        for (wasm.object_function_exports.items) |exp| {
            const function_index = exp.functionIndex(wasm) orelse continue;
            try result.functions.put(gpa, function_index, {});
            const name = exp.symbol_name.unwrap() orelse continue;
            try result.symbols.put(gpa, .{ .name = name, .function_index = function_index }, {});
        }
        return result;
    }

    fn deinit(exports: *ObjectExports, gpa: Allocator) void {
        exports.functions.deinit(gpa);
        exports.symbols.deinit(gpa);
    }

    fn marksSymbol(exports: *const ObjectExports, name: String, function_index: Wasm.FunctionIndex) bool {
        return exports.symbols.contains(.{ .name = name, .function_index = function_index });
    }
};

const FunctionExport = struct {
    function_index: Wasm.FunctionIndex,
    /// Exports that the linker adds by itself, such as those of `-rdynamic` for functions in
    /// static libraries, give way to those of an object.
    automatic: bool,
    /// Whether the function has an exported symbol with this name.
    is_symbol: bool,
};

fn isArchiveFunction(wasm: *const Wasm, function_index: Wasm.FunctionIndex) bool {
    return switch (function_index.ptr(wasm).unpack(wasm)) {
        .object_function => |i| wasm.lto.isFromLibrary(wasm, i),
        else => false,
    };
}

/// Every export name with its function. The program's own exports win over those of members
/// of static libraries, which may be unused, and two of its own with one name are an error.
fn mergeFunctionExports(
    wasm: *Wasm,
    object_exports: *const ObjectExports,
) Allocator.Error!std.array_hash_map.Auto(String, FunctionExport) {
    const gpa = wasm.base.comp.gpa;
    const diags = &wasm.base.comp.link_diags;
    const cabi_realloc = wasm.getExistingString("cabi_realloc");
    var exports: std.array_hash_map.Auto(String, FunctionExport) = .empty;
    errdefer exports.deinit(gpa);

    for (wasm.function_exports.keys(), wasm.function_exports.values()) |name, function_index| {
        if (object_exports.functions.contains(function_index)) continue;
        try exports.put(gpa, name, .{
            .function_index = function_index,
            .automatic = name == cabi_realloc or isArchiveFunction(wasm, function_index),
            .is_symbol = true,
        });
    }
    for ([_]bool{ false, true }) |archive_members| {
        for (wasm.object_function_exports.items) |exp| {
            if (wasm.lto.isFromLibrary(wasm, exp.function_index) != archive_members) continue;
            const function_index = exp.functionIndex(wasm) orelse continue;
            const gop = try exports.getOrPut(gpa, exp.name);
            if (!gop.found_existing or gop.value_ptr.automatic) {
                gop.value_ptr.* = .{
                    .function_index = function_index,
                    .automatic = false,
                    .is_symbol = exp.symbol_name == exp.name.toOptional(),
                };
            } else if (gop.value_ptr.function_index != function_index and !archive_members) {
                diags.addError("symbol collision: {s}", .{exp.name.slice(wasm)});
            }
        }
    }
    return exports;
}

fn exportsTable(wasm: *const Wasm) bool {
    const has_table = wasm.tables.contains(.__indirect_function_table) or
        wasm.table_imports.contains(wasm.preloaded_strings.__indirect_function_table);
    return has_table and
        (wasm.export_table or wasm.shouldExportTable() or (wasm.defaultExports() == .all and !wasm.import_table));
}

/// An error, a warning, or nothing, as the options say.
fn reportUndefined(wasm: *Wasm, location: Wasm.SourceLocation, comptime kind: []const u8, name: String) void {
    if (wasm.isAllowedUndefined(name)) return;
    switch (wasm.options.unresolved_symbols) {
        .ignore => {},
        .warn => if (wasm.fatal_warnings)
            location.addUndefinedError(wasm, kind, name)
        else
            std.log.warn("{f}: undefined " ++ kind ++ ": {f}", .{ location.fmt(wasm), name.fmtSymbol(wasm) }),
        .report, .import_dynamic => location.addUndefinedError(wasm, kind, name),
    }
}

/// Whether this exports a variable, and only `-rdynamic` asks for it.
fn isAutomaticDataExport(wasm: *const Wasm, name: String) bool {
    if (wasm.missing_exports.contains(name)) return false; // `--export`
    const flags = if (wasm.flush_buffer.data_exports.get(name)) |symbol|
        symbol.flags
    else if (wasm.object_data_imports.get(name)) |import|
        import.flags
    else
        return false;
    return !flags.exported;
}

/// A module is invalid if two of its exports have the same name.
fn checkExportNames(
    wasm: *Wasm,
    function_exports: *const std.array_hash_map.Auto(String, FunctionExport),
) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    var users: std.AutoHashMapUnmanaged(String, []const u8) = .empty;
    defer users.deinit(gpa);

    if (comp.config.export_memory)
        try users.put(gpa, try wasm.internString(wasm.options.memory_export_name), "the memory");
    if (exportsTable(wasm))
        try addExportName(wasm, &users, wasm.preloaded_strings.__indirect_function_table, "the function table");
    for (function_exports.keys()) |name| try addExportName(wasm, &users, name, "a function");
    var i: usize = 0;
    while (i < wasm.global_exports.items.len) {
        const exp = wasm.global_exports.items[i];
        // Any C variable can be called `memory`.
        if (users.contains(exp.name) and isAutomaticDataExport(wasm, exp.name)) {
            _ = wasm.global_exports.orderedRemove(i);
            continue;
        }
        try addExportName(wasm, &users, exp.name, "a global");
        i += 1;
    }
    for (wasm.tag_exports.items) |exp| try addExportName(wasm, &users, exp.name, "a tag");
}

fn addExportName(
    wasm: *Wasm,
    users: *std.AutoHashMapUnmanaged(String, []const u8),
    name: String,
    user: []const u8,
) Allocator.Error!void {
    const gop = try users.getOrPut(wasm.base.comp.gpa, name);
    if (gop.found_existing) wasm.base.comp.link_diags.addError(
        "export name '{s}' is used by {s} and by {s}",
        .{ name.slice(wasm), user, gop.value_ptr.* },
    );
    gop.value_ptr.* = user;
}

/// Writes which CPU features the linked objects use, and those of the target if there is Zig code.
fn emitFeaturesSection(wasm: *const Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const Tag = Wasm.Feature.Tag;

    var used: std.EnumSet(Tag) = .empty;
    var disallowed: std.EnumSet(Tag) = .empty;
    // Features that only newer compilers know.
    var other_used: std.array_hash_map.Auto(String, void) = .empty;
    defer other_used.deinit(gpa);
    var other_disallowed: std.array_hash_map.Auto(String, void) = .empty;
    defer other_disallowed.deinit(gpa);
    if (comp.zcu) |zcu| {
        for (std.enums.values(std.Target.wasm.Feature)) |feature| {
            if (zcu.common_target.cpu.has(.wasm, feature)) used.insert(.fromCpuFeature(feature));
        }
    }
    for (wasm.linked_objects.items) |object| {
        for (object.ptr(wasm).features.slice(wasm)) |feature| switch (feature.prefix) {
            .invalid => unreachable,
            .@"+", .@"=" => used.insert(feature.tag),
            .@"-" => disallowed.insert(feature.tag),
        };
        for (object.ptr(wasm).linking.unknown_features.items) |feature| {
            const names = if (feature.prefix == .@"-") &other_disallowed else &other_used;
            try names.put(gpa, feature.name, {});
        }
    }
    // Only the linker needs to know these.
    if (!wasm.base.isRelocatable()) {
        disallowed = .empty;
        other_disallowed.clearRetainingCapacity();
    }

    const count: u32 = @intCast(used.count() + disallowed.count() + other_used.count() + other_disallowed.count());
    if (count == 0) return;

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);
    try appendName(gpa, binary_bytes, "target_features");
    try appendLeb128(gpa, binary_bytes, count);
    inline for (.{ '+', '-' }, .{ &used, &disallowed }, .{ &other_used, &other_disallowed }) |prefix, features, others| {
        var it = features.iterator();
        while (it.next()) |tag| {
            try binary_bytes.append(gpa, prefix);
            try appendName(gpa, binary_bytes, @tagName(tag));
        }
        for (others.keys()) |name| {
            try binary_bytes.append(gpa, prefix);
            try appendName(gpa, binary_bytes, name.slice(wasm));
        }
    }
}

/// Sets the bits of a UUID that say what kind it is.
fn makeUuid(version: u4, id: [16]u8) [16]u8 {
    var uuid = id;
    uuid[6] = @as(u8, version) << 4 | (uuid[6] & 0xf);
    uuid[8] = 0x80 | (uuid[8] & 0x3f);
    return uuid;
}

/// See https://github.com/WebAssembly/tool-conventions/blob/main/BuildId.md
fn emitBuildIdSection(gpa: Allocator, binary_bytes: *ArrayList(u8), build_id: []const u8) !void {
    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);
    try appendName(gpa, binary_bytes, "build_id");
    try appendName(gpa, binary_bytes, build_id);
}

/// Writes which languages and tools made the linked objects, and that wazig linked them.
fn emitProducersSection(wasm: *Wasm, binary_bytes: *ArrayList(u8), names_own_backend: bool) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    const Versions = std.array_hash_map.Auto(String, String);
    var fields: std.array_hash_map.Auto(String, Versions) = .empty;
    defer {
        for (fields.values()) |*versions| versions.deinit(gpa);
        fields.deinit(gpa);
    }

    const own: [2]Wasm.Producer = .{
        .{
            .field = try wasm.internString("processed-by"),
            .name = try wasm.internString("wazig"),
            .version = try wasm.internString(build_options.version),
        },
        .{
            .field = try wasm.internString("language"),
            .name = try wasm.internString("Zig"),
            .version = try wasm.internString(build_options.zig_version),
        },
    };
    // Of several versions, the first one counts.
    for (own[0..if (comp.zcu == null) 1 else 2]) |producer| try addProducer(gpa, &fields, producer);
    const own_backend_name = try wasm.internString(Object.own_backend_name);
    if (names_own_backend) try addProducer(gpa, &fields, .{
        .field = own[0].field,
        .name = own_backend_name,
        .version = own[0].version,
    });
    for (wasm.linked_objects.items) |object| {
        const producers = object.ptr(wasm).producers;
        for (wasm.object_producers.items[producers.off..][0..producers.len]) |producer| {
            if (producer.name != own_backend_name) try addProducer(gpa, &fields, producer);
        }
    }

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);
    try appendName(gpa, binary_bytes, "producers");
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(fields.count())));
    for (fields.keys(), fields.values()) |field, *versions| {
        try appendName(gpa, binary_bytes, field.slice(wasm));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(versions.count())));
        for (versions.keys(), versions.values()) |name, version| {
            try appendName(gpa, binary_bytes, name.slice(wasm));
            try appendName(gpa, binary_bytes, version.slice(wasm));
        }
    }
}

fn addProducer(
    gpa: Allocator,
    fields: *std.array_hash_map.Auto(String, std.array_hash_map.Auto(String, String)),
    producer: Wasm.Producer,
) Allocator.Error!void {
    const versions = try fields.getOrPutValue(gpa, producer.field, .empty);
    _ = try versions.value_ptr.getOrPutValue(gpa, producer.name, producer.version);
}

/// Appends bytes with their length before them.
fn appendName(gpa: Allocator, binary_bytes: *ArrayList(u8), name: []const u8) Allocator.Error!void {
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
    try binary_bytes.appendSlice(gpa, name);
}

fn splitSegmentName(name: []const u8) struct { []const u8, []const u8 } {
    const start = @intFromBool(name.len >= 1 and name[0] == '.');
    const pivot = mem.findScalarPos(u8, name, start, '.') orelse name.len;
    return .{ name[0..pivot], name[pivot..] };
}

test splitSegmentName {
    {
        const a, const b = splitSegmentName(".data");
        try std.testing.expectEqualStrings(".data", a);
        try std.testing.expectEqualStrings("", b);
    }
}

/// `memory.init` and `data.drop` need this section. Without bulk memory, it is not valid.
fn needsDataCount(f: *const Flush, wasm: *const Wasm) bool {
    const groups = f.data_segment_groups.items;
    if (groups.len == 0) return false;
    if (wasm.cpuFeatures().isEnabled(@backingInt(std.Target.wasm.Feature.bulk_memory))) return true;
    for (groups) |group| if (group.first_segment.isPassive(wasm)) return true;
    return false;
}

fn wantSegmentMerge(
    wasm: *const Wasm,
    a_id: Wasm.DataSegmentId,
    b_id: Wasm.DataSegmentId,
    b_category: Wasm.DataSegmentId.Category,
) bool {
    const a_category = a_id.category(wasm);
    if (a_category != b_category) return false;
    if (a_category == .tls or b_category == .tls) return false;
    if (a_id.isPassive(wasm) != b_id.isPassive(wasm)) return false;
    if (b_category == .zero) return true;
    const a_name = a_id.name(wasm);
    const b_name = b_id.name(wasm);
    const a_prefix, _ = splitSegmentName(a_name);
    const b_prefix, _ = splitSegmentName(b_name);
    if (wasm.base.isRelocatable() and Wasm.isCIdentifier(a_prefix)) return mem.eql(u8, a_name, b_name);
    return mem.eql(u8, a_prefix, b_prefix);
}

/// section id + fixed leb contents size + fixed leb vector length
const section_header_reserve_size = 1 + 5 + 5;
const section_header_size = 5 + 1;

fn reserveVecSectionHeader(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, section_header_reserve_size);
    return @intCast(bytes.items.len - section_header_reserve_size);
}

fn replaceVecSectionHeader(
    bytes: *ArrayList(u8),
    offset: u32,
    section: std.wasm.Section,
    n_items: u32,
) void {
    const size: u32 = @intCast(bytes.items.len - offset - section_header_reserve_size + uleb128size(n_items));
    var buf: [section_header_reserve_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(@backingInt(section)) catch unreachable;
    w.writeUleb128(size) catch unreachable;
    w.writeUleb128(n_items) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, section_header_reserve_size, w.buffered());
}

fn reserveCustomSectionHeader(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, section_header_size);
    return @intCast(bytes.items.len - section_header_size);
}

fn writeCustomSectionHeader(bytes: *ArrayList(u8), offset: u32) void {
    return replaceHeader(bytes, offset, 0); // 0 = 'custom' section
}

fn replaceHeader(bytes: *ArrayList(u8), offset: u32, tag: u8) void {
    const size: u32 = @intCast(bytes.items.len - offset - section_header_size);
    var buf: [section_header_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(tag) catch unreachable;
    w.writeUleb128(size) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, section_header_size, w.buffered());
}

const max_size_encoding = 5;

fn reserveSize(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, max_size_encoding);
    return @intCast(bytes.items.len - max_size_encoding);
}

fn replaceSize(bytes: *ArrayList(u8), offset: u32) void {
    const size: u32 = @intCast(bytes.items.len - offset - max_size_encoding);
    var buf: [max_size_encoding]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeUleb128(size) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, max_size_encoding, w.buffered());
}

fn exportObjectDataAddress(wasm: *Wasm, name: String) !void {
    const gpa = wasm.base.comp.gpa;
    const import_index_usize = wasm.object_data_imports.getIndex(name).?;
    const import_index: Wasm.ObjectDataImport.Index = @fromBackingInt(@intCast(import_index_usize));
    try wasm.markDataImport(name, import_index.value(wasm), import_index);

    const got_index = wasm.got_globals.getIndex(.{ .data_export = name }).?;
    const resolution: Wasm.GlobalImport.Resolution = .pack(wasm, .{
        .got_global = @fromBackingInt(@intCast(got_index)),
    });
    try wasm.appendGlobalExportUnique(gpa, .{
        .name = name,
        .resolution = resolution,
    });
}

fn emitLimits(
    gpa: Allocator,
    binary_bytes: *ArrayList(u8),
    limits: anytype,
) Allocator.Error!void {
    try binary_bytes.append(gpa, @bitCast(limits.flags));
    try appendLeb128(gpa, binary_bytes, limits.min);
    if (limits.flags.has_max) try appendLeb128(gpa, binary_bytes, limits.max);
    if (limits.flags.has_page_size) try binary_bytes.append(gpa, 0); // One byte is the only other size.
}

fn emitMemoryImport(
    wasm: *Wasm,
    binary_bytes: *ArrayList(u8),
    name_index: String,
    memory_import: *const Wasm.MemoryImport,
) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const module_name = memory_import.module_name.slice(wasm);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
    try binary_bytes.appendSlice(gpa, module_name);

    const name = name_index.slice(wasm);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
    try binary_bytes.appendSlice(gpa, name);

    try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.memory));
    try emitLimits(gpa, binary_bytes, memory_import.limits());
}

fn emitInit(writer: *std.Io.Writer, init_expr: std.wasm.InitExpression) !void {
    switch (init_expr) {
        .i32_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.i32_const));
            try writer.writeSleb128(val);
        },
        .i64_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.i64_const));
            try writer.writeSleb128(val);
        },
        .f32_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.f32_const));
            try writer.writeInt(u32, @bitCast(val), .little);
        },
        .f64_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.f64_const));
            try writer.writeInt(u64, @bitCast(val), .little);
        },
        .global_get => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.global_get));
            try writer.writeUleb128(val);
        },
    }
    try writer.writeByte(@backingInt(std.wasm.Opcode.end));
}

pub fn emitExpr(wasm: *const Wasm, binary_bytes: *ArrayList(u8), expr: Wasm.Expr) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const slice = expr.slice(wasm);
    try binary_bytes.appendSlice(gpa, slice[0 .. slice.len + 1]); // +1 to include end opcode
}

fn uleb128size(x: u32) u32 {
    var value = x >> 7;
    var size: u32 = 1;
    while (value != 0) : (size += 1) value >>= 7;
    return size;
}

fn emitTagNameTable(
    wasm: *const Wasm,
    code: *ArrayList(u8),
    tag_name_offs: []const u32,
    tag_name_bytes: []const u8,
    base: u64,
    is64: bool,
) error{OutOfMemory}!void {
    const gpa = wasm.base.comp.gpa;
    const ptr_size_bytes: usize = if (is64) 8 else 4;
    try code.ensureUnusedCapacity(gpa, ptr_size_bytes * 2 * tag_name_offs.len);
    for (tag_name_offs) |off| {
        const name_len: u32 = @intCast(mem.findScalar(u8, tag_name_bytes[off..], 0).?);
        if (is64) {
            mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), base + off, .little);
            mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), name_len, .little);
        } else {
            mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), @intCast(base + off), .little);
            mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), name_len, .little);
        }
    }
}

fn emitRelocatableNameTable(
    wasm: *const Wasm,
    code: *ArrayList(u8),
    relocs: *ArrayList(Relocation),
    output_offset: u32,
    name_offs: []const u32,
    name_bytes: []const u8,
    names_resolution: Wasm.ObjectDataImport.Resolution,
) error{OutOfMemory}!void {
    const gpa = wasm.base.comp.gpa;
    const ptr_size = @divExact(wasm.base.comp.root_mod.resolved_target.result.ptrBitWidth(), 8);
    const table_start = code.items.len;
    const data_index: DataSymbolIndex = .fromResolution(wasm, names_resolution);
    try code.ensureUnusedCapacity(gpa, @as(usize, ptr_size) * 2 * name_offs.len);
    try relocs.ensureUnusedCapacity(gpa, name_offs.len);
    for (name_offs) |off| {
        const name_len: u32 = @intCast(mem.findScalar(u8, name_bytes[off..], 0).?);
        const reloc_offset = output_offset + @as(u32, @intCast(code.items.len - table_start));
        switch (ptr_size) {
            4 => {
                @memset(code.addManyAsArrayAssumeCapacity(4), 0);
                mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), name_len, .little);
            },
            8 => {
                @memset(code.addManyAsArrayAssumeCapacity(8), 0);
                mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), @intCast(name_len), .little);
            },
            else => unreachable,
        }
        relocs.appendAssumeCapacity(.{
            .tag = if (ptr_size == 4) .memory_addr_i32 else .memory_addr_i64,
            .offset = reloc_offset,
            .pointee = .{ .data = data_index },
            .addend = @intCast(off),
        });
    }
}

fn emitRelocSection(
    wasm: *const Wasm,
    binary_bytes: *ArrayList(u8),
    section_index: u32,
    reloc_name: []const u8,
    relocs: []const Relocation,
    symbol_table_offsets: SymbolTableOffsets,
) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(reloc_name.len)));
    try binary_bytes.appendSlice(gpa, reloc_name);

    try appendLeb128(gpa, binary_bytes, section_index);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(relocs.len)));

    for (relocs) |r| {
        try binary_bytes.append(gpa, @backingInt(r.tag));
        try appendLeb128(gpa, binary_bytes, r.offset);
        switch (r.tag) {
            .memory_addr_leb,
            .memory_addr_sleb,
            .memory_addr_i32,
            .memory_addr_rel_sleb,
            .memory_addr_leb64,
            .memory_addr_sleb64,
            .memory_addr_i64,
            .memory_addr_rel_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_locrel_i32,
            .memory_addr_tls_sleb64,
            => {
                const symbol_index: u32 = symbol_table_offsets.data + @backingInt(r.pointee.data);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            // Only custom sections have these. See `CustomSections`.
            .function_offset_i32, .function_offset_i64, .section_offset_i32 => unreachable,
            .type_index_leb => {
                try appendLeb128(gpa, binary_bytes, @backingInt(r.pointee.type_index));
            },
            .function_index_leb,
            .function_index_i32,
            .table_index_sleb,
            .table_index_i32,
            .table_index_sleb64,
            .table_index_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            => {
                const symbol_index: u32 = switch (r.pointee) {
                    .function => |function| symbol_table_offsets.function + @backingInt(function),
                    .function_symbol => |name| functionSymbolTableIndex(wasm, symbol_table_offsets, name).?,
                    else => unreachable,
                };
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .global_index_leb, .global_index_i32 => {
                const symbol_index: u32 = switch (r.pointee) {
                    .global => |global| globalSymbolTableIndex(wasm, symbol_table_offsets, global),
                    .got_data => |got| symbol_table_offsets.data + @backingInt(got.symbol),
                    .got_function => |got| symbol_table_offsets.function + @backingInt(got.symbol),
                    else => unreachable,
                };
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .tag_index_leb => {
                const symbol_index: u32 = symbol_table_offsets.tag + @backingInt(r.pointee.tag);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .table_number_leb => {
                const symbol_index: u32 = symbol_table_offsets.table + @backingInt(r.pointee.table);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
        }
        switch (r.tag) {
            .memory_addr_leb,
            .memory_addr_sleb,
            .memory_addr_i32,
            .memory_addr_rel_sleb,
            .memory_addr_leb64,
            .memory_addr_sleb64,
            .memory_addr_i64,
            .memory_addr_rel_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_locrel_i32,
            .memory_addr_tls_sleb64,
            .function_offset_i32,
            .function_offset_i64,
            .section_offset_i32,
            => {
                try appendLeb128(gpa, binary_bytes, r.addend);
            },
            else => {},
        }
    }
}

/// The indexes of a relocatable output for each COMDAT group. A group has no custom sections, because
/// the output has the sections of all objects as one.
fn collectComdats(wasm: *const Wasm) Allocator.Error!std.array_hash_map.Auto(String, ArrayList(Wasm.Comdat.Symbol)) {
    const gpa = wasm.base.comp.gpa;
    var groups: std.array_hash_map.Auto(String, ArrayList(Wasm.Comdat.Symbol)) = .empty;
    errdefer {
        for (groups.values()) |*symbols| symbols.deinit(gpa);
        groups.deinit(gpa);
    }
    const all_symbols = wasm.object_comdat_symbols.slice();
    for (wasm.linked_objects.items) |object_index| {
        const object = object_index.ptr(wasm);
        if (!object.is_included) continue;
        for (wasm.object_comdats.items[object.comdats.off..][0..object.comdats.len]) |comdat| {
            if (!wasm.ownsComdat(object_index, comdat.name)) continue;
            const symbols = all_symbols.subslice(comdat.symbols.off, comdat.symbols.len);
            for (symbols.items(.kind), symbols.items(.index)) |kind, index| {
                const output_index: u32 = switch (kind) {
                    .function => @backingInt(Wasm.OutputFunctionIndex.fromResolution(
                        wasm,
                        .fromObjectFunction(wasm, @fromBackingInt(@intCast(index))),
                    ) orelse continue),
                    .data => @intCast(wasm.flush_buffer.data_segments.getIndex(
                        .fromObjectDataSegment(wasm, @fromBackingInt(@intCast(index))),
                    ) orelse continue),
                    else => continue,
                };
                const gop = try groups.getOrPut(gpa, comdat.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(gpa, .{ .kind = kind, .index = output_index });
            }
        }
    }
    return groups;
}

/// Writes the values of relocations into the code or the data of a relocatable output. The next linker
/// ignores them, but without them, the output is not a valid module, and other tools show wrong values.
fn writeRelocValues(
    wasm: *const Wasm,
    section: []u8,
    /// Add an offset in the section to get an address. Only for data.
    section_addr: u64,
    relocs: []const Relocation,
) void {
    for (relocs) |r| {
        const code = section[r.offset..];
        switch (r.tag) {
            .type_index_leb => reloc_leb_type(code, r.pointee.type_index),
            .function_index_leb => reloc_leb_function(code, r.outputFunction(wasm)),
            .function_index_i32 => reloc_u32_function(code, r.outputFunction(wasm)),
            .tag_index_leb => reloc_leb_tag(code, r.pointee.tag),
            .table_number_leb => reloc_leb_table(code, r.pointee.table),
            .global_index_leb, .global_index_i32 => {
                const global = switch (r.pointee) {
                    .global => |global| global,
                    inline .got_data, .got_function => |got| got.import,
                    else => unreachable,
                };
                if (r.tag == .global_index_leb) reloc_leb_global(code, global) else reloc_u32_global(code, global);
            },
            .table_index_sleb,
            .table_index_i32,
            .table_index_sleb64,
            .table_index_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            => {
                const index = r.tableIndex(wasm);
                const value: RelocAddr = .{
                    .addr = if (index) |i| switch (r.tag) {
                        .table_index_rel_sleb, .table_index_rel_sleb64 => @backingInt(i), // like LLVM
                        else => i.toAbi(wasm),
                    } else 0,
                };
                switch (r.tag) {
                    .table_index_sleb, .table_index_rel_sleb => reloc_sleb_addr(code, value),
                    .table_index_sleb64, .table_index_rel_sleb64 => reloc_sleb64_addr(code, value),
                    .table_index_i32 => reloc_u32_addr(code, value),
                    .table_index_i64 => reloc_u64_addr(code, value),
                    else => unreachable,
                }
            },
            .memory_addr_leb,
            .memory_addr_sleb,
            .memory_addr_i32,
            .memory_addr_rel_sleb,
            .memory_addr_leb64,
            .memory_addr_sleb64,
            .memory_addr_i64,
            .memory_addr_rel_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_locrel_i32,
            .memory_addr_tls_sleb64,
            => {
                const symbol_addr = r.pointee.data.address(wasm);
                const is_defined = symbol_addr != null;
                const addr: RelocAddr = if (symbol_addr) |addr| .fromAddr(addr, r.addend) else .{ .addr = 0 };
                switch (r.tag) {
                    .memory_addr_leb => reloc_leb_addr(code, addr),
                    .memory_addr_leb64 => reloc_leb64_addr(code, addr),
                    .memory_addr_i32 => reloc_u32_addr(code, addr),
                    .memory_addr_i64 => reloc_u64_addr(code, addr),
                    .memory_addr_locrel_i32 => reloc_u32_addr(code, if (is_defined) addr.relativeTo(section_addr +% r.offset) else addr),
                    .memory_addr_sleb, .memory_addr_rel_sleb, .memory_addr_tls_sleb => reloc_sleb_addr(code, addr),
                    .memory_addr_sleb64, .memory_addr_rel_sleb64, .memory_addr_tls_sleb64 => reloc_sleb64_addr(code, addr),
                    else => unreachable,
                }
            },
            // Only custom sections have these. See `CustomSections`.
            .function_offset_i32, .function_offset_i64, .section_offset_i32 => unreachable,
        }
    }
}

/// The imports of `GOT.mem` and `GOT.func` have no symbols.
pub fn globalSymbolTableIndex(wasm: *const Wasm, offsets: SymbolTableOffsets, global: Wasm.GlobalIndex) u32 {
    const f = &wasm.flush_buffer;
    const index = @backingInt(global);
    if (index < f.global_imports.entries.len) return offsets.global + index;
    return offsets.global + index - @as(u32, @intCast(f.got_imports.entries.len));
}

/// Returns null if the output has no such symbol.
pub fn functionSymbolTableIndex(
    wasm: *const Wasm,
    offsets: SymbolTableOffsets,
    name: String,
) ?u32 {
    const f = &wasm.flush_buffer;
    if (f.function_imports.getIndex(name)) |i| return offsets.function + @as(u32, @intCast(i));
    if (f.function_export_symbols.getIndex(name)) |i| {
        return offsets.function + @as(u32, @intCast(
            f.function_imports.entries.len +
                f.intrinsic_function_imports.entries.len +
                wasm.functions.entries.len + i,
        ));
    }
    return offsets.function + @backingInt(Wasm.OutputFunctionIndex.fromSymbolNameOptional(wasm, name) orelse return null);
}

const FunctionCall = struct {
    type: Wasm.FunctionType.Index,
    location: Wasm.SourceLocation,
    /// The import that has this type.
    id: Wasm.FunctionImportId,
};

/// An import can only have one type. Take that of the calls, because an object that only uses the
/// address of a function can have a wrong type.
fn chooseImportTypes(f: *Flush, wasm: *Wasm) !void {
    if (!wasm.any_function_type_mismatch and wasm.zcu_externs.entries.len == 0 and
        f.called_intrinsics.count() == 0 and wasm.shared_libraries.items.len == 0) return;
    const gpa = wasm.base.comp.gpa;
    var calls: std.array_hash_map.Auto(String, FunctionCall) = .empty;
    defer calls.deinit(gpa);

    for (wasm.objects.items, 0..) |*object, i| {
        if (!object.is_included) continue;
        for (object.linking.symbol_table.items) |symbol| {
            const call_type = object.callType(wasm, symbol) orelse continue;
            const name = symbol.name.unwrap().?;
            const import_index = wasm.object_function_imports.getIndex(name).?;
            try addImportCall(wasm, &calls, name, .{
                .type = call_type,
                .location = .fromObject(@fromBackingInt(@intCast(i)), wasm),
                .id = .fromObject(@fromBackingInt(@intCast(import_index)), wasm),
            });
        }
    }
    for (wasm.zcu_externs.keys(), wasm.zcu_externs.values()) |nav_index, use| {
        if (!use.is_called) continue;
        const import: Wasm.ZcuImportIndex = @fromBackingInt(@intCast(wasm.imports.getIndex(nav_index).?));
        try addImportCall(wasm, &calls, import.symbolName(wasm), .{
            .type = import.functionType(wasm),
            .location = .zig_object_nofile,
            .id = if (wasm.isWeakExtern(nav_index))
                .fromObject(@fromBackingInt(@intCast(wasm.object_function_imports.getIndex(import.symbolName(wasm)).?)), wasm)
            else
                .fromZcuImport(import, wasm),
        });
    }

    var called_intrinsics = f.called_intrinsics.iterator();
    while (called_intrinsics.next()) |intrinsic| {
        const name = wasm.getExistingString(@tagName(intrinsic)).?;
        try addImportCall(wasm, &calls, name, .{
            .type = try wasm.intrinsicFunctionType(intrinsic),
            .location = .zig_object_nofile,
            .id = f.function_imports.get(name) orelse continue,
        });
    }

    for (calls.keys(), calls.values()) |name, call| {
        const object_import = wasm.object_function_imports.getPtr(name);
        if (object_import) |import| import.type = call.type;
        if (f.function_imports.getPtr(name)) |id| {
            if (id.functionType(wasm) == call.type) continue;
            if (object_import) |import| {
                if (id.flags(wasm).binding == .strong) import.flags.binding = .strong;
            }
            id.* = call.id;
            // Zig code can declare a function with another type than it calls it without a declaration.
            const import_type = id.functionType(wasm);
            if (import_type != call.type) call.location.addError(
                wasm,
                "function signature mismatch: {f} is declared as {f}, but called as {f}",
                .{ name.fmtSymbol(wasm), import_type.fmt(wasm), call.type.fmt(wasm) },
            );
        }
    }
}

/// Different symbols can be the same import.
fn mergeImports(f: *Flush, wasm: *Wasm) Allocator.Error!void {
    // A component can't have an import twice.
    try f.mergeFunctionImports(wasm);

    const gpa = wasm.base.comp.gpa;
    const env = wasm.preloaded_strings.env;
    var globals: std.array_hash_map.Auto(struct { String, String, Wasm.ObjectGlobal.Type }, String) = .empty;
    defer globals.deinit(gpa);
    var i: usize = 0;
    while (i < f.global_imports.entries.len) {
        const symbol = f.global_imports.keys()[i];
        const id = f.global_imports.values()[i];
        const gop = try globals.getOrPut(gpa, .{ id.moduleName(wasm).unwrap() orelse env, id.importName(wasm), id.globalType(wasm) });
        if (gop.found_existing) {
            try f.merged_imports.put(gpa, symbol, gop.value_ptr.*);
            f.global_imports.orderedRemoveAt(i);
        } else {
            gop.value_ptr.* = symbol;
            i += 1;
        }
    }

    var tables: std.array_hash_map.Auto(struct { String, String, std.wasm.RefType, u32, ?u32 }, String) = .empty;
    defer tables.deinit(gpa);
    i = 0;
    while (i < wasm.table_imports.entries.len) {
        const symbol = wasm.table_imports.keys()[i];
        const import = wasm.table_imports.values()[i].value(wasm);
        // Its size is not known yet.
        if (symbol == wasm.preloaded_strings.__indirect_function_table) {
            i += 1;
            continue;
        }
        const max: ?u32 = if (import.flags.limits_has_max) import.limits_max else null;
        const gop = try tables.getOrPut(gpa, .{ import.module_name, import.name, import.flags.ref_type.to(), import.limits_min, max });
        if (gop.found_existing) {
            try f.merged_imports.put(gpa, symbol, gop.value_ptr.*);
            wasm.table_imports.orderedRemoveAt(i);
        } else {
            gop.value_ptr.* = symbol;
            i += 1;
        }
    }
}

fn mergeFunctionImports(f: *Flush, wasm: *Wasm) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const Import = struct { String, String, Wasm.FunctionType.Index };
    var symbols: std.array_hash_map.Auto(Import, String) = .empty;
    defer symbols.deinit(gpa);
    try symbols.ensureTotalCapacity(gpa, f.function_imports.entries.len);
    var i: usize = 0;
    while (i < f.function_imports.entries.len) {
        const symbol = f.function_imports.keys()[i];
        const id = f.function_imports.values()[i];
        if (id.flags(wasm).binding == .weak) {
            // Its address can be null.
            i += 1;
            continue;
        }
        const module_name = id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env;
        const gop = symbols.getOrPutAssumeCapacity(.{ module_name, id.importName(wasm), id.functionType(wasm) });
        if (gop.found_existing) {
            try f.merged_imports.put(gpa, symbol, gop.value_ptr.*);
            f.function_imports.orderedRemoveAt(i);
        } else {
            gop.value_ptr.* = symbol;
            i += 1;
        }
    }
}

/// Zig code calls these functions without a declaration. `chooseImportTypes` checks undefined ones.
fn checkIntrinsicTypes(f: *const Flush, wasm: *Wasm) !void {
    var it = f.called_intrinsics.iterator();
    while (it.next()) |intrinsic| {
        const symbol_name = wasm.getExistingString(@tagName(intrinsic)).?;
        const call_type = try wasm.intrinsicFunctionType(intrinsic);
        if (f.function_imports.contains(symbol_name)) continue;
        const index = Wasm.FunctionIndex.fromSymbolName(wasm, symbol_name) orelse continue;
        const definition = index.ptr(wasm).*;
        const function_type = definition.typeIndex(wasm);
        if (function_type == call_type) continue;
        definition.sourceLocation(wasm).addError(
            wasm,
            "function signature mismatch: {t} is {f}, but Zig code calls it as {f}",
            .{ intrinsic, function_type.fmt(wasm), call_type.fmt(wasm) },
        );
    }
}

fn addImportCall(
    wasm: *Wasm,
    calls: *std.array_hash_map.Auto(String, FunctionCall),
    name: String,
    call: FunctionCall,
) !void {
    if (wasm.object_function_imports.getPtr(name)) |import| if (import.resolution != .unresolved) return;
    if (wasm.function_exports.contains(name) or wasm.hidden_function_exports.contains(name)) return;
    const gop = try calls.getOrPut(wasm.base.comp.gpa, name);
    if (!gop.found_existing) {
        gop.value_ptr.* = call;
        const shared_type, const library = wasm.sharedFunction(name) orelse return;
        if (shared_type == call.type) return;
        call.location.addError(wasm, "function signature mismatch: {f} is {f} in {f}, but it is called as {f}", .{
            name.fmtSymbol(wasm), shared_type.fmt(wasm), library.path, call.type.fmt(wasm),
        });
    } else if (gop.value_ptr.type != call.type) {
        // Nobody knows which type is right.
        var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
        try err.addMsg("function signature mismatch: {f}", .{name.fmtSymbol(wasm)});
        gop.value_ptr.location.addNote(&err, "called as {f} here", .{gop.value_ptr.type.fmt(wasm)});
        call.location.addNote(&err, "called as {f} here", .{call.type.fmt(wasm)});
    }
}

/// A call with another type than that of the function would make the module invalid. It goes to a
/// function that traps, as with LLD, because programs have such calls that never run. For example,
/// CMake and Autoconf declare all functions as `char f(void)` to find out whether they exist.
fn redirectMismatchedCalls(f: *Flush, wasm: *Wasm) !void {
    const gpa = wasm.base.comp.gpa;
    if (!wasm.any_function_type_mismatch and wasm.zcu_funcs.entries.len == 0) return;

    for (wasm.objects.items, 0..) |*object, i| {
        if (!object.is_included) continue;
        const object_index: Wasm.ObjectIndex = @fromBackingInt(@intCast(i));
        for (object.linking.symbol_table.items) |symbol| {
            const call_type = object.callType(wasm, symbol) orelse continue;
            const name = symbol.name.unwrap().?;
            const target = try f.trapForCall(wasm, name, call_type, .fromObject(object_index, wasm)) orelse continue;
            try f.mismatched_calls.put(gpa, .{ .object = object_index, .symbol_name = name }, target);
        }
    }
    for (wasm.zcu_externs.keys(), wasm.zcu_externs.values()) |nav_index, use| {
        if (!use.is_called) continue;
        const import: Wasm.ZcuImportIndex = @fromBackingInt(@intCast(wasm.imports.getIndex(nav_index).?));
        const target = try f.trapForCall(
            wasm,
            import.symbolName(wasm),
            import.functionType(wasm),
            .zig_object_nofile,
        ) orelse continue;
        try f.mismatched_externs.put(gpa, nav_index, target);
    }
}

/// If the function that is defined with the name has another type, reports that, and returns the
/// function to call instead.
fn trapForCall(
    f: *const Flush,
    wasm: *Wasm,
    name: String,
    call_type: Wasm.FunctionType.Index,
    call_location: Wasm.SourceLocation,
) Allocator.Error!?Wasm.FunctionImport.Resolution {
    const gpa = wasm.base.comp.gpa;
    if (f.function_imports.contains(name)) {
        // See `chooseImportTypes`. In a shared library, a weak definition is imported too.
        const import = wasm.object_function_imports.getPtr(name) orelse return null;
        if (import.resolution == .unresolved) return null;
    }
    const index = Wasm.FunctionIndex.fromSymbolName(wasm, name) orelse return null;
    const definition = index.ptr(wasm).*;
    if (definition.unpack(wasm) == .weak_function) return null; // The same.
    const definition_type = definition.typeIndex(wasm);
    if (definition_type == call_type) return null;

    const trap_name = try gpa.print("signature_mismatch:{s}", .{name.slice(wasm)});
    defer gpa.free(trap_name);
    const gop = try wasm.mismatch_functions.getOrPut(gpa, .{
        .name = try wasm.internString(trap_name),
        .type = call_type,
    });
    const target: Wasm.FunctionImport.Resolution =
        .pack(wasm, .{ .mismatch_function = @fromBackingInt(@intCast(gop.index)) });
    if (gop.found_existing) return target;
    try wasm.functions.put(gpa, target, {});

    const definition_location = definition.sourceLocation(wasm);
    if (wasm.fatal_warnings) {
        var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
        try err.addMsg("function signature mismatch: {f}", .{name.fmtSymbol(wasm)});
        definition_location.addNote(&err, "defined as {f} here", .{definition_type.fmt(wasm)});
        call_location.addNote(&err, "called as {f} here", .{call_type.fmt(wasm)});
    } else std.log.warn(
        \\function signature mismatch: {f}
        \\    defined as {f} in {f}
        \\    called as {f} in {f}, which traps
    , .{
        name.fmtSymbol(wasm),
        definition_type.fmt(wasm),
        definition_location.fmt(wasm),
        call_type.fmt(wasm),
        call_location.fmt(wasm),
    });
    return target;
}

fn mismatchedCallTarget(wasm: *const Wasm, object: Wasm.ObjectIndex, name: String) ?Wasm.OutputFunctionIndex {
    const target = wasm.flush_buffer.mismatched_calls.get(.{ .object = object, .symbol_name = name }) orelse return null;
    return .fromResolution(wasm, target);
}

/// What to call for a function of the Zcu or an extern.
pub fn callTarget(f: *const Flush, wasm: *const Wasm, nav_index: InternPool.Nav.Index) Wasm.OutputFunctionIndex {
    if (f.mismatched_externs.get(nav_index)) |target| return Wasm.OutputFunctionIndex.fromResolution(wasm, target).?;
    return .fromIpNav(wasm, nav_index);
}

fn processZcuRelocs(
    wasm: *const Wasm,
    out: *ArrayList(Relocation),
    output_offset: u32,
    input_offset: u32,
    relocs: Wasm.ZcuRelocation.Slice,
) !void {
    const gpa = wasm.base.comp.gpa;
    for (
        relocs.tags(wasm),
        relocs.pointees(wasm),
        relocs.offsets(wasm),
        relocs.addends(wasm),
    ) |tag, pointee, offset, addend| {
        const output_pointee: Relocation.Pointee = switch (pointee) {
            .function_nav => |nav_index| if (tag == .global_index_leb)
                .{ .got_function = .{
                    .symbol = .fromIpNav(wasm, nav_index),
                    .import = gotGlobalIndex(wasm, wasm.externGot(nav_index).?),
                } }
            else if (tag == .function_index_leb)
                .{ .function = .fromOutputFunctionIndex(wasm.flush_buffer.callTarget(wasm, nav_index)) }
            else
                .{ .function = .fromIpNav(wasm, nav_index) },
            .function_name => |name| .{ .function = .fromSymbolName(wasm, name) },
            .tag_function => |ip_index| .{ .function = .fromTagIndexType(wasm, ip_index) },
            .data_uav => |ip_index| .{ .data = .fromUav(wasm, ip_index) },
            .data_nav => |nav_index| if (tag == .global_index_leb)
                .{ .got_data = .{
                    .symbol = .fromNav(wasm, nav_index),
                    .import = gotGlobalIndex(wasm, wasm.externGot(nav_index).?),
                } }
            else
                .{ .data = .fromNav(wasm, nav_index) },
            .data_resolution => |resolution| .{ .data = .fromResolution(wasm, resolution) },
            .global_name => |name| .{ .global = .fromSymbolName(wasm, name) },
            .stack_pointer => .{ .global = .fromSymbolName(wasm, wasm.preloaded_strings.__stack_pointer) },
            .indirect_function_table => .{ .table = .fromSymbolName(wasm, wasm.preloaded_strings.__indirect_function_table) },
            .type_index => |type_index| .{ .type_index = .fromTypeIndex(type_index, &wasm.flush_buffer) },
        };
        try out.append(gpa, .{
            .tag = tag,
            .offset = output_offset + (offset - input_offset),
            .pointee = output_pointee,
            .addend = addend,
        });
    }
}

fn processRelocs(
    wasm: *const Wasm,
    out: *ArrayList(Relocation),
    output_offset: u32,
    input_offset: u32,
    relocs: Wasm.ObjectRelocation.IterableSlice,
    object: Wasm.ObjectIndex,
) !void {
    const gpa = wasm.base.comp.gpa;
    for (
        relocs.slice.tags(wasm),
        relocs.slice.pointees(wasm),
        relocs.slice.offsets(wasm),
        relocs.slice.addends(wasm),
    ) |tag, pointee, offset, addend| {
        if (offset >= relocs.end) break;
        const rebased_offset = output_offset + (offset - input_offset);
        try out.ensureUnusedCapacity(gpa, 1);
        switch (tag) {
            .function_index_i32 => out.appendAssumeCapacity(.{
                .tag = .function_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .function_index_leb => out.appendAssumeCapacity(.{
                .tag = .function_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_i32 => out.appendAssumeCapacity(.{
                .tag = .table_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_i64 => out.appendAssumeCapacity(.{
                .tag = .table_index_i64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_rel_sleb, .table_index_rel_sleb64 => out.appendAssumeCapacity(.{
                .tag = if (tag == .table_index_rel_sleb) .table_index_rel_sleb else .table_index_rel_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_sleb => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_sleb64 => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunction(wasm, pointee.function) },
                .addend = addend,
            }),

            .function_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .function_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .function_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .function_index_leb,
                .offset = rebased_offset,
                .pointee = if (mismatchedCallTarget(wasm, object, pointee.symbol_name)) |target|
                    .{ .function = .fromOutputFunctionIndex(target) }
                else
                    .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .table_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .table_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .table_import_index_i64 => out.appendAssumeCapacity(.{
                .tag = .table_index_i64,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .table_import_index_rel_sleb, .table_import_index_rel_sleb64 => out.appendAssumeCapacity(.{
                .tag = if (tag == .table_import_index_rel_sleb) .table_index_rel_sleb else .table_index_rel_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .table_import_index_sleb => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),
            .table_import_index_sleb64 => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function_symbol = pointee.symbol_name },
                .addend = addend,
            }),

            .global_index_i32 => out.appendAssumeCapacity(.{
                .tag = .global_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromObjectGlobalHandlingWeak(wasm, pointee.global) },
                .addend = addend,
            }),
            .global_index_leb => out.appendAssumeCapacity(.{
                .tag = .global_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromObjectGlobalHandlingWeak(wasm, pointee.global) },
                .addend = addend,
            }),

            .global_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .global_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .global_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .global_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .global_data_index_i32,
            .global_data_index_leb,
            .global_data_import_index_i32,
            .global_data_import_index_leb,
            => {
                const is_obj = wasm.base.isRelocatable();
                const got: Wasm.GotGlobal = switch (tag) {
                    .global_data_index_i32, .global_data_index_leb => .{
                        .data = pointee.data,
                    },
                    .global_data_import_index_i32, .global_data_import_index_leb => .{ .data_import = pointee.symbol_name },
                    else => unreachable,
                };
                out.appendAssumeCapacity(.{
                    .tag = if (tag == .global_data_index_i32 or tag == .global_data_import_index_i32)
                        .global_index_i32
                    else
                        .global_index_leb,
                    .offset = rebased_offset,
                    .pointee = if (is_obj) .{ .got_data = .{
                        .symbol = switch (got) {
                            .data => |data| .fromObjectData(wasm, data),
                            .data_import => |name| .fromSymbolName(wasm, name),
                            else => unreachable,
                        },
                        .import = gotGlobalIndex(wasm, got),
                    } } else .{
                        .global = Wasm.GlobalIndex.fromResolution(wasm, Wasm.GlobalImport.Resolution.pack(wasm, .{
                            .got_global = @fromBackingInt(@intCast(wasm.got_globals.getIndex(got).?)),
                        })).?,
                    },
                    .addend = addend,
                });
            },
            .global_function_index_i32,
            .global_function_index_leb,
            .global_function_import_index_i32,
            .global_function_import_index_leb,
            => {
                const is_obj = wasm.base.isRelocatable();
                const got: Wasm.GotGlobal = switch (tag) {
                    .global_function_index_i32, .global_function_index_leb => .{
                        .function = if (is_obj) pointee.function else pointee.function.chaseWeak(wasm),
                    },
                    .global_function_import_index_i32, .global_function_import_index_leb => .{ .function_import = pointee.symbol_name },
                    else => unreachable,
                };
                out.appendAssumeCapacity(.{
                    .tag = if (tag == .global_function_index_i32 or tag == .global_function_import_index_i32)
                        .global_index_i32
                    else
                        .global_index_leb,
                    .offset = rebased_offset,
                    .pointee = if (is_obj) .{ .got_function = .{
                        .symbol = switch (got) {
                            .function => |function| .fromObjectFunction(wasm, function),
                            .function_import => |name| .fromSymbolName(wasm, name),
                            else => unreachable,
                        },
                        .import = gotGlobalIndex(wasm, got),
                    } } else .{
                        .global = Wasm.GlobalIndex.fromResolution(wasm, Wasm.GlobalImport.Resolution.pack(wasm, .{
                            .got_global = @fromBackingInt(@intCast(wasm.got_globals.getIndex(got).?)),
                        })).?,
                    },
                    .addend = addend,
                });
            },
            .tag_index_leb => out.appendAssumeCapacity(.{
                .tag = .tag_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .tag = .fromObjectTagHandlingWeak(wasm, pointee.tag) },
                .addend = addend,
            }),
            .tag_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .tag_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .tag = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .memory_addr_i32,
            .memory_addr_i64,
            .memory_addr_leb,
            .memory_addr_leb64,
            .memory_addr_locrel_i32,
            .memory_addr_rel_sleb,
            .memory_addr_rel_sleb64,
            .memory_addr_sleb,
            .memory_addr_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_tls_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = memoryRelocationType(tag),
                .offset = rebased_offset,
                .pointee = .{ .data = .fromObjectData(wasm, pointee.data) },
                .addend = addend,
            }),

            .memory_addr_import_i32,
            .memory_addr_import_i64,
            .memory_addr_import_leb,
            .memory_addr_import_leb64,
            .memory_addr_import_locrel_i32,
            .memory_addr_import_rel_sleb,
            .memory_addr_import_rel_sleb64,
            .memory_addr_import_sleb,
            .memory_addr_import_sleb64,
            .memory_addr_import_tls_sleb,
            .memory_addr_import_tls_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = memoryRelocationType(tag),
                .offset = rebased_offset,
                .pointee = .{ .data = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .table_number_leb => out.appendAssumeCapacity(.{
                .tag = .table_number_leb,
                .offset = rebased_offset,
                .pointee = .{ .table = .fromObjectTable(wasm, pointee.table) },
                .addend = addend,
            }),
            .table_import_number_leb => out.appendAssumeCapacity(.{
                .tag = .table_number_leb,
                .offset = rebased_offset,
                .pointee = .{ .table = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .type_index_leb => out.appendAssumeCapacity(.{
                .tag = .type_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .type_index = .fromTypeIndex(pointee.type_index, &wasm.flush_buffer) },
                .addend = addend,
            }),
        }
    }
}

fn memoryRelocationType(tag: Wasm.ObjectRelocation.Tag) Object.RelocationType {
    return switch (tag) {
        .memory_addr_i32, .memory_addr_import_i32 => .memory_addr_i32,
        .memory_addr_i64, .memory_addr_import_i64 => .memory_addr_i64,
        .memory_addr_leb, .memory_addr_import_leb => .memory_addr_leb,
        .memory_addr_leb64, .memory_addr_import_leb64 => .memory_addr_leb64,
        .memory_addr_locrel_i32, .memory_addr_import_locrel_i32 => .memory_addr_locrel_i32,
        .memory_addr_rel_sleb, .memory_addr_import_rel_sleb => .memory_addr_rel_sleb,
        .memory_addr_rel_sleb64, .memory_addr_import_rel_sleb64 => .memory_addr_rel_sleb64,
        .memory_addr_sleb, .memory_addr_import_sleb => .memory_addr_sleb,
        .memory_addr_sleb64, .memory_addr_import_sleb64 => .memory_addr_sleb64,
        .memory_addr_tls_sleb, .memory_addr_import_tls_sleb => .memory_addr_tls_sleb,
        .memory_addr_tls_sleb64, .memory_addr_import_tls_sleb64 => .memory_addr_tls_sleb64,
        else => unreachable,
    };
}

/// The number of locals that the code of a function declares.
fn localsLen(code: []const u8) u64 {
    var r: std.Io.Reader = .fixed(code);
    var total: u64 = 0;
    const runs = r.takeLeb128(u32) catch return 0;
    for (0..runs) |_| {
        total += r.takeLeb128(u32) catch return total;
        _ = r.takeByte() catch return total; // type
    }
    return total;
}

fn applyRelocs(
    code: []u8,
    code_offset: u32,
    /// The address of `code` if it is data.
    code_addr: ?u64,
    relocs: Wasm.ObjectRelocation.IterableSlice,
    object: Wasm.ObjectIndex,
    wasm: *const Wasm,
) void {
    for (
        relocs.slice.tags(wasm),
        relocs.slice.pointees(wasm),
        relocs.slice.offsets(wasm),
        relocs.slice.addends(wasm),
    ) |tag, pointee, offset, *addend| {
        if (offset >= relocs.end) break;
        const sliced_code = code[offset - code_offset ..];
        if (wasm.pic != .none and code_addr != null and tag.isAbsolute()) {
            // `__wasm_apply_data_relocs` writes the address, unless it is null.
            @memset(sliced_code[0..tag.addressSize().?], 0);
            continue;
        }
        switch (tag) {
            .function_index_i32 => reloc_u32_function(sliced_code, .fromObjectFunction(wasm, pointee.function)),
            .function_index_leb => reloc_leb_function(sliced_code, .fromObjectFunction(wasm, pointee.function)),
            .table_index_i32 => reloc_u32_table_index(sliced_code, .fromObjectFunction(wasm, pointee.function), wasm),
            .table_index_i64 => reloc_u64_table_index(sliced_code, .fromObjectFunction(wasm, pointee.function), wasm),
            .table_index_rel_sleb => reloc_sleb_table_index_rel(sliced_code, .fromObjectFunction(wasm, pointee.function)),
            .table_index_rel_sleb64 => reloc_sleb64_table_index_rel(sliced_code, .fromObjectFunction(wasm, pointee.function)),
            .table_index_sleb => reloc_sleb_table_index(sliced_code, .fromObjectFunction(wasm, pointee.function), wasm),
            .table_index_sleb64 => reloc_sleb64_table_index(sliced_code, .fromObjectFunction(wasm, pointee.function), wasm),

            .function_import_index_i32 => reloc_u32_function(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .function_import_index_leb => reloc_leb_function(
                sliced_code,
                mismatchedCallTarget(wasm, object, pointee.symbol_name) orelse .fromSymbolName(wasm, pointee.symbol_name),
            ),
            .table_import_index_i32 => reloc_u32_table_import(sliced_code, pointee.symbol_name, wasm),
            .table_import_index_i64 => reloc_u64_table_import(sliced_code, pointee.symbol_name, wasm),
            .table_import_index_rel_sleb => reloc_sleb_table_import_rel(sliced_code, pointee.symbol_name, wasm),
            .table_import_index_rel_sleb64 => reloc_sleb64_table_import_rel(sliced_code, pointee.symbol_name, wasm),
            .table_import_index_sleb => reloc_sleb_table_import(sliced_code, pointee.symbol_name, wasm),
            .table_import_index_sleb64 => reloc_sleb64_table_import(sliced_code, pointee.symbol_name, wasm),

            .global_index_i32 => reloc_u32_global(sliced_code, .fromObjectGlobalHandlingWeak(wasm, pointee.global)),
            .global_index_leb => reloc_leb_global(sliced_code, .fromObjectGlobalHandlingWeak(wasm, pointee.global)),

            .global_import_index_i32 => reloc_u32_global(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .global_import_index_leb => reloc_leb_global(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .global_data_index_i32 => reloc_u32_global(sliced_code, gotGlobalIndex(wasm, .{
                .data = pointee.data,
            })),
            .global_data_index_leb => reloc_leb_got_data(code, offset - code_offset, .{ .data = pointee.data }, code_addr == null, wasm),
            .global_data_import_index_i32 => reloc_u32_global(sliced_code, gotGlobalIndex(wasm, .{ .data_import = pointee.symbol_name })),
            .global_data_import_index_leb => reloc_leb_got_data(code, offset - code_offset, .{ .data_import = pointee.symbol_name }, code_addr == null, wasm),
            .global_function_index_i32 => reloc_u32_global(sliced_code, gotGlobalIndex(wasm, .{
                .function = pointee.function.chaseWeak(wasm),
            })),
            .global_function_index_leb => reloc_leb_global(sliced_code, gotGlobalIndex(wasm, .{
                .function = pointee.function.chaseWeak(wasm),
            })),
            .global_function_import_index_i32 => reloc_u32_global(sliced_code, gotGlobalIndex(wasm, .{ .function_import = pointee.symbol_name })),
            .global_function_import_index_leb => reloc_leb_global(sliced_code, gotGlobalIndex(wasm, .{ .function_import = pointee.symbol_name })),
            .tag_index_leb => reloc_leb_tag(sliced_code, .fromObjectTagHandlingWeak(wasm, pointee.tag)),
            .tag_import_index_leb => reloc_leb_tag(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .memory_addr_i32 => reloc_u32_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_i64 => reloc_u64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_leb => reloc_leb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_leb64 => reloc_leb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_locrel_i32 => {
                const ra: RelocAddr = .fromObjectData(wasm, pointee.data, addend.*);
                reloc_u32_addr(sliced_code, ra.relativeTo(code_addr.? + (offset - code_offset)));
            },
            .memory_addr_rel_sleb => reloc_sleb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_rel_sleb64 => reloc_sleb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_sleb => reloc_sleb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_sleb64 => reloc_sleb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_tls_sleb => reloc_sleb_addr(sliced_code, .fromObjectDataTls(wasm, pointee.data, addend.*)),
            .memory_addr_tls_sleb64 => reloc_sleb64_addr(sliced_code, .fromObjectDataTls(wasm, pointee.data, addend.*)),

            .memory_addr_import_i32 => reloc_u32_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_i64 => reloc_u64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_leb => reloc_leb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_leb64 => reloc_leb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_locrel_i32 => {
                const ra: RelocAddr = .fromSymbolName(wasm, pointee.symbol_name, addend.*);
                const is_undefined = wasm.dataResolutionByName(pointee.symbol_name) == null;
                reloc_u32_addr(sliced_code, if (is_undefined)
                    .{ .addr = 0 }
                else
                    ra.relativeTo(code_addr.? + (offset - code_offset)));
            },
            .memory_addr_import_rel_sleb => reloc_sleb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_rel_sleb64 => reloc_sleb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_sleb => reloc_sleb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_sleb64 => reloc_sleb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_tls_sleb => reloc_sleb_addr(sliced_code, .fromSymbolNameTls(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_tls_sleb64 => reloc_sleb64_addr(sliced_code, .fromSymbolNameTls(wasm, pointee.symbol_name, addend.*)),

            .table_number_leb => reloc_leb_table(sliced_code, .fromObjectTable(wasm, pointee.table)),
            .table_import_number_leb => reloc_leb_table(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .type_index_leb => reloc_leb_type(sliced_code, .fromTypeIndex(pointee.type_index, &wasm.flush_buffer)),
        }
    }
}

/// Merges the locals of the function whose size is at `size_start` and that ends the output. Returns
/// false and does nothing if its code has something that is not supported.
fn compactLastFunction(
    gpa: Allocator,
    binary_bytes: *ArrayList(u8),
    size_start: usize,
    params: []const std.wasm.Valtype,
    is_64: bool,
) Allocator.Error!bool {
    const size = Wasm.component.leb128.readU32Leb128(binary_bytes.items[size_start..]) catch unreachable;
    const body = binary_bytes.items[size_start + size.bytes_read ..];
    const new_body = Optimizer.compactLargeFunction(gpa, params, is_64, body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    defer gpa.free(new_body);
    binary_bytes.shrinkRetainingCapacity(size_start);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(new_body.len)));
    try binary_bytes.appendSlice(gpa, new_body);
    return true;
}

/// Removes the padding of the numbers that `applyRelocs` has written. Returns the new length.
fn shortenRelocs(code: []u8, code_offset: u32, relocs: Wasm.ObjectRelocation.IterableSlice, wasm: *const Wasm) usize {
    var read: usize = 0;
    var write: usize = 0;
    for (relocs.slice.tags(wasm), relocs.slice.pointees(wasm), relocs.slice.offsets(wasm)) |tag, pointee, offset| {
        if (offset >= relocs.end) break;
        const start = offset - code_offset;
        if (start < read) continue; // Two relocations for the same number, in a malformed object.
        const len: usize, const signedness: std.lang.Signedness = switch (tag) {
            .function_index_leb,
            .function_import_index_leb,
            .global_index_leb,
            .global_import_index_leb,
            .global_function_index_leb,
            .global_function_import_index_leb,
            .tag_index_leb,
            .tag_import_index_leb,
            .memory_addr_leb,
            .memory_addr_import_leb,
            .table_number_leb,
            .table_import_number_leb,
            => .{ 5, .unsigned },
            .global_data_index_leb, .global_data_import_index_leb => number: {
                const got: Wasm.GotGlobal = if (tag == .global_data_index_leb)
                    .{ .data = pointee.data }
                else
                    .{ .data_import = pointee.symbol_name };
                if (sharedTlsOffset(wasm, got, code, start) != null) continue; // `writeTlsAddress` has no padding.
                break :number .{ 5, .unsigned };
            },
            .memory_addr_leb64,
            .memory_addr_import_leb64,
            => .{ 10, .unsigned },
            .table_index_rel_sleb,
            .table_index_sleb,
            .table_import_index_rel_sleb,
            .table_import_index_sleb,
            .memory_addr_rel_sleb,
            .memory_addr_sleb,
            .memory_addr_tls_sleb,
            .memory_addr_import_rel_sleb,
            .memory_addr_import_sleb,
            .memory_addr_import_tls_sleb,
            => .{ 5, .signed },
            .table_index_rel_sleb64,
            .table_index_sleb64,
            .table_import_index_rel_sleb64,
            .table_import_index_sleb64,
            .memory_addr_rel_sleb64,
            .memory_addr_sleb64,
            .memory_addr_tls_sleb64,
            .memory_addr_import_rel_sleb64,
            .memory_addr_import_sleb64,
            .memory_addr_import_tls_sleb64,
            => .{ 10, .signed },
            .type_index_leb => .{
                5,
                // The byte before the type is the opcode, except for some instructions of the GC
                // proposal, which LLVM does not have.
                switch (code[start -| 1]) {
                    0x11, 0x13 => .unsigned, // call_indirect, return_call_indirect
                    // block, loop, if, try_table. Signed, because 0x40 is a block without a type.
                    0x02, 0x03, 0x04, 0x1f => .signed,
                    else => continue,
                },
            },
            .function_index_i32,
            .table_index_i32,
            .table_index_i64,
            .function_import_index_i32,
            .table_import_index_i32,
            .table_import_index_i64,
            .global_index_i32,
            .global_import_index_i32,
            .global_data_index_i32,
            .global_data_import_index_i32,
            .global_function_index_i32,
            .global_function_import_index_i32,
            .memory_addr_i32,
            .memory_addr_i64,
            .memory_addr_locrel_i32,
            .memory_addr_import_i32,
            .memory_addr_import_i64,
            .memory_addr_import_locrel_i32,
            => continue,
        };
        const number_len = Wasm.component.leb128.removePadding(code[start..][0..len], signedness);
        const copied = code[read .. start + number_len];
        @memmove(code[write..][0..copied.len], copied);
        write += copied.len;
        read = start + len;
    }
    const rest = code[read..];
    @memmove(code[write..][0..rest.len], rest);
    return write + rest.len;
}

/// Like `shortenRelocs`, for a function without relocations.
fn shortenFunction(binary_bytes: *ArrayList(u8), code_start: u32) void {
    const len = Wasm.component.binary.shorten.shortenFunction(binary_bytes.items[code_start..]);
    binary_bytes.shrinkRetainingCapacity(code_start + len);
}

pub fn gotGlobalIndex(wasm: *const Wasm, got: Wasm.GotGlobal) Wasm.GlobalIndex {
    const f = &wasm.flush_buffer;
    if (f.got_imports.getIndex(got)) |i| return @fromBackingInt(@intCast(f.global_imports.entries.len + i));
    return Wasm.GlobalIndex.fromResolution(wasm, Wasm.GlobalImport.Resolution.pack(wasm, .{
        .got_global = @fromBackingInt(@intCast(wasm.got_globals.getIndex(got).?)),
    })).?;
}

fn reloc_leb_got_data(code: []u8, start: usize, got: Wasm.GotGlobal, is_code: bool, wasm: *const Wasm) void {
    if (is_code) if (sharedTlsOffset(wasm, got, code, start)) |offset| {
        return writeTlsAddress(code[start - 1 ..][0..6], offset, wasm);
    };
    reloc_leb_global(code[start..], gotGlobalIndex(wasm, got));
}

fn reloc_u32_table_index(code: []u8, i: IndirectFunctionTableIndex, wasm: *const Wasm) void {
    mem.writeInt(u32, code[0..4], i.toAbi(wasm), .little);
}

fn reloc_u64_table_index(code: []u8, i: IndirectFunctionTableIndex, wasm: *const Wasm) void {
    mem.writeInt(u64, code[0..8], i.toAbi(wasm), .little);
}

fn reloc_sleb_table_index(code: []u8, i: IndirectFunctionTableIndex, wasm: *const Wasm) void {
    leb.writeSignedFixed(5, code[0..5], @as(i32, @bitCast(i.toAbi(wasm))));
}

fn reloc_sleb64_table_index(code: []u8, i: IndirectFunctionTableIndex, wasm: *const Wasm) void {
    leb.writeSignedFixed(10, code[0..10], i.toAbi(wasm));
}

fn reloc_sleb_table_index_rel(code: []u8, i: IndirectFunctionTableIndex) void {
    leb.writeSignedFixed(5, code[0..5], @as(i32, @bitCast(@backingInt(i))));
}

fn reloc_sleb64_table_index_rel(code: []u8, i: IndirectFunctionTableIndex) void {
    leb.writeSignedFixed(10, code[0..10], @backingInt(i));
}

fn reloc_u32_table_import(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return mem.writeInt(u32, code[0..4], 0, .little);
    reloc_u32_table_index(code, .fromSymbolName(wasm, name), wasm);
}

fn reloc_u64_table_import(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return mem.writeInt(u64, code[0..8], 0, .little);
    reloc_u64_table_index(code, .fromSymbolName(wasm, name), wasm);
}

fn reloc_sleb_table_import(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return leb.writeSignedFixed(5, code[0..5], @as(i32, 0));
    reloc_sleb_table_index(code, .fromSymbolName(wasm, name), wasm);
}

fn reloc_sleb64_table_import(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return leb.writeSignedFixed(10, code[0..10], @as(i64, 0));
    reloc_sleb64_table_index(code, .fromSymbolName(wasm, name), wasm);
}

fn reloc_sleb_table_import_rel(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return leb.writeSignedFixed(5, code[0..5], @as(i32, 0));
    reloc_sleb_table_index_rel(code, .fromSymbolName(wasm, name));
}

fn reloc_sleb64_table_import_rel(code: []u8, name: String, wasm: *const Wasm) void {
    if (wasm.isUndefinedWeakFunction(name)) return leb.writeSignedFixed(10, code[0..10], @as(i64, 0));
    reloc_sleb64_table_index_rel(code, .fromSymbolName(wasm, name));
}

fn reloc_u32_function(code: []u8, function: Wasm.OutputFunctionIndex) void {
    mem.writeInt(u32, code[0..4], @backingInt(function), .little);
}

fn reloc_leb_function(code: []u8, function: Wasm.OutputFunctionIndex) void {
    leb.writeUnsignedFixed(5, code[0..5], @backingInt(function));
}

fn reloc_u32_global(code: []u8, global: Wasm.GlobalIndex) void {
    mem.writeInt(u32, code[0..4], @backingInt(global), .little);
}

fn reloc_leb_global(code: []u8, global: Wasm.GlobalIndex) void {
    leb.writeUnsignedFixed(5, code[0..5], @backingInt(global));
}

fn reloc_leb_tag(code: []u8, tag: Wasm.TagIndex) void {
    leb.writeUnsignedFixed(5, code[0..5], @backingInt(tag));
}

const RelocAddr = struct {
    addr: u64,

    fn fromObjectData(wasm: *const Wasm, i: Wasm.ObjectData.Index, addend: i64) RelocAddr {
        return fromDataLoc(&wasm.flush_buffer, .fromObjectDataIndex(wasm, i), addend);
    }

    fn fromObjectDataTls(wasm: *const Wasm, i: Wasm.ObjectData.Index, addend: i64) RelocAddr {
        return fromAddr(wasm.tlsOffset(dataAddress(wasm, .fromObjectDataIndex(wasm, i))), addend);
    }

    /// `checkTlsAccesses` makes sure that the symbol is defined.
    fn fromSymbolNameTls(wasm: *const Wasm, name: String, addend: i64) RelocAddr {
        return fromAddr(wasm.tlsOffset(dataAddress(wasm, wasm.dataResolutionByName(name).?)), addend);
    }

    fn fromSymbolName(wasm: *const Wasm, name: String, addend: i64) RelocAddr {
        return fromAddr(dataAddressByName(wasm, name) orelse unreachable, addend);
    }

    fn fromDataLoc(flush: *const Flush, data_loc: Wasm.DataLoc, addend: i64) RelocAddr {
        return fromAddr(flush.dataLocAddress(data_loc).?, addend);
    }

    fn relativeTo(ra: RelocAddr, addr: u64) RelocAddr {
        return .{ .addr = ra.addr -% addr };
    }

    fn fromAddr(addr: u64, addend: i64) RelocAddr {
        // An addend can legitimately point before the start of the symbol.
        return .{ .addr = addr +% @as(u64, @bitCast(addend)) };
    }
};

fn reloc_u32_addr(code: []u8, ra: RelocAddr) void {
    mem.writeInt(u32, code[0..4], @truncate(ra.addr), .little);
}

fn reloc_u64_addr(code: []u8, ra: RelocAddr) void {
    mem.writeInt(u64, code[0..8], ra.addr, .little);
}

fn reloc_leb_addr(code: []u8, ra: RelocAddr) void {
    leb.writeUnsignedFixed(5, code[0..5], @as(u32, @truncate(ra.addr)));
}

fn reloc_leb64_addr(code: []u8, ra: RelocAddr) void {
    leb.writeUnsignedFixed(10, code[0..10], ra.addr);
}

fn reloc_sleb_addr(code: []u8, ra: RelocAddr) void {
    leb.writeSignedFixed(5, code[0..5], @as(i32, @bitCast(@as(u32, @truncate(ra.addr)))));
}

fn reloc_sleb64_addr(code: []u8, ra: RelocAddr) void {
    leb.writeSignedFixed(10, code[0..10], @as(i64, @bitCast(ra.addr)));
}

fn reloc_leb_table(code: []u8, table: Wasm.TableIndex) void {
    leb.writeUnsignedFixed(5, code[0..5], @backingInt(table));
}

fn reloc_leb_type(code: []u8, index: FuncTypeIndex) void {
    leb.writeUnsignedFixed(5, code[0..5], @backingInt(index));
}

fn emitCallCtorsFunction(wasm: *Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;

    try binary_bytes.ensureUnusedCapacity(gpa, 5 + 1);
    appendReservedUleb32(binary_bytes, 0); // no locals

    for (wasm.flush_buffer.sorted_init_funcs.items) |init_func| {
        const n_returns = init_func.functionType(wasm).returns.slice(wasm).len;

        // Call function by its function index
        try binary_bytes.ensureUnusedCapacity(gpa, 1 + 5 + n_returns + 1);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
        appendReservedUleb32(binary_bytes, @backingInt(init_func.outputFunction(wasm)));

        // drop all returned values from the stack as __wasm_call_ctors has no return value
        binary_bytes.appendNTimesAssumeCapacity(@backingInt(std.wasm.Opcode.drop), n_returns);
    }

    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end function body
}

/// Decides which symbols another module can define. Their addresses are imported, and also the
/// functions with a weak definition here, because that of a module that is loaded earlier wins.
fn resolveDynamicSymbols(f: *Flush, wasm: *Wasm) !void {
    const gpa = wasm.base.comp.gpa;
    // Zig code that is not position-independent needs their addresses.
    if (wasm.pic == .none) for (wasm.zcu_externs.keys()) |nav_index| {
        try wasm.fixed_accesses.put(gpa, wasm.imports.get(nav_index).?, {});
    };
    for ([_][]const Wasm.GotGlobal{ wasm.got_globals.keys(), wasm.data_pointers.keys() }) |addresses| {
        for (addresses) |got| if (wasm.isDynamicSymbol(got)) try f.got_imports.put(gpa, got, {});
    }
    // With the exports of Zig code, more symbols can be defined here than while marking.
    for (wasm.got_globals.keys(), 0..) |got, i| if (!wasm.isDynamicSymbol(got)) {
        try wasm.globals.put(gpa, .pack(wasm, .{ .got_global = @fromBackingInt(@intCast(i)) }), {});
    };
    if (wasm.base.comp.zcu) |zcu| {
        const ip = &zcu.intern_pool;
        for (wasm.zcu_externs.keys(), wasm.zcu_externs.values()) |nav_index, use| {
            const name = wasm.imports.get(nav_index).?;
            const is_function = ip.isFunctionType(ip.getNav(nav_index).resolved.?.type);
            if (is_function and !use.needs_address) continue;
            const got: Wasm.GotGlobal = if (is_function) .{ .function_import = name } else .{ .data_import = name };
            if (wasm.isDynamicSymbol(got)) try f.got_imports.put(gpa, got, {});
        }
    }
    for (wasm.object_function_imports.keys(), wasm.object_function_imports.values(), 0..) |name, import, i| {
        if (!import.flags.alive or import.flags.binding != .weak or import.resolution == .unresolved) continue;
        if (!wasm.isDynamicSymbol(.{ .function_import = name })) continue;
        const import_index: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(i));
        try f.function_imports.put(gpa, name, .fromObject(import_index, wasm));
    }

    const has_data_relocs = has_data_relocs: for (wasm.data_segments.keys()) |segment_id| {
        const segment = segment_id.unpack(wasm).object.ptr(wasm);
        const relocs = segment.relocations(wasm);
        for (relocs.slice.tags(wasm), relocs.slice.pointees(wasm), relocs.slice.offsets(wasm)) |tag, pointee, offset| {
            if (offset >= relocs.end) break;
            if (!tag.isAbsolute()) continue;
            if (wasm.pic != .none) break :has_data_relocs true;
            switch (tag) {
                .memory_addr_import_i32, .memory_addr_import_i64 => {
                    if (f.got_imports.contains(.{ .data_import = pointee.symbol_name })) break :has_data_relocs true;
                },
                else => {},
            }
        }
    } else wasm.pic != .none and
        (wasm.uav_fixups.items.len + wasm.nav_fixups.items.len + wasm.func_table_fixups.items.len > 0 or
            wasm.error_name_table_ref_count + wasm.tag_name_table_ref_count > 0);
    if (has_data_relocs) {
        _ = f.missing_exports.swapRemove(wasm.preloaded_strings.__wasm_apply_data_relocs);
        try wasm.addFunction(.__wasm_apply_data_relocs, &.{}, &.{});
        try wasm.function_exports.put(
            gpa,
            wasm.preloaded_strings.__wasm_apply_data_relocs,
            Wasm.FunctionIndex.fromResolution(wasm, .__wasm_apply_data_relocs).?,
        );
    }
}

/// Whether an address that this module knows is null, because the symbol is weak and undefined.
fn gotIsNull(wasm: *const Wasm, got: Wasm.GotGlobal) bool {
    return switch (got) {
        .data, .function => false,
        .data_import, .data_export => |name| wasm.dataResolutionByName(name) == null,
        .function_import => |name| wasm.isUndefinedWeakFunction(name),
    };
}

/// Whether `__wasm_start` has to add the base address to a global.
fn needsBase(wasm: *const Wasm, resolution: Wasm.GlobalImport.Resolution) bool {
    return switch (resolution.unpack(wasm)) {
        .got_global => |i| switch (i.value(wasm)) {
            .data_export => false,
            else => |got| !gotIsNull(wasm, got) and tlsGlobalOffset(wasm, resolution) == null,
        },
        .__tls_base => !wasm.base.comp.config.shared_memory,
        else => false,
    };
}

/// If the global holds the address of a thread-local variable, and each thread has its own one,
/// returns the offset of the variable from `__tls_base`.
fn tlsGlobalOffset(wasm: *const Wasm, resolution: Wasm.GlobalImport.Resolution) ?u64 {
    return switch (resolution.unpack(wasm)) {
        .got_global => |i| tlsGotOffset(wasm, i.value(wasm)),
        else => null,
    };
}

fn tlsGotOffset(wasm: *const Wasm, got: Wasm.GotGlobal) ?u64 {
    if (!wasm.base.comp.config.shared_memory and !wasm.hasCooperativeTls()) return null;
    const data: Wasm.ObjectDataImport.Resolution = switch (got) {
        .data => |data| .fromObjectDataIndex(wasm, data),
        .data_import => |name| wasm.dataResolutionByName(name) orelse return null,
        .data_export, .function, .function_import => return null,
    };
    if (data.isSynthetic() or !data.dataLoc(wasm).segment.isTls(wasm)) return null;
    return wasm.tlsOffset(dataAddress(wasm, data));
}

/// The threads of WASI 0.3 share the globals, so one with the address of a thread-local variable can have that of
/// another thread. If there is a `global.get` of such a global, whose number is at `start`, `writeTlsAddress`
/// replaces it, and this returns the offset of the variable from `__tls_base`.
fn sharedTlsOffset(wasm: *const Wasm, got: Wasm.GotGlobal, code: []const u8, start: usize) ?u64 {
    if (!wasm.hasCooperativeTls()) return null;
    if (start == 0 or code[start - 1] != @backingInt(std.wasm.Opcode.global_get)) return null;
    return tlsGotOffset(wasm, got);
}

/// The largest values that `writeTlsAddress` has room for.
const max_shared_tls_base = 0x7f;
const max_shared_tls_offset = 0x1fff;

/// Replaces `global.get`, whose number has 5 bytes, by an addition of the same length.
fn writeTlsAddress(code: *[6]u8, offset: u64, wasm: *const Wasm) void {
    const tls_base = @backingInt(Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?);
    if (tls_base > max_shared_tls_base or offset > max_shared_tls_offset) return; // See `checkSharedTlsGlobals`.
    const @"const": std.wasm.Opcode, const add: std.wasm.Opcode = if (wasm.pointerSize() == 8)
        .{ .i64_const, .i64_add }
    else
        .{ .i32_const, .i32_add };
    code.* = .{
        @backingInt(std.wasm.Opcode.global_get), @intCast(tls_base),
        @backingInt(@"const"),                   0x80 | @as(u8, @truncate(offset)),
        @intCast(offset >> 7),                   @backingInt(add),
    };
}

fn checkSharedTlsGlobals(wasm: *Wasm) void {
    const tls_base = Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?;
    for (wasm.globals.keys()) |resolution| {
        const offset = tlsGlobalOffset(wasm, resolution) orelse continue;
        if (@backingInt(tls_base) <= max_shared_tls_base and offset <= max_shared_tls_offset) continue;
        const name = switch (resolution.unpack(wasm).got_global.value(wasm)) {
            .data => |data| data.ptr(wasm).name,
            .data_import => |name| name,
            else => unreachable,
        };
        wasm.base.comp.link_diags.addError(
            "an object needs a global with the address of thread-local variable '{f}', but threads would share the global; compile it with -ftls-model=local-exec",
            .{name.fmtSymbol(wasm)},
        );
    }
}

fn emitApplyGlobalTlsRelocsFunction(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    try bytes.append(gpa, 0); // no locals
    for (wasm.globals.keys(), f.globalImportsLen()..) |resolution, i| {
        const offset = tlsGlobalOffset(wasm, resolution) orelse continue;
        try appendGlobalOp(gpa, bytes, .global_get, Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?);
        try appendAddrConst(gpa, bytes, offset, is64);
        try bytes.append(gpa, @backingInt(@as(std.wasm.Opcode, if (is64) .i64_add else .i32_add)));
        try appendGlobalOp(gpa, bytes, .global_set, @fromBackingInt(@intCast(i)));
    }
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

/// `__wasm_init_memory` does it if the memory is shared, or the module is not position-independent.
fn startFillsZeros(f: *const Flush, wasm: *const Wasm) bool {
    return wasm.importsMemory() and !wasm.base.comp.config.shared_memory and f.zero_start < f.zero_end;
}

fn needsStart(f: *const Flush, wasm: *const Wasm) bool {
    if (f.startFillsZeros(wasm)) return true;
    for (wasm.globals.keys()) |resolution| if (needsBase(wasm, resolution)) return true;
    return false;
}

/// Prepares the module before the dynamic linker sets imported addresses.
fn emitStartFunction(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    const add: std.wasm.Opcode = if (is64) .i64_add else .i32_add;
    const memory_base: Wasm.GlobalIndex = .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base);
    const table_base: Wasm.GlobalIndex = .fromSymbolName(wasm, wasm.preloaded_strings.__table_base);

    try bytes.append(gpa, 0); // no locals
    if (f.startFillsZeros(wasm)) try f.emitFillZeros(wasm, bytes);
    for (wasm.globals.keys(), f.globalImportsLen()..) |resolution, i| {
        if (!needsBase(wasm, resolution)) continue;
        const global: Wasm.GlobalIndex = @fromBackingInt(@intCast(i));
        const base = switch (resolution.unpack(wasm)) {
            .__tls_base => memory_base,
            .got_global => |got_index| switch (got_index.value(wasm)) {
                .data, .data_import, .data_export => memory_base,
                .function, .function_import => table_base,
            },
            else => unreachable,
        };
        try appendGlobalOp(gpa, bytes, .global_get, base);
        try appendGlobalOp(gpa, bytes, .global_get, global);
        try bytes.append(gpa, @backingInt(add));
        try appendGlobalOp(gpa, bytes, .global_set, global);
    }
    if (Wasm.OutputFunctionIndex.fromResolution(wasm, .__wasm_init_memory)) |init_memory| {
        try appendCall(gpa, bytes, init_memory);
    }
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

fn emitFillZeros(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    try appendMemoryAddr(wasm, bytes, f.zero_start);
    try appendAddrConst(gpa, bytes, 0, false);
    try appendAddrConst(gpa, bytes, f.zero_end - f.zero_start, wasm.pointerSize() == 8);
    try bytes.appendSlice(gpa, &.{
        @backingInt(std.wasm.Opcode.misc_prefix),
        @backingInt(std.wasm.MiscOpcode.memory_fill),
        0, // memory index
    });
}

/// Writes the addresses that are stored in data, as far as they are not known yet. The dynamic linker
/// calls it after it has set the imported addresses.
fn emitApplyDataRelocsFunction(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    // One local, for `emitRelocateNameTable`.
    try bytes.appendSlice(gpa, &.{ 1, 1, @backingInt(@as(std.wasm.Valtype, if (is64) .i64 else .i32)) });
    try f.emitDataRelocs(wasm, bytes, .all);
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

fn emitDataRelocs(
    f: *const Flush,
    wasm: *const Wasm,
    bytes: *ArrayList(u8),
    /// The data of the module, or the thread-local data that `__tls_base` points to.
    which: enum { all, tls_block },
) Allocator.Error!void {
    const is_pic = wasm.pic != .none;
    const memory_base: Wasm.GlobalIndex = if (is_pic) .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base) else undefined;
    const table_base: Wasm.GlobalIndex = if (is_pic) .fromSymbolName(wasm, wasm.preloaded_strings.__table_base) else undefined;

    for (f.data_segments.keys(), f.data_segments.values()) |segment_id, segment_vaddr| {
        const start: DataStart = switch (which) {
            .all => .{ .base = if (is_pic) memory_base else null, .offset = segment_vaddr },
            .tls_block => .{
                .base = if (segment_id.isTls(wasm)) Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).? else continue,
                .offset = wasm.tlsOffset(segment_vaddr),
            },
        };
        const unpacked_id = segment_id.unpack(wasm);
        if (!is_pic and unpacked_id != .object) continue; // Zig code only has addresses that are known.
        const segment = switch (unpacked_id) {
            .object => |i| i.ptr(wasm),
            .__zig_error_name_table, .__zig_tag_name_table => {
                try emitRelocateNameTable(wasm, bytes, segment_vaddr, segment_id.size(wasm));
                continue;
            },
            .__zig_error_names, .__zig_tag_names, .__merged_strings => continue,
            inline .uav_exe, .nav_exe => |i| {
                try f.emitApplyZigDataRelocs(wasm, bytes, i.value(wasm).code, start);
                continue;
            },
            .uav_obj, .nav_obj => unreachable,
        };
        const relocs = segment.relocations(wasm);
        for (
            relocs.slice.tags(wasm),
            relocs.slice.pointees(wasm),
            relocs.slice.offsets(wasm),
            relocs.slice.addends(wasm),
        ) |tag, pointee, offset, addend| {
            if (offset >= relocs.end) break;
            const got: Wasm.GotGlobal = switch (tag) {
                .memory_addr_i32, .memory_addr_i64 => .{ .data = pointee.data },
                .memory_addr_import_i32, .memory_addr_import_i64 => .{ .data_import = pointee.symbol_name },
                .table_index_i32, .table_index_i64 => .{ .function = pointee.function },
                .table_import_index_i32, .table_import_index_i64 => .{ .function_import = pointee.symbol_name },
                else => continue,
            };
            const import = f.got_imports.getIndex(got);
            if (import == null and (!is_pic or gotIsNull(wasm, got))) continue;

            const base: Wasm.GlobalIndex, const value: u64 = if (import) |i| .{
                @fromBackingInt(@intCast(f.global_imports.entries.len + i)),
                if (got == .data_import) @bitCast(@as(i64, addend)) else 0,
            } else switch (got) {
                .data => |data| .{ memory_base, RelocAddr.fromObjectData(wasm, data, addend).addr },
                .data_import => |name| .{ memory_base, RelocAddr.fromSymbolName(wasm, name, addend).addr },
                .function => |function| .{ table_base, IndirectFunctionTableIndex.fromObjectFunction(wasm, function).toAbi(wasm) },
                .function_import => |name| .{ table_base, IndirectFunctionTableIndex.fromSymbolName(wasm, name).toAbi(wasm) },
                .data_export => unreachable,
            };
            try storeAddress(wasm, bytes, start.plus(offset - segment.offset), base, value, tag.addressSize().?);
        }
    }
}

/// Where data is at runtime.
const DataStart = struct {
    /// Null if the address is known already.
    base: ?Wasm.GlobalIndex,
    offset: u64,

    fn plus(start: DataStart, offset: u64) DataStart {
        return .{ .base = start.base, .offset = start.offset + offset };
    }
};

/// Stores `base` plus `value`, or the lower half of it.
fn storeAddress(
    wasm: *const Wasm,
    bytes: *ArrayList(u8),
    location: DataStart,
    base: Wasm.GlobalIndex,
    value: u64,
    size: u32,
) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    const add: std.wasm.Opcode = if (is64) .i64_add else .i32_add;
    if (location.base) |location_base| try appendGlobalOp(gpa, bytes, .global_get, location_base);
    try appendAddrConst(gpa, bytes, location.offset, is64);
    if (location.base != null) try bytes.append(gpa, @backingInt(add));
    try appendGlobalOp(gpa, bytes, .global_get, base);
    if (value != 0) {
        try appendAddrConst(gpa, bytes, value, is64);
        try bytes.append(gpa, @backingInt(add));
    }
    if (is64 and size == 4) try bytes.append(gpa, @backingInt(std.wasm.Opcode.i32_wrap_i64));
    try bytes.appendSlice(gpa, &.{
        @backingInt(@as(std.wasm.Opcode, if (size == 8) .i64_store else .i32_store)),
        0, // The alignment is only a hint, and packed data can have less.
        0, // offset
    });
}

fn emitApplyZigDataRelocs(
    f: *const Flush,
    wasm: *const Wasm,
    bytes: *ArrayList(u8),
    code: Wasm.DataPayload,
    location: DataStart,
) Allocator.Error!void {
    const start = code.off.unwrap() orelse return;
    const memory_base: Wasm.GlobalIndex = .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base);
    const table_base: Wasm.GlobalIndex = .fromSymbolName(wasm, wasm.preloaded_strings.__table_base);
    for (Wasm.fixupsOf(Wasm.UavFixup, wasm.uav_fixups.items, code)) |fixup| {
        const ds_id: Wasm.DataSegmentId = .pack(wasm, .{ .uav_exe = fixup.uavs_exe_index });
        const value = f.data_segments.get(ds_id).? +% fixup.addend;
        try storeAddress(wasm, bytes, location.plus(fixup.offset - start), memory_base, value, wasm.pointerSize());
    }
    for (Wasm.fixupsOf(Wasm.NavFixup, wasm.nav_fixups.items, code)) |fixup| {
        const base: Wasm.GlobalIndex, const addr = if (wasm.navGotImport(fixup.nav_index)) |got|
            .{ gotGlobalIndex(wasm, got), 0 }
        else if (wasm.isNullDataNav(fixup.nav_index))
            continue
        else
            .{ memory_base, wasm.navAddr(fixup.nav_index) };
        try storeAddress(wasm, bytes, location.plus(fixup.offset - start), base, addr +% fixup.addend, wasm.pointerSize());
    }
    for (Wasm.fixupsOf(Wasm.FuncTableFixup, wasm.func_table_fixups.items, code)) |fixup| {
        const base: Wasm.GlobalIndex, const index = if (wasm.navGotImport(fixup.nav_index)) |got|
            .{ gotGlobalIndex(wasm, got), 0 }
        else if (wasm.isNullFunctionNav(fixup.nav_index))
            continue
        else if (Wasm.OutputFunctionIndex.fromIpNavOptional(wasm, fixup.nav_index)) |function|
            .{ table_base, IndirectFunctionTableIndex.fromOutputFunctionIndex(f, function).toAbi(wasm) }
        else
            continue;
        try storeAddress(wasm, bytes, location.plus(fixup.offset - start), base, index, wasm.pointerSize());
    }
}

/// Adds `__memory_base` to the pointer of each slice in a table.
fn emitRelocateNameTable(wasm: *const Wasm, bytes: *ArrayList(u8), vaddr: u64, size: u64) Allocator.Error!void {
    if (size == 0) return;
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    const add: std.wasm.Opcode = if (is64) .i64_add else .i32_add;
    const memory_base: Wasm.GlobalIndex = .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base);

    try appendGlobalOp(gpa, bytes, .global_get, memory_base);
    try appendAddrConst(gpa, bytes, vaddr, is64);
    try bytes.appendSlice(gpa, &.{
        @backingInt(add),
        @backingInt(std.wasm.Opcode.local_set),
        0,
        @backingInt(std.wasm.Opcode.loop),
        @backingInt(std.wasm.BlockType.empty),
        @backingInt(std.wasm.Opcode.local_get),
        0,
        @backingInt(std.wasm.Opcode.local_get),
        0,
        @backingInt(@as(std.wasm.Opcode, if (is64) .i64_load else .i32_load)),
        2, // alignment
        0, // offset
    });
    try appendGlobalOp(gpa, bytes, .global_get, memory_base);
    try bytes.appendSlice(gpa, &.{
        @backingInt(add),
        @backingInt(@as(std.wasm.Opcode, if (is64) .i64_store else .i32_store)),
        2, // alignment
        0, // offset
        @backingInt(std.wasm.Opcode.local_get),
        0,
    });
    try appendAddrConst(gpa, bytes, wasm.pointerSize() * 2, is64);
    try bytes.appendSlice(gpa, &.{ @backingInt(add), @backingInt(std.wasm.Opcode.local_tee), 0 });
    try appendGlobalOp(gpa, bytes, .global_get, memory_base);
    try appendAddrConst(gpa, bytes, vaddr + size, is64);
    try bytes.appendSlice(gpa, &.{
        @backingInt(add),
        @backingInt(@as(std.wasm.Opcode, if (is64) .i64_ne else .i32_ne)),
        @backingInt(std.wasm.Opcode.br_if),
        0,
        @backingInt(std.wasm.Opcode.end),
    });
}

fn appendGlobalOp(
    gpa: Allocator,
    bytes: *ArrayList(u8),
    op: std.wasm.Opcode,
    global: Wasm.GlobalIndex,
) Allocator.Error!void {
    try bytes.append(gpa, @backingInt(op));
    try appendLeb128(gpa, bytes, @backingInt(global));
}

fn appendAddrConst(gpa: Allocator, bytes: *ArrayList(u8), val: u64, is64: bool) Allocator.Error!void {
    try bytes.ensureUnusedCapacity(gpa, 11);
    if (is64) appendReservedI64Const(bytes, val) else appendReservedI32Const(bytes, @truncate(val));
}

/// In a position-independent module, the address is relative to `__memory_base`.
fn appendMemoryAddr(wasm: *const Wasm, bytes: *ArrayList(u8), vaddr: u64) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const is64 = wasm.pointerSize() == 8;
    try appendAddrConst(gpa, bytes, vaddr, is64);
    if (wasm.pic == .none) return;
    try appendGlobalOp(gpa, bytes, .global_get, .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base));
    try bytes.append(gpa, @backingInt(@as(std.wasm.Opcode, if (is64) .i64_add else .i32_add)));
}

/// See https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md
fn emitDylinkSection(f: *const Flush, wasm: *const Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const Subsection = enum(u8) { mem_info = 1, needed = 2, export_info = 3, import_info = 4, runtime_path = 5 };

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);
    try appendString(gpa, binary_bytes, "dylink.0");

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(Subsection.mem_info));
        if (wasm.pic != .none) {
            try appendLeb128(gpa, binary_bytes, f.virtual_addrs.data_end);
            try appendLeb128(gpa, binary_bytes, @as(u32, f.max_alignment.toLog2Units()));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(f.indirect_function_table.entries.len)));
        } else {
            // It needs no space from the dynamic linker.
            try binary_bytes.appendSlice(gpa, &.{ 0, 0, 0 });
        }
        try appendLeb128(gpa, binary_bytes, @as(u32, 0)); // table alignment
    }

    if (wasm.shared_libraries.items.len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(Subsection.needed));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(wasm.shared_libraries.items.len)));
        for (wasm.shared_libraries.items) |library| try appendString(gpa, binary_bytes, library.path.basename());
    }

    // The dynamic linker adds `__tls_base` to these exports instead of `__memory_base`.
    var tls_exports_len: u32 = 0;
    for (wasm.global_exports.items) |exp| tls_exports_len += @intFromBool(isTlsExport(wasm, exp));
    if (tls_exports_len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(Subsection.export_info));
        try appendLeb128(gpa, binary_bytes, tls_exports_len);
        for (wasm.global_exports.items) |exp| if (isTlsExport(wasm, exp)) {
            try appendString(gpa, binary_bytes, exp.name.slice(wasm));
            const flags: Wasm.SymbolFlags = .{ .tls = true };
            try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
        };
    }

    // It is no error if the dynamic linker doesn't find a weak symbol.
    const WeakImport = struct { module_name: []const u8, name: String, flags: Wasm.SymbolFlags };
    var weak_symbols: std.array_hash_map.Auto(String, WeakImport) = .empty;
    defer weak_symbols.deinit(gpa);
    for (wasm.object_function_imports.keys(), wasm.object_function_imports.values()) |name, import| {
        if (!f.function_imports.contains(name) and !f.got_imports.contains(.{ .function_import = name })) continue;
        if (import.resolution == .unresolved and import.flags.binding == .weak) try weak_symbols.put(gpa, name, .{
            .module_name = import.module_name.slice(wasm) orelse "env",
            .name = import.name,
            .flags = import.flags,
        });
    }
    for (f.got_imports.keys()) |got| switch (got) {
        .data_import => |name| {
            const import = wasm.object_data_imports.getPtr(name) orelse continue;
            if (import.resolution == .unresolved and import.flags.binding == .weak) try weak_symbols.put(gpa, name, .{
                .module_name = "env",
                .name = name,
                .flags = import.flags,
            });
        },
        else => {},
    };
    // Zig code can need a symbol that an object only refers to weakly.
    if (wasm.base.comp.zcu != null) for (wasm.zcu_externs.keys()) |nav_index| {
        if (!wasm.isWeakExtern(nav_index)) _ = weak_symbols.orderedRemove(wasm.imports.get(nav_index).?);
    };
    if (weak_symbols.entries.len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(Subsection.import_info));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(weak_symbols.entries.len)));
        for (weak_symbols.values()) |import| {
            try appendString(gpa, binary_bytes, import.module_name);
            try appendString(gpa, binary_bytes, import.name.slice(wasm));
            try appendLeb128(gpa, binary_bytes, import.flags.toAbiInteger());
        }
    }

    if (wasm.rpath_list.len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(Subsection.runtime_path));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(wasm.rpath_list.len)));
        for (wasm.rpath_list) |path| try appendString(gpa, binary_bytes, path);
    }
}

/// Without shared memory, `__tls_base` is `__memory_base`, because thread-local data comes first.
fn isTlsExport(wasm: *const Wasm, exp: Wasm.GlobalExport) bool {
    return switch (exp.resolution.unpack(wasm)) {
        .got_global => |i| switch (i.value(wasm)) {
            .data_export => |name| dataSymbolIsTls(wasm, name),
            else => false,
        },
        .nav_exe => |i| i.isTls(wasm),
        else => false,
    };
}

fn appendString(gpa: Allocator, bytes: *ArrayList(u8), string: []const u8) Allocator.Error!void {
    try appendLeb128(gpa, bytes, @as(u32, @intCast(string.len)));
    try bytes.appendSlice(gpa, string);
}

/// The function of the libc that runs destructors, if there is one.
fn commandDestructors(wasm: *Wasm) ?Wasm.OutputFunctionIndex {
    const index = Wasm.FunctionIndex.fromSymbolName(wasm, wasm.preloaded_strings.__wasm_call_dtors) orelse return null;
    if (index.ptr(wasm).unpack(wasm) == .weak_function) return null; // Nothing defines it.
    if (!index.ptr(wasm).typeIndex(wasm).ptr(wasm).isEmpty(wasm)) return null;
    return .fromFunctionIndex(wasm, index);
}

fn emitCommandExportFunction(
    wasm: *Wasm,
    binary_bytes: *ArrayList(u8),
    function_index: Wasm.FunctionIndex,
) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const params_len = function_index.ptr(wasm).typeIndex(wasm).ptr(wasm).params.slice(wasm).len;

    try binary_bytes.append(gpa, 0); // no locals
    if (Wasm.OutputFunctionIndex.fromResolution(wasm, .__wasm_call_ctors)) |ctors| {
        try appendCall(gpa, binary_bytes, ctors);
    }
    for (0..params_len) |i| {
        try binary_bytes.append(gpa, @backingInt(std.wasm.Opcode.local_get));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(i)));
    }
    try appendCall(gpa, binary_bytes, .fromFunctionIndex(wasm, function_index));
    // The results stay on the stack.
    if (commandDestructors(wasm)) |dtors| try appendCall(gpa, binary_bytes, dtors);
    try binary_bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

fn appendCall(gpa: Allocator, binary_bytes: *ArrayList(u8), function: Wasm.OutputFunctionIndex) Allocator.Error!void {
    try binary_bytes.append(gpa, @backingInt(std.wasm.Opcode.call));
    try appendLeb128(gpa, binary_bytes, @backingInt(function));
}

fn emitInitMemoryFunction(wasm: *const Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const shared_memory = comp.config.shared_memory;
    const is64 = comp.root_mod.resolved_target.result.cpu.arch == .wasm64;
    const virtual_addrs = &wasm.flush_buffer.virtual_addrs;
    const memory_addr_len = 11 + 1 + 5 + 1;

    // Passive segments are used to avoid memory being reinitialized on each
    // thread's instantiation. These passive segments are initialized and
    // dropped in __wasm_init_memory, which is registered as the start function
    // We also initialize bss segments (using memory.fill) as part of this
    // function.
    try binary_bytes.ensureUnusedCapacity(gpa, 5 + 1);
    appendReservedUleb32(binary_bytes, 0); // no locals

    if (virtual_addrs.init_memory_flag) |flag_address| {
        assert(shared_memory);
        try binary_bytes.ensureUnusedCapacity(gpa, 2 * 3 + memory_addr_len + 6 * 2 + 1 + 6 * 3 + 1 + 5 * 4 + 1 + 1);
        // destination blocks
        // based on values we jump to corresponding label
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $drop
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $wait
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $init
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        // atomically check
        try appendMemoryAddr(wasm, binary_bytes, flag_address);
        appendReservedI32Const(binary_bytes, 0);
        appendReservedI32Const(binary_bytes, 1);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.i32_atomic_rmw_cmpxchg));
        appendReservedUleb32(binary_bytes, 2); // alignment
        appendReservedUleb32(binary_bytes, 0); // offset

        // based on the value from the atomic check, jump to the label.
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_table));
        appendReservedUleb32(binary_bytes, 2); // length of the table (we have 3 blocks but because of the mandatory default the length is 2).
        appendReservedUleb32(binary_bytes, 0); // $init
        appendReservedUleb32(binary_bytes, 1); // $wait
        appendReservedUleb32(binary_bytes, 2); // $drop
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
    }

    const segment_groups = wasm.flush_buffer.data_segment_groups.items;
    for (segment_groups, 0..) |group, segment_index| {
        const segment = group.first_segment;
        if (!segment.isPassive(wasm)) continue;

        const start_addr = wasm.flush_buffer.data_segments.get(segment).?;
        const segment_size = group.end_addr - start_addr;

        try binary_bytes.ensureUnusedCapacity(gpa, 2 * memory_addr_len + 1 + 5 + 6 + 11 + 1 + 6 * 2 + 1 + 1);

        // For passive BSS segments we can simply issue a memory.fill(0). For
        // non-BSS segments we do a memory.init. Both instructions take as
        // their first argument the destination address.
        try appendMemoryAddr(wasm, binary_bytes, start_addr);

        if ((shared_memory or wasm.hasCooperativeTls()) and segment.isTls(wasm)) {
            // When we initialize the TLS segment we also set the `__tls_base`
            // global.  This allows the runtime to use this static copy of the
            // TLS data for the first/main thread.
            const tls_base_global_index = Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?;
            try appendMemoryAddr(wasm, binary_bytes, start_addr);
            binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
            appendReservedUleb32(binary_bytes, @backingInt(tls_base_global_index));
        }

        appendReservedI32Const(binary_bytes, 0);
        if (segment.isBss(wasm)) {
            appendReservedAddrConst(binary_bytes, segment_size, is64);
            binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
            // fill bss segment with zeroes
            appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.memory_fill));
        } else {
            appendReservedI32Const(binary_bytes, @intCast(segment_size));
            binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
            // initialize the segment
            appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.memory_init));
            appendReservedUleb32(binary_bytes, @intCast(segment_index));
        }
        binary_bytes.appendAssumeCapacity(0); // memory index immediate

        if (segment.isTls(wasm)) {
            // The main thread uses this block without calling `__wasm_init_tls`.
            if (Wasm.OutputFunctionIndex.fromResolution(wasm, .__wasm_apply_global_tls_relocs)) |function| {
                try appendCall(gpa, binary_bytes, function);
            }
        }
    }
    const f = &wasm.flush_buffer;
    if (f.zero_start < f.zero_end) try f.emitFillZeros(wasm, binary_bytes);

    if (virtual_addrs.init_memory_flag) |flag_address| {
        assert(shared_memory);
        try binary_bytes.ensureUnusedCapacity(gpa, 3 * memory_addr_len + 6 + 1 + 3 * 5 + 1 + 5 + 1 + 3 * 5 + 1 + 1 + 5 + 1 + 6 + 1 + 5 + 1 + 3 * 5 + 1 + 1 + 1);
        // we set the init memory flag to value '2'
        try appendMemoryAddr(wasm, binary_bytes, flag_address);
        appendReservedI32Const(binary_bytes, 2);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.i32_atomic_store));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset

        // notify any waiters for segment initialization completion
        try appendMemoryAddr(wasm, binary_bytes, flag_address);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
        appendReservedLeb128(binary_bytes, @as(i32, -1)); // number of waiters
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.memory_atomic_notify));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.drop));

        // branch and drop segments
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br));
        appendReservedUleb32(binary_bytes, @as(u32, 1));

        // wait for thread to initialize memory segments
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end $wait
        try appendMemoryAddr(wasm, binary_bytes, flag_address);
        appendReservedI32Const(binary_bytes, 1); // expected flag value
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_const));
        appendReservedLeb128(binary_bytes, @as(i64, -1)); // timeout
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.memory_atomic_wait32));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.drop));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end $drop
    }

    for (segment_groups, 0..) |group, segment_index| {
        const segment = group.first_segment;
        if (!segment.isPassive(wasm)) continue;
        if (segment.isBss(wasm)) continue;
        // The TLS region should not be dropped since its is needed
        // during the initialization of each thread (__wasm_init_tls).
        if ((shared_memory or wasm.hasCooperativeTls()) and segment.isTls(wasm)) continue;

        try binary_bytes.ensureUnusedCapacity(gpa, 1 + 5 + 5 + 1);

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.data_drop));
        appendReservedUleb32(binary_bytes, @intCast(segment_index));
    }

    // End of the function body
    try binary_bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

fn emitInitTlsFunction(wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    assert(comp.config.shared_memory or wasm.hasCooperativeTls());

    try bytes.ensureUnusedCapacity(gpa, 5 * 10 + 8);

    appendReservedUleb32(bytes, 0); // no locals

    const param_local: u32 = 0;
    const tls_base_global_index = Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?;

    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
    appendReservedUleb32(bytes, param_local);

    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
    appendReservedUleb32(bytes, @backingInt(tls_base_global_index));

    // If there's a TLS segment, initialize it during runtime using the bulk-memory feature
    // TLS segment is always the first one due to how we sort the data segments.
    const data_segments = wasm.flush_buffer.data_segments.keys();
    if (data_segments.len > 0 and data_segments[0].isTls(wasm)) {
        const start_addr = wasm.flush_buffer.data_segments.values()[0];
        const end_addr = wasm.flush_buffer.data_segment_groups.items[0].end_addr;
        const group_size = end_addr - start_addr;
        const data_segment_index = 0;

        // load stack values for the bulk-memory operation
        {
            bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
            appendReservedUleb32(bytes, param_local);

            appendReservedI32Const(bytes, 0); // segment offset
            appendReservedI32Const(bytes, @intCast(group_size)); // byte count
        }

        // perform the bulk-memory operation to initialize the data segment
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        appendReservedUleb32(bytes, @backingInt(std.wasm.MiscOpcode.memory_init));
        // segment immediate
        appendReservedUleb32(bytes, data_segment_index);
        // memory index immediate (always 0)
        appendReservedUleb32(bytes, 0);

        if (wasm.pic != .none or wasm.importsData()) try wasm.flush_buffer.emitDataRelocs(wasm, bytes, .tls_block);
        try bytes.ensureUnusedCapacity(gpa, 1 + 5 + 1);
    }

    // If we have to perform any TLS relocations, call the corresponding function
    // which performs all runtime TLS relocations. This is a synthetic function,
    // generated by the linker.
    if (wasm.functions.getIndex(.__wasm_apply_global_tls_relocs)) |function_index| {
        const output_function_index: Wasm.OutputFunctionIndex = .fromFunctionIndex(wasm, @fromBackingInt(@intCast(function_index)));
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
        appendReservedUleb32(bytes, @backingInt(output_function_index));
    }

    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

fn emitStartSection(gpa: Allocator, bytes: *ArrayList(u8), i: Wasm.OutputFunctionIndex) !void {
    const header_offset = try reserveVecSectionHeader(gpa, bytes);
    replaceVecSectionHeader(bytes, header_offset, .start, @backingInt(i));
}

fn emitTagIndexFunction(
    wasm: *Wasm,
    code: *ArrayList(u8),
    enum_type_ip: InternPool.Index,
) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const enum_type = ip.loadEnumType(enum_type_ip);
    const tag_values = enum_type.field_values.get(ip);

    if (tag_values.len == 0) {
        // Auto-numbered

        const len = enum_type.field_names.len;

        try code.ensureUnusedCapacity(gpa, 13 + 5 * 2);

        appendReservedUleb32(code, 0); // no locals

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block));
        code.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(code, 0);

        appendReservedI32Const(code, len);

        // if < len -> break out of block
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_lt_u));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
        appendReservedUleb32(code, 0);

        // invalid -> return -1
        appendReservedI32Const(code, ~@as(u32, 0));
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.@"return"));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));

        // valid -> return input
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(code, 0);

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));

        return;
    }

    const int_info = Zcu.Type.intInfo(.fromInterned(enum_type.int_tag_type), zcu);
    const is_big_int = int_info.bits > 64;

    try code.ensureUnusedCapacity(
        gpa,
        (7 + tag_values.len * 6) * @sizeOf(std.wasm.Opcode) +
            (1 + tag_values.len * 1) * @sizeOf(std.wasm.BlockType) +
            (6 + tag_values.len * 3) * 5 + // appendReservedUleb32
            (tag_values.len * 2) * 11, // appendReservedI32Const / appendReservedI64Const
    );

    appendReservedUleb32(code, 0); // no locals

    for (tag_values, 0..) |tag_value, tag_index| {
        // block for this if case
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block));
        code.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        const val: Zcu.Value = .fromInterned(tag_value);
        if (is_big_int) {
            var val_space: Zcu.Value.BigIntSpace = undefined;
            const val_bigint = val.toBigInt(&val_space, zcu);
            const num_limbs = (int_info.bits + 63) / 64;

            const limbs = try gpa.alloc(u64, num_limbs);
            defer gpa.free(limbs);
            val_bigint.writeTwosComplement(@ptrCast(limbs), .little);

            try code.ensureUnusedCapacity(gpa, 35 * num_limbs);

            for (0..num_limbs) |limb_index| {
                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
                appendReservedUleb32(code, 0);

                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_load));
                appendReservedUleb32(code, @ctz(@as(u32, 8)));
                appendReservedUleb32(code, @intCast(limb_index * 8));

                appendReservedI64Const(code, limbs[limb_index]);
                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_ne));

                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
                appendReservedUleb32(code, 0);
            }
        } else {
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
            appendReservedUleb32(code, 0);

            switch (int_info.bits) {
                0...32 => {
                    const x: u32 = switch (int_info.signedness) {
                        .signed => @bitCast(@as(i32, @intCast(val.toSignedInt(zcu)))),
                        .unsigned => @intCast(val.toUnsignedInt(zcu)),
                    };
                    appendReservedI32Const(code, x);
                    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_ne));
                },
                33...64 => {
                    const x: u64 = switch (int_info.signedness) {
                        .signed => @bitCast(val.toSignedInt(zcu)),
                        .unsigned => val.toUnsignedInt(zcu),
                    };
                    appendReservedI64Const(code, x);
                    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_ne));
                },
                else => unreachable,
            }

            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
            appendReservedUleb32(code, 0);
        }

        appendReservedI32Const(code, @intCast(tag_index));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.@"return"));
        // end the block for this case
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
    }

    appendReservedI32Const(code, ~@as(u32, 0));

    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

/// Writes an unsigned 32-bit integer as a LEB128-encoded 'i32.const' value.
fn appendReservedI32Const(bytes: *ArrayList(u8), val: u32) void {
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeSleb128(@as(i32, @bitCast(val))) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

/// Writes an unsigned 64-bit integer as a LEB128-encoded 'i64.const' value.
fn appendReservedI64Const(bytes: *ArrayList(u8), val: u64) void {
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_const));
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeSleb128(@as(i64, @bitCast(val))) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

fn appendReservedAddrConst(bytes: *ArrayList(u8), val: u64, is64: bool) void {
    if (is64) {
        appendReservedI64Const(bytes, val);
    } else {
        appendReservedI32Const(bytes, @intCast(val));
    }
}

fn appendReservedUleb32(bytes: *ArrayList(u8), val: u32) void {
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeUleb128(val) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

fn dataAddress(wasm: *const Wasm, resolution: Wasm.ObjectDataImport.Resolution) u64 {
    return dataAddressFromResolution(wasm, resolution).?;
}

fn dataAddressFromResolution(wasm: *const Wasm, resolution: Wasm.ObjectDataImport.Resolution) ?u64 {
    if (resolution == .unresolved) return null;
    if (wasm.syntheticDataAddr(resolution)) |addr| return addr;
    return wasm.flush_buffer.dataLocAddress(resolution.dataLoc(wasm)).?;
}

/// Returns null if the output does not have the segment.
pub fn dataLocAddress(f: *const Flush, location: Wasm.DataLoc) ?u64 {
    if (f.data_segments.get(location.segment)) |addr| return addr + location.offset;
    const offset = f.merged_strings.outputOffset(location) orelse return null;
    return f.data_segments.get(.__merged_strings).? + offset;
}

fn dataAddressByName(wasm: *const Wasm, name: String) ?u64 {
    if (wasm.dataResolutionByName(name)) |resolution| return dataAddress(wasm, resolution);
    if (wasm.flush_buffer.data_imports.contains(name) or wasm.data_imports.contains(name)) return 0;
    if (wasm.object_data_imports.getPtr(name)) |import| {
        if (import.flags.binding == .weak) {
            if (dataAddressFromResolution(wasm, import.resolution)) |addr| return addr;
            return 0;
        }
    }
    return null;
}

fn dataSymbolIsTls(wasm: *const Wasm, name: String) bool {
    const resolution = wasm.dataResolutionByName(name) orelse return false;
    // LLVM does not always set the flag of the symbol.
    return !resolution.isSynthetic() and resolution.dataLoc(wasm).segment.isTls(wasm);
}

fn appendGlobal(gpa: Allocator, bytes: *ArrayList(u8), mutable: u8, val: u64, is64: bool) Allocator.Error!void {
    try bytes.ensureUnusedCapacity(gpa, if (is64) 14 else 9);
    bytes.appendAssumeCapacity(@backingInt(@as(std.wasm.Valtype, if (is64) .i64 else .i32)));
    bytes.appendAssumeCapacity(mutable);
    if (is64) {
        appendReservedI64Const(bytes, val);
    } else {
        appendReservedI32Const(bytes, @truncate(val));
    }
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

fn appendLeb128(gpa: Allocator, bytes: *ArrayList(u8), value: anytype) Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, bytes);
    defer bytes.* = aw.toArrayList();
    return aw.writer.writeLeb128(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

const WitSources = struct {
    wit_source: ?[]const u8,
    component_types: []const []const u8,
};

/// Reads the files that decide which WIT world a component has.
pub fn readWitSources(wasm: *const Wasm, arena: Allocator) error{ OutOfMemory, AlreadyReported }!WitSources {
    const comp = wasm.base.comp;
    const component_types = try arena.alloc([]const u8, wasm.component_types.len);
    for (component_types, wasm.component_types) |*source, path| source.* = try readWitPath(comp, arena, path);
    return .{
        .wit_source = if (wasm.wit_path) |path| try readWitPath(comp, arena, path) else null,
        .component_types = component_types,
    };
}

fn readWitPath(comp: *Compilation, arena: Allocator, path: []const u8) error{ OutOfMemory, AlreadyReported }![]const u8 {
    return readWitPathAlloc(comp.io, arena, path) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return comp.link_diags.fail("failed to read WIT path '{s}': {t}", .{ path, e }),
    };
}

fn readWitPathAlloc(io: std.Io, gpa: Allocator, wit_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, wit_path, gpa, .unlimited) catch |err| switch (err) {
        error.IsDir => {
            var dir = try std.Io.Dir.cwd().openDir(io, wit_path, .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            var names: ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| gpa.free(n);
                names.deinit(gpa);
            }
            while (try it.next(io)) |entry| {
                if (entry.kind == .file and mem.endsWith(u8, entry.name, ".wit")) {
                    const duped_name = try gpa.dupe(u8, entry.name);
                    errdefer gpa.free(duped_name);
                    try names.append(gpa, duped_name);
                }
            }
            if (names.items.len == 0) return error.FileNotFound;
            mem.sort([]u8, names.items, {}, struct {
                fn lessThan(_: void, a: []u8, b: []u8) bool {
                    return mem.lessThan(u8, a, b);
                }
            }.lessThan);
            const WitSource = Wasm.component.wit.resolver.WitSource;
            var sources: ArrayList(WitSource) = .empty;
            defer {
                for (sources.items) |s| gpa.free(s.text);
                sources.deinit(gpa);
            }
            for (names.items) |name| {
                const text = try dir.readFileAlloc(io, name, gpa, .unlimited);
                errdefer gpa.free(text);
                try sources.append(gpa, .{
                    .path = name,
                    .text = text,
                });
            }
            const combined = try Wasm.component.wit.resolver.combineWitSources(gpa, sources.items, wit_path, null);
            for (combined.paths) |p| gpa.free(p);
            gpa.free(combined.paths);
            return combined.text;
        },
        else => return err,
    };
}

fn appendReservedLeb128(bytes: *ArrayList(u8), value: anytype) void {
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeLeb128(value) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}
