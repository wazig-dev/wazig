//! check code <file> <export> <bytes in hex>...   The function has these bytes, in this order.
//! check names <file> <name>...                   The `name` section has these functions.
//! check size <own file> <file of wasm-ld>        No calls have padding in the file of wasm-ld, and ours is at
//!                                                most 1% larger.
//! check lines <file>                             Binaryen can read the line numbers.

const std = @import("std");
const Reader = std.Io.Reader;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .unlimited);

    if (std.mem.eql(u8, args[1], "code")) {
        const code = try exportedCode(arena, bytes, args[3]);
        var pos: usize = 0;
        for (args[4..]) |hex| {
            const pattern = try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
            const found = std.mem.findPos(u8, code, pos, pattern) orelse
                fail("{s} has no {s} at the right place: {x}", .{ args[3], hex, code });
            pos = found + pattern.len;
        }
    } else if (std.mem.eql(u8, args[1], "names")) {
        const names = try functionNames(arena, bytes);
        for (args[3..]) |name| {
            for (names) |other| {
                if (std.mem.eql(u8, name, other)) break;
            } else fail("no function has the name {s}", .{name});
        }
    } else if (std.mem.eql(u8, args[1], "lines")) {
        try checkLines(bytes);
    } else {
        const other = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], arena, .unlimited);
        for (0..other.len - 6) |i| {
            // The code of `call 1` to `call 127` with padding
            if (other[i] == 0x10 and other[i + 1] >= 0x80 and std.mem.eql(u8, other[i + 2 ..][0..4], &.{ 0x80, 0x80, 0x80, 0 }))
                fail("a call has padding", .{});
        }
        if (bytes.len * 100 > other.len * 101) fail("{d} bytes, but {d} with wasm-ld", .{ bytes.len, other.len });
    }
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}

/// Returns the contents of the section, or null if there is none.
fn findSection(bytes: []const u8, id: std.wasm.Section, name: []const u8) !?Reader {
    var r: Reader = .fixed(bytes);
    try r.discardAll(8);
    while (r.seek < r.end) {
        const section: std.wasm.Section = @fromBackingInt(@intCast(try r.takeByte()));
        var contents: Reader = .fixed(try r.take(try r.takeLeb128(u32)));
        if (section != id) continue;
        if (id != .custom or std.mem.eql(u8, name, try takeName(&contents))) return contents;
    }
    return null;
}

fn takeName(r: *Reader) ![]const u8 {
    return r.take(try r.takeLeb128(u32));
}

fn exportedCode(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) ![]const u8 {
    var exports = (try findSection(bytes, .@"export", "")) orelse return error.NoExports;
    const function = for (0..try exports.takeLeb128(u32)) |_| {
        const export_name = try takeName(&exports);
        const kind = try exports.takeByte();
        const index = try exports.takeLeb128(u32);
        if (kind == 0 and std.mem.eql(u8, name, export_name)) break index;
    } else return error.ExportNotFound;

    var code = (try findSection(bytes, .code, "")) orelse return error.NoCode;
    const bodies = try arena.alloc([]const u8, try code.takeLeb128(u32));
    for (bodies) |*body| body.* = try code.take(try code.takeLeb128(u32));
    return bodies[function]; // The programs import no functions.
}

/// Binaryen reads the operand of `DW_LNE_set_discriminator` as an address, and everything after it at the
/// wrong place.
fn checkLines(bytes: []const u8) !void {
    const LNS = std.dwarf.LNS;
    const LNE = std.dwarf.LNE;
    var tables = (try findSection(bytes, .custom, ".debug_line")) orelse return error.NoLines;
    var rows: usize = 0;
    while (tables.seek < tables.end) {
        var r: Reader = .fixed(try tables.take(try tables.takeInt(u32, .little)));
        const version = try r.takeInt(u16, .little);
        if (version != 4) fail("line numbers of DWARF {d}", .{version});
        const header_len = try r.takeInt(u32, .little);
        const program_start = r.seek + header_len;
        try r.discardAll(5); // up to `line_range`
        const opcode_base = try r.takeByte();
        const operand_counts = try r.take(opcode_base - 1);
        r.seek = program_start;
        while (r.seek < r.end) {
            const opcode = try r.takeByte();
            if (opcode >= opcode_base) {
                rows += 1;
            } else if (opcode == LNS.extended_op) {
                const extended = try r.take(try r.takeLeb128(u32));
                if (extended[0] == LNE.set_discriminator) fail("a line has a discriminator", .{});
            } else if (opcode == LNS.fixed_advance_pc) {
                try r.discardAll(2);
            } else for (0..operand_counts[opcode - 1]) |_| {
                while (try r.takeByte() >= 0x80) {}
            }
        }
    }
    if (rows == 0) return error.NoLines;
}

fn functionNames(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var section = (try findSection(bytes, .custom, "name")) orelse return error.NoNames;
    while (section.seek < section.end) {
        const id = try section.takeByte();
        var r: Reader = .fixed(try section.take(try section.takeLeb128(u32)));
        if (id != 1) continue;
        const names = try arena.alloc([]const u8, try r.takeLeb128(u32));
        for (names) |*name| {
            _ = try r.takeLeb128(u32);
            name.* = try takeName(&r);
        }
        return names;
    }
    return error.NoNames;
}
