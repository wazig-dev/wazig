//! Checks that Linux before 5.18 and QEMU 8 find the program headers, too. They do not look for the segment which
//! contains them.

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
        else => {},
    };
    if (linux.? != expected.? or qemu != expected.?) {
        std.debug.print("expected 0x{x}, Linux finds 0x{x}, QEMU finds 0x{x}\n", .{ expected.?, linux.?, qemu });
        return error.UnexpectedAddress;
    }
}
