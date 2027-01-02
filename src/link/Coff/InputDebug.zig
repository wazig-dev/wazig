//! The debug information (DWARF) of input objects: of C and C++ code, Zig code from LLVM, and libraries.
//!
//! In each section of the image, one node has what comes from all objects, in the order in which they were
//! loaded. `Debug` can have more in the same section. Like there, everything that depends on the place of
//! something waits for `flush`, and nothing from here can import an extern.

/// The keys are the names of the sections.
sections: std.array_hash_map.Auto(Coff.String, Section),
/// An update can only add more of them.
parts: std.ArrayList(Part),
/// How many of `parts` were already read into the image.
num_read: usize,
relocs: std.MultiArrayList(Reloc),

pub const empty: InputDebug = .{
    .sections = .empty,
    .parts = .empty,
    .num_read = 0,
    .relocs = .empty,
};

const Section = struct {
    /// It is `.none` before `place`.
    ni: MappedFile.Node.Index.Optional,
    /// The size of all parts.
    size: u64,
};

/// A section of an input object.
pub const Part = struct {
    ioi: Coff.InputObject.Index,
    file_location: MappedFile.Node.FileLocation,
    section_index: u32,
    /// In the node of the section. Nothing is aligned, because a gap would not be valid DWARF.
    offset: u64,
    /// The relocations up to those of the next part belong to this one.
    first_reloc: u32,

    pub const Index = enum(u32) { _ };
};

pub const Reloc = struct {
    /// In the part.
    offset: u32,
    type: Type,
    target: Target,
    /// Without what is in the file, until that is read.
    addend: u64,

    pub const Type = enum {
        address32,
        address64,
        /// Of debug information or a thread-local variable.
        section_offset,

        fn size(@"type": Type) u32 {
            return switch (@"type") {
                .address32, .section_offset => 4,
                .address64 => 8,
            };
        }
    };

    pub const Target = union(enum) {
        /// It is not in the image, like a function that the image has from another object.
        none,
        part: Part.Index,
        symbol: Symbol.Index,
        /// Only debug information refers to this extern.
        global: Coff.String,
    };
};

pub fn deinit(input_debug: *InputDebug, gpa: std.mem.Allocator) void {
    input_debug.sections.deinit(gpa);
    input_debug.parts.deinit(gpa);
    input_debug.relocs.deinit(gpa);
    input_debug.* = undefined;
}

/// CodeView has other names, like `.debug$S`. It is for a PDB file, which this linker does not write. And
/// a program can have such a name for its own data, which it loads.
pub fn isDwarf(section_name: []const u8, flags: std.coff.SectionHeader.Flags) bool {
    return flags.MEM_DISCARDABLE and std.mem.startsWith(u8, section_name, ".debug_");
}

pub fn addPart(
    input_debug: *InputDebug,
    gpa: std.mem.Allocator,
    section_name: Coff.String,
    ioi: Coff.InputObject.Index,
    file_location: MappedFile.Node.FileLocation,
) std.mem.Allocator.Error!Part.Index {
    try input_debug.parts.ensureUnusedCapacity(gpa, 1);
    const gop = try input_debug.sections.getOrPutValue(gpa, section_name, .{ .ni = .none, .size = 0 });
    const part: Part.Index = @fromBackingInt(@intCast(input_debug.parts.items.len));
    input_debug.parts.appendAssumeCapacity(.{
        .ioi = ioi,
        .file_location = file_location,
        .section_index = @intCast(gop.index),
        .offset = gop.value_ptr.size,
        .first_reloc = undefined,
    });
    gop.value_ptr.size += file_location.size;
    return part;
}

/// The next `len` calls of `addReloc` are for `pi`. This has to be called for all parts, in their order.
pub fn startRelocs(
    input_debug: *InputDebug,
    gpa: std.mem.Allocator,
    pi: Part.Index,
    len: usize,
) std.mem.Allocator.Error!void {
    try input_debug.relocs.ensureUnusedCapacity(gpa, len);
    input_debug.parts.items[@backingInt(pi)].first_reloc = @intCast(input_debug.relocs.len);
}

