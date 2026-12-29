//! Link-time optimization.
//!
//! The symbols of LLVM bitcode take part in symbol resolution like those of objects. When it is
//! done, LLVM compiles all bitcode files that are linked to objects, as one program, and these
//! objects replace the bitcode. What is linked, and which definitions win, does not change.
//!
//! But LLVM can add calls of functions that no input mentions, so this can need more members of
//! static libraries. If those are bitcode too, or need something that LLVM removed, everything
//! starts again with this knowledge.
//!
//! LLVM runs in a child process, as LLD does. So a crash of LLVM does not end the compiler, and the
//! options that LLVM only has as global variables do not affect other code.

const Lto = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Path = std.Build.Cache.Path;
const fatal = std.process.fatal;
const log = std.log.scoped(.link);

const build_options = @import("build_options");
const link = @import("../../link.zig");
const Archive = @import("Archive.zig");
const Compilation = @import("../../Compilation.zig");
const Wasm = @import("../Wasm.zig");
const String = Wasm.String;
const llvm = @import("../../codegen/llvm/bindings.zig");

files: std.ArrayList(File) = .empty,
stage: Stage = .bitcode,
/// What symbol resolution found in the bitcode files.
symbols: std.array_hash_map.Auto(String, Symbol) = .empty,
/// Symbols that must stay visible even if no input uses them, such as exports.
roots: std.array_hash_map.Auto(String, void) = .empty,
/// The bitcode files that are linked, in link order.
linked: std.ArrayList(File.Index) = .empty,
/// Where in `linked_objects` the objects belong: at the place of the last bitcode file, so that they
/// come after everything that bitcode needs. This decides when their constructors run.
position: usize = 0,
/// Whether the last file is linked before the code of the Zcu.
precedes_zcu: bool = false,
/// What LLVM wrote for `linked`.
objects: []const Wasm.ObjectIndex = &.{},
/// Symbols that only turned out to be needed after LLVM had compiled the bitcode.
needed_later: std.array_hash_map.Auto(String, void) = .empty,
/// Everything that LLVM compiled, also for earlier updates.
results: std.ArrayList(Result) = .empty,

const Stage = enum {
    /// Symbol resolution uses the symbols of the bitcode files.
    bitcode,
    /// The objects take their place.
    replacing,
    /// Symbol resolution goes on with the objects.
    objects,
};

pub const File = struct {
    path: Path,
    /// If the file is inside a static library. Members of thin archives are files of their own.
    member_name: ?[]const u8,
    in_library: bool,
    /// Position in the file at `path`.
    offset: u64,
    len: u64,
    symbols: []const FileSymbol,
    is_linked: bool,
    /// Whether it has thread-local variables that the threads of WASI 0.3 could share.
    has_tls: bool,

    /// Appends the names of the symbols that the file defines. They stay valid as long as the linker.
    pub fn definedSymbols(file: *const File, wasm: *Wasm, names: *std.ArrayList([]const u8)) Allocator.Error!void {
        const gpa = wasm.base.comp.gpa;
        var len: usize = 0;
        for (file.symbols) |symbol| {
            if (!symbol.flags.undefined) len += symbol.name.slice(wasm).len;
        }
        try wasm.input_contents.ensureUnusedCapacity(gpa, 1);
        const buffer = try gpa.alloc(u8, len);
        wasm.input_contents.appendAssumeCapacity(.{ .bytes = buffer });
        var rest = buffer;
        for (file.symbols) |symbol| {
            if (symbol.flags.undefined) continue;
            const name = symbol.name.slice(wasm);
            @memcpy(rest[0..name.len], name);
            try names.append(gpa, rest[0..name.len]);
            rest = rest[name.len..];
        }
    }

    pub const Index = enum(u32) {
        _,

        pub fn ptr(index: Index, lto: *const Lto) *File {
            return &lto.files.items[@backingInt(index)];
        }
    };
};

