//! Checks which functions an ELF file has. A `-` before the name means that it must not have the function.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .unlimited);
    const names = try symbolNames(file);

    var ok = true;
    for (args[2..]) |arg| {
        const unwanted = std.mem.startsWith(u8, arg, "-");
        const name = if (unwanted) arg[1..] else arg;
        const with_zeros = try std.fmt.allocPrint(init.arena.allocator(), "\x00{s}\x00", .{name});
        const found = std.mem.find(u8, names, with_zeros) != null;
        if (found != unwanted) continue;
        std.debug.print("{s} {s} '{s}'\n", .{ args[1], if (unwanted) "has" else "doesn't have", name });
        ok = false;
    }
    if (!ok) return error.WrongFunctions;
}

/// The string table for the symbols.
fn symbolNames(file: []const u8) ![]const u8 {
    var reader: std.Io.Reader = .fixed(file);
    const header: std.elf.Header = try .read(&reader);
    var sections = header.iterateSectionHeadersBuffer(file);
    const index = while (try sections.next()) |section| {
        if (section.sh_type == std.elf.SHT_SYMTAB) break section.sh_link;
    } else return error.NoSymbols;
    sections.index = index;
    const strings = (try sections.next()) orelse return error.NoSymbols;
    return file[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
}
