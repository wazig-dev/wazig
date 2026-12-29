const Object = @This();

const link = @import("../../link.zig");
const Wasm = @import("../Wasm.zig");
const CustomSections = @import("CustomSections.zig");
const leb128 = @import("component/leb128.zig");
const Alignment = Wasm.Alignment;

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;
const log = std.log.scoped(.object);
const assert = std.debug.assert;

/// Wasm spec version used for this `Object`
version: u32,
/// For error reporting purposes only.
/// Name (read path) of the object or archive file.
path: Path,
/// For error reporting purposes only.
/// If this represents an object in an archive, it's the basename of the
/// object, and path refers to the archive.
archive_member_name: Wasm.OptionalString,
/// Represents the function ID that must be called on startup.
/// This is `null` by default as runtimes may determine the startup
/// function themselves. This is essentially legacy.
start_function: Wasm.OptionalObjectFunctionIndex,
/// A slice of features that tell the linker what features are mandatory, used
/// (or therefore missing) and must generate an error when another object uses
/// features that are not supported by the other.
features: Wasm.Feature.Set,
/// Points into `Wasm.object_functions`
functions: RelativeSlice,
/// Points into `Wasm.object_data_segments`
data_segments: RelativeSlice,
/// Points into Wasm object_custom_segments
custom_segments: RelativeSlice,
/// The `Wasm.ObjectSectionIndex` of section 0 of the object.
first_section: u32,
/// Points into `Wasm.object_producers`
producers: RelativeSlice,
/// Points into Wasm object_init_funcs
init_funcs: RelativeSlice,
/// Points into Wasm object_comdats
comdats: RelativeSlice,
/// Guaranteed to be non-null when functions has nonzero length.
code_section_index: ?Wasm.ObjectSectionIndex,
/// Guaranteed to be non-null when globals has nonzero length.
global_section_index: ?Wasm.ObjectSectionIndex,
/// Guaranteed to be non-null when data segments has nonzero length.
data_section_index: ?Wasm.ObjectSectionIndex,
/// Whether the output contains anything of this object.
is_included: bool,
/// Whether the object is linked even if nothing refers to it, unlike a member of a static library.
is_root: bool,
/// Whether the object is from one of `Wasm.runtimeLibraries`.
is_runtime: bool = false,
/// Whether the object takes part in the current update.
is_linked: bool = false,
/// Whether the object comes before the Zcu in link order.
precedes_zcu: bool = false,
/// Index into `Wasm.linked_objects`.
link_index: u32 = undefined,
has_tls: bool,
/// Objects for old CPUs refer to the function table by its index, without a relocation.
uses_first_table: bool,
/// Whether the object has code of our own backend.
is_from_own_backend: bool,
/// The symbol table, which `resolve` reads in every update.
linking: ScratchSpace,

/// What `Flush` writes as `processed-by` into the `producers` section of objects with code of our own
/// backend, so that the optimizer works on it, and not on the code of other compilers.
pub const own_backend_name = "wazig-backend";

pub const RelativeSlice = struct {
    off: u32,
    len: u32,
};

pub const SegmentInfo = struct {
    name: Wasm.String,
    flags: Flags,

    /// Matches the ABI.
    pub const Flags = packed struct(u32) {
        /// Signals that the segment contains only null terminated strings allowing
        /// the linker to perform merging.
        strings: bool,
        /// The segment contains thread-local data. This means that a unique copy
        /// of this segment will be created for each thread.
        tls: bool,
        /// If the object file is included in the final link, the segment should be
        /// retained in the final output regardless of whether it is used by the
        /// program.
        retain: bool,
        alignment: Alignment,

        _: u23 = 0,
    };
};

pub const FunctionImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    function_index: ScratchSpace.FuncTypeIndex,
};

pub const GlobalImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    valtype: Wasm.GlobalValtype,
    mutable: bool,
};

pub const TagImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    type_index: ScratchSpace.FuncTypeIndex,
};

pub const TableImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    limits_min: u32,
    limits_max: u32,
    limits_has_max: bool,
    limits_is_shared: bool,
    ref_type: std.wasm.RefType,
};

pub const DataSegmentFlags = enum(u32) { active, passive, active_memidx };

pub const SubsectionType = enum(u8) {
    segment_info = 5,
    init_funcs = 6,
    comdat_info = 7,
    symbol_table = 8,
};

/// Specified by https://github.com/WebAssembly/tool-conventions/blob/main/Linking.md
pub const RelocationType = enum(u8) {
    function_index_leb = 0,
    table_index_sleb = 1,
    table_index_i32 = 2,
    memory_addr_leb = 3,
    memory_addr_sleb = 4,
    memory_addr_i32 = 5,
    type_index_leb = 6,
    global_index_leb = 7,
    function_offset_i32 = 8,
    section_offset_i32 = 9,
    tag_index_leb = 10,
    memory_addr_rel_sleb = 11,
    table_index_rel_sleb = 12,
    global_index_i32 = 13,
    memory_addr_leb64 = 14,
    memory_addr_sleb64 = 15,
    memory_addr_i64 = 16,
    memory_addr_rel_sleb64 = 17,
    table_index_sleb64 = 18,
    table_index_i64 = 19,
    table_number_leb = 20,
    memory_addr_tls_sleb = 21,
    function_offset_i64 = 22,
    memory_addr_locrel_i32 = 23,
    table_index_rel_sleb64 = 24,
    memory_addr_tls_sleb64 = 25,
    function_index_i32 = 26,

    pub fn hasAddend(t: RelocationType) bool {
        return switch (t) {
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
            => true,

            .function_index_leb,
            .function_index_i32,
            .table_index_sleb,
            .table_index_i32,
            .table_index_sleb64,
            .table_index_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            .type_index_leb,
            .global_index_leb,
            .global_index_i32,
            .tag_index_leb,
            .table_number_leb,
            => false,
        };
    }

    /// The number of bytes that applying the relocation overwrites.
    pub fn patchSize(t: RelocationType) u32 {
        return switch (t) {
            .table_index_i32,
            .memory_addr_i32,
            .function_offset_i32,
            .section_offset_i32,
            .global_index_i32,
            .memory_addr_locrel_i32,
            .function_index_i32,
            => 4,

            .function_index_leb,
            .table_index_sleb,
            .memory_addr_leb,
            .memory_addr_sleb,
            .type_index_leb,
            .global_index_leb,
            .tag_index_leb,
            .memory_addr_rel_sleb,
            .table_index_rel_sleb,
            .table_number_leb,
            .memory_addr_tls_sleb,
            => 5,

            .memory_addr_i64,
            .table_index_i64,
            .function_offset_i64,
            => 8,

            .memory_addr_leb64,
            .memory_addr_sleb64,
            .memory_addr_rel_sleb64,
            .table_index_sleb64,
            .table_index_rel_sleb64,
            .memory_addr_tls_sleb64,
            => 10,
        };
    }
};

pub const Symbol = struct {
    flags: Wasm.SymbolFlags,
    name: Wasm.OptionalString,
    pointee: Pointee,
    /// Whether the object calls the function, and does not only use its address.
    is_called: bool = false,

    /// https://github.com/WebAssembly/tool-conventions/blob/df8d737539eb8a8f446ba5eab9dc670c40dfb81e/Linking.md#symbol-table-subsection
    pub const Tag = enum(u8) {
        function,
        data,
        global,
        section,
        tag,
        table,
    };

    const Pointee = union(enum) {
        function: Wasm.ObjectFunctionIndex,
        function_import: ScratchSpace.FuncImportIndex,
        data: Wasm.ObjectData.Index,
        data_import: void,
        global: Wasm.ObjectGlobalIndex,
        global_import: ScratchSpace.GlobalImportIndex,
        tag: Wasm.ObjectTagIndex,
        tag_import: ScratchSpace.TagImportIndex,
        section: Wasm.ObjectSectionIndex,
        table: Wasm.ObjectTableIndex,
        table_import: ScratchSpace.TableImportIndex,
    };
};

/// Reads the entries of a `reloc.*` section without interpreting them. Debug information has many.
pub const RelocationIterator = struct {
    bytes: []const u8,
    remaining: u32,
    /// The size of the section that the relocations are for.
    section_len: u32,

    pub const Relocation = struct {
        type: RelocationType,
        offset: u32,
        /// Into the symbol table of the object, or into its types.
        index: u32,
        addend: i64,
    };

    pub fn next(it: *RelocationIterator) ReadError!?Relocation {
        if (it.remaining == 0) return null;
        it.remaining -= 1;
        if (it.bytes.len == 0) return error.MalformedObject;
        const tag = std.enums.fromInt(RelocationType, it.bytes[0]) orelse return error.MalformedObject;
        it.bytes = it.bytes[1..];
        const offset = try it.number(leb128.readU32Leb128);
        const index = try it.number(leb128.readU32Leb128);
        const addend = if (tag.hasAddend()) try it.number(leb128.readS64Leb128) else 0;
        if (offset > it.section_len or tag.patchSize() > it.section_len - offset) return error.MalformedObject;
        return .{ .type = tag, .offset = offset, .index = index, .addend = addend };
    }

    /// Faster than `readLeb`.
    fn number(
        it: *RelocationIterator,
        comptime read: anytype,
    ) ReadError!@FieldType(@typeInfo(@typeInfo(@TypeOf(read)).@"fn".return_type.?).error_union.payload, "value") {
        const result = read(it.bytes) catch return error.MalformedObject;
        it.bytes = it.bytes[result.bytes_read..];
        return result.value;
    }
};