pub const FileSymbol = struct {
    name: String,
    comdat: Wasm.OptionalString,
    flags: packed struct(u8) {
        undefined: bool,
        weak: bool,
        hidden: bool,
        _: u5 = 0,
    },
};

const Symbol = struct {
    /// The definition that wins against those in other bitcode files.
    definition: ?Definition,
    /// Whether bitcode refers to it, and not only weakly.
    needed: bool,
    /// Whether the definition also wins against those of objects and of the Zcu. LLVM can write a
    /// definition that does not, if an alias refers to it.
    prevails: bool,

    const Definition = struct {
        file: File.Index,
        weak: bool,
        /// Whether an object defined the symbol before.
        after_object: bool,
    };
};

const Result = struct {
    /// LLVM would write the same objects if it got the same request again.
    request: []const u8,
    objects: []const Wasm.ObjectIndex,
};

pub fn deinit(lto: *Lto, gpa: Allocator) void {
    for (lto.files.items) |file| gpa.free(file.symbols);
    for (lto.results.items) |result| {
        gpa.free(result.request);
        gpa.free(result.objects);
    }
    lto.files.deinit(gpa);
    lto.symbols.deinit(gpa);
    lto.roots.deinit(gpa);
    lto.linked.deinit(gpa);
    lto.needed_later.deinit(gpa);
    lto.results.deinit(gpa);
    lto.* = undefined;
}

/// Forgets the files and results that came later.
pub fn restore(lto: *Lto, gpa: Allocator, files_len: usize, results_len: usize) void {
    lto.startResolve();
    for (lto.files.items[files_len..]) |file| gpa.free(file.symbols);
    for (lto.results.items[results_len..]) |result| {
        gpa.free(result.request);
        gpa.free(result.objects);
    }
    lto.files.shrinkRetainingCapacity(files_len);
    lto.results.shrinkRetainingCapacity(results_len);
}

pub fn failWithoutLlvm(wasm: *Wasm, path: Path, member_name: ?[]const u8) error{AlreadyReported} {
    return wasm.base.comp.link_diags.failParse(
        path,
        "{s} is LLVM bitcode, for example from -flto, and this compiler was built without LLVM: compile it without -flto",
        .{member_name orelse "this file"},
    );
}

/// Reads the symbols of a bitcode file. `path` and `member_name` must stay valid.
pub fn addFile(
    lto: *Lto,
    wasm: *Wasm,
    path: Path,
    member_name: ?[]const u8,
    in_library: bool,
    offset: u64,
    bytes: []const u8,
    /// Whether it is from a compiler that does not know whether there are threads.
    is_foreign: bool,
) link.Error!File.Index {
    if (!build_options.have_llvm) return failWithoutLlvm(wasm, path, member_name);
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    @import("../../codegen/llvm.zig").initializeLLVMTarget(comp.io, .wasm32);

    const Reader = struct {
        wasm: *Wasm,
        symbols: std.ArrayList(FileSymbol) = .empty,
        result: Allocator.Error!void = {},

        fn add(context: *anyopaque, symbol: *const llvm.BitcodeSymbol) callconv(.c) void {
            const reader: *@This() = @ptrCast(@alignCast(context));
            reader.addFallible(symbol) catch |err| {
                reader.result = err;
            };
        }

        fn addFallible(reader: *@This(), symbol: *const llvm.BitcodeSymbol) Allocator.Error!void {
            const comdat = if (symbol.comdat_name_ptr) |ptr| ptr[0..symbol.comdat_name_len] else null;
            try reader.symbols.append(reader.wasm.base.comp.gpa, .{
                .name = try reader.wasm.internString(symbol.name_ptr[0..symbol.name_len]),
                .comdat = try reader.wasm.internOptionalString(comdat),
                .flags = .{
                    .undefined = symbol.is_undefined,
                    .weak = symbol.is_weak,
                    .hidden = symbol.is_hidden,
                },
            });
        }
    };
    var reader: Reader = .{ .wasm = wasm };
    defer reader.symbols.deinit(gpa);
    var message: [*:0]u8 = undefined;
    const target = &comp.root_mod.resolved_target.result;
    var has_tls = false;
    const has_tls_ptr = if (is_foreign and target.os.tag == .wasip3) &has_tls else null;
    if (llvm.ReadBitcodeSymbols(bytes.ptr, bytes.len, @tagName(target.cpu.arch), &reader, Reader.add, has_tls_ptr, &message)) {
        defer std.c.free(message);
        return comp.link_diags.failParse(path, "failed to parse {s}: {s}", .{ member_name orelse "bitcode", message });
    }
    try reader.result;

    try lto.files.ensureUnusedCapacity(gpa, 1);
    lto.files.appendAssumeCapacity(.{
        .path = path,
        .member_name = member_name,
        .in_library = in_library,
        .offset = offset,
        .len = bytes.len,
        .symbols = try reader.symbols.toOwnedSlice(gpa),
        .is_linked = false,
        .has_tls = has_tls,
    });
    return @fromBackingInt(@intCast(lto.files.items.len - 1));
}

