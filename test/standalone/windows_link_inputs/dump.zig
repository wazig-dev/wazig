//! Prints the resources of a Windows program, and what it imports from one DLL.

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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    const image: Image = .{ .data = data, .file = try .init(data, false) };
    const directories = image.file.getDataDirectories();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &stdout.interface;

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
        if (!std.mem.eql(u8, image.string(int(u32, imports, entry + 12)), args[2])) continue;
        const lookup = image.loaded(int(u32, imports, entry));
        var i: usize = 0;
        while (int(u64, lookup, i) != 0) : (i += 8) try names.append(arena, image.string(@intCast(int(u64, lookup, i) + 2)));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (names.items) |name| try w.print("{s}: {s}\n", .{ args[2], name });
    try w.flush();
}