/// What the symbol table of an object refers to, with indexes of the object. Kept for `resolve`.
pub const ScratchSpace = struct {
    func_types: std.ArrayList(Wasm.FunctionType.Index) = .empty,
    func_type_indexes: std.ArrayList(FuncTypeIndex) = .empty,
    func_imports: std.ArrayList(FunctionImport) = .empty,
    global_imports: std.ArrayList(GlobalImport) = .empty,
    tag_imports: std.ArrayList(TagImport) = .empty,
    table_imports: std.ArrayList(TableImport) = .empty,
    symbol_table: std.ArrayList(Symbol) = .empty,
    segment_info: std.ArrayList(SegmentInfo) = .empty,
    exports: std.ArrayList(Export) = .empty,
    /// Features that only newer compilers know.
    unknown_features: std.ArrayList(UnknownFeature) = .empty,

    pub const UnknownFeature = struct {
        prefix: Wasm.Feature.Prefix,
        name: Wasm.String,
    };

    const Export = struct {
        name: Wasm.String,
        pointee: Pointee,

        const Pointee = union(std.wasm.ExternalKind) {
            function: Wasm.ObjectFunctionIndex,
            table: Wasm.ObjectTableIndex,
            memory: Wasm.ObjectMemory.Index,
            global: Wasm.ObjectGlobalIndex,
            tag: Wasm.ObjectTagIndex,
        };
    };

    /// Index into `func_imports`.
    const FuncImportIndex = enum(u32) {
        _,

        fn ptr(index: FuncImportIndex, ss: *const ScratchSpace) *FunctionImport {
            return &ss.func_imports.items[@backingInt(index)];
        }
    };

    /// Index into `global_imports`.
    const GlobalImportIndex = enum(u32) {
        _,

        fn ptr(index: GlobalImportIndex, ss: *const ScratchSpace) *GlobalImport {
            return &ss.global_imports.items[@backingInt(index)];
        }
    };

    const TagImportIndex = enum(u32) {
        _,

        fn ptr(index: TagImportIndex, ss: *const ScratchSpace) *TagImport {
            return &ss.tag_imports.items[@backingInt(index)];
        }
    };

    /// Index into `table_imports`.
    const TableImportIndex = enum(u32) {
        _,

        fn ptr(index: TableImportIndex, ss: *const ScratchSpace) *TableImport {
            return &ss.table_imports.items[@backingInt(index)];
        }
    };

    /// Index into `func_types`.
    const FuncTypeIndex = enum(u32) {
        _,

        fn ptr(index: FuncTypeIndex, ss: *const ScratchSpace) *Wasm.FunctionType.Index {
            return &ss.func_types.items[@backingInt(index)];
        }
    };

    pub fn deinit(ss: *ScratchSpace, gpa: Allocator) void {
        ss.exports.deinit(gpa);
        ss.func_types.deinit(gpa);
        ss.func_type_indexes.deinit(gpa);
        ss.func_imports.deinit(gpa);
        ss.global_imports.deinit(gpa);
        ss.tag_imports.deinit(gpa);
        ss.table_imports.deinit(gpa);
        ss.symbol_table.deinit(gpa);
        ss.segment_info.deinit(gpa);
        ss.unknown_features.deinit(gpa);
        ss.* = undefined;
    }
};

