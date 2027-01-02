//! Prints the resources of a Windows program, and what it imports from one DLL. Or prints what a DLL exports,
//! and checks its tables of base relocations and exceptions, and what its DWARF information says about `add`.
//! Or prints what the DWARF information of a DLL says about some of its functions. Or prints whether a DLL has
//! an import table. Or prints what the exception table of a program says about saved registers.

const std = @import("std");
const coff = std.coff;

const Image = struct {
    data: []const u8,
    file: coff.Coff,

    fn loaded(image: Image, rva: u32) []const u8 {
        for (image.file.getSectionHeaders()) |header| {
            if (rva < header.virtual_address or rva - header.virtual_address >= header.size_of_raw_data) continue;
            return image.data[header.pointer_to_raw_data..][0..header.size_of_raw_data][rva - header.virtual_address ..];
        }
        std.debug.panic("no section has the address 0x{x}", .{rva});
    }

    fn string(image: Image, rva: u32) []const u8 {
        return std.mem.sliceTo(image.loaded(rva), 0);
    }
};

fn int(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn printTable(image: Image, resources: []const u8, offset: u32, prefix: []const u8, depth: u32, arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    const entries_len = @as(u32, int(u16, resources, offset + 12)) + int(u16, resources, offset + 14);
    for (0..entries_len) |i| {
        const entry = offset + 16 + 8 * i;
        const id = int(u32, resources, entry);
        const target = int(u32, resources, entry + 4);
        const has_name = id >> 31 != 0;
        const name = if (has_name) name: {
            const name_offset = id & 0x7fff_ffff;
            const units = try arena.alloc(u16, int(u16, resources, name_offset));
            for (units, 0..) |*unit, k| unit.* = int(u16, resources, name_offset + 2 + 2 * k);
            break :name try std.fmt.allocPrint(arena, "{s}\"{f}\"", .{ prefix, std.unicode.fmtUtf16Le(units) });
        } else try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, id });
        const is_table = target >> 31 != 0;
        if (is_table != (depth < 2)) return error.InvalidDepth;
        if (is_table) {
            try printTable(image, resources, target & 0x7fff_ffff, try std.fmt.allocPrint(arena, "{s} ", .{name}), depth + 1, arena, w);
        } else {
            const data = image.loaded(int(u32, resources, target))[0..int(u32, resources, target + 4)];
            try w.print("{s}: {s}\n", .{ name, data });
        }
    }
}

fn printLibrary(image: Image, arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    const directories = image.file.getDataDirectories();
    const exports = image.loaded(directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.EXPORT)].virtual_address);
    const names = image.loaded(int(u32, exports, 32));
    try w.writeAll("exports:");
    for (0..int(u32, exports, 24)) |i| {
        const name = image.string(int(u32, names, 4 * i));
        // The standard library exports the others.
        for ([_][]const u8{ "add", "answer", "remainder", "zero" }) |known| {
            if (std.mem.eql(u8, name, known)) try w.print(" {s}", .{name});
        }
    }

    const image_base = image.file.getImageBase();
    const size_of_image = image.file.getOptionalHeader64().size_of_image;
    const relocations = directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.BASERELOC)];
    if (relocations.size == 0) return error.NoBaseRelocations;
    const blocks = image.loaded(relocations.virtual_address)[0..relocations.size];
    var relocations_len: usize = 0;
    var block: usize = 0;
    while (block < blocks.len) {
        const block_end = block + int(u32, blocks, block + 4);
        if (block_end < block + 8 or block_end % 4 != 0) return error.InvalidBaseRelocation;
        defer block = block_end;
        var entry = block + 8;
        while (entry < block_end) : (entry += 2) {
            const relocation: coff.BaseRelocation = @bitCast(int(u16, blocks, entry));
            if (relocation.type == .ABSOLUTE) continue;
            if (relocation.type != .DIR64) return error.InvalidBaseRelocation;
            if (isDebugInfo(image, int(u32, blocks, block))) return error.RelocatedDebugInfo;
            const address = int(u64, image.loaded(int(u32, blocks, block) + relocation.offset), 0);
            if (address < image_base or address - image_base >= size_of_image) return error.InvalidBaseRelocation;
            relocations_len += 1;
        }
    }
    if (relocations_len == 0) return error.NoBaseRelocations;
    try w.writeAll("\nbase relocations: valid\n");

    _ = try checkExceptions(image);
    try w.writeAll("exception table: valid\n");
    try printSymbols(image, &.{"add"}, arena, w);
}

fn isDebugInfo(image: Image, rva: u32) bool {
    for (image.file.getSectionHeaders()) |header| {
        if (rva < header.virtual_address or rva - header.virtual_address >= header.virtual_size) continue;
        return header.flags.MEM_DISCARDABLE;
    }
    return false;
}

/// Returns the address of something that a DLL exports.
fn findExport(image: Image, wanted: []const u8) !u64 {
    const directories = image.file.getDataDirectories();
    const exports = image.loaded(directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.EXPORT)].virtual_address);
    const names = image.loaded(int(u32, exports, 32));
    for (0..int(u32, exports, 24)) |i| {
        if (!std.mem.eql(u8, image.string(int(u32, names, 4 * i)), wanted)) continue;
        const ordinal = int(u16, image.loaded(int(u32, exports, 36)), 2 * i);
        return image.file.getImageBase() + int(u32, image.loaded(int(u32, exports, 28)), 4 * @as(usize, ordinal));
    }
    return error.NoExport;
}

