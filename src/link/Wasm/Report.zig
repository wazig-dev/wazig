//! What the options `--trace`, `--trace-symbol`, `--why-extract`, and `--Map` show, as in `wasm-ld`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Path = std.Build.Cache.Path;

const link = @import("../../link.zig");
const Wasm = @import("../Wasm.zig");
const Lto = @import("Lto.zig");

/// A member of a static library that is linked.
pub const Extraction = struct {
    /// Index into `Wasm.lazy_members`.
    member: u32,
    symbol: Wasm.String,
    reason: Reason,
};

pub const Reason = union(enum) {
    option: []const u8,
    file: File,
};

pub const File = union(enum) {
    zcu,
    linker,
    object: Wasm.ObjectIndex,
    bitcode: Lto.File.Index,
    /// Index into `Wasm.lazy_members`.
    member: u32,
    /// Index into `Wasm.stub_libraries`.
    stub_library: u32,

    fn fmt(file: File, wasm: *const Wasm) Formatter {
        return .{ .file = file, .wasm = wasm };
    }

    const Formatter = struct {
        file: File,
        wasm: *const Wasm,

        pub fn format(formatter: Formatter, w: *Io.Writer) Io.Writer.Error!void {
            const wasm = formatter.wasm;
            const path, const member_name: ?[]const u8 = switch (formatter.file) {
                .zcu => return w.writeAll("<zig>"),
                .linker => return w.writeAll("<internal>"),
                .object => |index| .{ index.ptr(wasm).path, index.ptr(wasm).archive_member_name.slice(wasm) },
                .bitcode => |index| .{ index.ptr(&wasm.lto).path, index.ptr(&wasm.lto).member_name },
                .member => |index| .{ wasm.lazy_members.items[index].path, wasm.lazy_members.items[index].name },
                .stub_library => |index| .{ wasm.stub_libraries.items[index].path, null },
            };
            try w.print("{f}", .{path});
            if (member_name) |name| try w.print("({s})", .{std.fs.path.basename(name)});
        }
    };

    /// The first file that needs a symbol that nothing defines yet.
    pub fn ofReference(wasm: *const Wasm, name: Wasm.String) File {
        inline for (.{
            &wasm.object_function_imports,
            &wasm.object_data_imports,
            &wasm.object_global_imports,
            &wasm.object_tag_imports,
            &wasm.object_table_imports,
        }, 0..) |imports, i| if (imports.getPtr(name)) |import| {
            // A weak reference to a function or a variable does not link a member of a library.
            const is_weak = i < 2 and import.flags.binding == .weak;
            if (!is_weak) switch (import.source_location.unpack(wasm)) {
                .object_index => |object| return .{ .object = object },
                else => {},
            };
        };
        for (wasm.lto.linked.items) |index| {
            for (index.ptr(&wasm.lto).symbols) |symbol| {
                if (symbol.name == name and !symbol.flags.weak) return .{ .bitcode = index };
            }
        }
        return if (wasm.zcu_undefined.contains(name)) .zcu else .linker;
    }
};

/// Shows how symbols were resolved.
pub fn writeSymbols(wasm: *Wasm) link.Error!void {
    const options = &wasm.options;
    if (!options.trace and options.trace_symbols.len == 0 and options.why_extract == null) return;
    var text: Io.Writer.Allocating = .init(wasm.base.comp.gpa);
    defer text.deinit();

    traceInputs(wasm, &text.writer) catch return error.OutOfMemory;
    if (text.written().len != 0) try writeFile(wasm, "-", text.written());

    const path = options.why_extract orelse return;
    text.clearRetainingCapacity();
    writeExtractions(wasm, &text.writer) catch return error.OutOfMemory;
    try writeFile(wasm, path, text.written());
}

fn traceInputs(wasm: *const Wasm, w: *Io.Writer) Io.Writer.Error!void {
    for (wasm.inputs.items) |input| switch (input) {
        .object => |object| try traceObject(wasm, w, object),
        .bitcode => |file| try traceBitcode(wasm, w, file),
        .lazy_members => |range| for (wasm.lazy_members.items[range.start..range.end], range.start..) |*member, index| {
            if (member.object) |object| if (object.ptr(wasm).is_linked) {
                try traceObject(wasm, w, object);
                continue;
            };
            if (member.bitcode) |file| if (file.ptr(&wasm.lto).is_linked) {
                try traceBitcode(wasm, w, file);
                continue;
            };
            const file: File = .{ .member = @intCast(index) };
            for (wasm.options.trace_symbols) |name| for (member.symbols.items) |symbol| {
                if (std.mem.eql(u8, symbol, name)) try w.print("{f}: lazy definition of {s}\n", .{ file.fmt(wasm), name });
            };
        },
        .shared_library => |i| {
            const library = &wasm.shared_libraries.items[i];
            if (wasm.options.trace) try w.print("{f}\n", .{library.path});
            for (wasm.options.trace_symbols) |name| {
                const string = wasm.getExistingString(name) orelse continue;
                if (library.symbols.contains(string)) try w.print("{f}: definition of {s}\n", .{ library.path, name });
            }
        },
        .zcu => for (wasm.options.trace_symbols) |name| {
            const string = wasm.getExistingString(name) orelse continue;
            if (wasm.zcu_defined.contains(string)) try w.print("{f}: definition of {s}\n", .{ @as(File, .zcu).fmt(wasm), name });
            if (wasm.zcu_undefined.contains(string)) try w.print("{f}: reference to {s}\n", .{ @as(File, .zcu).fmt(wasm), name });
        },
        .member => {},
    };
    for (wasm.stub_libraries.items) |*library| for (wasm.options.trace_symbols) |name| {
        const string = wasm.getExistingString(name) orelse continue;
        if (wasm.host_symbols.contains(string) and library.symbols.contains(name))
            try w.print("{f}: importing {s}\n", .{ library.path, name });
    };
}