/// The custom sections of the object keep pointing into `bytes`.
pub fn parse(
    wasm: *Wasm,
    bytes: []const u8,
    path: Path,
    archive_member_name: ?[]const u8,
    is_root: bool,
) anyerror!Object {
    var pos: usize = 0;

    if (bytes.len < std.wasm.magic.len + std.wasm.version.len or
        !std.mem.eql(u8, bytes[0..std.wasm.magic.len], &std.wasm.magic))
    {
        return error.BadObjectMagic;
    }
    pos += std.wasm.magic.len;

    const version = std.mem.readInt(u32, bytes[pos..][0..4], .little);
    pos += 4;

    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;

    const data_segment_start: u32 = @intCast(wasm.object_data_segments.items.len);
    const custom_segment_start: u32 = @intCast(wasm.object_custom_segments.entries.len);
    const functions_start: u32 = @intCast(wasm.object_functions.items.len);
    const tables_start: u32 = @intCast(wasm.object_tables.items.len);
    const memories_start: u32 = @intCast(wasm.object_memories.items.len);
    const relocations_start = wasm.object_relocations.len;
    const globals_start: u32 = @intCast(wasm.object_globals.items.len);
    const tags_start: u32 = @intCast(wasm.object_tags.items.len);
    const init_funcs_start: u32 = @intCast(wasm.object_init_funcs.items.len);
    const comdats_start: u32 = @intCast(wasm.object_comdats.items.len);
    const producers_start: u32 = @intCast(wasm.object_producers.items.len);
    const local_section_index_base = wasm.object_total_sections;
    const object_index: Wasm.ObjectIndex = @fromBackingInt(@intCast(wasm.objects.items.len));

    var linking: ScratchSpace = .{};
    errdefer linking.deinit(gpa);
    const ss = &linking;

    var start_function: Wasm.OptionalObjectFunctionIndex = .none;
    var opt_features: ?Wasm.Feature.Set = null;
    var is_from_own_backend = false;
    var saw_linking_section = false;
    var has_tls = false;
    var table_import_symbol_count: usize = 0;
    var code_section_index: ?Wasm.ObjectSectionIndex = null;
    var global_section_index: ?Wasm.ObjectSectionIndex = null;
    var data_section_index: ?Wasm.ObjectSectionIndex = null;
    while (pos < bytes.len) : (wasm.object_total_sections += 1) {
        const section_index: Wasm.ObjectSectionIndex = @fromBackingInt(@intCast(wasm.object_total_sections));

        const section_tag, pos = try readEnum(std.wasm.Section, bytes, pos);
        const len, pos = try readLeb(u32, bytes, pos);
        if (len > bytes.len - pos) return error.MalformedObject;
        const section_end = pos + len;
        switch (section_tag) {
            .custom => {
                const section_name, pos = try readName(bytes, pos);
                if (pos > section_end) return error.MalformedObject;
                if (std.mem.eql(u8, section_name, "linking")) {
                    saw_linking_section = true;
                    const section_version, pos = try readLeb(u32, bytes, pos);
                    log.debug("link meta data version: {d}", .{section_version});
                    if (section_version != 2) return error.UnsupportedVersion;
                    while (pos < section_end) {
                        const sub_type, pos = try readEnum(SubsectionType, bytes, pos);
                        log.debug("found subsection: {t}", .{sub_type});
                        const payload_len, pos = try readLeb(u32, bytes, pos);
                        if (payload_len == 0) break;

                        const count, pos = try readCount(bytes, pos, section_end);

                        switch (sub_type) {
                            .segment_info => {
                                for (try ss.segment_info.addManyAsSlice(gpa, count)) |*segment| {
                                    const name, pos = try readName(bytes, pos);
                                    const alignment, pos = try readLeb(u32, bytes, pos);
                                    if (alignment >= 32) return error.MalformedObject;
                                    const flags_u32, pos = try readLeb(u32, bytes, pos);
                                    const flags: SegmentInfo.Flags = @bitCast(flags_u32);
                                    const tls = flags.tls or
                                        // Supports legacy object files that specified
                                        // being TLS by the name instead of the TLS flag.
                                        std.mem.startsWith(u8, name, ".tdata") or
                                        std.mem.startsWith(u8, name, ".tbss");
                                    has_tls = has_tls or tls;
                                    segment.* = .{
                                        .name = try wasm.internString(name),
                                        .flags = .{
                                            .strings = flags.strings,
                                            .tls = tls,
                                            .alignment = @fromBackingInt(@intCast(alignment)),
                                            .retain = flags.retain,
                                        },
                                    };
                                }
                            },
                            .init_funcs => {
                                for (try wasm.object_init_funcs.addManyAsSlice(gpa, count)) |*func| {
                                    const priority, pos = try readLeb(u32, bytes, pos);
                                    const symbol_index, pos = try readLeb(u32, bytes, pos);
                                    if (symbol_index >= ss.symbol_table.items.len)
                                        return diags.failParse(path, "init_funcs before symbol table", .{});
                                    const sym = &ss.symbol_table.items[symbol_index];
                                    const function: Wasm.OptionalObjectFunctionIndex = switch (sym.pointee) {
                                        .function => |i| @fromBackingInt(@backingInt(i)),
                                        // Another object defines it.
                                        .function_import => .none,
                                        else => return diags.failParse(path, "init_func symbol '{s}' not a function", .{
                                            sym.name.slice(wasm) orelse "(unnamed)",
                                        }),
                                    };
                                    func.* = .{
                                        .priority = priority,
                                        .function_index = function,
                                        .symbol_name = if (sym.flags.binding == .local) .none else sym.name,
                                    };
                                    if (function == .none and func.symbol_name == .none) return error.MalformedObject;
                                }
                            },
                            .comdat_info => {
                                for (try wasm.object_comdats.addManyAsSlice(gpa, count)) |*comdat| {
                                    const name, pos = try readName(bytes, pos);
                                    const flags, pos = try readLeb(u32, bytes, pos);
                                    if (flags != 0) return error.UnexpectedComdatFlags;
                                    const symbol_count, pos = try readCount(bytes, pos, section_end);
                                    const start_off: u32 = @intCast(wasm.object_comdat_symbols.len);
                                    try wasm.object_comdat_symbols.ensureUnusedCapacity(gpa, symbol_count);
                                    for (0..symbol_count) |_| {
                                        const kind, pos = try readEnum(Wasm.Comdat.Symbol.Type, bytes, pos);
                                        const index, pos = try readLeb(u32, bytes, pos);
                                        wasm.object_comdat_symbols.appendAssumeCapacity(.{
                                            .kind = kind,
                                            .index = switch (kind) {
                                                .function => try definedIndex(index, ss.func_imports.items.len, functions_start, wasm.object_functions.items.len),
                                                .data => try definedIndex(index, 0, data_segment_start, wasm.object_data_segments.items.len),
                                                else => index,
                                            },
                                        });
                                    }
                                    comdat.* = .{
                                        .name = try wasm.internString(name),
                                        .flags = flags,
                                        .symbols = .{
                                            .off = start_off,
                                            .len = @intCast(wasm.object_comdat_symbols.len - start_off),
                                        },
                                    };
                                }
                            },
                            .symbol_table => {
                                for (try ss.symbol_table.addManyAsSlice(gpa, count)) |*symbol| {
                                    const tag, pos = try readEnum(Symbol.Tag, bytes, pos);
                                    const flags, pos = try readLeb(u32, bytes, pos);
                                    symbol.* = .{
                                        .flags = @bitCast(flags),
                                        .name = .none,
                                        .pointee = undefined,
                                    };
                                    symbol.flags.initZigSpecific(symbol.flags.no_strip);

                                    switch (tag) {
                                        .data => {
                                            const name, pos = try readName(bytes, pos);
                                            const interned_name = try wasm.internString(name);
                                            symbol.name = interned_name.toOptional();
                                            if (symbol.flags.undefined) {
                                                symbol.pointee = .data_import;
                                            } else {
                                                const segment_index, pos = try readLeb(u32, bytes, pos);
                                                const segment_offset, pos = try readLeb(u32, bytes, pos);
                                                const size, pos = try readLeb(u32, bytes, pos);
                                                const segments = wasm.object_data_segments.items[data_segment_start..];
                                                if (segment_index >= segments.len) return error.MalformedObject;
                                                if (!symbol.flags.absolute and segment_offset > segments[segment_index].payload.len)
                                                    return error.MalformedObject;
                                                try wasm.object_datas.append(gpa, .{
                                                    .segment = @fromBackingInt(@intCast(data_segment_start + segment_index)),
                                                    .offset = segment_offset,
                                                    .size = size,
                                                    .name = interned_name,
                                                    .flags = symbol.flags,
                                                });
                                                symbol.pointee = .{
                                                    .data = @fromBackingInt(@intCast(wasm.object_datas.items.len - 1)),
                                                };
                                            }
                                        },
                                        .section => {
                                            const local_section, pos = try readLeb(u32, bytes, pos);
                                            const section: Wasm.ObjectSectionIndex = @fromBackingInt(std.math.add(u32, local_section_index_base, local_section) catch
                                                return error.MalformedObject);
                                            symbol.pointee = .{ .section = section };
                                        },

                                        .function => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            if (symbol.flags.undefined) {
                                                if (local_index >= ss.func_imports.items.len) return error.MalformedObject;
                                                const function_import: ScratchSpace.FuncImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .function_import = function_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readName(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = function_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .function = @fromBackingInt(try definedIndex(local_index, ss.func_imports.items.len, functions_start, wasm.object_functions.items.len)) };
                                                const name, pos = try readName(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .global => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            if (symbol.flags.undefined) {
                                                if (local_index >= ss.global_imports.items.len) return error.MalformedObject;
                                                const global_import: ScratchSpace.GlobalImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .global_import = global_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readName(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = global_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .global = @fromBackingInt(try definedIndex(local_index, ss.global_imports.items.len, globals_start, wasm.object_globals.items.len)) };
                                                const name, pos = try readName(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .tag => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            if (symbol.flags.undefined) {
                                                if (local_index >= ss.tag_imports.items.len) return error.MalformedObject;
                                                const tag_import: ScratchSpace.TagImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .tag_import = tag_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readName(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = tag_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .tag = @fromBackingInt(try definedIndex(local_index, ss.tag_imports.items.len, tags_start, wasm.object_tags.items.len)) };
                                                const name, pos = try readName(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .table => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            if (symbol.flags.undefined) {
                                                table_import_symbol_count += 1;
                                                if (local_index >= ss.table_imports.items.len) return error.MalformedObject;
                                                const table_import: ScratchSpace.TableImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .table_import = table_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readName(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = table_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .table = @fromBackingInt(try definedIndex(local_index, ss.table_imports.items.len, tables_start, wasm.object_tables.items.len)) };
                                                const name, pos = try readName(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                    }
                                }
                            },
                        }
                    }
                } else if (std.mem.startsWith(u8, section_name, "reloc.")) {
                    // 'The "reloc." custom sections must come after the "linking" custom section'
                    if (!saw_linking_section) return error.RelocBeforeLinkingSection;

                    // "Relocation sections start with an identifier specifying
                    // which section they apply to, and must be sequenced in
                    // the module after that section."
                    // "Relocation sections can only target code, data and custom sections."
                    const local_section, pos = try readLeb(u32, bytes, pos);
                    const count, pos = try readCount(bytes, pos, section_end);
                    if (pos > section_end) return error.MalformedObject;
                    if (local_section >= wasm.object_total_sections - local_section_index_base) return error.MalformedObject;
                    const section: Wasm.ObjectSectionIndex = @fromBackingInt(@intCast(local_section_index_base + local_section));

                    log.debug("found {d} relocations for section={d}", .{ count, section });

                    if (section != code_section_index and section != global_section_index and section != data_section_index) {
                        // A custom section. The relocations are for `CustomSections`, if the output can have it.
                        if (wasm.object_custom_segments.getPtr(section)) |segment| {
                            if (segment.relocations_len != 0) return error.MalformedObject;
                            segment.relocation_bytes = bytes[pos..section_end];
                            segment.relocations_len = count;
                        }
                        pos = section_end;
                        continue;
                    }

                    var targets: RelocationTargets = if (section == code_section_index)
                        .{ .functions = wasm.object_functions.items[functions_start..] }
                    else if (section == global_section_index)
                        .{ .globals = wasm.object_globals.items[globals_start..] }
                    else
                        .{ .data_segments = wasm.object_data_segments.items[data_segment_start..] };

                    var prev_offset: u32 = 0;
                    try wasm.object_relocations.ensureUnusedCapacity(gpa, count);
                    for (0..count) |_| {
                        const tag, pos = try readEnum(RelocationType, bytes, pos);
                        const offset, pos = try readLeb(u32, bytes, pos);
                        const index, pos = try readLeb(u32, bytes, pos);
                        if (offset < prev_offset)
                            return diags.failParse(path, "relocation entries not sorted by offset", .{});
                        prev_offset = offset;

                        if (!targets.canPatch(offset, tag.patchSize())) return error.MalformedObject;

                        if (tag == .type_index_leb) {
                            if (index >= ss.func_types.items.len) return error.MalformedObject;
                            wasm.object_relocations.appendAssumeCapacity(.{
                                .tag = .type_index_leb,
                                .offset = offset,
                                .pointee = .{ .type_index = ss.func_types.items[index] },
                                .addend = undefined,
                            });
                            continue;
                        }

                        if (index >= ss.symbol_table.items.len) return error.MalformedObject;
                        const sym = &ss.symbol_table.items[index];

                        switch (tag) {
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
                                const addend, pos = try readAddend(tag, bytes, pos);
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .data => |data| if (sym.flags.binding == .local) .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .data = data },
                                        .addend = addend,
                                    } else .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = addend,
                                    },
                                    .data_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = addend,
                                    },
                                    else => return error.MalformedObject,
                                });
                            },
                            .function_offset_i32,
                            .function_offset_i64,
                            .section_offset_i32,
                            => return diags.failParse(path, "relocation {t} is only supported in custom sections", .{tag}),
                            .type_index_leb => unreachable, // handled above
                            .function_index_leb,
                            .function_index_i32,
                            .table_index_sleb,
                            .table_index_i32,
                            .table_index_sleb64,
                            .table_index_i64,
                            .table_index_rel_sleb,
                            .table_index_rel_sleb64,
                            => {
                                if (tag == .function_index_leb) sym.is_called = true;
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .function => if (sym.flags.binding == .local) .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .function = sym.pointee.function },
                                        .addend = undefined,
                                    } else .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    .function_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.MalformedObject,
                                });
                            },
                            .global_index_leb, .global_index_i32 => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .global => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .global = sym.pointee.global },
                                        .addend = undefined,
                                    },
                                    .global_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    .data => |data| if (sym.flags.binding == .local) .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_data_index_leb
                                        else
                                            .global_data_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .data = data },
                                        .addend = undefined,
                                    } else .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_data_import_index_leb
                                        else
                                            .global_data_import_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    .data_import => .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_data_import_index_leb
                                        else
                                            .global_data_import_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    .function => |function| if (sym.flags.binding == .local) .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_function_index_leb
                                        else
                                            .global_function_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .function = function },
                                        .addend = undefined,
                                    } else .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_function_import_index_leb
                                        else
                                            .global_function_import_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    .function_import => .{
                                        .tag = if (tag == .global_index_leb)
                                            .global_function_import_index_leb
                                        else
                                            .global_function_import_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.MalformedObject,
                                });
                            },

                            .table_number_leb => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .table => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .table = sym.pointee.table },
                                        .addend = undefined,
                                    },
                                    .table_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.MalformedObject,
                                });
                            },
                            .tag_index_leb => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .tag => .{
                                        .tag = .tag_index_leb,
                                        .offset = offset,
                                        .pointee = .{ .tag = sym.pointee.tag },
                                        .addend = undefined,
                                    },
                                    .tag_import => .{
                                        .tag = .tag_import_index_leb,
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.MalformedObject,
                                });
                            },
                        }
                    }

                    const gop = try wasm.object_relocations_table.getOrPut(gpa, section);
                    if (gop.found_existing) return error.MalformedObject;
                    gop.value_ptr.* = .{
                        .off = @intCast(wasm.object_relocations.len - count),
                        .len = count,
                    };
                } else if (std.mem.eql(u8, section_name, "target_features")) {
                    opt_features, pos = try parseFeatures(wasm, ss, bytes, pos, path);
                } else if (std.mem.eql(u8, section_name, "producers")) {
                    is_from_own_backend = try namesOwnBackend(bytes[pos..section_end]);
                    if (comp.config.debug_format != .strip) try parseProducers(wasm, bytes[pos..section_end]);
                    pos = section_end;
                } else {
                    if (CustomSections.isCopied(wasm, section_name)) {
                        try wasm.object_custom_segments.put(gpa, section_index, .{
                            .name = try wasm.internString(section_name),
                            .object_index = object_index,
                            .payload = bytes[pos..section_end],
                        });
                    }
                    pos = section_end;
                }
            },
            .type => {
                const func_types_len, pos = try readCount(bytes, pos, section_end);
                for (try ss.func_types.addManyAsSlice(gpa, func_types_len)) |*func_type| {
                    const form, pos = try readByte(bytes, pos);
                    if (form != std.wasm.function_type) return error.ExpectedFuncType;

                    // These may contain types that `std.wasm.Valtype` lacks, such as `externref`.
                    const params, pos = try readName(bytes, pos);
                    const returns, pos = try readName(bytes, pos);
                    func_type.* = try wasm.addFuncType(.{
                        .params = .fromString(try wasm.internString(params)),
                        .returns = .fromString(try wasm.internString(returns)),
                    });
                }
            },
            .import => {
                const imports_len, pos = try readLeb(u32, bytes, pos);
                for (0..imports_len) |_| {
                    const module_name, pos = try readName(bytes, pos);
                    const name, pos = try readName(bytes, pos);
                    const kind, pos = try readEnum(std.wasm.ExternalKind, bytes, pos);
                    const interned_module_name = try wasm.internString(module_name);
                    const interned_name = try wasm.internString(name);
                    switch (kind) {
                        .function => {
                            const function, pos = try readLeb(u32, bytes, pos);
                            if (function >= ss.func_types.items.len) return error.MalformedObject;
                            try ss.func_imports.append(gpa, .{
                                .module_name = interned_module_name,
                                .name = interned_name,
                                .function_index = @fromBackingInt(@intCast(function)),
                            });
                        },
                        .memory => {
                            // Like in `wasm-ld`, only the options decide the limits of the output.
                            const limits, pos = try readLimits(bytes, pos);
                            try checkAddressSize(wasm, path, limits.flags);
                        },
                        .global => {
                            const valtype, pos = try readEnum(Wasm.GlobalValtype, bytes, pos);
                            const mutability, pos = try readByte(bytes, pos);
                            try ss.global_imports.append(gpa, .{
                                .name = interned_name,
                                .valtype = valtype,
                                .mutable = mutability == 0x01,
                                .module_name = interned_module_name,
                            });
                        },
                        .tag => {
                            const attribute, pos = try readByte(bytes, pos);
                            if (attribute != 0) return error.MalformedObject;
                            const type_index, pos = try readLeb(u32, bytes, pos);
                            if (type_index >= ss.func_types.items.len) return error.MalformedObject;
                            if (ss.func_types.items[type_index].ptr(wasm).returns.slice(wasm).len != 0)
                                return error.MalformedObject;
                            try ss.tag_imports.append(gpa, .{
                                .module_name = interned_module_name,
                                .name = interned_name,
                                .type_index = @fromBackingInt(@intCast(type_index)),
                            });
                        },
                        .table => {
                            const ref_type, pos = try readEnum(std.wasm.RefType, bytes, pos);
                            const limits, pos = try readLimits(bytes, pos);
                            try ss.table_imports.append(gpa, .{
                                .name = interned_name,
                                .module_name = interned_module_name,
                                .limits_min = limits.min,
                                .limits_max = limits.max,
                                .limits_has_max = limits.flags.has_max,
                                .limits_is_shared = limits.flags.is_shared,
                                .ref_type = ref_type,
                            });
                        },
                    }
                }
            },
            .function => {
                const functions_len, pos = try readCount(bytes, pos, section_end);
                for (try ss.func_type_indexes.addManyAsSlice(gpa, functions_len)) |*func_type_index| {
                    const i, pos = try readLeb(u32, bytes, pos);
                    if (i >= ss.func_types.items.len) return error.MalformedObject;
                    func_type_index.* = @fromBackingInt(@intCast(i));
                }
            },
            .table => {
                const tables_len, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_tables.addManyAsSlice(gpa, tables_len)) |*table| {
                    const ref_type, pos = try readEnum(std.wasm.RefType, bytes, pos);
                    const limits, pos = try readLimits(bytes, pos);
                    table.* = .{
                        .name = .none,
                        .module_name = .none,
                        .flags = .{
                            .ref_type = .from(ref_type),
                            .limits_has_max = limits.flags.has_max,
                            .limits_is_shared = limits.flags.is_shared,
                        },
                        .limits_min = limits.min,
                        .limits_max = limits.max,
                    };
                }
            },
            .memory => {
                const memories_len, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_memories.addManyAsSlice(gpa, memories_len)) |*memory| {
                    const limits, pos = try readLimits(bytes, pos);
                    try checkAddressSize(wasm, path, limits.flags);
                    memory.* = .{
                        .name = .none,
                        .flags = .{
                            .limits_has_max = limits.flags.has_max,
                            .limits_is_shared = limits.flags.is_shared,
                        },
                        .limits_min = limits.min,
                        .limits_max = limits.max,
                    };
                }
            },
            .global => {
                if (global_section_index != null)
                    return diags.failParse(path, "object has more than one global section", .{});
                global_section_index = section_index;

                const section_start = pos;
                const globals_len, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_globals.addManyAsSlice(gpa, globals_len)) |*global| {
                    const valtype, pos = try readEnum(Wasm.GlobalValtype, bytes, pos);
                    const mutability, pos = try readByte(bytes, pos);
                    const init_start = pos;
                    const expr, pos = try readInit(wasm, bytes, pos);
                    global.* = .{
                        .name = .none,
                        .flags = .{
                            .global_type = .{
                                .valtype = .from(valtype),
                                .mutable = mutability == 0x01,
                            },
                        },
                        .expr = expr,
                        .object_index = object_index,
                        .offset = @intCast(init_start - section_start),
                        .size = @intCast(pos - init_start),
                    };
                }
            },
            .tag => {
                const tags_len, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_tags.addManyAsSlice(gpa, tags_len)) |*tag| {
                    const attribute, pos = try readByte(bytes, pos);
                    if (attribute != 0) return error.MalformedObject;
                    const type_index, pos = try readLeb(u32, bytes, pos);
                    if (type_index >= ss.func_types.items.len) return error.MalformedObject;
                    if (ss.func_types.items[type_index].ptr(wasm).returns.slice(wasm).len != 0)
                        return error.MalformedObject;
                    tag.* = .{
                        .name = .none,
                        .flags = .{},
                        .type_index = ss.func_types.items[type_index],
                        .object_index = object_index,
                    };
                }
            },
            .@"export" => {
                const exports_len, pos = try readCount(bytes, pos, section_end);
                // Read into scratch space, and then later add this data as if
                // it were extra symbol table entries, but allow merging with
                // existing symbol table data if the name matches.
                for (try ss.exports.addManyAsSlice(gpa, exports_len)) |*exp| {
                    const name, pos = try readName(bytes, pos);
                    const kind, pos = try readEnum(std.wasm.ExternalKind, bytes, pos);
                    const index, pos = try readLeb(u32, bytes, pos);
                    exp.* = .{
                        .name = try wasm.internString(name),
                        .pointee = switch (kind) {
                            .function => .{ .function = @fromBackingInt(try definedIndex(index, ss.func_imports.items.len, functions_start, functions_start + ss.func_type_indexes.items.len)) },
                            .table => .{ .table = @fromBackingInt(try definedIndex(index, ss.table_imports.items.len, tables_start, wasm.object_tables.items.len)) },
                            .memory => .{ .memory = @fromBackingInt(try definedIndex(index, 0, memories_start, wasm.object_memories.items.len)) },
                            .global => .{ .global = @fromBackingInt(try definedIndex(index, ss.global_imports.items.len, globals_start, wasm.object_globals.items.len)) },
                            .tag => .{ .tag = @fromBackingInt(try definedIndex(index, ss.tag_imports.items.len, tags_start, wasm.object_tags.items.len)) },
                        },
                    };
                }
            },
            .start => {
                const index, pos = try readLeb(u32, bytes, pos);
                start_function = @fromBackingInt(try definedIndex(index, 0, functions_start, functions_start + ss.func_type_indexes.items.len));
            },
            .element => {
                // element section is not needed for linking, validating it serves no purpose
                pos = section_end;
            },
            .code => {
                if (code_section_index != null)
                    return diags.failParse(path, "object has more than one code section", .{});
                code_section_index = section_index;

                const start = pos;
                const count, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_functions.addManyAsSlice(gpa, count)) |*elem| {
                    const code_len, pos = try readLeb(u32, bytes, pos);
                    const offset: u32 = @intCast(pos - start);
                    if (code_len > section_end -| pos) return error.MalformedObject;
                    const payload = try wasm.addObjectPayload(bytes[pos..][0..code_len]);
                    pos += code_len;
                    elem.* = .{
                        .flags = .{}, // populated from symbol table
                        .name = .none, // populated from symbol table
                        .type_index = undefined, // populated from func_types
                        .code = payload,
                        .offset = offset,
                        .object_index = object_index,
                    };
                }
            },
            .data => {
                if (data_section_index != null)
                    return diags.failParse(path, "object has more than one data section", .{});
                data_section_index = section_index;

                const section_start = pos;
                const count, pos = try readCount(bytes, pos, section_end);
                for (try wasm.object_data_segments.addManyAsSlice(gpa, count)) |*elem| {
                    const flags, pos = try readEnum(DataSegmentFlags, bytes, pos);
                    if (flags == .active_memidx) {
                        const memidx, pos = try readLeb(u32, bytes, pos);
                        if (memidx != 0) return diags.failParse(path, "data section uses mem index {d}", .{memidx});
                    }
                    //const expr, pos = if (flags != .passive) try readInit(wasm, bytes, pos) else .{ .none, pos };
                    if (flags != .passive) pos = try skipInit(bytes, pos);
                    const data_len, pos = try readLeb(u32, bytes, pos);
                    const segment_start = pos;
                    if (data_len > section_end -| pos) return error.MalformedObject;
                    const payload = try wasm.addObjectPayload(bytes[pos..][0..data_len]);
                    pos += data_len;
                    elem.* = .{
                        .payload = payload,
                        .name = .none, // Populated from segment_info
                        .flags = .{
                            .is_passive = flags == .passive,
                        }, // Remainder populated from segment_info
                        .offset = @intCast(segment_start - section_start),
                        .object_index = object_index,
                    };
                }
            },
            else => pos = section_end,
        }
        if (pos != section_end) return error.MalformedSection;
    }
    if (!saw_linking_section) return error.MissingLinkingSection;

    const features: Wasm.Feature.Set = opt_features orelse .fromString(try wasm.internString(""));
    // Apply function type information.
    if (ss.func_type_indexes.items.len != wasm.object_functions.items.len - functions_start)
        return error.MalformedObject;
    for (ss.func_type_indexes.items, wasm.object_functions.items[functions_start..]) |func_type, *func| {
        func.type_index = func_type.ptr(ss).*;
    }

    // Check for indirect function table in case of an MVP object file.
    const has_table_numbers = for (features.slice(wasm)) |feature| switch (feature.tag) {
        .@"reference-types", .@"call-indirect-overlong" => if (feature.prefix != .@"-") break true,
        else => {},
    } else for (
        // Assembly code does not have to list its features.
        wasm.object_relocations.items(.tag)[relocations_start..],
        wasm.object_relocations.items(.pointee)[relocations_start..],
    ) |tag, pointee| {
        if (tag == .table_import_number_leb and
            pointee.symbol_name == wasm.preloaded_strings.__indirect_function_table) break true;
    } else false;
    const uses_first_table = !has_table_numbers and for (ss.table_imports.items) |table_import| {
        if (table_import.name == wasm.preloaded_strings.__indirect_function_table) break true;
    } else false;
    legacy_indirect_function_table: {
        // If there is a symbol for each import table, this is not a legacy object file.
        if (ss.table_imports.items.len == table_import_symbol_count) break :legacy_indirect_function_table;
        if (table_import_symbol_count != 0) {
            return diags.failParse(path, "expected a table entry symbol for each of the {d} table(s), but instead got {d} symbols.", .{
                ss.table_imports.items.len, table_import_symbol_count,
            });
        }
        // MVP object files cannot have any table definitions, only imports
        // (for the indirect function table).
        const tables = wasm.object_tables.items[tables_start..];
        if (tables.len > 0) {
            return diags.failParse(path, "table definition without representing table symbols", .{});
        }
        if (ss.table_imports.items.len != 1) {
            return diags.failParse(path, "found more than one table import, but no representing table symbols", .{});
        }
        const table_import_name = ss.table_imports.items[0].name;
        if (table_import_name != wasm.preloaded_strings.__indirect_function_table) {
            return diags.failParse(path, "non-indirect function table import '{s}' is missing a corresponding symbol", .{
                table_import_name.slice(wasm),
            });
        }

        try ss.symbol_table.append(gpa, .{
            .flags = .{
                .undefined = true,
                .no_strip = true,
            },
            .name = table_import_name.toOptional(),
            .pointee = .{ .table_import = @fromBackingInt(@intCast(0)) },
        });
    }

    // Apply segment_info.
    const data_segments = wasm.object_data_segments.items[data_segment_start..];
    if (data_segments.len != ss.segment_info.items.len) {
        return diags.failParse(path, "expected {d} segment_info entries; found {d}", .{
            data_segments.len, ss.segment_info.items.len,
        });
    }
    for (data_segments, ss.segment_info.items) |*data, info| {
        data.name = info.name.toOptional();
        data.flags = .{
            .is_passive = data.flags.is_passive,
            .strings = info.flags.strings,
            .tls = info.flags.tls,
            .retain = info.flags.retain,
            .alignment = info.flags.alignment,
        };
    }

    for (wasm.object_init_funcs.items[init_funcs_start..]) |init_func| {
        const function_index = init_func.function_index.unwrap() orelse continue; // `Flush` checks the others.
        const params = function_index.ptr(wasm).type_index.ptr(wasm).params.slice(wasm);
        if (params.len == 0) continue;
        const name: Wasm.OptionalString = for (ss.symbol_table.items) |symbol| {
            if (symbol.pointee == .function and symbol.pointee.function == function_index) break symbol.name;
        } else .none;
        diags.addError("constructor function '{s}' has non-empty parameter list", .{
            name.slice(wasm) orelse "(unnamed)",
        });
    }

    const functions_len: u32 = @intCast(wasm.object_functions.items.len - functions_start);
    if (functions_len > 0 and code_section_index == null)
        return diags.failParse(path, "code section missing ({d} functions)", .{functions_len});

    // `resolve` does not need these.
    ss.func_type_indexes.clearAndFree(gpa);
    ss.segment_info.clearAndFree(gpa);

    return .{
        .version = version,
        .path = path,
        .archive_member_name = try wasm.internOptionalString(archive_member_name),
        .start_function = start_function,
        .features = features,
        .functions = .{
            .off = functions_start,
            .len = functions_len,
        },
        .data_segments = .{
            .off = data_segment_start,
            .len = @intCast(data_segments.len),
        },
        .init_funcs = .{
            .off = init_funcs_start,
            .len = @intCast(wasm.object_init_funcs.items.len - init_funcs_start),
        },
        .comdats = .{
            .off = comdats_start,
            .len = @intCast(wasm.object_comdats.items.len - comdats_start),
        },
        .custom_segments = .{
            .off = custom_segment_start,
            .len = @intCast(wasm.object_custom_segments.entries.len - custom_segment_start),
        },
        .first_section = local_section_index_base,
        .producers = .{
            .off = producers_start,
            .len = @intCast(wasm.object_producers.items.len - producers_start),
        },
        .code_section_index = code_section_index,
        .global_section_index = global_section_index,
        .data_section_index = data_section_index,
        .is_included = false,
        .is_root = is_root,
        .has_tls = has_tls,
        .uses_first_table = uses_first_table,
        .is_from_own_backend = is_from_own_backend,
        .linking = linking,
    };
}