/// Images are only for x86_64, see `Coff.create`. What DWARF does not need stays as it is in the file: wrong
/// debug information is no reason not to link a program.
pub fn addReloc(
    input_debug: *InputDebug,
    pi: Part.Index,
    offset: u32,
    coff_type: Coff.Reloc.Type,
    target: Reloc.Target,
    /// In addition to what is in the file.
    addend: u32,
) void {
    const @"type": Reloc.Type = switch (coff_type.AMD64) {
        .ADDR32 => .address32,
        .ADDR64 => .address64,
        .SECREL => .section_offset,
        else => return,
    };
    const size = input_debug.parts.items[@backingInt(pi)].file_location.size;
    if (@as(u64, offset) + @"type".size() > size) return;
    input_debug.relocs.appendAssumeCapacity(.{
        .offset = offset,
        .type = @"type",
        .target = target,
        .addend = addend,
    });
}

/// Makes space for all parts. Nothing that the program needs can be added after this.
pub fn place(input_debug: *InputDebug, coff: *Coff) Error!void {
    const gpa = coff.base.comp.gpa;
    const mf = &coff.mf;
    for (input_debug.sections.keys(), input_debug.sections.values()) |name, *section| {
        if (section.size == 0) continue;
        const shared_ni = sharedSection(coff, name);
        const ni = section.ni.unwrap() orelse ni: {
            const ni = try Debug.addNode(coff, shared_ni orelse try Debug.addSection(coff, name), .floating, .{});
            section.ni = .wrap(ni);
            break :ni ni;
        };
        const size = section.size + @as(u64, if (shared_ni == null) 0 else Debug.input_padding_size);
        _, const old_size = ni.location(mf).resolve(mf);
        if (size == old_size) continue;
        if (shared_ni == null) {
            const section_ni = ni.parent(mf).unwrap().?;
            const section_size = section_ni.alignment(mf).forward(size);
            _, const old_section_size = section_ni.location(mf).resolve(mf);
            if (section_size > old_section_size) try section_ni.growExact(gpa, mf, section_size);
            try section_ni.resized(gpa, mf);
        }
        try ni.resizeLeaf(gpa, mf, size);
    }
}

/// The section with this name if `Debug` generates a part of it.
fn sharedSection(coff: *Coff, name: Coff.String) ?MappedFile.Node.Index {
    const debug = if (coff.debug) |*debug| debug else return null;
    return debug.sections.get(Debug.sectionByName(name.toSlice(coff)) orelse return null);
}

/// The size of the contents of the section, or `null` if `Debug` fills all of its space.
pub fn sectionSize(input_debug: *const InputDebug, coff: *Coff, name: Coff.String) ?u64 {
    if (sharedSection(coff, name) != null) return null;
    return input_debug.sections.get(name).?.size;
}

/// Everything in the image must be at its final address, and all nodes at their final offsets.
pub fn flush(input_debug: *InputDebug, coff: *Coff) link.Error!void {
    try input_debug.readParts(coff);

    const endian = coff.targetEndian();
    const relocs = input_debug.relocs.slice();
    for (input_debug.parts.items, 0..) |*part, part_index| {
        const contents = input_debug.partContents(coff, part);
        // Two zeros end these lists, so a range that is not in the image starts and ends at 1 instead.
        const section_name = input_debug.sections.keys()[part.section_index].toSlice(coff);
        const no_value: u64 = for ([_][]const u8{ ".debug_ranges", ".debug_loc" }) |name| {
            if (std.mem.eql(u8, section_name, name)) break 1;
        } else 0;
        for (part.first_reloc..input_debug.relocsEnd(part_index)) |reloc_index| {
            const reloc = relocs.get(reloc_index);
            const value = if (input_debug.targetValue(coff, reloc)) |value| value +% reloc.addend else no_value;
            const bytes = contents[reloc.offset..][0..reloc.type.size()];
            switch (reloc.type) {
                .address32, .section_offset => Debug.update(
                    bytes,
                    &std.mem.toBytes(std.mem.nativeTo(u32, @truncate(value), endian)),
                ),
                .address64 => Debug.update(bytes, &std.mem.toBytes(std.mem.nativeTo(u64, value, endian))),
            }
        }
    }

    const debug = if (coff.debug) |*debug| debug else return;
    for (input_debug.sections.keys(), input_debug.sections.values()) |name, *section| {
        const ni = section.ni.unwrap() orelse continue;
        debug.finishInputs(coff, Debug.sectionByName(name.toSlice(coff)) orelse continue, ni, section.size);
    }
}