/// Prints what is at the addresses of these exports: functions, and their lines. `*` is for a variable with the
/// address of a function. This finds the sections like `std.debug.SelfInfo`.
fn printSymbols(image: Image, names: []const []const u8, arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    const Dwarf = std.debug.Dwarf;
    if (image.file.getSectionByName(".debug_info") == null) return w.writeAll("no DWARF information\n");
    var sections: Dwarf.SectionArray = @splat(null);
    inline for (@typeInfo(Dwarf.Section.Id).@"enum".field_names, &sections) |name, *section| {
        if (image.file.getSectionByName("." ++ name)) |header| {
            if (!header.flags.MEM_DISCARDABLE) return error.LoadedDebugInfo;
            section.* = .{ .data = image.file.getSectionData(header), .owned = false };
        }
    }
    var dwarf: Dwarf = .{ .sections = sections };
    try dwarf.open(arena, .little);
    var symbols: std.ArrayList(std.debug.Symbol) = .empty;
    for (names) |name| {
        const address = if (std.mem.cutPrefix(u8, name, "*")) |variable|
            int(u64, image.loaded(@intCast(try findExport(image, variable) - image.file.getImageBase())), 0)
        else
            try findExport(image, name);
        try dwarf.getSymbols(arena, arena, .little, address, false, &symbols);
    }
    for (symbols.items) |symbol| {
        const location = symbol.source_location orelse return error.NoLine;
        const file_name = std.fs.path.basename(location.file_name);
        try w.print("{s} is at {s}:{d}\n", .{ symbol.name orelse "?", file_name, location.line });
    }
}

/// Returns whether there is a function that saves `xmm6` to `xmm15`.
fn checkExceptions(image: Image) !bool {
    const exceptions = image.file.getDataDirectories()[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.EXCEPTION)];
    if (exceptions.size == 0 or exceptions.size % 12 != 0) return error.NoExceptionTable;
    const functions = image.loaded(exceptions.virtual_address)[0..exceptions.size];
    var saves_vectors = false;
    var end: u32 = 0;
    var function: usize = 0;
    while (function < functions.len) : (function += 12) {
        const start = int(u32, functions, function);
        if (start < end) return error.InvalidExceptionTable;
        end = int(u32, functions, function + 4);
        if (end <= start) return error.InvalidExceptionTable;
        const info = image.loaded(int(u32, functions, function + 8));
        const version = info[0] & 7;
        if (version != 1) return error.InvalidExceptionTable;

        const codes = info[4..][0 .. 2 * @as(usize, info[2])];
        var vectors: usize = 0;
        var code: usize = 0;
        while (code < codes.len) {
            const op = codes[code + 1] & 15;
            const op_info = codes[code + 1] >> 4;
            code += switch (op) {
                0, 2, 3, 10 => 2,
                1 => if (op_info == 0) 4 else 6,
                4 => 4,
                5, 9 => 6,
                8 => len: {
                    vectors += 1;
                    break :len 4;
                },
                else => return error.InvalidUnwindInformation,
            };
        }
        if (vectors == 10) saves_vectors = true;
    }
    return saves_vectors;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .unlimited);
    const image: Image = .{ .data = data, .file = try .init(data, false) };
    const directories = image.file.getDataDirectories();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &stdout.interface;

    if (std.mem.eql(u8, args[1], "library")) {
        try printLibrary(image, arena, w);
        return w.flush();
    }

    if (std.mem.eql(u8, args[1], "symbols")) {
        try printSymbols(image, args[3..], arena, w);
        return w.flush();
    }

    if (std.mem.eql(u8, args[1], "unwind")) {
        try w.print("exception table: valid\nsaved vector registers: {s}\n", .{if (try checkExceptions(image)) "yes" else "no"});
        return w.flush();
    }

    if (std.mem.eql(u8, args[1], "imports")) {
        const imports = directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.IMPORT)];
        // An empty table only has the entry that ends it.
        if (imports.size != 0) _ = image.loaded(imports.virtual_address)[0..@sizeOf(coff.ImportDirectoryEntry)];
        try w.print("import table: {s}\n", .{if (imports.size != 0) "yes" else "no"});
        return w.flush();
    }

    const resources = directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.RESOURCE)];
    const section = image.file.getSectionByName(".rsrc");
    if ((section != null) != (resources.size != 0)) return error.InvalidResourceDirectory;
    if (section) |header| {
        if (header.virtual_address != resources.virtual_address) return error.InvalidResourceDirectory;
        if (header.flags.MEM_WRITE) return error.WritableResources;
        try printTable(image, image.loaded(resources.virtual_address), 0, "", 0, arena, w);
    }

    var names: std.ArrayList([]const u8) = .empty;
    const imports = image.loaded(directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.IMPORT)].virtual_address);
    var entry: usize = 0;
    while (int(u32, imports, entry + 12) != 0) : (entry += 20) {
        if (!std.mem.eql(u8, image.string(int(u32, imports, entry + 12)), args[3])) continue;
        const lookup = image.loaded(int(u32, imports, entry));
        var i: usize = 0;
        while (int(u64, lookup, i) != 0) : (i += 8) try names.append(arena, image.string(@intCast(int(u64, lookup, i) + 2)));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (names.items) |name| try w.print("{s}: {s}\n", .{ args[3], name });
    try w.flush();
}