/// `cpu_features` and `other_features` are those of the target and of all objects in the output.
pub fn checkFeatures(
    object: *const Object,
    wasm: *const Wasm,
    cpu_features: std.Target.Cpu.Feature.Set,
    other_features: []const Wasm.String,
) void {
    const diags = &wasm.base.comp.link_diags;
    if (!wasm.options.check_features) return;
    if (object.has_tls and !wasm.hasCooperativeTls()) {
        for ([_]std.Target.wasm.Feature{ .atomics, .bulk_memory }) |feature| {
            if (cpu_features.isEnabled(@backingInt(feature))) continue;
            diags.addParseError(object.path, "object has TLS segment but target CPU feature {t} is disabled", .{feature});
            break;
        }
    }
    for (object.features.slice(wasm)) |feature| {
        const is_enabled, const is_option = switch (feature.tag) {
            .@"shared-mem" => .{ wasm.base.comp.config.shared_memory, true },
            .memory64 => .{ wasm.pointerSize() == 8, true },
            else => .{ cpu_features.isEnabled(@backingInt(feature.tag.toCpuFeature().?)), false },
        };
        switch (feature.prefix) {
            .invalid => unreachable,
            .@"-" => if (is_enabled) {
                const user = if (is_option) "the output" else "the target or another object";
                diags.addParseError(object.path, "object forbids {t}, but {s} uses it", .{ feature.tag, user });
            },
            .@"+", .@"=" => if (!is_enabled) {
                diags.addParseError(object.path, "object requires {t}, but the output does not use it", .{feature.tag});
            },
        }
    }
    for (object.linking.unknown_features.items) |feature| {
        if (feature.prefix != .@"-" or std.mem.findScalar(Wasm.String, other_features, feature.name) == null) continue;
        diags.addParseError(object.path, "object forbids {s}, but another object uses it", .{feature.name.slice(wasm)});
    }
}