/// If the output is an object and the only input is bitcode, there is nothing to link, and the output
/// is the same bitcode. This is what `-c -flto` needs.
pub fn copyOnlyInput(lto: *const Lto, wasm: *Wasm) link.Error!bool {
    if (!wasm.base.isRelocatable() or wasm.inputs.items.len != 1) return false;
    const file = switch (wasm.inputs.items[0]) {
        .bitcode => |file| file.ptr(lto),
        else => return false,
    };
    if (file.member_name != null) return false;
    const comp = wasm.base.comp;
    const io = comp.io;
    const bytes = file.path.root_dir.handle.readFileAlloc(io, file.path.sub_path, comp.gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return comp.link_diags.fail("failed to read '{f}': {t}", .{ file.path, e }),
    };
    defer comp.gpa.free(bytes);
    try wasm.writeOutput(bytes);
    return true;
}

/// Forgets what the previous update needed.
pub fn reset(lto: *Lto) void {
    lto.needed_later.clearRetainingCapacity();
}

/// Forgets what is linked.
pub fn startResolve(lto: *Lto) void {
    for (lto.files.items) |*file| file.is_linked = false;
    lto.stage = .bitcode;
    lto.symbols.clearRetainingCapacity();
    lto.roots.clearRetainingCapacity();
    lto.linked.clearRetainingCapacity();
    lto.objects = &.{};
}

/// Keeps a symbol visible that the linker itself looks for.
pub fn addRoot(lto: *Lto, wasm: *Wasm, name: []const u8) Allocator.Error!void {
    if (lto.files.items.len == 0) return;
    const string = wasm.getExistingString(name) orelse try wasm.internString(name);
    try lto.roots.put(wasm.base.comp.gpa, string, {});
}

pub const SymbolState = enum { absent, undefined, defined };

pub fn symbolState(lto: *const Lto, name: String) SymbolState {
    if (lto.stage != .bitcode) return .absent;
    const symbol = lto.symbols.get(name) orelse return .absent;
    if (symbol.definition != null) return .defined;
    return if (symbol.needed) .undefined else .absent;
}

pub fn prevails(lto: *const Lto, name: String) bool {
    const symbol = lto.symbols.get(name) orelse return false;
    return symbol.prevails;
}

/// Whether LLVM wrote the object.
pub fn isOutput(lto: *const Lto, object: Wasm.ObjectIndex) bool {
    return std.mem.findScalar(Wasm.ObjectIndex, lto.objects, object) != null;
}

/// Whether an object with this function comes from a static library. The objects that LLVM wrote have
/// functions of all inputs.
pub fn isFromLibrary(lto: *const Lto, wasm: *const Wasm, function: Wasm.ObjectFunctionIndex) bool {
    const object = function.ptr(wasm).object_index;
    if (!lto.isOutput(object)) return object.ptr(wasm).archive_member_name != .none;
    const name = function.ptr(wasm).name.unwrap() orelse return false;
    const symbol = lto.symbols.get(name) orelse return false;
    const definition = symbol.definition orelse return false;
    return definition.file.ptr(lto).in_library;
}