fn traceObject(wasm: *const Wasm, w: *Io.Writer, object: Wasm.ObjectIndex) Io.Writer.Error!void {
    const file = File.fmt(.{ .object = object }, wasm);
    if (wasm.options.trace) try w.print("{f}\n", .{file});
    for (wasm.options.trace_symbols) |name| {
        const string = wasm.getExistingString(name) orelse continue;
        for (object.ptr(wasm).linking.symbol_table.items) |symbol| {
            if (symbol.name == string.toOptional() and symbol.flags.binding != .local)
                try traceSymbol(w, file, name, symbol.flags.undefined);
        }
    }
}

fn traceBitcode(wasm: *const Wasm, w: *Io.Writer, index: Lto.File.Index) Io.Writer.Error!void {
    const file = File.fmt(.{ .bitcode = index }, wasm);
    if (wasm.options.trace) try w.print("{f}\n", .{file});
    for (wasm.options.trace_symbols) |name| {
        const string = wasm.getExistingString(name) orelse continue;
        for (index.ptr(&wasm.lto).symbols) |symbol| {
            if (symbol.name == string) try traceSymbol(w, file, name, symbol.flags.undefined);
        }
    }
}

fn traceSymbol(w: *Io.Writer, file: File.Formatter, name: []const u8, is_undefined: bool) Io.Writer.Error!void {
    try w.print("{f}: {s} {s}\n", .{ file, if (is_undefined) "reference to" else "definition of", name });
}

fn writeExtractions(wasm: *const Wasm, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("reference\textracted\tsymbol\n");
    for (wasm.extractions.items) |extraction| {
        switch (extraction.reason) {
            .option => |option| try w.writeAll(option),
            .file => |file| try file.fmt(wasm).format(w),
        }
        const name: Wasm.DemangledName = .init(extraction.symbol.slice(wasm));
        defer name.deinit();
        try w.print("\t{f}\t{s}\n", .{ File.fmt(.{ .member = extraction.member }, wasm), name.name });
    }
}

/// Writes the addresses, the offsets, and the sizes of what the module contains. After an optimization,
/// it is unknown which function is which.
pub fn writeMap(wasm: *Wasm, module: []const u8, is_optimized: bool) link.Error!void {
    const path = wasm.options.map_file orelse return;
    var text: Io.Writer.Allocating = .init(wasm.base.comp.gpa);
    defer text.deinit();
    var reader: Io.Reader = .fixed(module);
    mapModule(wasm, &text.writer, &reader, is_optimized) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        // The linker wrote the module itself.
        error.EndOfStream, error.ReadFailed, error.Overflow => unreachable,
    };
    try writeFile(wasm, path, text.written());
}

const MapError = Io.Writer.Error || Io.Reader.Error || error{Overflow};

fn mapModule(wasm: *const Wasm, w: *Io.Writer, r: *Io.Reader, is_optimized: bool) MapError!void {
    try w.writeAll("    Addr      Off     Size Out     In      Symbol\n");
    r.toss(8); // magic and version
    var has_data = false;
    while (r.bufferedLen() != 0) {
        const start = r.seek;
        const id = try r.takeByte();
        const size = try r.takeLeb128(u32);
        const end = r.seek + size;
        try mapHeader(w, null, start, end - start);
        if (id == @backingInt(std.wasm.Section.custom)) {
            const name = try r.take(try r.takeLeb128(u32));
            try w.print("CUSTOM({s})\n", .{name});
        } else {
            const section: std.wasm.Section = @fromBackingInt(id);
            var buffer: [16]u8 = undefined;
            try w.print("{s}\n", .{switch (section) {
                .element => "ELEM",
                .data_count => "DATACOUNT",
                else => std.ascii.upperString(&buffer, @tagName(section)),
            }});
            switch (section) {
                .global => for (wasm.globals.keys(), wasm.flush_buffer.globalImportsLen()..) |global, index| {
                    var name_buffer: [32]u8 = undefined;
                    try mapHeader(w, index, 0, 0);
                    try w.print("        {s}\n", .{global.name(wasm, &name_buffer) orelse ""});
                },
                .code => try mapCode(wasm, w, r, is_optimized),
                .data => {
                    try mapData(wasm, w, r);
                    has_data = true;
                },
                else => {},
            }
        }
        r.seek = end;
    }
    if (!has_data) try mapZeros(wasm, w, 0);
}