/// The type of the calls of the symbol, or null if the object has no calls that use its name.
pub fn callType(object: *const Object, wasm: *const Wasm, symbol: Symbol) ?Wasm.FunctionType.Index {
    if (!symbol.is_called or symbol.flags.binding == .local) return null;
    return switch (symbol.pointee) {
        .function => |index| index.ptr(wasm).type_index,
        .function_import => |index| index.ptr(&object.linking).function_index.ptr(&object.linking).*,
        else => unreachable,
    };
}

/// Adds the symbols of the object to the symbol table of the linker, and links the members of
/// static libraries that define symbols that the object needs.
pub fn resolve(object_index: Wasm.ObjectIndex, wasm: *Wasm) link.Error!void {
    const gpa = wasm.base.comp.gpa;
    // A copy, because `wasm.objects` can grow.
    const object = object_index.ptr(wasm).*;
    const ss = &object.linking;

    // A function can have more than one symbol, so forget what the previous update chose.
    for (wasm.object_functions.items[object.functions.off..][0..object.functions.len]) |*function| {
        function.name = .none;
        function.flags = .{};
    }
    const comdat_symbols = wasm.object_comdat_symbols.slice();
    for (wasm.object_comdats.items[object.comdats.off..][0..object.comdats.len]) |comdat| {
        const is_discarded = !wasm.ownsComdat(object_index, comdat.name);
        const symbols = comdat_symbols.subslice(comdat.symbols.off, comdat.symbols.len);
        for (symbols.items(.kind), symbols.items(.index)) |kind, index| switch (kind) {
            .function => wasm.object_functions.items[index].flags.discarded = is_discarded,
            .data => wasm.object_data_segments.items[index].flags.discarded = is_discarded,
            else => {},
        };
    }
    for (ss.symbol_table.items) |symbol| {
        try resolveSymbol(wasm, ss, symbol, object.path, .fromObject(object_index, wasm));
        if (symbol.flags.undefined) if (symbol.name.unwrap()) |name| try wasm.linkMemberIfNeeded(name);
    }

    // Export names are separate from linker symbol names. This maps exported functions to
    // the global symbol that marks them, if there is one.
    var exported_functions: std.AutoHashMapUnmanaged(Wasm.ObjectFunctionIndex, Wasm.OptionalString) = .empty;
    defer exported_functions.deinit(gpa);
    for (ss.exports.items) |exp| switch (exp.pointee) {
        .function => |index| if (!index.ptr(wasm).flags.discarded) try exported_functions.put(gpa, index, .none),
        else => {},
    };
    if (exported_functions.count() != 0) {
        for (ss.symbol_table.items) |symbol| switch (symbol.pointee) {
            .function => |index| if (symbol.flags.exported and symbol.flags.binding != .local) {
                if (exported_functions.getPtr(index)) |name| name.* = symbol.name;
            },
            else => {},
        };
        for (wasm.object_function_imports.values()) |*import| {
            if (import.resolution == .unresolved) continue;
            switch (import.resolution.unpack(wasm)) {
                .object_function => |index| if (exported_functions.contains(index)) {
                    import.flags.exported = false;
                },
                else => {},
            }
        }
    }
    for (ss.exports.items) |*exp| {
        switch (exp.pointee) {
            .function => |index| {
                const ptr = index.ptr(wasm);
                if (ptr.flags.discarded) continue;
                ptr.flags.exported = false;
                try wasm.object_function_exports.append(gpa, .{
                    .name = exp.name,
                    .function_index = index,
                    .symbol_name = exported_functions.get(index).?,
                });
            },
            inline .table, .memory, .global, .tag => |index| {
                const ptr = index.ptr(wasm);
                ptr.name = exp.name.toOptional();
                ptr.flags.exported = true;
            },
        }
    }
}

/// Whether another definition takes the place of a definition.
fn isReplaced(
    wasm: *const Wasm,
    binding: Wasm.SymbolFlags.Binding,
    source_location: Wasm.SourceLocation,
    name: Wasm.String,
    new_binding: Wasm.SymbolFlags.Binding,
) bool {
    if (binding != .weak) return false;
    if (new_binding != .weak) return true;
    // The new object is one that LLVM wrote. Its bitcode was maybe the first with a weak definition.
    if (wasm.lto.stage != .replacing or !wasm.lto.prevails(name)) return false;
    return switch (source_location.unpack(wasm)) {
        .object_index => |object| !wasm.lto.isOutput(object),
        else => true,
    };
}