/// If LLVM wrote `object`, returns the bitcode file that refers to the symbol, for error messages.
pub fn fileThatNeeds(lto: *const Lto, object: Wasm.ObjectIndex, name: String) ?*const File {
    if (!lto.isOutput(object)) return null;
    for (lto.linked.items) |index| {
        const file = index.ptr(lto);
        for (file.symbols) |symbol| {
            if (symbol.flags.undefined and symbol.name == name) return file;
        }
    }
    return null;
}

pub fn linkFile(lto: *Lto, wasm: *Wasm, index: File.Index) link.Error!void {
    assert(lto.stage == .bitcode);
    const gpa = wasm.base.comp.gpa;
    const file = index.ptr(lto);
    if (file.is_linked) return;
    file.is_linked = true;
    try lto.linked.append(gpa, index);
    log.debug("link bitcode {f} {s}", .{ file.path, file.member_name orelse "" });

    // Before the loop below, which can link other files with the same groups.
    for (file.symbols) |symbol| if (symbol.comdat.unwrap()) |comdat| {
        _ = try wasm.comdat_owners.getOrPutValue(gpa, comdat, .{ .bitcode = index });
    };

    // `linkMemberIfNeeded` can link other files, but `files` does not grow.
    for (file.symbols) |file_symbol| {
        const name = file_symbol.name;
        const undefined_ = file_symbol.flags.undefined or !ownsComdat(wasm, index, file_symbol.comdat);
        const gop = try lto.symbols.getOrPut(gpa, name);
        if (!gop.found_existing) gop.value_ptr.* = .{ .definition = null, .needed = false, .prevails = false };
        if (undefined_) {
            if (file_symbol.flags.weak and file_symbol.flags.undefined) continue;
            gop.value_ptr.needed = true;
            if (file_symbol.flags.undefined)
                try wasm.linkMemberIfNeeded(name)
            else
                try wasm.discarded_symbols.append(gpa, name);
            continue;
        }
        const definition: Symbol.Definition = .{
            .file = index,
            .weak = file_symbol.flags.weak,
            .after_object = wasm.regularDefinition(name) != null,
        };
        if (gop.value_ptr.definition) |previous| {
            if (definition.weak) continue;
            if (!previous.weak and wasm.options.allow_multiple_definition) continue;
            if (!previous.weak) {
                var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                for ([_]File.Index{ previous.file, index }) |i| {
                    const f = i.ptr(lto);
                    err.addNote("defined in {f}{s}{s}{s}", .{
                        f.path,
                        if (f.member_name != null) "(" else "",
                        f.member_name orelse "",
                        if (f.member_name != null) ")" else "",
                    });
                }
                continue;
            }
        }
        gop.value_ptr.definition = definition;
    }

    // Members that the file needs come before it.
    lto.position = wasm.linked_objects.items.len;
    lto.precedes_zcu = !wasm.is_zcu_linked;
}

/// If something needs the symbol after LLVM compiled the bitcode, and only bitcode can provide it,
/// remembers that and returns true.
pub fn needLater(lto: *Lto, gpa: Allocator, name: String, member: ?*const Wasm.LazyMember) Allocator.Error!bool {
    assert(lto.stage == .objects);
    const is_defined = if (lto.symbols.get(name)) |symbol| symbol.definition != null else false;
    if (!is_defined and (member == null or member.?.kind != .bitcode)) return false;
    try lto.needed_later.put(gpa, name, {});
    return true;
}

/// Whether the output has the copy of the COMDAT group that is in the file.
fn ownsComdat(wasm: *const Wasm, index: File.Index, comdat: Wasm.OptionalString) bool {
    return switch (wasm.comdat_owners.get(comdat.unwrap() orelse return true).?) {
        .object => false,
        .bitcode => |owner| owner == index,
    };
}

