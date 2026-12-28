//! Copies the custom sections of the linked objects into the output, for example their debug
//! information. Sections of the same name are joined in link order, as `wasm-ld` does.

const CustomSections = @This();
const Wasm = @import("../Wasm.zig");
const Object = @import("Object.zig");
const Flush = @import("Flush.zig");
const String = Wasm.String;
const leb128 = @import("component/leb128.zig");
const shorten = @import("component/binary/shorten.zig");

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;

/// The sections of the output, in the order in which the objects have them.
sections: std.array_hash_map.Auto(String, Section) = .empty,
/// The index into `Wasm.object_custom_segments` for each `Wasm.ObjectSectionIndex`, or `none`.
segments_by_section: std.ArrayList(u32) = .empty,
/// Where the strings of the objects are in the output.
moved_strings: std.ArrayList(MovedString) = .empty,
/// Whether something has the position of an instruction, so that code must not move.
has_code_positions: bool = false,
/// Whether something has the index of a function or another item, so that they must keep them.
has_indexes: bool = false,
has_debug_info: bool = false,

const none = std.math.maxInt(u32);

const Section = struct {
    kind: Kind,
    /// Indexes into `Wasm.object_custom_segments`.
    segments: std.ArrayList(u32) = .empty,
    size: u32 = 0,
    /// The contents, if the kind is `debug_strings`.
    strings: StringTable = .{},

    const Kind = enum {
        other,
        debug_info,
        /// Debug information that consists of strings. The output has each of them only once.
        debug_strings,

        fn fromName(name: []const u8) Kind {
            for ([_][]const u8{ ".debug_str", ".debug_line_str", ".debug_str.dwo" }) |strings_name| {
                if (mem.eql(u8, name, strings_name)) return .debug_strings;
            }
            return if (isDebugInfo(name)) .debug_info else .other;
        }
    };
};

pub fn clear(cs: *CustomSections, gpa: Allocator) void {
    for (cs.sections.values()) |*section| {
        section.segments.deinit(gpa);
        section.strings.deinit(gpa);
    }
    cs.sections.clearRetainingCapacity();
    cs.segments_by_section.clearRetainingCapacity();
    cs.moved_strings.clearRetainingCapacity();
    cs.has_code_positions = false;
    cs.has_indexes = false;
    cs.has_debug_info = false;
}

pub fn deinit(cs: *CustomSections, gpa: Allocator) void {
    cs.clear(gpa);
    cs.sections.deinit(gpa);
    cs.segments_by_section.deinit(gpa);
    cs.moved_strings.deinit(gpa);
}

fn isDebugInfo(name: []const u8) bool {
    return mem.startsWith(u8, name, ".debug_");
}

/// Whether the output can have a section of this name from an object. This does not know the sections
/// that `Object.parse` reads.
pub fn isCopied(wasm: *const Wasm, name: []const u8) bool {
    if (isDebugInfo(name)) return wasm.keepsDebugInfo();
    // The linker writes the first three itself. The others are bitcode, for example from Rust, and the
    // options with which it was made.
    for ([_][]const u8{ "name", "producers", "build_id", ".llvmbc", ".llvmcmd" }) |dropped| {
        if (mem.eql(u8, name, dropped)) return false;
    }
    return true;
}

