const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .unlimited);
    const expected_module = if (args.len > 2) args[2] else "env";
    const expected_name = if (args.len > 3) args[3] else "g_missing";
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], &std.wasm.magic)) return error.InvalidWasm;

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
            const module = try readName(bytes, &pos);
            const name = try readName(bytes, &pos);
            const kind: std.wasm.ExternalKind = @fromBackingInt(@intCast(bytes[pos]));
            pos += 1;
            if (kind == .function and
                std.mem.eql(u8, module, expected_module) and
                std.mem.eql(u8, name, expected_name)) return;
            try skipDescriptor(bytes, &pos, kind);
        }
        return error.MissingFunctionImport;
    }
    return error.MissingImportSection;
}

fn skipDescriptor(bytes: []const u8, pos: *usize, kind: std.wasm.ExternalKind) !void {
    switch (kind) {
        .function => _ = try readUleb(bytes, pos),
        .table => {
            pos.* += 1;
            try skipLimits(bytes, pos);
        },
        .memory => try skipLimits(bytes, pos),
        .global => pos.* += 2,
        .tag => {
            pos.* += 1;
            _ = try readUleb(bytes, pos);
        },
    }
}

fn skipLimits(bytes: []const u8, pos: *usize) !void {
    const flags = bytes[pos.*];
    pos.* += 1;
    _ = try readUleb(bytes, pos);
    if (flags & 1 != 0) _ = try readUleb(bytes, pos);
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