/// Compiles the bitcode that is linked, and replaces it with the objects. Returns false if symbol
/// resolution has to start again.
pub fn compile(lto: *Lto, wasm: *Wasm) link.Error!bool {
    if (lto.linked.items.len == 0) return true;
    lto.objects = try lto.compileLinked(wasm);

    lto.stage = .replacing;
    try wasm.replaceBitcode(lto.objects, lto.position);
    if (wasm.base.comp.link_diags.hasErrors()) return error.AlreadyReported;

    lto.stage = .objects;
    const needed_before = lto.needed_later.count();
    for (lto.objects) |object| {
        // The list stays valid, although `wasm.objects` can grow.
        for (object.ptr(wasm).linking.symbol_table.items) |symbol| {
            if (symbol.flags.undefined) if (symbol.name.unwrap()) |name| try wasm.linkMemberIfNeeded(name);
        }
    }
    try wasm.linkMembersForDiscarded();
    try wasm.resolveHostSymbols();
    return lto.needed_later.count() == needed_before;
}

/// Returns the objects that LLVM wrote, which stay valid as long as `results`.
fn compileLinked(lto: *Lto, wasm: *Wasm) link.Error![]const Wasm.ObjectIndex {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const target = &comp.root_mod.resolved_target.result;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const inputs = try arena.alloc(Input, lto.linked.items.len);
    for (inputs, lto.linked.items) |*input, file_index| {
        const file = file_index.ptr(lto);
        const resolutions = try arena.alloc(llvm.LtoResolution, file.symbols.len);
        for (resolutions, file.symbols) |*resolution, symbol| {
            resolution.* = lto.symbolResolution(wasm, file_index, symbol);
            if (resolution.prevailing) lto.symbols.getPtr(symbol.name).?.prevails = true;
        }
        const basename = std.fs.path.basename(file.path.sub_path);
        input.* = .{
            .id = if (file.member_name) |name|
                try arena.print("{d}:{s}({s})", .{ @backingInt(file_index), basename, name })
            else
                try arena.print("{d}:{s}", .{ @backingInt(file_index), basename }),
            .path = try file.path.toString(arena),
            .offset = file.offset,
            .len = file.len,
            .resolutions = resolutions,
        };
    }

    const cpu = target.cpu.model.llvm_name orelse "";
    const features = try featureList(arena, target.cpu);
    var request: Io.Writer.Allocating = .init(arena);
    writeRequest(&request.writer, .{
        .inputs_len = @intCast(inputs.len),
        .opt_level = 2,
        .reloc = if (wasm.base.isRelocatable() or wasm.importsData()) .as_compiled else if (wasm.pic != .none) .pic else .static,
        .exceptions = target.cpu.has(.wasm, .exception_handling),
        .legacy_exceptions = @import("../Lld.zig").wasmUseLegacyEh(comp),
        .cpu_len = @intCast(cpu.len),
        .features_len = @intCast(features.len),
    }, cpu, features, inputs) catch return error.OutOfMemory;

    for (lto.results.items) |result| {
        if (std.mem.eql(u8, result.request, request.written())) return result.objects;
    }
    try lto.results.ensureUnusedCapacity(gpa, 1);
    const objects = try lto.runChild(wasm, arena, request.written());
    errdefer gpa.free(objects);
    lto.results.appendAssumeCapacity(.{ .request = try gpa.dupe(u8, request.written()), .objects = objects });
    return objects;
}

/// In the syntax of LLVM. Disabled features come last, because LLVM applies them in order, and some
/// features enable others.
fn featureList(arena: Allocator, cpu: std.Target.Cpu) Allocator.Error![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for ([_]bool{ true, false }) |enabled| {
        for (cpu.arch.allFeaturesList()) |feature| {
            const name = feature.llvm_name orelse continue;
            if (cpu.features.isEnabled(feature.index) == enabled)
                try list.print(arena, "{c}{s},", .{ "-+"[@intFromBool(enabled)], name });
        }
    }
    return list.items;
}

