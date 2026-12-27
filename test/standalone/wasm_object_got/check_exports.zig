const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .unlimited);
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], &std.wasm.magic)) return error.InvalidWasm;

    var exports: std.StringHashMapUnmanaged(std.wasm.ExternalKind) = .empty;
    var pos: usize = 8;
    while (pos < bytes.len) {
        const section = bytes[pos];
        pos += 1;
        const size = try readUleb(bytes, &pos);
        const end = pos + size;
        if (section != @backingInt(std.wasm.Section.@"export")) {
            pos = end;
            continue;
        }
        const count = try readUleb(bytes, &pos);
        for (0..count) |_| {
            const name = try readName(bytes, &pos);
            const kind: std.wasm.ExternalKind = @fromBackingInt(@intCast(bytes[pos]));
            pos += 1;
            _ = try readUleb(bytes, &pos);
            try exports.put(init.arena.allocator(), name, kind);
        }
        break;
    }

    for (args[2..]) |arg| {
        const absent = arg[0] == '!';
        const spec = if (absent) arg[1..] else arg;
        const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return error.InvalidArgument;
        const expected_kind: std.wasm.ExternalKind = if (std.mem.eql(u8, spec[0..colon], "function"))
            .function
        else if (std.mem.eql(u8, spec[0..colon], "global"))
            .global
        else
            return error.InvalidArgument;
        const actual = exports.get(spec[colon + 1 ..]);
        if (absent) {
            if (actual != null) return error.UnexpectedExport;
        } else if (actual == null or actual.? != expected_kind) {
            return error.MissingExport;
        }
    }
}

fn readName(bytes: []const u8, pos: *usize) ![]const u8 {
    const len = try readUleb(bytes, pos);
    const result = bytes[pos.*..][0..len];
    pos.* += len;
    return result;
}

fn readUleb(bytes: []const u8, pos: *usize) !usize {
    var result: usize = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) : (shift += 7) {
        const byte = bytes[pos.*];
        pos.* += 1;
        result |= @as(usize, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return result;
    }
    return error.InvalidWasm;
}