/// Decides where the sections of the linked objects are in the output.
pub fn collect(cs: *CustomSections, wasm: *Wasm) (Allocator.Error || error{AlreadyReported})!void {
    const gpa = wasm.base.comp.gpa;
    const diags = &wasm.base.comp.link_diags;
    const segments = wasm.object_custom_segments.values();
    if (segments.len == 0) return;

    try cs.segments_by_section.appendNTimes(gpa, none, wasm.object_total_sections);
    for (wasm.object_custom_segments.keys(), 0..) |section, i| {
        cs.segments_by_section.items[@backingInt(section)] = @intCast(i);
    }

    for (wasm.linked_objects.items) |object_index| {
        const object = object_index.ptr(wasm);
        const first = object.custom_segments.off;
        for (segments[first..][0..object.custom_segments.len]) |*segment| {
            segment.output_offset = null;
            segment.is_duplicate = false;
        }
        cs.findDuplicates(wasm, object_index);

        for (segments[first..][0..object.custom_segments.len], first..) |*segment, i| {
            if (segment.is_duplicate or segment.payload.len == 0) continue;
            const name = segment.name.slice(wasm);
            // Without code and data, there is nothing that debug information could describe.
            if (isDebugInfo(name) and !object.is_included) continue;

            const gop = try cs.sections.getOrPut(gpa, segment.name);
            if (!gop.found_existing) gop.value_ptr.* = .{ .kind = .fromName(name) };
            const section = gop.value_ptr;
            try section.segments.append(gpa, @intCast(i));
            const offset = alignment(name).forward(section.size);
            segment.output_offset = @truncate(offset);
            section.size = std.math.cast(u32, offset + segment.payload.len) orelse
                return diags.fail("custom section '{s}' is too large", .{name});

            if (shorten.refersToCode(name)) cs.has_code_positions = true;
            switch (section.kind) {
                .other => {},
                .debug_info => {
                    cs.has_debug_info = true;
                    continue;
                },
                .debug_strings => {
                    segment.moved_strings_start = @intCast(cs.moved_strings.items.len);
                    try section.strings.addAll(gpa, segment.payload, &cs.moved_strings);
                    segment.moved_strings_len = @intCast(cs.moved_strings.items.len - segment.moved_strings_start);
                    section.size = @intCast(section.strings.bytes.items.len);
                    continue;
                },
            }
            var relocs = segment.relocations();
            while (relocs.next() catch return failMalformed(wasm, object, segment)) |reloc| switch (reloc.type) {
                .function_offset_i32, .function_offset_i64 => cs.has_code_positions = true,
                .memory_addr_i32, .memory_addr_i64, .section_offset_i32 => {},
                else => cs.has_indexes = true,
            };
        }
    }
}

/// Objects cannot specify it, but `llvm-cov` needs it for its sections.
fn alignment(section_name: []const u8) mem.Alignment {
    for ([_][]const u8{ "__llvm_covfun", "__llvm_covmap" }) |aligned| {
        if (mem.eql(u8, section_name, aligned)) return .@"8";
    }
    return .@"1";
}

/// If several files have the same COMDAT group, the output only has the sections of the first one,
/// even if that has other sections.
fn findDuplicates(cs: *const CustomSections, wasm: *const Wasm, object_index: Wasm.ObjectIndex) void {
    const object = object_index.ptr(wasm);
    const kinds = wasm.object_comdat_symbols.items(.kind);
    const indexes = wasm.object_comdat_symbols.items(.index);
    for (wasm.object_comdats.items[object.comdats.off..][0..object.comdats.len]) |comdat| {
        if (wasm.ownsComdat(object_index, comdat.name)) continue;
        const symbols = comdat.symbols;
        for (kinds[symbols.off..][0..symbols.len], indexes[symbols.off..][0..symbols.len]) |kind, index| {
            if (kind != .section) continue;
            const segment = cs.segmentOfSection(wasm, @fromBackingInt(object.first_section +| index)) orelse continue;
            segment.is_duplicate = true;
        }
    }
}

fn segmentOfSection(
    cs: *const CustomSections,
    wasm: *const Wasm,
    section: Wasm.ObjectSectionIndex,
) ?*Wasm.CustomSegment {
    if (@backingInt(section) >= cs.segments_by_section.items.len) return null;
    const i = cs.segments_by_section.items[@backingInt(section)];
    return if (i == none) null else &wasm.object_custom_segments.values()[i];
}