fn symbolResolution(lto: *const Lto, wasm: *const Wasm, file: File.Index, file_symbol: FileSymbol) llvm.LtoResolution {
    const name = file_symbol.name;
    const regular = wasm.regularDefinition(name);
    const prevailing = !file_symbol.flags.undefined and prevailing: {
        const definition = lto.symbols.get(name).?.definition orelse break :prevailing false;
        if (definition.file != file) break :prevailing false;
        const other = regular orelse break :prevailing true;
        const is_first = !definition.after_object;
        if (other == .strong and wasm.options.allow_multiple_definition) break :prevailing !definition.weak and is_first;
        // If both are strong, linking the compiled object reports the collision.
        break :prevailing !definition.weak or (other == .weak and is_first);
    };
    return .{
        .prevailing = prevailing,
        .visible = wasm.base.isRelocatable() or lto.roots.contains(name) or wasm.isUsedByRegularCode(name) or
            (prevailing and wasm.defaultExports().contains(file_symbol.flags.hidden)),
    };
}

/// Returns the objects that LLVM wrote.
fn runChild(lto: *const Lto, wasm: *Wasm, arena: Allocator, request: []const u8) link.Error![]const Wasm.ObjectIndex {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const diags = &comp.link_diags;

    const n = lto.results.items.len;
    const request_path = try comp.resolveEmitPathFlush(arena, .temp, try arena.print("lto.{d}.request", .{n}));
    const output_path = try comp.resolveEmitPathFlush(arena, .temp, try arena.print("lto.{d}.a", .{n}));
    request_path.root_dir.handle.writeFile(io, .{ .sub_path = request_path.sub_path, .data = request }) catch |err|
        return diags.fail("failed to write '{f}': {t}", .{ request_path, err });
    defer request_path.root_dir.handle.deleteFile(io, request_path.sub_path) catch {};

    const argv: []const []const u8 = &.{
        comp.self_exe_path orelse return diags.fail("LTO needs to start this compiler, but its path is unknown", .{}),
        "wasm-lto",
        try request_path.toString(arena),
        try output_path.toString(arena),
    };
    if (comp.verbose_link) try Compilation.dumpArgv(io, argv[1..]);
    var process_diags: Compilation.EvalZigLlvmProcessDiagnostics = undefined;
    const result = comp.evalZigLlvmProcess(arena, &process_diags, argv) catch |err| switch (err) {
        error.EvalZigLlvmFail => return diags.fail("failed to run LLVM for LTO: {f}", .{process_diags}),
        else => |e| return e,
    };
    switch (result.term) {
        .exited => |code| if (code != 0) {
            // Windows also reports a crash as an exit code.
            if (comp.clang_passthrough_mode and code == 1) std.process.exit(code);
            if (code == 1 and reportErrors(diags, result.stderr)) return error.AlreadyReported;
            return diags.fail("LTO failed with code {d} and stderr:\n{s}{s}", .{
                code, result.stderr, try lto.crashNote(wasm, arena),
            });
        },
        else => return diags.fail("LTO crashed ({any}) with stderr:\n{s}{s}", .{
            result.term, result.stderr, try lto.crashNote(wasm, arena),
        }),
    }
    if (result.stderr.len > 0) log.warn("LTO:\n{s}", .{result.stderr});

    defer output_path.root_dir.handle.deleteFile(io, output_path.sub_path) catch {};
    try wasm.input_contents.ensureUnusedCapacity(gpa, 1);
    const bytes = output_path.root_dir.handle.readFileAlloc(io, output_path.sub_path, gpa, .unlimited) catch |err|
        return diags.fail("failed to read '{f}': {t}", .{ output_path, err });
    // Custom sections of the objects point there.
    wasm.input_contents.appendAssumeCapacity(.{ .bytes = bytes });
    var objects: std.ArrayList(Wasm.ObjectIndex) = .empty;
    defer objects.deinit(gpa);
    const object_path: Path = .{
        .root_dir = output_path.root_dir,
        .sub_path = sub_path: {
            comp.mutex.lockUncancelable(io); // protect comp.arena
            defer comp.mutex.unlock(io);
            break :sub_path try comp.arena.dupe(u8, output_path.sub_path);
        },
    };
    var it = Archive.Iterator.init(bytes) catch |err|
        return diags.fail("failed to parse '{f}': {t}", .{ output_path, err });
    while (it.next() catch |err| return diags.fail("failed to parse '{f}': {t}", .{ output_path, err })) |member| {
        const object = wasm.parseObject(object_path, null, member.contents, true) catch |err| switch (err) {
            error.OutOfMemory, error.AlreadyReported, error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to parse '{s}' of '{f}': {t}", .{ member.name, output_path, e }),
        };
        try objects.append(gpa, object);
    }
    return objects.toOwnedSlice(gpa);
}

