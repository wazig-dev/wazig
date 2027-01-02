const std = @import("std");
const macho = std.macho;

/// A symbol of the program, the name in the debug info, and the first line of the function.
const functions = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
    .{ "_library", "library", "library.zig", "export fn library(x: c_int) c_int {" },
    .{ "_library_c", "library_c", "library.c", "int library_c(int x) {" },
    .{ "_object", "object", "object.zig", "export fn object(x: c_int) c_int {" },
    .{ "_object.increment", "increment", "object.zig", "fn increment() c_int {" },
    .{ "_object_c", "object_c", "object.c", "int object_c(int x) {" },
    .{ "_increment", "increment", "object.c", "static int increment(void) {" },
    .{ "_main", "main", "main.c", "int main(void) {" },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const arch = std.meta.stringToEnum(std.Target.Cpu.Arch, args[1]).?;

    var app: std.debug.MachOFile = try .load(arena, init.io, args[2], arch);
    inline for (functions) |function| {
        const symbol, const name, const file_name, const first_line = function;
        const source = @embedFile(file_name);
        const line = 1 + std.mem.count(u8, source[0..std.mem.find(u8, source, first_line).?], "\n");
        const address = for (app.symbols) |other| {
            if (std.mem.eql(u8, std.mem.sliceTo(app.strings[other.strx..], 0), symbol)) break other.addr;
        } else return fail("{s} has no symbol {s}", .{ args[2], symbol });

        const dwarf, const object_address = app.getDwarfForAddress(arena, init.io, address) catch |err|
            return fail("no debug info for {s}: {t}", .{ symbol, err });
        var found: std.ArrayList(std.debug.Symbol) = .empty;
        dwarf.getSymbols(arena, arena, .little, object_address, false, &found) catch |err|
            return fail("wrong debug info for {s}: {t}", .{ symbol, err });
        const found_name = found.items[0].name orelse "nothing";
        const location = found.items[0].source_location orelse return fail("no line for {s}", .{symbol});
        if (!std.mem.eql(u8, found_name, name) or location.line != line or
            !std.mem.eql(u8, std.fs.path.basename(location.file_name), file_name))
        {
            return fail("{s} is {s} at {s}:{d}, not {s}:{d}", .{
                symbol, found_name, location.file_name, location.line, file_name, line,
            });
        }
    }

    try checkObjectTimes(try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .unlimited));
    try checkRelocations(try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], arena, .unlimited));
}

/// All objects are in the cache. With their time, the program would be different after the cache was empty.
fn checkObjectTimes(app: []const u8) !void {
    const header = std.mem.bytesToValue(macho.mach_header_64, app[0..@sizeOf(macho.mach_header_64)]);
    var commands: macho.LoadCommandIterator = try .init(&header, app[@sizeOf(macho.mach_header_64)..]);
    const symtab = while (try commands.next()) |command| {
        if (command.hdr.cmd == .SYMTAB) break command.cast(macho.symtab_command).?;
    } else unreachable;
    const symbols: []align(1) const macho.nlist_64 =
        @ptrCast(app[symtab.symoff..][0 .. symtab.nsyms * @sizeOf(macho.nlist_64)]);
    var count: usize = 0;
    for (symbols) |symbol| {
        if (symbol.n_type.stab != .oso) continue;
        if (symbol.n_value != 0) return fail("an object has the time {d}", .{symbol.n_value});
        count += 1;
    }
    if (count < 3) return fail("only {d} objects in the debug map", .{count});
}

/// `dsymutil` needs a relocation for every address in debug info. Other programs ignore these, so the
/// address within the object must be there already.
fn checkRelocations(object: []const u8) !void {
    const header = std.mem.bytesToValue(macho.mach_header_64, object[0..@sizeOf(macho.mach_header_64)]);
    var commands: macho.LoadCommandIterator = try .init(&header, object[@sizeOf(macho.mach_header_64)..]);
    const segment = while (try commands.next()) |command| {
        if (command.hdr.cmd == .SEGMENT_64) break command;
    } else unreachable;
    const sections = segment.getSections();
    for ([_][]const u8{ "__debug_aranges", "__debug_info", "__debug_line", "__debug_rnglists" }) |name| {
        const section = for (sections) |section| {
            if (std.mem.eql(u8, section.sectName(), name)) break section;
        } else return fail("no {s}", .{name});
        if (section.nreloc == 0) return fail("no relocations in {s}", .{name});
        const relocations: []align(1) const macho.relocation_info =
            @ptrCast(object[section.reloff..][0 .. section.nreloc * @sizeOf(macho.relocation_info)]);
        for (relocations) |relocation| {
            const offset = section.offset + @as(usize, @intCast(relocation.r_address));
            const address = std.mem.readInt(u64, object[offset..][0..8], .little);
            if (relocation.r_length != 3 or relocation.r_pcrel != 0 or relocation.r_type != 0)
                return fail("wrong relocation in {s}", .{name});
            if (relocation.r_extern == 1) continue; // Something that is not in this object.
            const target = sections[relocation.r_symbolnum - 1];
            if (address < target.addr or address > target.addr + target.size)
                return fail("0x{x} in {s} is not in {s}", .{ address, name, target.sectName() });
        }
    }
}

fn fail(comptime format: []const u8, args: anytype) error{TestFailed} {
    std.debug.print(format ++ "\n", args);
    return error.TestFailed;
}