/// With `--allow-multiple-definition`, the first strong definition of a symbol wins, and the others
/// become weak, so that references in their objects also use the first one.
fn weakenDuplicate(wasm: *Wasm, symbol: *Symbol) void {
    if (symbol.flags.binding != .strong) return;
    const name = symbol.name.unwrap() orelse return;
    const first = switch (symbol.pointee) {
        inline .function, .global, .tag, .data => |_, kind| first: {
            const table = switch (kind) {
                .function => &wasm.object_function_imports,
                .global => &wasm.object_global_imports,
                .tag => &wasm.object_tag_imports,
                .data => &wasm.object_data_imports,
                else => comptime unreachable,
            };
            const import = table.getPtr(name) orelse return;
            if (import.resolution == .unresolved) return;
            break :first &import.flags.binding;
        },
        else => return,
    };
    if (first.* != .strong) return;
    // An object that LLVM wrote comes later than all others, but maybe its bitcode came first.
    if (wasm.lto.stage == .replacing and wasm.lto.prevails(name)) {
        switch (symbol.pointee) {
            .function => wasm.object_function_imports.get(name).?.resolution.unpack(wasm).object_function.ptr(wasm).flags.binding = .weak,
            .data => wasm.object_data_imports.get(name).?.resolution.unpack(wasm).object.ptr(wasm).flags.binding = .weak,
            else => return,
        }
        first.* = .weak;
    } else {
        symbol.flags.binding = .weak;
    }
}

fn resolveSymbol(
    wasm: *Wasm,
    ss: *const ScratchSpace,
    symbol_in_object: Symbol,
    path: Path,
    source_location: Wasm.SourceLocation,
) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const diags = &wasm.base.comp.link_diags;
    const host_name = wasm.object_host_name;
    var symbol = symbol_in_object;
    if (wasm.options.allow_multiple_definition) weakenDuplicate(wasm, &symbol);
    switch (symbol.pointee) {
        .function_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                return;
            }
            const gop = try wasm.object_function_imports.getOrPut(gpa, name);
            const fn_ty_index = ptr.function_index.ptr(ss).*;
            if (gop.found_existing) {
                const has_other_type = gop.value_ptr.type != fn_ty_index;
                if (has_other_type) wasm.any_function_type_mismatch = true;
                if (gop.value_ptr.resolution == .unresolved) {
                    if (gop.value_ptr.module_name != ptr.module_name.toOptional()) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching module names", .{name.fmtSymbol(wasm)});
                        if (gop.value_ptr.module_name.slice(wasm)) |module_name| {
                            gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{module_name});
                        } else {
                            gop.value_ptr.source_location.addNote(&err, "no module here", .{});
                        }
                        source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                        return;
                    }
                    if (gop.value_ptr.name != ptr.name) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching import names", .{name.fmtSymbol(wasm)});
                        gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                        source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                        return;
                    }
                    mergeUndefinedSymbolFlags(&gop.value_ptr.flags, symbol.flags, source_location, &gop.value_ptr.source_location);
                    // LLVM uses `() -> void` if it does not know the type.
                    if (has_other_type and gop.value_ptr.type.ptr(wasm).isEmpty(wasm)) gop.value_ptr.type = fn_ty_index;
                }
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .type = fn_ty_index,
                };
            }
        },
        .global_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                return;
            }
            const gop = try wasm.object_global_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_ty = gop.value_ptr.type();
                if (ptr.valtype != existing_ty.valtype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching global types", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "type {s} here", .{@tagName(existing_ty.valtype)});
                    source_location.addNote(&err, "type {s} here", .{@tagName(ptr.valtype)});
                    return;
                }
                if (ptr.mutable != existing_ty.mutable and !linkerDefinesGlobalMutability(wasm, name)) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching global mutability", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{
                        if (existing_ty.mutable) "mutable" else "not mutable",
                    });
                    source_location.addNote(&err, "{s} here", .{
                        if (ptr.mutable) "mutable" else "not mutable",
                    });
                    return;
                }
                if (gop.value_ptr.resolution == .unresolved) {
                    if (gop.value_ptr.module_name != ptr.module_name.toOptional()) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching module names", .{name.fmtSymbol(wasm)});
                        if (gop.value_ptr.module_name.slice(wasm)) |module_name| {
                            gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{module_name});
                        } else {
                            gop.value_ptr.source_location.addNote(&err, "no module here", .{});
                        }
                        source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                        return;
                    }
                    if (gop.value_ptr.name != ptr.name) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching import names", .{name.fmtSymbol(wasm)});
                        gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                        source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                        return;
                    }
                    if (symbol.flags.explicit_name) gop.value_ptr.flags.explicit_name = true;
                }
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                };
                gop.value_ptr.flags.global_type = .{
                    .valtype = .from(ptr.valtype),
                    .mutable = ptr.mutable,
                };
            }
        },
        .tag_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                return;
            }
            const type_index = ptr.type_index.ptr(ss).*;
            const gop = try wasm.object_tag_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.type != type_index) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching tag signatures", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "tag has type {f} here", .{
                        gop.value_ptr.type.fmt(wasm),
                    });
                    source_location.addNote(&err, "tag has type {f} here", .{type_index.fmt(wasm)});
                    return;
                }
                if (gop.value_ptr.resolution == .unresolved) {
                    if (gop.value_ptr.module_name != ptr.module_name.toOptional()) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching module names", .{name.fmtSymbol(wasm)});
                        if (gop.value_ptr.module_name.slice(wasm)) |module_name| {
                            gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{module_name});
                        } else {
                            gop.value_ptr.source_location.addNote(&err, "no module here", .{});
                        }
                        source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                        return;
                    }
                    if (gop.value_ptr.name != ptr.name) {
                        var err = try diags.addErrorWithNotes(2);
                        try err.addMsg("symbol '{f}' mismatching import names", .{name.fmtSymbol(wasm)});
                        gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                        source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                        return;
                    }
                    if (symbol.flags.explicit_name) gop.value_ptr.flags.explicit_name = true;
                }
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .type = type_index,
                };
            }
        },
        .table_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                return;
            }
            const gop = try wasm.object_table_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_reftype = gop.value_ptr.flags.ref_type.to();
                if (ptr.ref_type != existing_reftype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching table reftypes", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{@tagName(existing_reftype)});
                    source_location.addNote(&err, "{s} here", .{@tagName(ptr.ref_type)});
                    return;
                }
                if (gop.value_ptr.module_name != ptr.module_name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching module names", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{
                        gop.value_ptr.module_name.slice(wasm),
                    });
                    source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                    return;
                }
                if (gop.value_ptr.name != ptr.name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching import names", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                    source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                    return;
                }
                if (symbol.flags.binding == .strong) gop.value_ptr.flags.binding = .strong;
                if (!symbol.flags.visibility_hidden) gop.value_ptr.flags.visibility_hidden = false;
                if (symbol.flags.no_strip) gop.value_ptr.flags.no_strip = true;
                if (symbol.flags.explicit_name) gop.value_ptr.flags.explicit_name = true;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name,
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .limits_min = ptr.limits_min,
                    .limits_max = ptr.limits_max,
                };
                gop.value_ptr.flags.limits_has_max = ptr.limits_has_max;
                gop.value_ptr.flags.limits_is_shared = ptr.limits_is_shared;
                gop.value_ptr.flags.ref_type = .from(ptr.ref_type);
            }
        },
        .data_import => {
            const name = symbol.name.unwrap().?;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                return;
            }
            const gop = try wasm.object_data_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.resolution == .unresolved) {
                    mergeUndefinedSymbolFlags(&gop.value_ptr.flags, symbol.flags, source_location, &gop.value_ptr.source_location);
                }
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .source_location = source_location,
                    .resolution = .unresolved,
                };
            }
        },
        .function => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            const is_discarded = ptr.flags.discarded;
            if (ptr.name == .none or
                (ptr.flags.binding == .weak and symbol.flags.binding != .weak))
            {
                ptr.name = symbol.name;
                ptr.flags = symbol.flags;
                ptr.flags.discarded = is_discarded;
            }
            if (symbol.flags.binding == .local) return; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const gop = try wasm.object_function_imports.getOrPut(gpa, name);
            if (is_discarded) {
                const flags = discardedSymbolFlags(symbol.flags);
                if (!gop.found_existing or gop.value_ptr.resolution == .unresolved)
                    try wasm.discarded_symbols.append(gpa, name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .flags = flags,
                        .module_name = wasm.preloaded_strings.env.toOptional(),
                        .name = name,
                        .source_location = source_location,
                        .resolution = .unresolved,
                        .type = ptr.type_index,
                    };
                    return;
                }
                if (gop.value_ptr.type != ptr.type_index) wasm.any_function_type_mismatch = true;
                if (gop.value_ptr.resolution == .unresolved)
                    mergeUndefinedSymbolFlags(&gop.value_ptr.flags, flags, source_location, &gop.value_ptr.source_location);
                return;
            }
            if (gop.found_existing) {
                if (gop.value_ptr.type != ptr.type_index) wasm.any_function_type_mismatch = true;
                const new_resolution: Wasm.FunctionImport.Resolution = .fromObjectFunction(wasm, index);
                if (gop.value_ptr.resolution == new_resolution) {
                    if (symbol.flags.binding == .strong) gop.value_ptr.flags.binding = .strong;
                    if (!symbol.flags.visibility_hidden) gop.value_ptr.flags.visibility_hidden = false;
                    if (symbol.flags.exported) gop.value_ptr.flags.exported = true;
                    if (symbol.flags.no_strip) gop.value_ptr.flags.no_strip = true;
                    return;
                }
                if (gop.value_ptr.resolution == .unresolved or
                    isReplaced(wasm, gop.value_ptr.flags.binding, gop.value_ptr.source_location, name, symbol.flags.binding))
                {
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.module_name = host_name;
                    gop.value_ptr.resolution = .fromObjectFunction(wasm, index);
                    gop.value_ptr.type = ptr.type_index;
                    gop.value_ptr.flags = symbol.flags;
                    return;
                }
                if (symbol.flags.binding == .weak) {
                    // Keep the existing one.
                    return;
                }
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {f}", .{name.fmtSymbol(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported as {f} here", .{gop.value_ptr.type.fmt(wasm)});
                source_location.addNote(&err, "exported as {f} here", .{ptr.type_index.fmt(wasm)});
                return;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = host_name,
                    .name = name,
                    .source_location = source_location,
                    .resolution = .fromObjectFunction(wasm, index),
                    .type = ptr.type_index,
                };
            }
        },
        .global => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            ptr.name = symbol.name;
            ptr.flags = symbol.flags.withTypeOf(ptr.flags);
            if (symbol.flags.binding == .local) return; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const new_ty = ptr.type();
            const gop = try wasm.object_global_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_ty = gop.value_ptr.type();
                if (new_ty.valtype != existing_ty.valtype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching global types", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "type {s} here", .{@tagName(existing_ty.valtype)});
                    source_location.addNote(&err, "type {s} here", .{@tagName(new_ty.valtype)});
                    return;
                }
                if (new_ty.mutable != existing_ty.mutable) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching global mutability", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{
                        if (existing_ty.mutable) "mutable" else "not mutable",
                    });
                    source_location.addNote(&err, "{s} here", .{
                        if (new_ty.mutable) "mutable" else "not mutable",
                    });
                    return;
                }
                if (gop.value_ptr.resolution == .unresolved or
                    isReplaced(wasm, gop.value_ptr.flags.binding, gop.value_ptr.source_location, name, symbol.flags.binding))
                {
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.module_name = host_name;
                    gop.value_ptr.resolution = .fromObjectGlobal(wasm, index);
                    gop.value_ptr.flags = ptr.flags;
                    return;
                }
                if (ptr.flags.binding == .weak) {
                    // Keep the existing one.
                    return;
                }
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {f}", .{name.fmtSymbol(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported as {s} here", .{@tagName(existing_ty.valtype)});
                source_location.addNote(&err, "exported as {s} here", .{@tagName(new_ty.valtype)});
                return;
            } else {
                gop.value_ptr.* = .{
                    .flags = ptr.flags,
                    .module_name = .none,
                    .name = name,
                    .source_location = source_location,
                    .resolution = .fromObjectGlobal(wasm, index),
                };
            }
        },
        .tag => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            ptr.name = symbol.name;
            ptr.flags = symbol.flags;
            if (symbol.flags.binding == .local) return;
            const name = symbol.name.unwrap().?;
            const gop = try wasm.object_tag_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.type != ptr.type_index) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{f}' mismatching tag signatures", .{name.fmtSymbol(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "tag has type {f} here", .{
                        gop.value_ptr.type.fmt(wasm),
                    });
                    source_location.addNote(&err, "tag has type {f} here", .{ptr.type_index.fmt(wasm)});
                    return;
                }
                if (gop.value_ptr.resolution == .unresolved or
                    isReplaced(wasm, gop.value_ptr.flags.binding, gop.value_ptr.source_location, name, symbol.flags.binding))
                {
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.module_name = host_name;
                    gop.value_ptr.resolution = .fromObjectTag(index);
                    gop.value_ptr.flags = symbol.flags;
                    return;
                }
                if (ptr.flags.binding == .weak) return;
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {f}", .{name.fmtSymbol(wasm)});
                gop.value_ptr.source_location.addNote(&err, "tag has type {f} here", .{
                    gop.value_ptr.type.fmt(wasm),
                });
                source_location.addNote(&err, "tag has type {f} here", .{ptr.type_index.fmt(wasm)});
                return;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = .none,
                    .name = name,
                    .source_location = source_location,
                    .resolution = .fromObjectTag(index),
                    .type = ptr.type_index,
                };
            }
        },
        .table => |i| {
            assert(!symbol.flags.undefined);
            const ptr = i.ptr(wasm);
            ptr.name = symbol.name;
            ptr.flags = symbol.flags.withTypeOf(ptr.flags);
        },
        .data => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            const name = ptr.name;
            assert(name.toOptional() == symbol.name);
            ptr.flags = symbol.flags;
            if (symbol.flags.binding == .local) return; // No participation in symbol resolution.
            const gop = try wasm.object_data_imports.getOrPut(gpa, name);
            if (ptr.segment.ptr(wasm).flags.discarded) {
                const flags = discardedSymbolFlags(symbol.flags);
                if (!gop.found_existing or gop.value_ptr.resolution == .unresolved)
                    try wasm.discarded_symbols.append(gpa, name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .flags = flags, .source_location = source_location, .resolution = .unresolved };
                } else if (gop.value_ptr.resolution == .unresolved) {
                    mergeUndefinedSymbolFlags(&gop.value_ptr.flags, flags, source_location, &gop.value_ptr.source_location);
                }
                return;
            }
            if (gop.found_existing) {
                if (gop.value_ptr.resolution == .unresolved or
                    isReplaced(wasm, gop.value_ptr.flags.binding, gop.value_ptr.source_location, name, ptr.flags.binding))
                {
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.resolution = .fromObjectDataIndex(wasm, index);
                    gop.value_ptr.flags = symbol.flags;
                    return;
                }
                if (ptr.flags.binding == .weak) {
                    // Keep the existing one.
                    return;
                }
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {f}", .{name.fmtSymbol(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported here", .{});
                source_location.addNote(&err, "exported here", .{});
                return;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .source_location = source_location,
                    .resolution = .fromObjectDataIndex(wasm, index),
                };
            }
        },
        .section => |i| {
            // Name is provided by the section directly; symbol table does not have it.
            //const ptr = i.ptr(wasm);
            //ptr.flags = symbol.flags;
            _ = i;
            if (symbol.flags.undefined and symbol.flags.binding == .local) {
                const name = symbol.name.slice(wasm) orelse "(unnamed)";
                diags.addParseError(path, "local symbol '{s}' references import", .{name});
            }
        },
    }
}