/// LLVM gives no reason for this crash.
fn crashNote(lto: *const Lto, wasm: *Wasm, arena: Allocator) Allocator.Error![]const u8 {
    const personality = wasm.getExistingString("__gxx_personality_v0") orelse return "";
    for (lto.linked.items) |index| {
        const file = index.ptr(lto);
        for (file.symbols) |symbol| {
            if (symbol.name != personality or !symbol.flags.undefined) continue;
            return arena.print("\nnote: this can happen because LLVM bitcode in '{f}' uses ordinary C++ exceptions; " ++
                "compile it with -fwasm-exceptions or -fno-exceptions when targeting WebAssembly exception handling", .{file.path});
        }
    }
    return "";
}

const error_prefix = "wasm-lto: error: ";

/// Returns false if the child process printed no error, for example after a crash.
fn reportErrors(diags: *link.Diags, stderr: []const u8) bool {
    var any = false;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, error_prefix)) |message| {
        diags.addError("LTO: {s}", .{std.mem.trimEnd(u8, message, "\r")});
        any = true;
    };
    return any;
}

const Options = extern struct {
    inputs_len: u32,
    opt_level: u8,
    reloc: llvm.LtoReloc,
    exceptions: bool,
    legacy_exceptions: bool,
    cpu_len: u32,
    features_len: u32,
};

const Input = struct {
    /// Has to be different for each input. It is in error messages, and thin LTO hashes it for the
    /// names of local symbols that other modules use, so it should not depend on where the cache is.
    id: []const u8,
    path: []const u8,
    offset: u64,
    len: u64,
    /// One for each symbol of the file.
    resolutions: []const llvm.LtoResolution,
};

/// Writes what `main` reads.
fn writeRequest(
    w: *Io.Writer,
    options: Options,
    cpu: []const u8,
    features: []const u8,
    inputs: []const Input,
) Io.Writer.Error!void {
    assert(options.inputs_len == inputs.len);
    try w.writeStruct(options, .little);
    try w.writeAll(cpu);
    try w.writeAll(features);
    for (inputs) |input| {
        try w.writeStruct(@as(InputHeader, .{
            .offset = input.offset,
            .len = input.len,
            .id_len = @intCast(input.id.len),
            .path_len = @intCast(input.path.len),
            .resolutions_len = @intCast(input.resolutions.len),
        }), .little);
        try w.writeAll(input.id);
        try w.writeAll(input.path);
        try w.writeAll(@ptrCast(input.resolutions));
    }
}

const InputHeader = extern struct {
    offset: u64,
    len: u64,
    id_len: u32,
    path_len: u32,
    resolutions_len: u32,
    _: u32 = 0,
};

