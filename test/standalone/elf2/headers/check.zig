//! Checks that Linux before 5.18 and QEMU 8 find the program headers, too. They do not look for the segment which
//! contains them.
//!
//! Also checks that GNU strip and objcopy keep the segments for thread-local variables and for RELRO, and the hash
//! table for the dynamic linker. They make new program headers from the sections, and only keep what is in a section.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    var reader: std.Io.Reader = .fixed(file);
    const header: std.elf.Header = try .read(&reader);
    var expected: ?u64 = null;
    var linux: ?u64 = null;
    var qemu: u64 = std.math.maxInt(u64);
    var end: u64 = 0;
    var phdrs = header.iterateProgramHeadersBuffer(file);
    while (try phdrs.next()) |phdr| switch (phdr.type) {
        .PHDR => expected = phdr.vaddr,
        .LOAD => {
            if (phdr.vaddr < end) return error.WrongOrderOfSegments;
            end = phdr.vaddr + phdr.memsz;
            if (linux == null) linux = phdr.vaddr -% phdr.offset +% header.phoff;
            qemu = @min(qemu, phdr.vaddr + header.phoff);
        },
        .TLS, std.elf.PT.GNU_RELRO => if (phdr.memsz > 0) try checkBounds(&header, file, phdr),
        else => {},
    };
    var shdrs = header.iterateSectionHeadersBuffer(file);
    while (try shdrs.next()) |shdr| if (shdr.sh_type == std.elf.SHT_HASH) {
        const table = file[@intCast(shdr.sh_offset)..];
        const nbucket: u64 = std.mem.readInt(u32, table[0..4], header.endian);
        const nchain: u64 = std.mem.readInt(u32, table[4..8], header.endian);
        if (shdr.sh_size != 4 * (2 + nbucket + nchain)) {
            std.debug.print("size of .hash: {d}, buckets: {d}, chains: {d}\n", .{ shdr.sh_size, nbucket, nchain });
            return error.UnexpectedSizeOfHashTable;
        }
    };
    if (linux.? != expected.? or qemu != expected.?) {
        std.debug.print("expected 0x{x}, Linux finds 0x{x}, QEMU finds 0x{x}\n", .{ expected.?, linux.?, qemu });
        return error.UnexpectedAddress;
    }
}

fn checkBounds(header: *const std.elf.Header, file: []const u8, phdr: std.elf.Elf64.Phdr) !void {
    const phdr_end = phdr.vaddr + phdr.memsz;
    var start: u64 = std.math.maxInt(u64);
    var end: u64 = 0;
    var size: u64 = 0;
    var shdrs = header.iterateSectionHeadersBuffer(file);
    while (try shdrs.next()) |shdr| {
        if (shdr.sh_flags & std.elf.SHF_ALLOC == 0 or shdr.sh_size == 0) continue;
        if (shdr.sh_addr < phdr.vaddr or shdr.sh_addr >= phdr_end) continue;
        start = @min(start, shdr.sh_addr);
        end = @max(end, shdr.sh_addr + shdr.sh_size);
        size += shdr.sh_size;
    }
    if (start != phdr.vaddr or end != phdr_end or
        (phdr.type == .TLS and size != phdr.memsz)) // gaps would count as zeros at the end
    {
        std.debug.print("segment 0x{x} to 0x{x}, sections 0x{x} to 0x{x} with 0x{x} bytes\n", .{
            phdr.vaddr, phdr_end, start, end, size,
        });
        return error.UnexpectedBounds;
    }
}