fn mapCode(wasm: *const Wasm, w: *Io.Writer, r: *Io.Reader, is_optimized: bool) MapError!void {
    const functions = if (is_optimized) &.{} else wasm.functions.keys();
    for (0..try r.takeLeb128(u32)) |i| {
        const start = r.seek;
        const size = try r.takeLeb128(u32);
        r.toss(size);
        // The functions after these call them for an export.
        const file: File, const name = if (i < functions.len) .{
            switch (functions[i].unpack(wasm)) {
                .object_function => |index| .{ .object = index.ptr(wasm).object_index },
                .zcu_func => .zcu,
                else => .linker,
            },
            functions[i].name(wasm) orelse "",
        } else .{ .linker, "" };
        try mapInput(wasm, w, null, start, r.seek - start, file, name);
        try mapHeader(w, null, start, r.seek - start);
        const demangled: Wasm.DemangledName = .init(name);
        defer demangled.deinit();
        try w.print("                {s}\n", .{demangled.name});
    }
}

fn mapData(wasm: *const Wasm, w: *Io.Writer, r: *Io.Reader) MapError!void {
    const f = &wasm.flush_buffer;
    const groups = f.data_segment_groups.items;
    if (try r.takeLeb128(u32) != groups.len) unreachable;
    const ids = f.data_segments.keys();
    const addresses = f.data_segments.values();
    var i: usize = 0;
    for (groups, 0..) |group, group_index| {
        const flags = try r.takeLeb128(u32);
        if (flags != @backingInt(Wasm.Object.DataSegmentFlags.passive)) {
            _ = try r.takeByte(); // `i32.const`, `i64.const`, or `global.get`
            _ = try r.takeLeb128(i64);
            _ = try r.takeByte(); // `end`
        }
        const size = try r.takeLeb128(u32);
        const offset = r.seek;
        r.toss(size);
        if (i == ids.len) break;
        const address = addresses[i];
        try mapHeader(w, address, offset, size);
        try w.print("{s}\n", .{group.first_segment.name(wasm)});
        const next = if (group_index + 1 < groups.len) groups[group_index + 1].first_segment else null;
        while (i < ids.len and ids[i] != next) : (i += 1) {
            if (next == null and addresses[i] - address >= size and size != 0) break;
            try mapSegment(wasm, w, ids[i], addresses[i], offset + (addresses[i] - address));
        }
    }
    try mapZeros(wasm, w, i);
}

/// The module does not contain the zeros at the end.
fn mapZeros(wasm: *const Wasm, w: *Io.Writer, i: usize) Io.Writer.Error!void {
    const ids = wasm.flush_buffer.data_segments.keys();
    const addresses = wasm.flush_buffer.data_segments.values();
    if (i == ids.len) return;
    const end = addresses[ids.len - 1] + ids[ids.len - 1].size(wasm);
    try mapHeader(w, addresses[i], 0, end - addresses[i]);
    try w.print("{s}\n", .{ids[i].name(wasm)});
    for (ids[i..], addresses[i..]) |id, address| try mapSegment(wasm, w, id, address, 0);
}

fn mapSegment(wasm: *const Wasm, w: *Io.Writer, id: Wasm.DataSegmentId, address: u64, offset: u64) Io.Writer.Error!void {
    const file: File = switch (id.unpack(wasm)) {
        .object => |index| .{ .object = index.ptr(wasm).object_index },
        .__merged_strings => .linker,
        else => .zcu,
    };
    try mapInput(wasm, w, address, offset, id.size(wasm), file, id.name(wasm));
}

fn mapInput(wasm: *const Wasm, w: *Io.Writer, address: ?u64, offset: u64, size: u64, file: File, name: []const u8) Io.Writer.Error!void {
    try mapHeader(w, address, offset, size);
    try w.print("        {f}:({s})\n", .{ file.fmt(wasm), name });
}

fn mapHeader(w: *Io.Writer, address: ?u64, offset: u64, size: u64) Io.Writer.Error!void {
    if (address) |a| try w.print("{x:>8} ", .{a}) else try w.writeAll("       - ");
    try w.print("{x:>8} {x:>8} ", .{ offset, size });
}

/// "-" stands for stdout.
fn writeFile(wasm: *Wasm, path: []const u8, bytes: []const u8) link.Error!void {
    const comp = wasm.base.comp;
    const result = if (std.mem.eql(u8, path, "-"))
        Io.File.stdout().writeStreamingAll(comp.io, bytes)
    else
        Io.Dir.cwd().writeFile(comp.io, .{ .sub_path = path, .data = bytes });
    result catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return comp.link_diags.fail("failed to write '{s}': {t}", .{ path, e }),
    };
}