/// Appends the sections to the output, which must have its final code already. Debug information does
/// not match the code of `changed_functions`. The values of an object only count for tools that ignore
/// its relocations.
pub fn write(
    cs: *const CustomSections,
    wasm: *const Wasm,
    bytes: *std.ArrayList(u8),
    changed_functions: []const Wasm.FunctionIndex,
) !void {
    const gpa = wasm.base.comp.gpa;
    if (cs.sections.count() == 0) return;

    const function_offsets = if (cs.has_code_positions) try functionOffsets(gpa, bytes.items) else &.{};
    defer gpa.free(function_offsets);
    const object_function_offsets = if (cs.has_debug_info)
        try objectFunctionOffsets(wasm, function_offsets, changed_functions)
    else
        &.{};
    defer gpa.free(object_function_offsets);

    var size: usize = 0;
    var segments_len: usize = 0;
    for (cs.sections.keys(), cs.sections.values()) |name, *section| {
        size += 1 + 2 * leb128.max_u32_bytes + name.slice(wasm).len + section.size;
        segments_len += section.segments.items.len;
    }
    try bytes.ensureUnusedCapacity(gpa, size);

    var copier: Copier = .{
        .relocator = .{
            .wasm = wasm,
            .custom_sections = cs,
            .function_offsets = function_offsets,
            .object_function_offsets = object_function_offsets,
        },
        .jobs = try .initCapacity(gpa, segments_len),
    };
    defer copier.jobs.deinit(gpa);
    for (cs.sections.keys(), cs.sections.values()) |name_index, *section| {
        const contents = try addCustomSection(bytes, name_index.slice(wasm), section.size);
        if (section.kind == .debug_strings) {
            @memcpy(contents, section.strings.bytes.items);
            continue;
        }
        var end: usize = 0;
        for (section.segments.items) |i| {
            const segment = &wasm.object_custom_segments.values()[i];
            const start = segment.output_offset.?;
            @memset(contents[end..start], 0);
            end = start + segment.payload.len;
            copier.jobs.appendAssumeCapacity(.{ .segment = segment, .destination = contents[start..end] });
        }
    }
    try copier.run(size);
}

/// Appends the relocations of the sections, for an object. `first_section` is the index of the first one
/// that `write` added.
pub fn writeRelocations(
    cs: *const CustomSections,
    wasm: *const Wasm,
    bytes: *std.ArrayList(u8),
    first_section: u32,
    symbol_table: Flush.SymbolTableOffsets,
) !void {
    const gpa = wasm.base.comp.gpa;
    var entries: std.ArrayList(u8) = .empty;
    defer entries.deinit(gpa);
    for (cs.sections.keys(), cs.sections.values(), first_section..) |name, *section, section_index| {
        if (section.kind == .debug_strings) continue;
        entries.clearRetainingCapacity();
        var count: u32 = 0;
        for (section.segments.items) |i| {
            const segment = &wasm.object_custom_segments.values()[i];
            const object = segment.object_index.ptr(wasm);
            const is_debug_info = section.kind == .debug_info;
            var relocs = segment.relocations();
            while (relocs.next() catch return failMalformed(wasm, object, segment)) |reloc| {
                if (reloc.index >= object.linking.symbol_table.items.len) return failMalformed(wasm, object, segment);
                const symbol = &object.linking.symbol_table.items[reloc.index];
                // `write` has put a value for a missing target there.
                const symbol_index = cs.outputSymbol(wasm, symbol_table, symbol, is_debug_info) orelse continue;
                count += 1;
                const max_len = 1 + 2 * leb128.max_u32_bytes + leb128.max_s64_bytes;
                const entry = try entries.addManyAsArray(gpa, max_len);
                entry[0] = @backingInt(reloc.type);
                var len: usize = 1;
                len += leb128.writeU32Leb128(entry[len..], segment.output_offset.? + reloc.offset);
                len += leb128.writeU32Leb128(entry[len..], symbol_index);
                if (reloc.type.hasAddend()) {
                    const addend = if (reloc.type == .section_offset_i32)
                        cs.sectionOffset(wasm, symbol, reloc.addend) catch return failMalformed(wasm, object, segment)
                    else
                        reloc.addend;
                    len += leb128.writeS64Leb128(entry[len..], addend.?);
                }
                entries.items.len -= max_len - len;
            }
        }
        if (count == 0) continue;

        const reloc_name = try std.fmt.allocPrint(gpa, "reloc.{s}", .{name.slice(wasm)});
        defer gpa.free(reloc_name);
        var prefix: [2 * leb128.max_u32_bytes]u8 = undefined;
        var prefix_len = leb128.writeU32Leb128(&prefix, @intCast(section_index));
        prefix_len += leb128.writeU32Leb128(prefix[prefix_len..], count);
        const size = prefix_len + entries.items.len;
        try bytes.ensureUnusedCapacity(gpa, 1 + 2 * leb128.max_u32_bytes + reloc_name.len + size);
        const contents = try addCustomSection(bytes, reloc_name, std.math.cast(u32, size) orelse return error.SectionTooLarge);
        @memcpy(contents[0..prefix_len], prefix[0..prefix_len]);
        @memcpy(contents[prefix_len..], entries.items);
    }
}

