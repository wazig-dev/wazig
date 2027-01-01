//! Updates an object file several times with one compiler process, checks its relocations after each update, and
//! writes the last version to the path in the arguments.

const std = @import("std");
const Io = std.Io;

/// `use.zig` calls `entry`, and the stack trace of `callback` shows line 11 of this.
const source = sourceWith("1");
const source_with_other_number = sourceWith("2");

fn sourceWith(comptime number: []const u8) []const u8 {
    return
    \\threadlocal var last: u32 = 0;
    \\var calls: u32 = 0;
    \\noinline fn count(number: u32) u32 {
    \\    last = number;
    \\    calls +=
    ++ " " ++ number ++
        \\;
        \\    return last + calls;
        \\}
        \\extern fn callback() void;
        \\export fn entry(number: u32) u32 {
        \\    const result = count(number);
        \\    callback();
        \\    return result;
        \\}
        \\
    ;
}

/// Without a call, `entry` has fewer relocations.
const source_without_call =
    \\extern fn callback() void;
    \\export fn entry(number: u32) u32 {
    \\    callback();
    \\    return number;
    \\}
    \\
;

const source_with_more =
    source ++
    \\const Point = struct { x: u32, name: []const u8 };
    \\var point: Point = .{ .x = 1, .name = "point" };
    \\export fn other(number: u32) u32 {
    \\    point.x += count(number);
    \\    return point.x + @as(u32, @intCast(point.name.len));
    \\}
    \\
    ;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd: Io.Dir = .cwd();

    try cwd.deleteTree(io, "cache");
    _ = init.environ_map.swapRemove("ZIG_PROGRESS");
    var child = try std.process.spawn(io, .{
        .argv = &.{
            args[1],         "build-obj",   "object.zig",   "-target",            "x86_64-linux",
            "-fincremental", "-fno-llvm",   "-fnew-linker", "-fPIE",              "--zig-lib-dir",
            args[2],         "--cache-dir", "cache",        "--global-cache-dir", "cache",
            "--listen=-",
        },
        .environ_map = init.environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(io);
    var writer = child.stdin.?.writerStreaming(io, &.{});
    const client: std.zig.Client = .{ .in = undefined, .out = &writer.interface };
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);

    var object: []const u8 = undefined;
    for ([_][]const u8{
        source,
        source,
        source_without_call,
        source_with_more,
        source_with_other_number,
        source,
    }, 0..) |contents, i| {
        try cwd.writeFile(io, .{ .sub_path = "object.zig", .data = contents });
        // The compiler does not read the file again if the time stays the same.
        const file = try cwd.openFile(io, "object.zig", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(i * std.time.ns_per_s) } });

        try client.serveBodylessMessage(.update);
        object = try cwd.readFileAlloc(io, try waitForObject(arena, &reader.interface), arena, .unlimited);
        checkRelocations(object) catch |err| {
            std.debug.print("wrong object after update {d}\n", .{i});
            return err;
        };
    }
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = object });
}

fn waitForObject(arena: std.mem.Allocator, reader: *Io.Reader) ![]const u8 {
    while (true) {
        const header = try reader.takeStruct(std.zig.Server.Message.Header, .little);
        const body = try reader.readAlloc(arena, header.bytes_len);
        switch (header.tag) {
            .emit_digest => {
                const digest = body[@sizeOf(std.zig.Server.Message.EmitDigest)..][0..std.Build.Cache.bin_digest_len];
                return arena.print("cache/o/{s}/object.o", .{std.Build.Cache.binToHex(digest.*)});
            },
            .error_bundle => {
                const errors = try std.zig.Server.allocErrorBundle(arena, body);
                if (errors.errorMessageCount() > 0) return error.UnexpectedCompileError;
            },
            else => {},
        }
    }
}

/// GNU ld refuses relocations outside of a section, and expects that those of `.eh_frame` are in order. All linkers
/// expect that the relocation for a thread-local variable comes right before the one for the call that gets its address.
fn checkRelocations(object: []const u8) !void {
    const elf = std.elf;
    const ehdr: *align(1) const elf.Elf64.Ehdr = @ptrCast(object);
    const shdrs = @as([*]align(1) const elf.Elf64.Shdr, @ptrCast(object[@intCast(ehdr.shoff)..]))[0..ehdr.shnum];
    const names = object[@intCast(shdrs[ehdr.shstrndx].offset)..];
    var found_thread_local = false;
    for (shdrs) |*shdr| {
        if (shdr.type != .RELA) continue;
        const name = std.mem.sliceTo(names[shdr.name..], 0);
        const contents = object[@intCast(shdr.offset)..][0..@intCast(shdr.size)];
        const relas = std.mem.bytesAsSlice(elf.Elf64.Rela, contents);
        var last_offset: u64 = 0;
        for (relas, 0..) |rela, i| {
            if (rela.offset >= shdrs[shdr.info].size) return error.RelocationOutOfSection;
            if (std.mem.eql(u8, name, ".rela.eh_frame") and rela.offset < last_offset) return error.WrongOrderOfRelocations;
            last_offset = rela.offset;
            switch (@as(elf.R_X86_64, @fromBackingInt(rela.info.type))) {
                .TLSGD, .TLSLD => {
                    found_thread_local = true;
                    if (relas[i + 1].offset -% rela.offset > 8) return error.SeparatedRelocations;
                },
                else => {},
            }
        }
    }
    if (!found_thread_local) return error.MissingThreadLocalVariable;
}