/// Based on the "features" custom section, parses it into a list of
/// features that tell the linker what features were enabled and may be mandatory
/// to be able to link.
fn parseFeatures(
    wasm: *Wasm,
    ss: *ScratchSpace,
    bytes: []const u8,
    start_pos: usize,
    path: Path,
) error{ OutOfMemory, AlreadyReported, MalformedObject }!struct { Wasm.Feature.Set, usize } {
    const gpa = wasm.base.comp.gpa;
    const diags = &wasm.base.comp.link_diags;
    const features_len, var pos = try readCount(bytes, start_pos, bytes.len);
    // This temporary allocation could be avoided by using the string_bytes buffer as a scratch space.
    var features: std.ArrayList(Wasm.Feature) = try .initCapacity(gpa, features_len);
    defer features.deinit(gpa);
    for (0..features_len) |_| {
        const prefix_byte, pos = try readByte(bytes, pos);
        const prefix: Wasm.Feature.Prefix = switch (prefix_byte) {
            '-' => .@"-",
            '+' => .@"+",
            '=' => .@"=",
            else => |b| return diags.failParse(path, "invalid feature prefix: 0x{x}", .{b}),
        };
        const name, pos = try readName(bytes, pos);
        const tag = std.meta.stringToEnum(Wasm.Feature.Tag, name) orelse {
            try ss.unknown_features.append(gpa, .{ .prefix = prefix, .name = try wasm.internString(name) });
            continue;
        };
        features.appendAssumeCapacity(.{ .prefix = prefix, .tag = tag });
    }
    std.mem.sortUnstable(Wasm.Feature, features.items, {}, Wasm.Feature.lessThan);

    return .{
        .fromString(try wasm.internString(@ptrCast(features.items))),
        pos,
    };
}

/// Reads which languages and tools made the object.
fn parseProducers(wasm: *Wasm, bytes: []const u8) (Allocator.Error || ReadError)!void {
    const fields_len, var pos = try readCount(bytes, 0, bytes.len);
    for (0..fields_len) |_| {
        const field, pos = try readName(bytes, pos);
        const field_index = try wasm.internString(field);
        const values_len, pos = try readCount(bytes, pos, bytes.len);
        for (0..values_len) |_| {
            const name, pos = try readName(bytes, pos);
            const version, pos = try readName(bytes, pos);
            try wasm.object_producers.append(wasm.base.comp.gpa, .{
                .field = field_index,
                .name = try wasm.internString(name),
                .version = try wasm.internString(version),
            });
        }
    }
    if (pos != bytes.len) return error.MalformedObject;
}

const ReadError = error{MalformedObject};

fn linkerDefinesGlobalMutability(wasm: *const Wasm, name: Wasm.String) bool {
    return name == wasm.preloaded_strings.__memory_base or
        name == wasm.preloaded_strings.__table_base or
        name == wasm.preloaded_strings.__stack_pointer;
}

/// The flags of the reference to a symbol whose definition is discarded.
fn discardedSymbolFlags(flags: Wasm.SymbolFlags) Wasm.SymbolFlags {
    return .{ .undefined = true, .visibility_hidden = flags.visibility_hidden };
}

fn mergeUndefinedSymbolFlags(
    existing: *Wasm.SymbolFlags,
    new: Wasm.SymbolFlags,
    new_source: Wasm.SourceLocation,
    existing_source: *Wasm.SourceLocation,
) void {
    if (new.binding == .strong and existing.binding != .strong) {
        existing.binding = .strong;
        existing_source.* = new_source;
    }
    if (!new.visibility_hidden) existing.visibility_hidden = false;
    if (new.no_strip) existing.no_strip = true;
    if (new.explicit_name) existing.explicit_name = true;
}

/// Reads the content of a `producers` section.
fn namesOwnBackend(bytes: []const u8) ReadError!bool {
    const fields_len, var pos = try readLeb(u32, bytes, 0);
    for (0..fields_len) |_| {
        const field, pos = try readName(bytes, pos);
        const values_len, pos = try readLeb(u32, bytes, pos);
        for (0..values_len) |_| {
            const name, pos = try readName(bytes, pos);
            _, pos = try readName(bytes, pos); // The version.
            if (std.mem.eql(u8, field, "processed-by") and std.mem.eql(u8, name, own_backend_name)) return true;
        }
    }
    return false;
}

test namesOwnBackend {
    try std.testing.expect(!try namesOwnBackend("\x00"));
    try std.testing.expect(!try namesOwnBackend("\x01\x08language\x01\x0dwazig-backend\x00"));
    try std.testing.expect(!try namesOwnBackend("\x02\x08language\x01\x03C11\x00\x0cprocessed-by\x01\x05clang\x0222"));
    try std.testing.expect(try namesOwnBackend("\x01\x0cprocessed-by\x02\x05wazig\x011\x0dwazig-backend\x011"));
}

pub fn readByte(bytes: []const u8, pos: usize) ReadError!struct { u8, usize } {
    if (pos >= bytes.len) return error.MalformedObject;
    return .{ bytes[pos], pos + 1 };
}

/// Reads the addend of a `memory_addr_*` or `function_offset_*` relocation, which is as wide as the
/// address.
fn readAddend(tag: RelocationType, bytes: []const u8, pos: usize) ReadError!struct { i64, usize } {
    return switch (tag) {
        .memory_addr_leb64,
        .memory_addr_sleb64,
        .memory_addr_i64,
        .memory_addr_rel_sleb64,
        .memory_addr_tls_sleb64,
        .function_offset_i64,
        => readLeb(i64, bytes, pos),
        else => {
            const addend, const end = try readLeb(i32, bytes, pos);
            return .{ addend, end };
        },
    };
}