/// Returns the index of the symbol in the symbol table of the output, or null if it does not have it.
fn outputSymbol(
    cs: *const CustomSections,
    wasm: *const Wasm,
    symbol_table: Flush.SymbolTableOffsets,
    symbol: *const Object.Symbol,
    is_debug_info: bool,
) ?u32 {
    switch (symbol.pointee) {
        .function => |i| if (is_debug_info or symbol.flags.binding == .local) {
            const index = Wasm.OutputFunctionIndex.fromResolution(wasm, .fromObjectFunction(wasm, i)) orelse return null;
            return symbol_table.function + @backingInt(index);
        },
        .data => |i| if (symbol.flags.binding == .local) {
            const index = Wasm.OutputDataIndex.fromResolution(wasm, .fromObjectDataIndex(wasm, i)) orelse return null;
            return symbol_table.data + @backingInt(index);
        },
        .global => |i| if (symbol.flags.binding == .local) {
            const index = Wasm.GlobalIndex.fromResolution(wasm, .fromObjectGlobal(wasm, i)) orelse return null;
            return Flush.globalSymbolTableIndex(wasm, symbol_table, index);
        },
        .section => |section| {
            const segment = cs.segmentOfSection(wasm, section) orelse return null;
            if (segment.output_offset == null) return null;
            return symbol_table.section + @as(u32, @intCast(cs.sections.getIndex(segment.name).?));
        },
        else => {},
    }
    const name = symbol.name.unwrap().?;
    return switch (symbol.pointee) {
        .function, .function_import => Flush.functionSymbolTableIndex(wasm, symbol_table, name),
        .data, .data_import => symbol_table.data +
            @backingInt(Flush.DataSymbolIndex.fromSymbolNameOptional(wasm, name) orelse return null),
        .global, .global_import => Flush.globalSymbolTableIndex(
            wasm,
            symbol_table,
            Wasm.GlobalIndex.fromSymbolNameOptional(wasm, name) orelse return null,
        ),
        else => null,
    };
}

/// Returns where a place in a section of an object is in the output, or null if it does not have it.
fn sectionOffset(
    cs: *const CustomSections,
    wasm: *const Wasm,
    symbol: *const Object.Symbol,
    addend: i64,
) error{MalformedObject}!?i64 {
    if (symbol.pointee != .section) return error.MalformedObject;
    const segment = cs.segmentOfSection(wasm, symbol.pointee.section) orelse return null;
    const offset = segment.output_offset orelse return null;
    const strings = cs.moved_strings.items[segment.moved_strings_start..][0..segment.moved_strings_len];
    if (strings.len == 0) return @as(i64, offset) +% addend;
    if (addend < 0 or addend > segment.payload.len) return error.MalformedObject;
    return MovedString.outputOffset(strings, @intCast(addend));
}

