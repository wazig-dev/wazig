//! Prints for each object file of a static library, or for one file, whether it asks for an executable stack.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});

    if (!std.mem.startsWith(u8, file, std.elf.ARMAG)) return print(&stdout.interface, file);
    var offset: usize = std.elf.ARMAG.len;
    while (offset < file.len) {
        const header: *const std.elf.ar_hdr = @ptrCast(file[offset..]);
        const contents = file[offset + @sizeOf(std.elf.ar_hdr) ..][0..try header.size()];
        if (std.mem.startsWith(u8, contents, std.elf.MAGIC)) try print(&stdout.interface, contents);
        offset = std.mem.alignForward(usize, offset + @sizeOf(std.elf.ar_hdr) + contents.len, 2);
    }
}

fn print(stdout: *std.Io.Writer, file: []const u8) !void {
    var reader: std.Io.Reader = .fixed(file);
    const header: std.elf.Header = try .read(&reader);
    const is_executable = if (header.type == .REL) note: {
        var shdrs = header.iterateSectionHeadersBuffer(file);
        shdrs.index = header.shstrndx;
        const names = file[@intCast((try shdrs.next()).?.sh_offset)..];
        shdrs.index = 0;
        while (try shdrs.next()) |shdr| {
            if (!std.mem.eql(u8, std.mem.sliceTo(names[shdr.sh_name..], 0), ".note.GNU-stack")) continue;
            if (shdr.sh_type != std.elf.SHT_PROGBITS or shdr.sh_size != 0) return error.InvalidNote;
            break :note shdr.sh_flags & std.elf.SHF_EXECINSTR != 0;
        }
        return stdout.writeAll("missing\n");
    } else segment: {
        var phdrs = header.iterateProgramHeadersBuffer(file);
        while (try phdrs.next()) |phdr| if (phdr.type == std.elf.PT.GNU_STACK) break :segment phdr.flags.X;
        return stdout.writeAll("missing\n");
    };
    try stdout.writeAll(if (is_executable) "executable\n" else "not executable\n");
}
