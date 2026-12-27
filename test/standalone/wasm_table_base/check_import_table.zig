const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .unlimited);
    if (bytes.len < 8 or
        !std.mem.eql(u8, bytes[0..4], &std.wasm.magic) or
        std.mem.readInt(u32, bytes[4..8], .little) != 1)
    {
        return error.InvalidWasm;
    }

    var pos: usize = 8;
    while (pos < bytes.len) {
        const section = bytes[pos];
        pos += 1;
        const size = try readUleb(bytes, &pos);
        const end = pos + size;
        if (section != @backingInt(std.wasm.Section.import)) {
            pos = end;
            continue;
        }

        const count = try readUleb(bytes, &pos);
        for (0..count) |_| {
            try skipName(bytes, &pos);
            try skipName(bytes, &pos);
            const kind = bytes[pos];
            pos += 1;
            if (kind != @backingInt(std.wasm.ExternalKind.table)) return error.UnexpectedImport;
            pos += 1;
            const flags = bytes[pos];
            pos += 1;
            if (flags & 1 != 0) return error.ImportedTableHasMaximum;
            _ = try readUleb(bytes, &pos);
        }
        return;
    }
    return error.MissingImportSection;
}

fn skipName(bytes: []const u8, pos: *usize) !void {
    const len = try readUleb(bytes, pos);
    pos.* += len;
    if (pos.* > bytes.len) return error.InvalidWasm;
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