/// Copies and relocates segments, several at once.
const Copier = struct {
    relocator: Relocator,
    jobs: std.ArrayList(Job),
    next_job: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    const Job = struct {
        segment: *const Wasm.CustomSegment,
        destination: []u8,
    };

    const max_workers = 32;
    const min_bytes_per_worker = 256 * 1024;

    fn run(copier: *Copier, size: usize) error{AlreadyReported}!void {
        const io = copier.relocator.wasm.base.comp.io;
        const cpu_count = if (builtin.single_threaded) 1 else std.Thread.getCpuCount() catch 1;
        const workers = std.math.clamp(size / min_bytes_per_worker, 1, @min(cpu_count, max_workers));
        if (workers == 1) {
            copier.work();
        } else {
            // The workers use memory of the caller, so it has to wait for them in any case.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var group: std.Io.Group = .init;
            for (0..workers) |_| group.async(io, work, .{copier});
            group.await(io) catch |err| switch (err) {
                error.Canceled => unreachable,
            };
        }
        if (copier.failed.load(.monotonic)) return error.AlreadyReported;
    }

    fn work(copier: *Copier) void {
        while (true) {
            const i = copier.next_job.fetchAdd(1, .monotonic);
            if (i >= copier.jobs.items.len) return;
            const job = copier.jobs.items[i];
            @memcpy(job.destination, job.segment.payload);
            copier.relocator.relocate(job.segment, job.destination) catch |err| switch (err) {
                error.AlreadyReported => copier.failed.store(true, .monotonic),
            };
        }
    }
};

/// Appends a custom section with undefined contents, which it returns. `bytes` must have the capacity.
fn addCustomSection(bytes: *std.ArrayList(u8), name: []const u8, len: u32) error{SectionTooLarge}![]u8 {
    var name_len: [leb128.max_u32_bytes]u8 = undefined;
    const name_len_size = leb128.writeU32Leb128(&name_len, @intCast(name.len));
    const size = std.math.add(u32, len, @intCast(name_len_size + name.len)) catch return error.SectionTooLarge;
    bytes.appendAssumeCapacity(0);
    var size_buffer: [leb128.max_u32_bytes]u8 = undefined;
    bytes.appendSliceAssumeCapacity(size_buffer[0..leb128.writeU32Leb128(&size_buffer, size)]);
    bytes.appendSliceAssumeCapacity(name_len[0..name_len_size]);
    bytes.appendSliceAssumeCapacity(name);
    return bytes.addManyAsSliceAssumeCapacity(len);
}

/// Returns where the body of each function is, counted from the start of the contents of the code
/// section. `Wasm.functions` come first.
fn functionOffsets(gpa: Allocator, module: []const u8) ![]u32 {
    const code = shorten.findCode(module) orelse return &.{};
    var offsets: std.ArrayList(u32) = .empty;
    errdefer offsets.deinit(gpa);
    var pos = code.first_function;
    while (pos < code.end) {
        const size = leb128.readU32Leb128(module[pos..code.end]) catch unreachable; // `findCode` has checked it.
        pos += size.bytes_read;
        try offsets.append(gpa, @intCast(pos - code.size_end));
        pos += size.value;
    }
    return offsets.toOwnedSlice(gpa);
}

/// Returns the same for each of `Wasm.object_functions`, or `none`.
fn objectFunctionOffsets(
    wasm: *const Wasm,
    function_offsets: []const u32,
    changed_functions: []const Wasm.FunctionIndex,
) Allocator.Error![]u32 {
    const offsets = try wasm.base.comp.gpa.alloc(u32, wasm.object_functions.items.len);
    @memset(offsets, none);
    for (wasm.functions.keys(), function_offsets[0..wasm.functions.entries.len]) |resolution, offset| switch (resolution.unpack(wasm)) {
        .object_function => |i| offsets[@backingInt(i)] = offset,
        else => {},
    };
    for (changed_functions) |index| switch (index.ptr(wasm).unpack(wasm)) {
        .object_function => |i| offsets[@backingInt(i)] = none,
        else => {},
    };
    return offsets;
}