pub fn readLeb(comptime T: type, bytes: []const u8, pos: usize) ReadError!struct { T, usize } {
    if (pos >= bytes.len) return error.MalformedObject;
    if (@bitSizeOf(T) >= 32) {
        // Almost all numbers have so few bytes that they fit, and objects have millions of them.
        var value: u32 = 0;
        for (bytes[pos..][0..@min(4, bytes.len - pos)], 1..) |byte, len| {
            const bits: u5 = @intCast(7 * len);
            value |= @as(u32, byte & 0x7f) << (bits - 7);
            if (byte & 0x80 != 0) continue;
            if (@typeInfo(T).int.signedness == .unsigned) return .{ value, pos + len };
            const unused = @as(u5, 0) -% bits; // 32 - bits
            return .{ @as(i32, @bitCast(value << unused)) >> unused, pos + len };
        }
    }
    var reader: std.Io.Reader = .fixed(bytes[pos..]);
    const value = reader.takeLeb128(T) catch return error.MalformedObject;
    return .{ value, pos + reader.seek };
}

/// Reads the length of a vector whose elements must all end at or before `end`. Every element is
/// at least one byte, which bounds how much memory a malformed length can make the caller allocate.
pub fn readCount(bytes: []const u8, start_pos: usize, end: usize) ReadError!struct { u32, usize } {
    const count, const pos = try readLeb(u32, bytes, start_pos);
    if (count > end -| pos) return error.MalformedObject;
    return .{ count, pos };
}

fn readBytes(bytes: []const u8, start_pos: usize) ReadError!struct { []const u8, usize } {
    const len, const pos = try readCount(bytes, start_pos, bytes.len);
    return .{ bytes[pos..][0..len], pos + len };
}

/// Interned strings are null-terminated, so they cannot contain a null byte.
pub fn readName(bytes: []const u8, start_pos: usize) ReadError!struct { []const u8, usize } {
    const name, const pos = try readBytes(bytes, start_pos);
    if (std.mem.findScalar(u8, name, 0) != null) return error.MalformedObject;
    return .{ name, pos };
}

pub fn readEnum(comptime T: type, bytes: []const u8, pos: usize) ReadError!struct { T, usize } {
    const Tag = @typeInfo(T).@"enum".tag_type;
    const int, const new_pos = try readLeb(Tag, bytes, pos);
    return .{ std.enums.fromInt(T, int) orelse return error.MalformedObject, new_pos };
}

/// Modules that use the memory import or define it, with the size of its addresses.
pub fn checkAddressSize(wasm: *const Wasm, path: Path, flags: std.wasm.Limits.Flags) error{AlreadyReported}!void {
    if (flags.is_64 == (wasm.pointerSize() == 8)) return;
    const comp = wasm.base.comp;
    return comp.link_diags.failParse(path, "a file for {s} cannot be linked for {t}", .{
        if (flags.is_64) "wasm64" else "wasm32", comp.getTarget().cpu.arch,
    });
}

fn readLimits(bytes: []const u8, start_pos: usize) ReadError!struct { std.wasm.Limits, usize } {
    const flags_byte, const min_pos = try readByte(bytes, start_pos);
    const flags: std.wasm.Limits.Flags = @bitCast(flags_byte);
    const min, const max_pos = try readLeb(u32, bytes, min_pos);
    const max, const end_pos = if (flags.has_max) try readLeb(u32, bytes, max_pos) else .{ 0, max_pos };
    return .{ .{
        .flags = flags,
        .min = min,
        .max = max,
    }, end_pos };
}

/// Converts an index from the object's own index space, where imports come first, to an index into
/// the linker's list of all definitions, where this object's definitions are `start..end`.
fn definedIndex(index: u32, imports_len: usize, start: u32, end: usize) ReadError!u32 {
    if (index < imports_len) return error.MalformedObject;
    const result = start + (index - imports_len);
    if (result >= end) return error.MalformedObject;
    return @intCast(result);
}

/// The ranges of a section that relocations are applied to, in the order of their offsets.
const RelocationTargets = union(enum) {
    functions: []const Wasm.ObjectFunction,
    globals: []const Wasm.ObjectGlobal,
    data_segments: []const Wasm.ObjectDataSegment,

    /// Returns whether patching `size` bytes at `offset` stays inside of the range that contains
    /// `offset`. Relocations outside of every range are never applied. `offset` must not decrease
    /// between calls.
    fn canPatch(targets: *RelocationTargets, offset: u32, size: u32) bool {
        switch (targets.*) {
            inline else => |*items, tag| while (items.len > 0) : (items.* = items.*[1..]) {
                const item = &items.*[0];
                const len: u32 = switch (tag) {
                    .functions => item.code.len,
                    .globals => item.size,
                    .data_segments => item.payload.len,
                };
                if (offset < item.offset) return true;
                if (offset - item.offset < len) return size <= len - (offset - item.offset);
            } else return true,
        }
    }
};

fn readInit(wasm: *Wasm, bytes: []const u8, pos: usize) !struct { Wasm.Expr, usize } {
    const end_pos = try skipInit(bytes, pos); // one after the end opcode
    return .{ try wasm.addExpr(bytes[pos..end_pos]), end_pos };
}

/// `ref.null`, which `std.wasm.Opcode` lacks. Its operand is the type.
pub const ref_null = 0xd0;

pub fn exprEndPos(bytes: []const u8, pos: usize) (ReadError || error{InvalidInitOpcode})!usize {
    const opcode, const operand_pos = try readByte(bytes, pos);
    if (opcode == ref_null) {
        const heap_type, const end_pos = try readLeb(i32, bytes, operand_pos);
        if (heap_type >= 0) return error.InvalidInitOpcode; // The index of a type, which can change.
        return end_pos;
    }
    const end_pos = switch (std.enums.fromInt(std.wasm.Opcode, opcode) orelse return error.InvalidInitOpcode) {
        .i32_const => (try readLeb(i32, bytes, operand_pos))[1],
        .i64_const => (try readLeb(i64, bytes, operand_pos))[1],
        .f32_const => operand_pos + 4,
        .f64_const => operand_pos + 8,
        .global_get => (try readLeb(u32, bytes, operand_pos))[1],
        else => return error.InvalidInitOpcode,
    };
    if (end_pos > bytes.len) return error.MalformedObject;
    return end_pos;
}

fn skipInit(bytes: []const u8, pos: usize) !usize {
    const end_pos = try exprEndPos(bytes, pos);
    const op, const final_pos = try readEnum(std.wasm.Opcode, bytes, end_pos);
    if (op != .end) return error.InitExprMissingEnd;
    return final_pos;
}

test readLeb {
    var buffer: [16]u8 = undefined;
    inline for (.{ u32, u64, i32, i64 }) |T| {
        for (0..@bitSizeOf(T)) |bits| {
            const power = @as(T, 1) << @intCast(bits);
            for ([_]T{ power, power -% 1, ~power, 0 -% power }) |value| {
                var writer: std.Io.Writer = .fixed(&buffer);
                try writer.writeLeb128(value);
                try std.testing.expectEqual(.{ value, writer.end }, try readLeb(T, writer.buffered(), 0));
                for (0..writer.end) |len| {
                    try std.testing.expectError(error.MalformedObject, readLeb(T, buffer[0..len], 0));
                }
            }
        }
        // Objects have numbers with more bytes than necessary.
        try std.testing.expectEqual(.{ @as(T, 1), 5 }, try readLeb(T, "\x81\x80\x80\x80\x00", 0));
        try std.testing.expectEqual(.{ @as(T, 1), 3 }, try readLeb(T, "\x81\x80\x00", 0));
    }
}

test "malformed lengths, indexes, and names" {
    const expectError = std.testing.expectError;
    try expectError(error.MalformedObject, readLeb(u32, "", 0));
    try expectError(error.MalformedObject, readLeb(u32, "\x80", 0));
    try expectError(error.MalformedObject, readLeb(u32, "\xff\xff\xff\xff\x7f", 0));
    try expectError(error.MalformedObject, readCount("\x03ab", 0, 3));
    try expectError(error.MalformedObject, readBytes("\x05abc", 0));
    try expectError(error.MalformedObject, readName("\x03a\x00c", 0));
    try expectError(error.MalformedObject, readEnum(SubsectionType, "\x04", 0));
    try expectError(error.MalformedObject, readLimits("\x01\x01", 0));
    try expectError(error.MalformedObject, exprEndPos("\x43\x00\x00", 0));

    try std.testing.expectEqual(12, try definedIndex(3, 1, 10, 13));
    try expectError(error.MalformedObject, definedIndex(0, 1, 10, 13));
    try expectError(error.MalformedObject, definedIndex(4, 1, 10, 13));
}

test "relocations must fit in the range that contains them" {
    var globals: [2]Wasm.ObjectGlobal = undefined;
    globals[0].offset = 10;
    globals[0].size = 6;
    globals[1].offset = 20;
    globals[1].size = 5;

    var targets: RelocationTargets = .{ .globals = &globals };
    try std.testing.expect(targets.canPatch(0, 10)); // Before every range, so never applied.
    try std.testing.expect(targets.canPatch(11, 5));
    try std.testing.expect(!targets.canPatch(12, 5));
    try std.testing.expect(targets.canPatch(16, 10)); // Between ranges.
    try std.testing.expect(targets.canPatch(20, 5));
    try std.testing.expect(!targets.canPatch(21, 5));
}

test "relocations of custom sections must fit in the section" {
    var it: RelocationIterator = .{ .bytes = "\x09\x00\x01\x7f\x0d\x04\x02", .remaining = 2, .section_len = 8 };
    try std.testing.expectEqual(
        RelocationIterator.Relocation{ .type = .section_offset_i32, .offset = 0, .index = 1, .addend = -1 },
        try it.next(),
    );
    try std.testing.expectEqual(
        RelocationIterator.Relocation{ .type = .global_index_i32, .offset = 4, .index = 2, .addend = 0 },
        try it.next(),
    );
    try std.testing.expectEqual(null, try it.next());

    it = .{ .bytes = "\x0d\x05\x02", .remaining = 1, .section_len = 8 };
    try std.testing.expectError(error.MalformedObject, it.next());
    it = .{ .bytes = "\x0d\x00", .remaining = 1, .section_len = 8 };
    try std.testing.expectError(error.MalformedObject, it.next());
}

test "Object.parse bounds checking on empty and truncated inputs" {
    try std.testing.expectError(
        error.BadObjectMagic,
        Object.parse(undefined, &.{}, undefined, null, false),
    );
    try std.testing.expectError(
        error.BadObjectMagic,
        Object.parse(undefined, "\x00asm", undefined, null, false),
    );
}