/// `zig wasm-lto <request> <output>`: the child process. Writes an archive with the objects.
pub fn main(arena: Allocator, io: Io, args: []const []const u8) !u8 {
    if (!build_options.have_llvm) fatal("`zig {s}` unavailable: compiler built without LLVM extensions", .{args[1]});
    if (args.len != 4) fatal("usage: zig {s} <request> <output>", .{args[1]});
    const cwd = Io.Dir.cwd();

    const request = try cwd.readFileAlloc(io, args[2], arena, .unlimited);
    var r: Io.Reader = .fixed(request);
    const options = try r.takeStruct(Options, .little);
    const cpu = try arena.dupeSentinel(u8, try r.take(options.cpu_len), 0);
    const features = try arena.dupeSentinel(u8, try r.take(options.features_len), 0);

    const inputs = try arena.alloc(llvm.LtoInput, options.inputs_len);
    for (inputs) |*input| {
        const header = try r.takeStruct(InputHeader, .little);
        const id = try arena.dupeSentinel(u8, try r.take(header.id_len), 0);
        const path = try r.take(header.path_len);
        const resolutions: []const llvm.LtoResolution = @ptrCast(try r.take(header.resolutions_len));

        const file = cwd.openFile(io, path, .{}) catch |err| fatal("failed to open '{s}': {t}", .{ path, err });
        defer file.close(io);
        const bytes = try arena.alloc(u8, std.math.cast(usize, header.len) orelse return error.FileTooBig);
        const n = file.readPositionalAll(io, bytes, header.offset) catch |err|
            fatal("failed to read '{s}': {t}", .{ path, err });
        if (n != bytes.len) fatal("failed to read '{s}': it changed during the link", .{path});

        input.* = .{
            .id = id,
            .bytes_ptr = bytes.ptr,
            .bytes_len = bytes.len,
            .resolutions_ptr = resolutions.ptr,
            .resolutions_len = resolutions.len,
        };
    }

    if (options.exceptions) {
        // LTO does not inherit Clang's exception settings from the bitcode. Enable SjLj too, because
        // the linker cannot tell which inputs use setjmp.
        const argv = [_][*:0]const u8{
            "wasm-lto",
            "-wasm-enable-eh",
            "-wasm-enable-sjlj",
            if (options.legacy_exceptions) "-wasm-use-legacy-eh=true" else "-wasm-use-legacy-eh=false",
        };
        llvm.ParseCommandLineOptions(argv.len, &argv);
    }
    @import("../../codegen/llvm.zig").initializeLLVMTarget(io, .wasm32);

    const Objects = struct {
        arena: Allocator,
        archive: Archive.Builder = .{},
        len: usize = 0,
        result: anyerror!void = {},

        fn add(context: *anyopaque, bytes_ptr: [*]const u8, bytes_len: usize) callconv(.c) void {
            const objects: *@This() = @ptrCast(@alignCast(context));
            objects.addFallible(bytes_ptr[0..bytes_len]) catch |err| {
                objects.result = err;
            };
        }

        fn addFallible(objects: *@This(), bytes: []const u8) !void {
            const name = try objects.arena.print("lto.{d}.o", .{objects.len});
            objects.len += 1;
            try objects.archive.append(objects.arena, name, bytes);
        }
    };
    var objects: Objects = .{ .arena = arena };
    var message: [*:0]u8 = undefined;
    if (llvm.RunLto(
        inputs.ptr,
        inputs.len,
        cpu,
        features,
        options.opt_level,
        options.reloc,
        options.exceptions,
        &objects,
        Objects.add,
        &message,
    )) {
        var lines = std.mem.splitScalar(u8, std.mem.span(message), '\n');
        while (lines.next()) |line| std.debug.print(error_prefix ++ "{s}\n", .{line});
        return 1;
    }
    try objects.result;

    const out_file = cwd.createFile(io, args[3], .{}) catch |err| fatal("failed to create '{s}': {t}", .{ args[3], err });
    defer out_file.close(io);
    var buffer: [4096]u8 = undefined;
    var out = out_file.writer(io, &buffer);
    objects.archive.write(&out.interface) catch return out.err.?;
    out.interface.flush() catch return out.err.?;
    return 0;
}