fn failMalformed(wasm: *const Wasm, object: *const Object, segment: *const Wasm.CustomSegment) error{AlreadyReported} {
    return fail(wasm, object, segment, "malformed relocations", .{});
}

fn fail(
    wasm: *const Wasm,
    object: *const Object,
    segment: *const Wasm.CustomSegment,
    comptime format: []const u8,
    args: anytype,
) error{AlreadyReported} {
    const diags = &wasm.base.comp.link_diags;
    return diags.failParse(object.path, "{s}{s}custom section '{s}': " ++ format, .{
        object.archive_member_name.slice(wasm) orelse "",
        if (object.archive_member_name == .none) "" else ": ",
        segment.name.slice(wasm),
    } ++ args);
}

/// The value that a relocation gets if its target is not in the output, or null for its addend. These
/// are the values of `wasm-ld`. Tools ignore them, but an addend can look like the place of real code.
fn missingTarget(section_name: []const u8) ?i64 {
    // In these two sections, -1 has a meaning of its own.
    if (mem.eql(u8, section_name, ".debug_ranges") or mem.eql(u8, section_name, ".debug_loc")) return -2;
    if (isDebugInfo(section_name) or mem.startsWith(u8, section_name, "llvm.func_attr.")) return -1;
    return null;
}

const Relocator = struct {
    wasm: *const Wasm,
    custom_sections: *const CustomSections,
    function_offsets: []const u32,
    object_function_offsets: []const u32,

    fn relocate(r: *const Relocator, segment: *const Wasm.CustomSegment, contents: []u8) error{AlreadyReported}!void {
        const wasm = r.wasm;
        const object = segment.object_index.ptr(wasm);
        const symbols = object.linking.symbol_table.items;
        const name = segment.name.slice(wasm);
        const is_debug_info = isDebugInfo(name);
        const missing = missingTarget(name);
        var relocs = segment.relocations();
        while (relocs.next() catch return failMalformed(wasm, object, segment)) |reloc| {
            const value = r.targetValue(symbols, is_debug_info, reloc) catch |err| switch (err) {
                error.MalformedObject => return failMalformed(wasm, object, segment),
                error.Unsupported => return fail(wasm, object, segment, "relocation {t} is not supported here", .{
                    reloc.type,
                }),
            } orelse missing orelse reloc.addend;
            const place = contents[reloc.offset..];
            switch (reloc.type.patchSize()) {
                4 => mem.writeInt(u32, place[0..4], @truncate(@as(u64, @bitCast(value))), .little),
                8 => mem.writeInt(i64, place[0..8], value, .little),
                else => unreachable, // `targetValue` does not support numbers of variable length.
            }
        }
    }

    /// Returns null if the output does not have the target.
    fn targetValue(
        r: *const Relocator,
        symbols: []const Object.Symbol,
        is_debug_info: bool,
        reloc: Object.RelocationIterator.Relocation,
    ) error{ MalformedObject, Unsupported }!?i64 {
        const wasm = r.wasm;
        const f = &wasm.flush_buffer;
        switch (reloc.type) {
            .function_offset_i32,
            .function_offset_i64,
            .function_index_i32,
            .table_index_i32,
            .table_index_i64,
            .memory_addr_i32,
            .memory_addr_i64,
            .global_index_i32,
            .section_offset_i32,
            => {},
            else => return error.Unsupported,
        }
        if (reloc.index >= symbols.len) return error.MalformedObject;
        const symbol = &symbols[reloc.index];
        // An object only has the target if its symbol table has it.
        if (wasm.base.isRelocatable() and
            r.custom_sections.outputSymbol(wasm, .zero, symbol, is_debug_info) == null) return null;
        switch (reloc.type) {
            .function_offset_i32, .function_offset_i64 => {
                return @as(i64, try r.functionOffset(symbol, is_debug_info) orelse return null) +% reloc.addend;
            },
            .function_index_i32 => return @backingInt(try r.function(symbol, is_debug_info) orelse return null),
            .table_index_i32, .table_index_i64 => {
                const function_index = try r.function(symbol, is_debug_info) orelse return null;
                const index = f.indirect_function_table.getIndex(function_index) orelse return 0;
                return wasm.functionTableBase() + @as(i64, @intCast(index));
            },
            .memory_addr_i32, .memory_addr_i64 => {
                const address: i64 = @bitCast(try r.dataAddress(symbol) orelse return null);
                return address +% reloc.addend;
            },
            .global_index_i32 => return @backingInt(switch (symbol.pointee) {
                .global => |i| Wasm.GlobalIndex.fromResolution(wasm, .fromObjectGlobal(wasm, i.chaseWeak(wasm))),
                .global_import => Wasm.GlobalIndex.fromSymbolNameOptional(wasm, symbol.name.unwrap().?),
                else => return error.Unsupported,
            } orelse return null),
            .section_offset_i32 => return r.custom_sections.sectionOffset(wasm, symbol, reloc.addend),
            else => unreachable, // checked above
        }
    }

    fn functionOffset(r: *const Relocator, symbol: *const Object.Symbol, is_debug_info: bool) error{MalformedObject}!?u32 {
        if (is_debug_info and symbol.pointee == .function) {
            const offset = r.object_function_offsets[@backingInt(symbol.pointee.function)];
            return if (offset == none) null else offset;
        }
        return r.function_offsets[@backingInt(try r.definedFunction(symbol, is_debug_info) orelse return null)];
    }

    fn function(
        r: *const Relocator,
        symbol: *const Object.Symbol,
        is_debug_info: bool,
    ) error{MalformedObject}!?Wasm.OutputFunctionIndex {
        const wasm = r.wasm;
        if (try r.definedFunction(symbol, is_debug_info)) |index| return .fromFunctionIndex(wasm, index);
        if (symbol.pointee != .function_import) return null;
        return .fromSymbolNameOptional(wasm, symbol.name.unwrap().?);
    }

    /// Returns null if the output has no such function, or imports it.
    fn definedFunction(
        r: *const Relocator,
        symbol: *const Object.Symbol,
        is_debug_info: bool,
    ) error{MalformedObject}!?Wasm.FunctionIndex {
        switch (symbol.pointee) {
            // Debug information describes the function of its own object. If the output has another
            // definition, that can have other instructions.
            .function => |i| if (is_debug_info or symbol.flags.binding == .local) {
                return .fromResolution(r.wasm, .fromObjectFunction(r.wasm, i));
            },
            .function_import => {},
            else => return error.MalformedObject,
        }
        return .fromSymbolName(r.wasm, symbol.name.unwrap().?);
    }

    fn dataAddress(r: *const Relocator, symbol: *const Object.Symbol) error{MalformedObject}!?u64 {
        const wasm = r.wasm;
        const data_segments = &wasm.flush_buffer.data_segments;
        const location: Wasm.DataLoc = switch (symbol.pointee) {
            .data, .data_import => location: {
                if (symbol.pointee == .data and symbol.flags.binding == .local) {
                    break :location .fromObjectDataIndex(wasm, symbol.pointee.data);
                }
                const resolution = wasm.dataResolutionByName(symbol.name.unwrap().?) orelse return null;
                if (wasm.syntheticDataAddr(resolution)) |address| return address;
                break :location resolution.dataLoc(wasm);
            },
            else => return error.MalformedObject,
        };
        const address = (data_segments.get(location.segment) orelse return null) + location.offset;
        // Each thread has its own copy of a thread-local variable, so this is the position in the copy.
        const is_relative = wasm.base.comp.config.shared_memory and location.segment.isTls(wasm);
        return if (is_relative) address - data_segments.values()[0] else address;
    }
};