/// Reads the parts that are not in the image yet.
fn readParts(input_debug: *InputDebug, coff: *Coff) link.Error!void {
    const comp = coff.base.comp;
    const io = comp.io;
    // Most parts are in the same file as the one before.
    var opened: ?struct { path: std.Build.Cache.Path, file: Io.File } = null;
    defer if (opened) |o| o.file.close(io);
    while (input_debug.num_read < input_debug.parts.items.len) : (input_debug.num_read += 1) {
        const path = input_debug.parts.items[input_debug.num_read].ioi.path(coff);
        if (opened) |o| if (!o.path.eql(path)) {
            o.file.close(io);
            opened = null;
        };
        if (opened == null) opened = .{
            .path = path,
            .file = path.root_dir.handle.openFile(io, path.sub_path, .{}) catch |err| return failRead(coff, path, err),
        };
        input_debug.readPart(coff, opened.?.file, input_debug.num_read) catch |err| return failRead(coff, path, err);
    }
}

fn readPart(input_debug: *InputDebug, coff: *Coff, file: Io.File, part_index: usize) !void {
    const part = &input_debug.parts.items[part_index];
    const contents = input_debug.partContents(coff, part);
    if (contents.len == 0) return;
    var fr = file.reader(coff.base.comp.io, &.{});
    try fr.seekTo(part.file_location.offset);
    fr.interface.readSliceAll(contents) catch |err| switch (err) {
        error.ReadFailed => return fr.err.?,
        error.EndOfStream => |e| return e,
    };

    const relocs = input_debug.relocs.slice();
    for (part.first_reloc..input_debug.relocsEnd(part_index)) |reloc_index| {
        const bytes = contents[relocs.items(.offset)[reloc_index]..];
        relocs.items(.addend)[reloc_index] +%= switch (relocs.items(.type)[reloc_index]) {
            .address32, .section_offset => std.mem.readInt(u32, bytes[0..4], coff.targetEndian()),
            .address64 => std.mem.readInt(u64, bytes[0..8], coff.targetEndian()),
        };
    }
}

fn failRead(coff: *Coff, path: std.Build.Cache.Path, err: anyerror) link.Error {
    return switch (err) {
        error.Canceled => |e| e,
        else => coff.base.comp.link_diags.fail(
            "failed to read debug information from \"{f}\": {t}",
            .{ path.fmtEscapeString(), err },
        ),
    };
}

fn partContents(input_debug: *InputDebug, coff: *Coff, part: *const Part) []u8 {
    const ni = input_debug.sections.values()[part.section_index].ni.unwrap() orelse return &.{};
    return ni.slice(&coff.mf)[@intCast(part.offset)..][0..@intCast(part.file_location.size)];
}

fn relocsEnd(input_debug: *const InputDebug, part_index: usize) usize {
    const parts = input_debug.parts.items;
    return if (part_index + 1 < parts.len) parts[part_index + 1].first_reloc else input_debug.relocs.len;
}

/// Returns `null` if the target is not in the image.
fn targetValue(input_debug: *InputDebug, coff: *Coff, reloc: Reloc) ?u64 {
    const si = switch (reloc.target) {
        .none => return null,
        .part => |pi| {
            const part = &input_debug.parts.items[@backingInt(pi)];
            const ni = input_debug.sections.values()[part.section_index].ni.unwrap() orelse return null;
            return Debug.sectionOffset(coff, ni) + part.offset;
        },
        .symbol => |si| si,
        .global => |name| (coff.globals.get(name) orelse return null).si,
    };
    const sym = si.get(coff);
    if (sym.ni == .none) return if (sym.section_number == .ABSOLUTE) sym.rva else null;
    return switch (reloc.type) {
        .address32, .address64 => Debug.symbolValue(coff, si),
        .section_offset => coff.computeSymbolSectionOffset(sym, .pseudo),
    };
}

const Coff = @import("../Coff.zig");
const Debug = @import("Debug.zig");
const Error = link.Error || error{MappedFileIo};
const InputDebug = @This();
const Io = std.Io;
const link = @import("../../link.zig");
const MappedFile = link.MappedFile;
const std = @import("std");
const Symbol = Coff.Symbol;