/// A string of an object, which the output has at another place.
const MovedString = struct {
    input_offset: u32,
    output_offset: u32,

    /// `strings` has all strings of a section in order. The offset can be inside of one, or at its end.
    fn outputOffset(strings: []const MovedString, input_offset: u32) u32 {
        const S = struct {
            fn order(offset: u32, string: MovedString) std.math.Order {
                return std.math.order(offset, string.input_offset);
            }
        };
        const string = strings[std.sort.upperBound(MovedString, strings, input_offset, S.order) - 1];
        return string.output_offset + (input_offset - string.input_offset);
    }
};

/// Strings that end with a null byte, each only once.
const StringTable = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// The offsets of the strings in `bytes`.
    offsets: std.HashMapUnmanaged(u32, void, Context, std.hash_map.default_max_load_percentage) = .empty,

    const Context = struct {
        bytes: []const u8,

        pub fn hash(context: Context, offset: u32) u64 {
            return std.hash_map.hashString(mem.sliceTo(context.bytes[offset..], 0));
        }

        pub fn eql(_: Context, a: u32, b: u32) bool {
            return a == b;
        }
    };

    const Adapter = struct {
        bytes: []const u8,

        pub fn hash(_: Adapter, string: []const u8) u64 {
            return std.hash_map.hashString(string);
        }

        pub fn eql(adapter: Adapter, string: []const u8, offset: u32) bool {
            const other = adapter.bytes[offset..];
            return other.len > string.len and other[string.len] == 0 and mem.eql(u8, other[0..string.len], string);
        }
    };

    fn deinit(table: *StringTable, gpa: Allocator) void {
        table.bytes.deinit(gpa);
        table.offsets.deinit(gpa);
    }

    /// Adds the strings of a section, and appends where each of them is.
    fn addAll(
        table: *StringTable,
        gpa: Allocator,
        section: []const u8,
        moved_strings: *std.ArrayList(MovedString),
    ) Allocator.Error!void {
        var pos: usize = 0;
        while (pos < section.len) {
            const end = mem.findScalarPos(u8, section, pos, 0) orelse section.len;
            try moved_strings.append(gpa, .{
                .input_offset = @intCast(pos),
                .output_offset = try table.add(gpa, section[pos..end]),
            });
            pos = end + 1;
        }
    }

    fn add(table: *StringTable, gpa: Allocator, string: []const u8) Allocator.Error!u32 {
        const bytes = &table.bytes;
        try bytes.ensureUnusedCapacity(gpa, string.len + 1);
        const gop = try table.offsets.getOrPutContextAdapted(
            gpa,
            string,
            @as(Adapter, .{ .bytes = bytes.items }),
            @as(Context, .{ .bytes = bytes.items }),
        );
        if (!gop.found_existing) {
            gop.key_ptr.* = @intCast(bytes.items.len);
            bytes.appendSliceAssumeCapacity(string);
            bytes.appendAssumeCapacity(0);
        }
        return gop.key_ptr.*;
    }
};

test StringTable {
    const gpa = std.testing.allocator;
    var table: StringTable = .{};
    defer table.deinit(gpa);
    var first: std.ArrayList(MovedString) = .empty;
    defer first.deinit(gpa);
    try table.addAll(gpa, "main\x00\x00int\x00", &first);
    var second: std.ArrayList(MovedString) = .empty;
    defer second.deinit(gpa);
    try table.addAll(gpa, "int\x00char\x00main\x00", &second);

    try std.testing.expectEqualStrings("main\x00\x00int\x00char\x00", table.bytes.items);
    try std.testing.expectEqual(6, MovedString.outputOffset(first.items, 6));
    try std.testing.expectEqual(6, MovedString.outputOffset(second.items, 0));
    try std.testing.expectEqual(12, MovedString.outputOffset(second.items, 6)); // inside of "char"
    try std.testing.expectEqual(0, MovedString.outputOffset(second.items, 9));
}
