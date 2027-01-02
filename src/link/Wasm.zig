//! The overall strategy here is to load all the object file data into memory.
//! Inputs arrive in the order in which they are compiled, so `prelink` sorts
//! them into link order before it parses them.
//!
//! `updateFunc`, `updateNav`, and `updateExports` are handled by merely
//! tracking references to the relevant functions and globals. All the linking
//! happens in `flush`, from scratch in every update: it builds the symbol table,
//! marks what the output needs, and then many components of the final output are
//! computed on-the-fly rather than being precomputed and stored separately.
//!
//! Many tables hold indexes in which the items of the Zcu come after all items
//! of the objects, such as `FunctionImport.Resolution`. Such an index is wrong
//! after another object is parsed, so it must not outlive a `flush`.

const Wasm = @This();
pub const Archive = @import("Wasm/Archive.zig");
const Lto = @import("Wasm/Lto.zig");
const SharedLibrary = @import("Wasm/SharedLibrary.zig");
pub const StubLibrary = @import("Wasm/StubLibrary.zig");
const Report = @import("Wasm/Report.zig");
const WitFiles = @import("Wasm/WitFiles.zig");
pub const Object = @import("Wasm/Object.zig");
pub const Flush = @import("Wasm/Flush.zig");
pub const component = @import("Wasm/component/root.zig");

const builtin = @import("builtin");
const native_endian = builtin.cpu.arch.endian();

const build_options = @import("build_options");

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cache = std.Build.Cache;
const Path = Cache.Path;
const assert = std.debug.assert;
const fs = std.fs;
const leb = std.leb;
const log = std.log.scoped(.link);
const mem = std.mem;

const Mir = @import("../codegen/wasm/Mir.zig");
const CodeGen = @import("../codegen/wasm/CodeGen.zig");
const llvm = @import("../codegen/llvm/bindings.zig");
const abi = @import("../codegen/wasm/abi.zig");
const Compilation = @import("../Compilation.zig");
const Dwarf = @import("Dwarf.zig");
const InternPool = @import("../InternPool.zig");
const Zcu = @import("../Zcu.zig");
const codegen = @import("../codegen.zig");
const link = @import("../link.zig");
const trace = @import("../tracy.zig").trace;
const wasi_libc = @import("../libs/wasi_libc.zig");
const Value = @import("../Value.zig");

base: link.File,
/// Null-terminated strings, indexes have type String and string_table provides
/// lookup.
///
/// There are a couple of sites that add things here without adding
/// corresponding string_table entries. For such cases, when implementing
/// serialization/deserialization, they should be adjusted to prefix that data
/// with a null byte so that deserialization does not attempt to create
/// string_table entries for them. Alternately those sites could be moved to
/// use a different byte array for this purpose.
string_bytes: std.ArrayList(u8),
/// Sometimes we have logic that wants to borrow string bytes to store
/// arbitrary things in there. In this case it is not allowed to intern new
/// strings during this time. This safety lock is used to detect misuses.
string_bytes_lock: std.debug.SafetyLock = .{},
/// Omitted when serializing linker state.
string_table: String.Table,
/// Symbol name of the entry function to export
entry_name: OptionalString,
/// When true, will allow undefined symbols
import_symbols: bool,
options: link.WasmLdOptions,
/// `options.allow_undefined`
allowed_undefined: std.array_hash_map.Auto(String, void) = .empty,
/// The names in `missing_exports` that are no error if nothing defines them.
exports_if_defined: std.array_hash_map.Auto(String, void) = .empty,
/// Whether warnings are errors.
fatal_warnings: bool = false,
/// Set of *global* symbol names to export to the host environment.
export_symbol_names: []const []const u8,
/// When defined, sets the start of the data section.
global_base: ?u64,
/// When defined, sets the first occupied indirect function table index.
table_base: ?u64,
/// When defined, sets the initial memory size of the memory.
initial_memory: ?u64,
/// When defined, sets the maximum memory size of the memory.
max_memory: ?u64,
wit_path: ?[]const u8 = null,
wit_world: ?[]const u8 = null,
component_types: []const []const u8 = &.{},
wit_string_encoding: component.types.StringEncoding = .utf8,
wit_prune: bool = false,
wasi_adapter_path: ?[]const u8 = null,
/// When true, will import the function table from the host environment.
import_table: bool,
/// Whether an option asks for the function table, so the output has it even if nothing uses it.
keeps_table: bool = false,
/// Whether a shared library uses its own definitions, even if another module defines the symbols, too.
binds_locally: bool = false,
/// Where a dynamic linker looks for shared libraries.
rpath_list: []const []const u8 = &.{},
/// Whether the output needs a dynamic linker, which chooses the addresses of its data and functions.
pic: Pic = .none,
/// When true, will export the function table to the host environment.
export_table: bool,
/// When true, remove maximum size from function table, allowing table to grow.
growable_table: bool,
/// Output name of the file
name: []const u8,
/// List of relocatable files to be linked into the final binary.
objects: std.ArrayList(Object) = .empty,
/// The code of all functions of objects, their data, and the initial values of their globals.
object_payloads: std.ArrayList(u8) = .empty,
/// Index into `inputs` of the object that LLVM wrote for the Zcu.
llvm_input: ?u32 = null,
/// What was parsed before the first object that replaced another one.
checkpoint: ?Checkpoint = null,
/// Only for incremental builds.
optimizer_cache: component.Optimizer.Cache = .{},
/// The dynamic linker has to load these before the output, in this order.
shared_libraries: std.ArrayList(SharedLibrary) = .empty,
stub_libraries: std.ArrayList(StubLibrary) = .empty,
/// Inputs that `prelink` has not parsed yet, in the order in which they arrived.
pending_inputs: std.ArrayList(PendingInput) = .empty,
/// The file that is at the path of the output, if there is one.
old_output: ?Io.File.INode = null,
/// Every input except for the object that LLVM makes of the Zcu. Only for incremental builds.
input_files: std.ArrayList(InputFile) = .empty,
/// Whether `updateInputs` has to read all inputs, because it did not succeed the last time.
needs_inputs: bool = false,
/// Files that static libraries refer to: the members of thin archives, and lists of symbols that the
/// host defines. Only for incremental builds.
thin_members: std.ArrayList(ThinMember) = .empty,
/// For the paths in `thin_members`.
thin_member_arena: std.heap.ArenaAllocator,
/// Everything that can be linked, in link order.
inputs: std.ArrayList(Input) = .empty,
/// Members of static libraries, which are linked only if they define a symbol that is needed.
lazy_members: std.ArrayList(LazyMember) = .empty,
/// For `--why-extract`.
extractions: std.ArrayList(Report.Extraction) = .empty,
/// What `lazy_members` and `object_custom_segments` point to.
input_contents: std.ArrayList(Contents) = .empty,

/// The objects that this update links, in the order in which `wasm-ld` would do it.
linked_objects: std.ArrayList(ObjectIndex) = .empty,
/// The inputs that are LLVM bitcode.
lto: Lto = .{},
/// The first linked file that has each COMDAT group. The output only has the copy of that file.
comdat_owners: std.AutoHashMapUnmanaged(String, ComdatOwner) = .empty,
/// Symbols whose definition was not used, because another file owns its COMDAT group. That file normally
/// defines them too, but maybe later.
discarded_symbols: std.ArrayList(String) = .empty,
/// The first member that defines a symbol, as an index into `lazy_members`. Has the members that
/// were not linked when it was their turn.
lazy_symbols: std.StringHashMapUnmanaged(u32) = .empty,
/// Whether the symbols of the Zcu are part of the symbol table yet.
is_zcu_linked: bool = false,
/// How many of `linked_objects` come before the code of the Zcu.
zcu_link_index: u32 = 0,
/// Symbols that the Zcu exports.
zcu_defined: std.array_hash_map.Auto(String, void) = .empty,
/// Symbols that the code of the Zcu needs, except for weak externs.
zcu_undefined: std.array_hash_map.Auto(String, void) = .empty,
/// Symbols that the Zcu exports, but that an object defines instead.
zcu_overridden: std.array_hash_map.Auto(String, void) = .empty,
/// Undefined symbols that `stub_libraries` have.
host_symbols: std.array_hash_map.Auto(String, void) = .empty,
/// What the host needs for `host_symbols`, so it is exported.
host_dependencies: std.array_hash_map.Auto(String, void) = .empty,
/// Functions that a component exports if something defines them.
optional_exports: std.ArrayList(String) = .empty,

func_types: std.array_hash_map.Auto(FunctionType, void) = .empty,
/// Provides a mapping of both imports and provided functions to symbol name.
/// Local functions may be unnamed.
/// Key is symbol name, however the `FunctionImport` may have an name override for the import name.
object_function_imports: std.array_hash_map.Auto(String, FunctionImport) = .empty,
/// All functions for all objects.
object_functions: std.ArrayList(ObjectFunction) = .empty,
/// Function exports from object export sections. Export names do not
/// participate in linker symbol resolution.
object_function_exports: std.ArrayList(ObjectFunctionExport) = .empty,
/// Trap stubs for undefined weak functions, deduplicated by signature.
weak_functions: std.array_hash_map.Auto(FunctionType.Index, void) = .empty,
mismatch_functions: std.array_hash_map.Auto(MismatchFunction, void) = .empty,

/// Provides a mapping of both imports and provided globals to symbol name.
/// Local globals may be unnamed.
object_global_imports: std.array_hash_map.Auto(String, GlobalImport) = .empty,
/// All globals for all objects.
object_globals: std.ArrayList(ObjectGlobal) = .empty,

/// Provides a mapping of both imports and provided tags to symbol name.
/// Local tags may be unnamed.
object_tag_imports: std.array_hash_map.Auto(String, TagImport) = .empty,
/// All tags for all objects.
object_tags: std.ArrayList(ObjectTag) = .empty,

/// All table imports for all objects.
object_table_imports: std.array_hash_map.Auto(String, TableImport) = .empty,
/// All parsed table sections for all objects.
object_tables: std.ArrayList(Table) = .empty,

/// All parsed memory sections for all objects.
object_memories: std.ArrayList(ObjectMemory) = .empty,

/// All relocations from all objects concatenated. `relocs_start` marks the end
/// point of object relocations and start point of Zcu relocations.
object_relocations: std.MultiArrayList(ObjectRelocation) = .empty,

/// List of initialization functions. These must be called in order of priority
/// by the (synthetic) `__wasm_call_ctors` function.
object_init_funcs: std.ArrayList(InitFunc) = .empty,

/// The data section of an object has many segments. Each segment corresponds
/// logically to an object file's .data section, or .rodata section. In
/// the case of `-fdata-sections` there will be one segment per data symbol.
object_data_segments: std.ArrayList(ObjectDataSegment) = .empty,
/// Each segment has many data symbols, which correspond logically to global
/// constants.
object_datas: std.ArrayList(ObjectData) = .empty,
object_data_imports: std.array_hash_map.Auto(String, ObjectDataImport) = .empty,
/// Custom sections that the output has if the object is linked. See `CustomSections`.
object_custom_segments: std.array_hash_map.Auto(ObjectSectionIndex, CustomSegment) = .empty,

/// What the `producers` sections of all objects say about the tools that made them.
object_producers: std.ArrayList(Producer) = .empty,

/// All comdat information for all objects.
object_comdats: std.ArrayList(Comdat) = .empty,
/// A table that maps the relocations to be performed where the key represents
/// the section (across all objects) that the slice of relocations applies to.
object_relocations_table: std.array_hash_map.Auto(ObjectSectionIndex, ObjectRelocation.Slice) = .empty,
/// Incremented across all objects in order to enable calculation of `ObjectSectionIndex` values.
object_total_sections: u32 = 0,
/// All comdat symbols from all objects concatenated.
object_comdat_symbols: std.MultiArrayList(Comdat.Symbol) = .empty,

/// Relocations produced by Zig code and data lowering. These retain semantic
/// targets until `flush`, where final output indexes are known.
zcu_relocations: std.MultiArrayList(ZcuRelocation) = .empty,
/// List of locations within `string_bytes` that must be patched with the virtual
/// memory address of a Uav during `flush`.
/// When emitting an object file, `zcu_relocations` is used instead.
uav_fixups: std.ArrayList(UavFixup) = .empty,
/// List of locations within `string_bytes` that must be patched with the virtual
/// memory address of a Nav during `flush`.
/// When emitting an object file, `zcu_relocations` is used instead.
/// No functions here only global variables.
nav_fixups: std.ArrayList(NavFixup) = .empty,
/// When a nav reference is a function pointer, this tracks the required function
/// table entry index that needs to overwrite the code in the final output.
func_table_fixups: std.ArrayList(FuncTableFixup) = .empty,
/// When importing objects from the host environment, a name must be supplied.
/// LLVM uses "env" by default when none is given.
/// This value is passed to object files since wasm tooling conventions provides
/// no way to specify the module name in the symbol table.
object_host_name: OptionalString,

/// Memory section
memories: Memory = .empty,

/// `--verbose-link` output.
/// Initialized on creation, appended to as inputs are added, printed during `flush`.
/// String data is allocated into Compilation arena.
dump_argv_list: std.ArrayList([]const u8),

preloaded_strings: PreloadedStrings,

/// This field is used when emitting an object; `navs_exe` used otherwise.
/// Does not include externs since that data lives elsewhere.
navs_obj: std.array_hash_map.Auto(InternPool.Nav.Index, ZcuDataObj) = .empty,
/// This field is unused when emitting an object; `navs_obj` used otherwise.
/// Does not include externs since that data lives elsewhere.
navs_exe: std.array_hash_map.Auto(InternPool.Nav.Index, ZcuDataExe) = .empty,
/// Tracks all InternPool values referenced by codegen. Needed for outputting
/// the data segment. This one does not track ref count because object files
/// require using max LEB encoding for these references anyway.
uavs_obj: std.array_hash_map.Auto(InternPool.Index, ZcuDataObj) = .empty,
/// Tracks ref count to optimize LEB encodings for UAV references.
uavs_exe: std.array_hash_map.Auto(InternPool.Index, ZcuDataExe) = .empty,
/// Indexes of UAVs in the table above whose data has to be lowered again, because the layout of a
/// type changed after an earlier update lowered it. Empty except while lowering.
outdated_uavs: std.ArrayList(u32) = .empty,
/// Sparse table of uavs that need to be emitted with greater alignment than
/// the default for the type.
overaligned_uavs: std.array_hash_map.Auto(InternPool.Index, Alignment) = .empty,
/// When the key is an enum type, this represents a `@tagName` function.
zcu_funcs: std.array_hash_map.Auto(InternPool.Index, ZcuFunc) = .empty,
/// Globals defined in `Zcu.global_assembly` via `.globaltype <name>, <valtype>`.
asm_globals: std.array_hash_map.Auto(String, GlobalType4) = .empty,
nav_exports: std.array_hash_map.Auto(NavExport, Zcu.Export.Index) = .empty,
uav_exports: std.array_hash_map.Auto(UavExport, Zcu.Export.Index) = .empty,
imports: std.array_hash_map.Auto(InternPool.Nav.Index, String) = .empty,
/// The subset of `imports` that the Zig code of the current update refers to. Populated by `flush`.
zcu_externs: std.array_hash_map.Auto(InternPool.Nav.Index, ExternUse) = .empty,
/// Variables that the Zig code of this update accesses as thread-local.
zcu_tls_accesses: std.array_hash_map.Auto(InternPool.Nav.Index, void) = .empty,

dwarf: ?Dwarf = null,

flush_buffer: Flush = .{},

/// Populated by `markInputs` based on object files. Next, it is copied into
/// `Flush.missing_exports`.
missing_exports: std.array_hash_map.Auto(String, void) = .empty,
entry_resolution: FunctionImport.Resolution = .unresolved,

/// Empty when outputting an object.
function_exports: std.array_hash_map.Auto(String, FunctionIndex) = .empty,
hidden_function_exports: std.array_hash_map.Auto(String, FunctionIndex) = .empty,
global_exports: std.ArrayList(GlobalExport) = .empty,
tag_exports: std.ArrayList(TagExport) = .empty,

/// Ordered list of non-import functions that will appear in the final binary.
functions: std.array_hash_map.Auto(FunctionImport.Resolution, void) = .empty,

/// Functions that the objects need and that no object defines. `flush` gets a copy of this table and
/// adds the externs of the Zcu. Then Zcu exports are applied to remove elements from the copy, and
/// the remainder are either undefined symbol errors, or import section entries depending on the
/// output mode.
function_imports: std.array_hash_map.Auto(String, FunctionImportId) = .empty,

/// Data symbols that the objects need and that no object defines. `flush` handles a copy of this
/// table like the one of `function_imports`.
data_imports: std.array_hash_map.Auto(String, DataImportId) = .empty,
/// Set of data symbols that will appear in the final binary when outputting an object file.
datas: std.array_hash_map.Auto(ObjectDataImport.Resolution, void) = .empty,
/// Set of data segment symbols that will appear in the final binary. Used to populate
/// `Flush.data_segments` before sorting.
data_segments: std.array_hash_map.Auto(DataSegmentId, void) = .empty,

/// Ordered list of non-import globals that will appear in the final binary.
globals: std.array_hash_map.Auto(GlobalImport.Resolution, void) = .empty,
got_globals: std.array_hash_map.Auto(GotGlobal, void) = .empty,
/// Symbols that the code of an object accesses as thread-local, with the first such object.
tls_accesses: std.array_hash_map.Auto(String, ObjectIndex) = .empty,
/// Symbols that position-independent code expects in the same module, with the first such object.
relative_accesses: std.array_hash_map.Auto(GotGlobal, ObjectIndex) = .empty,
/// Symbols whose addresses are stored in data. Only used if the output can import them.
data_pointers: std.array_hash_map.Auto(GotGlobal, void) = .empty,
/// Variables whose addresses have to be known now, although `importsData`.
fixed_accesses: std.array_hash_map.Auto(String, void) = .empty,
/// The symbols `__start_<section>` and `__stop_<section>` that something refers to.
section_bounds: std.array_hash_map.Auto(String, SectionBound) = .empty,
global_imports: std.array_hash_map.Auto(String, GlobalImportId) = .empty,

/// Ordered list of non-import tags that will appear in the final binary.
tags: std.array_hash_map.Auto(TagImport.Resolution, void) = .empty,
tag_imports: std.array_hash_map.Auto(String, TagImport.Index) = .empty,

/// Ordered list of non-import tables that will appear in the final binary.
tables: std.array_hash_map.Auto(TableImport.Resolution, void) = .empty,
table_imports: std.array_hash_map.Auto(String, TableImport.Index) = .empty,

/// All functions that have had their address taken and therefore might be
/// called via a `call_indirect` function.
zcu_indirect_function_set: std.array_hash_map.Auto(InternPool.Nav.Index, void) = .empty,
object_indirect_function_import_set: std.array_hash_map.Auto(String, void) = .empty,
object_indirect_function_set: std.array_hash_map.Auto(ObjectFunctionIndex, void) = .empty,

error_name_table_ref_count: u32 = 0,
tag_name_table_ref_count: u32 = 0,

any_passive_inits: bool = false,
/// Whether the data of the Zcu needs `any_passive_inits`.
zcu_passive_inits: bool = false,
/// Whether objects use the same function with different types.
any_function_type_mismatch: bool = false,
/// Whether data contains the index of a function, so that the optimizer must not remove functions.
any_function_index_in_data: bool = false,
/// All MIR instructions for all Zcu functions.
mir_instructions: std.MultiArrayList(Mir.Inst) = .empty,
/// Corresponds to `mir_instructions`.
mir_extra: std.ArrayList(u32) = .empty,
/// All local types for all Zcu functions.
mir_locals: std.ArrayList(std.wasm.Valtype) = .empty,

params_scratch: std.ArrayList(std.wasm.Valtype) = .empty,
/// The results of `zcuFunctionType` in this update. In the next one, a type can have another layout.
zcu_function_types: std.AutoHashMapUnmanaged(InternPool.Index, FunctionType.Index) = .empty,
returns_scratch: std.ArrayList(std.wasm.Valtype) = .empty,

/// All Zcu error names in order, null-terminated, concatenated. No need to
/// serialize; trivially reconstructed.
error_name_bytes: std.ArrayList(u8) = .empty,
/// For each Zcu error, in order, offset into `error_name_bytes` where the name
/// is stored. No need to serialize; trivially reconstructed.
error_name_offs: std.ArrayList(u32) = .empty,

tag_name_bytes: std.ArrayList(u8) = .empty,
tag_name_offs: std.ArrayList(u32) = .empty,

pub const TagNameOff = extern struct {
    off: u32,
    len: u32,
};

/// Index into `tag_imports` followed by `tags`.
pub const TagIndex = enum(u32) {
    _,

    pub fn fromResolution(wasm: *const Wasm, resolution: TagImport.Resolution) ?TagIndex {
        const i = wasm.tags.getIndex(resolution) orelse return null;
        return @fromBackingInt(@intCast(wasm.flush_buffer.tag_imports.entries.len + i));
    }

    pub fn fromObjectTag(wasm: *const Wasm, index: ObjectTagIndex) TagIndex {
        return fromResolution(wasm, .fromObjectTag(index)).?;
    }

    pub fn fromObjectTagHandlingWeak(wasm: *const Wasm, index: ObjectTagIndex) TagIndex {
        const tag = index.ptr(wasm);
        return if (tag.flags.binding == .weak)
            fromSymbolName(wasm, tag.name.unwrap().?)
        else
            fromObjectTag(wasm, index);
    }

    pub fn fromSymbolName(wasm: *const Wasm, name: String) TagIndex {
        if (wasm.flush_buffer.tag_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        const import = wasm.object_tag_imports.getPtr(name).?;
        return fromResolution(wasm, import.resolution).?;
    }
};

pub const UavFixup = extern struct {
    uavs_exe_index: UavsExeIndex,
    /// Index into `string_bytes`.
    offset: u32,
    addend: u64,
};

pub const NavFixup = extern struct {
    nav_index: InternPool.Nav.Index,
    /// Index into `string_bytes`.
    offset: u32,
    addend: u64,
};

/// How Zig code uses an extern function.
pub const ExternUse = struct {
    is_called: bool = false,
    needs_address: bool = false,

    fn add(use: *ExternUse, other: ExternUse) void {
        use.is_called = use.is_called or other.is_called;
        use.needs_address = use.needs_address or other.needs_address;
    }
};

pub const FuncTableFixup = extern struct {
    nav_index: InternPool.Nav.Index,
    /// Index into `string_bytes`.
    offset: u32,
};

const Contents = struct {
    bytes: []const u8,
    /// Null: `bytes` was allocated.
    map: ?Io.File.MemoryMap = null,

    fn deinit(contents: *Contents, comp: *const Compilation) void {
        if (contents.map) |*map| map.destroy(comp.io) else comp.gpa.free(contents.bytes);
        contents.* = undefined;
    }
};

/// The content of an object or an archive that arrived, but is not parsed yet.
const PendingInput = struct {
    kind: enum { object, archive, shared_library },
    path: Path,
    contents: Contents,
    must_link: bool,
    is_lazy: bool,
    rank: u32,
    /// Whether it is one of `runtimeLibraries`.
    is_runtime: bool,
    /// Whether LLVM wrote it for the Zcu.
    is_llvm: bool,

    fn isForeign(input: PendingInput) bool {
        return !input.is_runtime and !input.is_llvm;
    }

    fn lessThan(_: void, a: PendingInput, b: PendingInput) bool {
        return a.rank < b.rank;
    }
};

const InputFile = struct {
    kind: @FieldType(PendingInput, "kind"),
    path: Path,
    must_link: bool,
};

const ThinMember = struct {
    path: Path,
    /// `null` if the file was missing.
    stat: ?Io.File.Stat,
};

const Input = union(enum) {
    object: ObjectIndex,
    bitcode: Lto.File.Index,
    /// If the output is a static library.
    member: Archive.NewMember,
    /// The members of a static library that `lazy_members` has at these indexes.
    lazy_members: struct { start: u32, end: u32 },
    /// Index into `shared_libraries`.
    shared_library: u32,
    /// The code of the Zcu, unless LLVM makes an object of it.
    zcu,
};

pub const LazyMember = struct {
    path: Path,
    /// If the file at `path` is a static library, and not an object after `--start-lib`.
    name: ?[]const u8,
    contents: []const u8,
    kind: enum { object, bitcode },
    is_runtime: bool = false,
    /// `Archive.Member.offset`
    offset: u64,
    /// The global symbols that the member defines.
    symbols: std.ArrayList([]const u8) = .empty,
    /// Set when the member is parsed. That happens once, even if later updates link it again.
    object: ?ObjectIndex = null,
    /// Set if the member is bitcode, unless this compiler cannot read it.
    bitcode: ?Lto.File.Index = null,
};

/// Index into `objects`.
pub const ObjectIndex = enum(u32) {
    _,

    pub fn ptr(index: ObjectIndex, wasm: *const Wasm) *Object {
        return &wasm.objects.items[@backingInt(index)];
    }
};

/// Index into `Wasm.functions`.
pub const FunctionIndex = enum(u32) {
    _,

    pub fn ptr(index: FunctionIndex, wasm: *const Wasm) *FunctionImport.Resolution {
        return &wasm.functions.keys()[@backingInt(index)];
    }

    pub fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?FunctionIndex {
        return fromResolution(wasm, .fromIpNav(wasm, nav_index));
    }

    pub fn fromTagIndexType(wasm: *const Wasm, tag_type: InternPool.Index) ?FunctionIndex {
        const zcu_func: ZcuFunc.Index = @fromBackingInt(@intCast(wasm.zcu_funcs.getIndex(tag_type) orelse return null));
        return fromResolution(wasm, .pack(wasm, .{ .zcu_func = zcu_func }));
    }

    pub fn fromSymbolName(wasm: *const Wasm, name: String) ?FunctionIndex {
        if (wasm.object_function_imports.getPtr(name)) |import| {
            if (import.flags.binding != .weak and import.resolution != .unresolved) {
                return fromResolution(wasm, import.resolution);
            }
        }
        if (wasm.function_exports.get(name)) |index| return index;
        if (wasm.hidden_function_exports.get(name)) |index| return index;
        if (wasm.object_function_imports.getPtr(name)) |import| {
            if (import.flags.binding == .weak and import.resolution != .unresolved) {
                return fromResolution(wasm, import.resolution);
            }
        }
        if (name == wasm.preloaded_strings.__wasm_init_memory) return fromResolution(wasm, .__wasm_init_memory);
        if (name == wasm.preloaded_strings.__wasm_apply_global_tls_relocs) return fromResolution(wasm, .__wasm_apply_global_tls_relocs);
        if (name == wasm.preloaded_strings.__wasm_call_ctors) return fromResolution(wasm, .__wasm_call_ctors);
        if (name == wasm.preloaded_strings.__wasm_init_tls) return fromResolution(wasm, .__wasm_init_tls);
        return null;
    }

    pub fn fromResolution(wasm: *const Wasm, resolution: FunctionImport.Resolution) ?FunctionIndex {
        const i = wasm.functions.getIndex(resolution) orelse return null;
        return @fromBackingInt(@intCast(i));
    }
};

pub const GlobalExport = extern struct {
    name: String,
    /// The index in the output depends on the number of imports, which is not known yet.
    resolution: GlobalImport.Resolution,
};

pub const Pic = enum {
    none,
    shared_library,
    pie,

    fn init(comp: *const Compilation) Pic {
        const target = &comp.root_mod.resolved_target.result;
        if (comp.config.isWasmSharedLibrary(target)) return .shared_library;
        const is_component = target.os.tag == .wasip2 or target.os.tag == .wasip3;
        return if (comp.config.output_mode == .Exe and comp.config.pie and !is_component) .pie else .none;
    }
};

/// Whether the module writes its data to the memory only once, because each thread has an instance.
fn hasPassiveData(wasm: *const Wasm) bool {
    return wasm.base.comp.config.shared_memory;
}

/// Whether a module at a fixed address gets the addresses of undefined variables from the dynamic
/// linker. Only its data and code compiled with -fPIC can use them.
pub fn importsData(wasm: *const Wasm) bool {
    if (wasm.options.unresolved_symbols != .import_dynamic or wasm.pic != .none or wasm.base.isRelocatable()) return false;
    return switch (wasm.base.comp.root_mod.resolved_target.result.os.tag) {
        .wasip2, .wasip3 => false, // A component can only import functions.
        else => true,
    };
}

pub fn importsMemory(wasm: *const Wasm) bool {
    return wasm.base.comp.config.import_memory or wasm.pic == .shared_library;
}

/// Which symbols are exported if nothing asks for each of them.
pub const DefaultExports = enum {
    none,
    visible,
    all,

    pub fn contains(exports: DefaultExports, is_hidden: bool) bool {
        return switch (exports) {
            .none => false,
            .visible => !is_hidden,
            .all => true,
        };
    }
};

pub fn defaultExports(wasm: *const Wasm) DefaultExports {
    if (wasm.options.export_all and !wasm.base.isRelocatable()) return .all;
    return if (wasm.base.comp.config.rdynamic or wasm.pic == .shared_library) .visible else .none;
}

pub const TagExport = extern struct {
    name: String,
    resolution: TagImport.Resolution,
};

pub fn shouldExportStackPointerForConfig(
    output_mode: std.lang.OutputMode,
    link_mode: std.lang.LinkMode,
    rdynamic: bool,
    wasi_exec_model: std.lang.WasiExecModel,
    os_tag: std.Target.Os.Tag,
) bool {
    if (output_mode == .Obj or (output_mode == .Lib and link_mode == .static)) return false;
    return rdynamic or
        wasi_exec_model == .reactor or
        (output_mode == .Lib and os_tag.isWasi()) or
        os_tag == .wasip3;
}

pub fn shouldExportStackPointer(wasm: *const Wasm) bool {
    if (wasm.base.isRelocatable() or wasm.pic != .none) return false;
    const comp = wasm.base.comp;
    const target = &comp.root_mod.resolved_target.result;
    return shouldExportStackPointerForConfig(
        comp.config.output_mode,
        comp.config.link_mode,
        comp.config.rdynamic,
        comp.config.wasi_exec_model,
        target.os.tag,
    );
}

/// Whether the module can import and export mutable globals. All engines that can load a component or a
/// shared library have that feature.
pub fn canShareMutableGlobals(wasm: *const Wasm, cpu_features: std.Target.Cpu.Feature.Set) bool {
    return switch (wasm.base.comp.root_mod.resolved_target.result.os.tag) {
        .wasip2, .wasip3 => true,
        else => wasm.pic != .none or cpu_features.isEnabled(@backingInt(std.Target.wasm.Feature.mutable_globals)),
    };
}

/// Whether something asks for the export of this symbol, unlike `-rdynamic` and `--export-all`.
pub fn isExportedByName(wasm: *const Wasm, name: String) bool {
    if (wasm.host_dependencies.contains(name)) return true;
    for ([_][]const []const u8{ wasm.export_symbol_names, wasm.options.export_if_defined }) |names| {
        for (names) |exported| if (mem.eql(u8, exported, name.slice(wasm))) return true;
    }
    return false;
}

/// Returns true when `__indirect_function_table` should be exported by default
/// so Component Model `thread.new-indirect` (`0x27`) can alias it on `wasip3`.
/// Suppressed for `--pie`, `--shared`, and `--import-table` modes where the table
/// is imported rather than exported.
pub fn shouldExportTableForConfig(
    output_mode: std.lang.OutputMode,
    link_mode: std.lang.LinkMode,
    pie: bool,
    import_table: bool,
    os_tag: std.Target.Os.Tag,
) bool {
    if (import_table or pie) return false;
    if (output_mode == .Obj or output_mode == .Lib) return false;
    _ = link_mode;
    return os_tag == .wasip3;
}

pub fn shouldExportTable(wasm: *const Wasm) bool {
    if (wasm.base.isRelocatable()) return false;
    const comp = wasm.base.comp;
    const target = &comp.root_mod.resolved_target.result;
    return shouldExportTableForConfig(
        comp.config.output_mode,
        comp.config.link_mode,
        comp.config.pie,
        wasm.import_table,
        target.os.tag,
    );
}

pub fn functionTableBase(wasm: *const Wasm) u32 {
    if (wasm.pic != .none) return 0; // Relative to `__table_base`.
    const table_base = wasm.table_base orelse 1;
    return @intCast(if (table_base == 0) 1 else table_base);
}

pub fn isUndefinedWeakFunction(wasm: *const Wasm, name: String) bool {
    if (wasm.flush_buffer.function_imports.get(name)) |id| {
        if (id.flags(wasm).binding == .strong) return false;
    }
    if (wasm.flush_buffer.merged_imports.contains(name)) return false;
    if (wasm.function_exports.contains(name) or wasm.hidden_function_exports.contains(name)) return false;
    const import = wasm.object_function_imports.getPtr(name) orelse return false;
    if (import.flags.binding != .weak) return false;
    return switch (import.resolution.unpack(wasm)) {
        .unresolved, .weak_function => true,
        else => false,
    };
}

/// Whether the nav is a weak extern of the Zcu, which is part of the symbol table. See `linkZcu`.
pub fn isWeakExtern(wasm: *const Wasm, nav_index: InternPool.Nav.Index) bool {
    if (wasm.base.isRelocatable()) return false;
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    const ext = ip.getNav(nav_index).getExtern(ip) orelse return false;
    return ext.linkage == .weak;
}

/// Whether the function is a weak extern of the Zcu that nothing defines, so that its address is null.
pub fn isNullFunctionNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) bool {
    if (wasm.base.isRelocatable()) return false;
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    const ext = ip.getNav(nav_index).getExtern(ip) orelse return false;
    if (ext.linkage != .weak) return false;
    return wasm.isUndefinedWeakFunction(wasm.imports.get(ext.owner_nav) orelse return false);
}

/// The same for a variable.
pub fn isNullDataNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) bool {
    if (!wasm.isWeakExtern(nav_index)) return false;
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    const name = wasm.imports.get(ip.getNav(nav_index).getExtern(ip).?.owner_nav) orelse return false;
    return wasm.dataResolutionByName(name) == null and ObjectDataImport.Resolution.fromSyntheticName(wasm, name) == null;
}

/// Whether the output has the debug information of the objects. It keeps `Flush` from running the
/// optimizer, which moves code. Zig code of our own backend needs that, and has no debug information.
/// The C library can be such code too, but in a C program, the debug information is more important.
pub fn keepsDebugInfo(wasm: *const Wasm) bool {
    const comp = wasm.base.comp;
    const is_own_zig_code = comp.zcu != null and !comp.config.use_llvm;
    return comp.config.debug_format != .strip and (wasm.base.isRelocatable() or !is_own_zig_code);
}

/// Returns true when `wasip3` cooperative threads require non-shared-memory
/// TLS (`__tls_base`/`__wasm_init_tls` with a passive TLS data segment).
pub fn hasCooperativeTls(wasm: *const Wasm) bool {
    if (wasm.base.isRelocatable()) return false;
    const comp = wasm.base.comp;
    const target = &comp.root_mod.resolved_target.result;
    return target.os.tag == .wasip3 and comp.config.any_non_single_threaded;
}

pub fn appendGlobalExportUnique(wasm: *Wasm, gpa: Allocator, exp: GlobalExport) Allocator.Error!void {
    for (wasm.global_exports.items) |existing| {
        if (existing.name == exp.name) return;
    }
    try wasm.global_exports.append(gpa, exp);
}

pub fn exportSyntheticObjectGlobals(
    wasm: *Wasm,
    gpa: Allocator,
    missing_exports: *std.array_hash_map.Auto(String, void),
) Allocator.Error!void {
    for (wasm.object_global_imports.keys(), wasm.object_global_imports.values()) |name, import| {
        if (!import.flags.exported) continue;
        const maybe_global_res: ?GlobalImport.Resolution = switch (import.resolution.unpack(wasm)) {
            .__heap_base,
            .__heap_end,
            .__memory_base,
            .__stack_pointer,
            .__table_base,
            .__tls_align,
            .__tls_base,
            .__tls_size,
            => import.resolution,
            .unresolved => if (name == wasm.preloaded_strings.__heap_base)
                .__heap_base
            else if (name == wasm.preloaded_strings.__heap_end)
                .__heap_end
            else if (name == wasm.preloaded_strings.__memory_base)
                .__memory_base
            else if (name == wasm.preloaded_strings.__stack_pointer)
                .__stack_pointer
            else if (name == wasm.preloaded_strings.__table_base)
                .__table_base
            else if (name == wasm.preloaded_strings.__tls_align)
                .__tls_align
            else if (name == wasm.preloaded_strings.__tls_base)
                .__tls_base
            else if (name == wasm.preloaded_strings.__tls_size)
                .__tls_size
            else
                null,
            else => null,
        };
        if (maybe_global_res) |global_res| {
            try wasm.globals.put(gpa, global_res, {});
            try wasm.appendGlobalExportUnique(gpa, .{
                .name = name,
                .resolution = global_res,
            });
            _ = missing_exports.swapRemove(name);
        }
    }
    if (missing_exports.swapRemove(wasm.preloaded_strings.__memory_base)) {
        try wasm.globals.put(gpa, .__memory_base, {});
        try wasm.appendGlobalExportUnique(gpa, .{
            .name = wasm.preloaded_strings.__memory_base,
            .resolution = .__memory_base,
        });
    }
    if (missing_exports.swapRemove(wasm.preloaded_strings.__table_base)) {
        try wasm.globals.put(gpa, .__table_base, {});
        try wasm.appendGlobalExportUnique(gpa, .{
            .name = wasm.preloaded_strings.__table_base,
            .resolution = .__table_base,
        });
    }
}

/// 0. Index into `Flush.function_imports`
/// 1. Index into `Flush.intrinsic_function_imports`
/// 2. Index into `functions`.
///
/// Note that function_imports indexes are subject to swap removals during
/// `flush`.
pub const OutputFunctionIndex = enum(u32) {
    _,

    pub fn fromResolution(wasm: *const Wasm, resolution: FunctionImport.Resolution) ?OutputFunctionIndex {
        return fromFunctionIndex(wasm, FunctionIndex.fromResolution(wasm, resolution) orelse return null);
    }

    pub fn fromFunctionIndex(wasm: *const Wasm, index: FunctionIndex) OutputFunctionIndex {
        return @fromBackingInt(@intCast(
            wasm.flush_buffer.function_imports.entries.len +
                wasm.flush_buffer.intrinsic_function_imports.entries.len +
                @backingInt(index),
        ));
    }

    pub fn fromObjectFunction(wasm: *const Wasm, index: ObjectFunctionIndex) OutputFunctionIndex {
        return fromResolution(wasm, .fromObjectFunction(wasm, index)).?;
    }

    pub fn fromObjectFunctionHandlingWeak(wasm: *const Wasm, index: ObjectFunctionIndex) OutputFunctionIndex {
        const ptr = index.ptr(wasm);
        if (ptr.flags.binding == .weak) {
            const name = ptr.name.unwrap().?;
            return fromSymbolName(wasm, name);
        }
        return fromResolution(wasm, .fromObjectFunction(wasm, index)).?;
    }

    pub fn fromIpIndexOptional(wasm: *const Wasm, ip_index: InternPool.Index) ?OutputFunctionIndex {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        return switch (ip.indexToKey(ip_index)) {
            .@"extern" => |ext| {
                if (!wasm.zcu_externs.contains(ext.owner_nav)) return null;
                const name = wasm.imports.get(ext.owner_nav) orelse return null;
                return fromSymbolName(wasm, name);
            },
            else => fromResolution(wasm, FunctionImport.Resolution.fromIpIndexOptional(wasm, ip_index) orelse return null),
        };
    }

    pub fn fromIpIndex(wasm: *const Wasm, ip_index: InternPool.Index) OutputFunctionIndex {
        return fromIpIndexOptional(wasm, ip_index).?;
    }

    pub fn fromIpNavOptional(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?OutputFunctionIndex {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav = ip.getNav(nav_index);
        return fromIpIndexOptional(wasm, nav.resolved.?.value);
    }

    pub fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) OutputFunctionIndex {
        return fromIpNavOptional(wasm, nav_index).?;
    }

    pub fn fromTagIndexType(wasm: *const Wasm, tag_type: InternPool.Index) OutputFunctionIndex {
        return fromFunctionIndex(wasm, FunctionIndex.fromTagIndexType(wasm, tag_type).?);
    }

    pub fn fromSymbolName(wasm: *const Wasm, name: String) OutputFunctionIndex {
        return fromSymbolNameOptional(wasm, name) orelse {
            if (std.debug.runtime_safety) {
                std.debug.panic("function index for symbol not found: {s}", .{name.slice(wasm)});
            } else unreachable;
        };
    }

    /// Returns null if the output does not have the function.
    pub fn fromSymbolNameOptional(wasm: *const Wasm, name: String) ?OutputFunctionIndex {
        if (wasm.flush_buffer.function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (wasm.flush_buffer.intrinsic_function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(
            wasm.flush_buffer.function_imports.entries.len + i,
        ));
        if (FunctionIndex.fromSymbolName(wasm, name)) |i| return fromFunctionIndex(wasm, i);
        const other_name = wasm.flush_buffer.merged_imports.get(name) orelse return null;
        return fromSymbolNameOptional(wasm, other_name);
    }
};

// Order
// 0. Flush.data_imports
// 1. Wasm.datas
pub const OutputDataIndex = enum(u32) {
    _,

    pub fn fromSymbolName(wasm: *const Wasm, name: String) OutputDataIndex {
        if (wasm.flush_buffer.data_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (wasm.dataResolutionByName(name)) |resolution| return fromResolution(wasm, resolution).?;
        if (std.debug.runtime_safety) {
            std.debug.panic("data index for symbol not found: {s}", .{name.slice(wasm)});
        } else unreachable;
    }

    pub fn fromObjectData(wasm: *const Wasm, index: ObjectData.Index) OutputDataIndex {
        return fromResolution(wasm, .fromObjectDataIndex(wasm, index.chaseWeak(wasm))).?;
    }

    pub fn fromResolution(wasm: *const Wasm, resolution: ObjectDataImport.Resolution) ?OutputDataIndex {
        const i = wasm.datas.getIndex(resolution) orelse return null;
        return @fromBackingInt(@intCast(wasm.flush_buffer.data_imports.entries.len + i));
    }

    pub fn fromUav(wasm: *const Wasm, ip_index: InternPool.Index) OutputDataIndex {
        const resolution: ObjectDataImport.Resolution = if (wasm.base.isRelocatable())
            .pack(wasm, .{ .uav_obj = @fromBackingInt(@intCast(wasm.uavs_obj.getIndex(ip_index).?)) })
        else
            .pack(wasm, .{ .uav_exe = @fromBackingInt(@intCast(wasm.uavs_exe.getIndex(ip_index).?)) });
        return fromResolution(wasm, resolution).?;
    }

    pub fn fromNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) OutputDataIndex {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav = ip.getNav(nav_index);
        if (nav.getExtern(ip) != null) {
            return fromSymbolName(wasm, wasm.imports.get(nav_index).?);
        }
        const resolution: ObjectDataImport.Resolution = if (wasm.base.isRelocatable())
            .pack(wasm, .{ .nav_obj = @fromBackingInt(@intCast(wasm.navs_obj.getIndex(nav_index).?)) })
        else
            .pack(wasm, .{ .nav_exe = @fromBackingInt(@intCast(wasm.navs_exe.getIndex(nav_index).?)) });
        return fromResolution(wasm, resolution).?;
    }
};

/// `resolveZcuCollisions` already chose between Zig code and objects. Only a symbol that the linker
/// defines can be in both tables, because that happens before the exports of Zig code are known.
pub fn dataResolutionByName(wasm: *const Wasm, name: String) ?ObjectDataImport.Resolution {
    if (wasm.flush_buffer.data_exports.get(name)) |symbol| return symbol.resolution;
    const import = wasm.object_data_imports.getPtr(name) orelse return null;
    return if (import.resolution == .unresolved) null else import.resolution;
}

/// Index into `Wasm.globals`.
pub const GlobalIndex = enum(u32) {
    _,

    /// The index of the stack pointer among the imports of a position-independent module, and among the
    /// other globals of a program. Only if there is a Zcu, and not for an object.
    const stack_pointer: GlobalIndex = @fromBackingInt(@intCast(0));

    pub fn stackPointer(wasm: *const Wasm) GlobalIndex {
        assert(!wasm.base.isRelocatable());
        assert(wasm.base.comp.zcu != null);
        if (wasm.pic != .none) return stack_pointer;
        return @fromBackingInt(@intCast(wasm.flush_buffer.globalImportsLen() + @backingInt(stack_pointer)));
    }

    pub fn fromResolution(wasm: *const Wasm, resolution: GlobalImport.Resolution) ?GlobalIndex {
        const i = wasm.globals.getIndex(resolution) orelse return null;
        return @fromBackingInt(@intCast(wasm.flush_buffer.globalImportsLen() + i));
    }

    pub fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?GlobalIndex {
        return fromResolution(wasm, .fromIpNav(wasm, nav_index));
    }

    pub fn fromObjectGlobal(wasm: *const Wasm, i: ObjectGlobalIndex) GlobalIndex {
        return fromResolution(wasm, .fromObjectGlobal(wasm, i)).?;
    }

    pub fn fromObjectGlobalHandlingWeak(wasm: *const Wasm, index: ObjectGlobalIndex) GlobalIndex {
        const global = index.ptr(wasm);
        return if (global.flags.binding == .weak)
            fromSymbolName(wasm, global.name.unwrap().?)
        else
            fromObjectGlobal(wasm, index);
    }

    pub fn fromSymbolName(wasm: *const Wasm, name: String) GlobalIndex {
        return fromSymbolNameOptional(wasm, name).?;
    }

    /// Returns null if the output does not have the global.
    pub fn fromSymbolNameOptional(wasm: *const Wasm, name: String) ?GlobalIndex {
        const f = &wasm.flush_buffer;
        if (f.global_imports.getIndex(f.merged_imports.get(name) orelse name)) |i| return @fromBackingInt(@intCast(i));
        if (name == wasm.preloaded_strings.__heap_base) return fromResolution(wasm, .__heap_base);
        if (name == wasm.preloaded_strings.__heap_end) return fromResolution(wasm, .__heap_end);
        if (name == wasm.preloaded_strings.__memory_base) return fromResolution(wasm, .__memory_base);
        if (name == wasm.preloaded_strings.__stack_pointer) return fromResolution(wasm, .__stack_pointer);
        if (name == wasm.preloaded_strings.__table_base) return fromResolution(wasm, .__table_base);
        if (name == wasm.preloaded_strings.__tls_align) return fromResolution(wasm, .__tls_align);
        if (name == wasm.preloaded_strings.__tls_base) return fromResolution(wasm, .__tls_base);
        if (name == wasm.preloaded_strings.__tls_size) return fromResolution(wasm, .__tls_size);
        if (wasm.asm_globals.getIndex(name)) |i| {
            return fromResolution(wasm, .pack(wasm, .{ .asm_global = @fromBackingInt(@intCast(i)) }));
        }
        const import = wasm.object_global_imports.getPtr(name) orelse return null;
        if (import.resolution == .unresolved) return null;
        return fromResolution(wasm, import.resolution);
    }
};

/// Index into `table_imports` followed by `tables`.
pub const TableIndex = enum(u32) {
    _,

    pub fn fromObjectTable(wasm: *const Wasm, i: ObjectTableIndex) TableIndex {
        return @fromBackingInt(@intCast(wasm.table_imports.entries.len + wasm.tables.getIndex(.fromObjectTable(i)).?));
    }

    pub fn fromSymbolName(wasm: *const Wasm, name: String) TableIndex {
        if (wasm.table_imports.getIndex(wasm.flush_buffer.merged_imports.get(name) orelse name)) |idx| {
            return @fromBackingInt(@intCast(idx));
        }
        const import = wasm.object_table_imports.getPtr(name).?;
        return @fromBackingInt(@intCast(wasm.table_imports.entries.len + wasm.tables.getIndex(import.resolution).?));
    }
};

/// The table that function pointers are indexes of, if there is one.
pub fn functionTableIndex(wasm: *const Wasm) ?TableIndex {
    const name = wasm.preloaded_strings.__indirect_function_table;
    if (wasm.table_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
    const i = wasm.tables.getIndex(.__indirect_function_table) orelse return null;
    return @fromBackingInt(@intCast(wasm.table_imports.entries.len + i));
}

/// The first N indexes correspond to input objects (`objects`) array.
/// After that, the indexes correspond to the `source_locations` array,
/// representing a location in a Zig source file that can be pinpointed
/// precisely via AST node and token.
pub const SourceLocation = enum(u32) {
    /// From the Zig compilation unit but no precise source location.
    zig_object_nofile = std.math.maxInt(u32) - 1,
    none = std.math.maxInt(u32),
    _,

    /// Index into `source_locations`.
    pub const Index = enum(u32) {
        _,
    };

    pub const Unpacked = union(enum) {
        none,
        zig_object_nofile,
        object_index: ObjectIndex,
        source_location_index: Index,
    };

    pub fn pack(unpacked: Unpacked, wasm: *const Wasm) SourceLocation {
        _ = wasm;
        return switch (unpacked) {
            .zig_object_nofile => .zig_object_nofile,
            .none => .none,
            .object_index => |object_index| @fromBackingInt(@intCast(@backingInt(object_index))),
            .source_location_index => @panic("TODO"),
        };
    }

    pub fn unpack(sl: SourceLocation, wasm: *const Wasm) Unpacked {
        return switch (sl) {
            .zig_object_nofile => .zig_object_nofile,
            .none => .none,
            _ => {
                const i = @backingInt(sl);
                if (i < wasm.objects.items.len) return .{ .object_index = @fromBackingInt(@intCast(i)) };
                const sl_index = i - wasm.objects.items.len;
                _ = sl_index;
                @panic("TODO");
            },
        };
    }

    pub fn fromObject(object_index: ObjectIndex, wasm: *const Wasm) SourceLocation {
        return pack(.{ .object_index = object_index }, wasm);
    }

    /// For messages. The object that LLVM makes of the Zcu is a temporary file, so its path says
    /// nothing to users.
    pub fn unpackForMessage(sl: SourceLocation, wasm: *const Wasm) Unpacked {
        const unpacked = sl.unpack(wasm);
        const llvm_input = wasm.llvm_input orelse return unpacked;
        switch (wasm.inputs.items[llvm_input]) {
            .object => |llvm_object| switch (unpacked) {
                .object_index => |i| if (i == llvm_object) return .zig_object_nofile,
                else => {},
            },
            else => {},
        }
        return unpacked;
    }

    pub fn addError(sl: SourceLocation, wasm: *Wasm, comptime f: []const u8, args: anytype) void {
        const diags = &wasm.base.comp.link_diags;
        switch (sl.unpackForMessage(wasm)) {
            .none => unreachable,
            .zig_object_nofile => diags.addError("zig compilation unit: " ++ f, args),
            .object_index => |i| diags.addError("{f}: " ++ f, .{i.ptr(wasm).path} ++ args),
            .source_location_index => @panic("TODO"),
        }
    }

    pub fn addUndefinedError(sl: SourceLocation, wasm: *Wasm, comptime kind: []const u8, name: String) void {
        switch (sl.unpack(wasm)) {
            .object_index => |i| if (wasm.lto.fileThatNeeds(i, name)) |file| {
                const diags = &wasm.base.comp.link_diags;
                return diags.addError("{f}: undefined " ++ kind ++ ": {f}", .{ file.path, name.fmtSymbol(wasm) });
            },
            else => {},
        }
        sl.addError(wasm, "undefined " ++ kind ++ ": {f}", .{name.fmtSymbol(wasm)});
    }

    pub fn addNote(
        sl: SourceLocation,
        err: *link.Diags.ErrorWithNotes,
        comptime f: []const u8,
        args: anytype,
    ) void {
        err.addNote(f, args);
        const err_msg = &err.diags.msgs.items[err.index];
        err_msg.notes[err.note_slot - 1].source_location = .{ .wasm = sl };
    }

    pub fn fail(sl: SourceLocation, diags: *link.Diags, comptime format: []const u8, args: anytype) error{AlreadyReported} {
        return diags.failSourceLocation(.{ .wasm = sl }, format, args);
    }

    pub fn fmt(sl: SourceLocation, wasm: *const Wasm) Formatter {
        return .{ .sl = sl, .wasm = wasm };
    }

    pub const Formatter = struct {
        sl: SourceLocation,
        wasm: *const Wasm,

        pub fn format(self: Formatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (self.sl.unpackForMessage(self.wasm)) {
                .none => try writer.writeAll("the linker"),
                .zig_object_nofile => try writer.writeAll("zig compilation unit"),
                .object_index => |i| {
                    const obj = i.ptr(self.wasm);
                    try writer.print("{f}", .{obj.path});
                    if (obj.archive_member_name.slice(self.wasm)) |obj_name| {
                        try writer.print(" ({s})", .{std.fs.path.basename(obj_name)});
                    }
                },
                .source_location_index => @panic("TODO"),
            }
        }
    };

    pub fn string(
        sl: SourceLocation,
        msg: []const u8,
        bundle: *std.zig.ErrorBundle.Wip,
        wasm: *const Wasm,
    ) Allocator.Error!std.zig.ErrorBundle.String {
        return switch (sl.unpackForMessage(wasm)) {
            .none => try bundle.addString(msg),
            .zig_object_nofile => try bundle.printString("zig compilation unit: {s}", .{msg}),
            .object_index => |i| {
                const obj = i.ptr(wasm);
                return if (obj.archive_member_name.slice(wasm)) |obj_name|
                    try bundle.printString("{f} ({s}): {s}", .{ obj.path, std.fs.path.basename(obj_name), msg })
                else
                    try bundle.printString("{f}: {s}", .{ obj.path, msg });
            },
            .source_location_index => @panic("TODO"),
        };
    }
};

/// The lower bits of this ABI-match the flags here:
/// https://github.com/WebAssembly/tool-conventions/blob/df8d737539eb8a8f446ba5eab9dc670c40dfb81e/Linking.md#symbol-table-subsection
/// The upper bits are used for nefarious purposes.
pub const SymbolFlags = packed struct(u32) {
    binding: Binding = .strong,
    /// Indicating that this is a hidden symbol. Hidden symbols are not to be
    /// exported when performing the final link, but may be linked to other
    /// modules.
    visibility_hidden: bool = false,
    padding0: u1 = 0,
    /// For non-data symbols, this must match whether the symbol is an import
    /// or is defined; for data symbols, determines whether a segment is
    /// specified.
    undefined: bool = false,
    /// The symbol is intended to be exported from the wasm module to the host
    /// environment. This differs from the visibility flags in that it affects
    /// static linking.
    exported: bool = false,
    /// The symbol uses an explicit symbol name, rather than reusing the name
    /// from a wasm import. This allows it to remap imports from foreign
    /// WebAssembly modules into local symbols with different names.
    explicit_name: bool = false,
    /// The symbol is intended to be included in the linker output, regardless
    /// of whether it is used by the program. Same meaning as `retain`.
    no_strip: bool = false,
    /// The symbol resides in thread local storage.
    tls: bool = false,
    /// The symbol represents an absolute address. This means its offset is
    /// relative to the start of the wasm memory as opposed to being relative
    /// to a data segment.
    absolute: bool = false,

    // Above here matches the tooling conventions ABI.

    padding1: u12 = 0,
    /// Zig-specific. Dead things are allowed to be garbage collected.
    alive: bool = false,
    /// Zig-specific. Another file has the COMDAT group of the function too, and the output has its copy.
    discarded: bool = false,
    /// Zig-specific.
    global_type: GlobalType4 = .zero,
    /// Zig-specific.
    limits_has_max: bool = false,
    /// Zig-specific.
    limits_is_shared: bool = false,
    /// Zig-specific.
    ref_type: RefType1 = .funcref,

    pub const Binding = enum(u2) {
        strong = 0,
        /// Indicating that this is a weak symbol. When linking multiple modules
        /// defining the same symbol, all weak definitions are discarded if any
        /// strong definitions exist; then if multiple weak definitions exist all
        /// but one (unspecified) are discarded; and finally it is an error if more
        /// than one definition remains.
        weak = 1,
        /// Indicating that this is a local symbol. Local symbols are not to be
        /// exported, or linked to other modules/sections. The names of all
        /// non-local symbols must be unique, but the names of local symbols
        /// are not considered for uniqueness. A local function or global
        /// symbol cannot reference an import.
        local = 2,
    };

    /// Symbol tables do not have the type of a global or a table, only its definition or import has.
    pub fn withTypeOf(flags: SymbolFlags, other: SymbolFlags) SymbolFlags {
        var result = flags;
        result.global_type = other.global_type;
        result.limits_has_max = other.limits_has_max;
        result.limits_is_shared = other.limits_is_shared;
        result.ref_type = other.ref_type;
        return result;
    }

    pub fn initZigSpecific(flags: *SymbolFlags, no_strip: bool) void {
        flags.no_strip = no_strip;
        flags.alive = false;
        flags.discarded = false;
        flags.global_type = .zero;
        flags.limits_has_max = false;
        flags.limits_is_shared = false;
        flags.ref_type = .funcref;
    }

    pub fn isIncluded(flags: SymbolFlags, default_exports: DefaultExports, is_obj: bool, gc_sections: bool) bool {
        return flags.exported or
            (!flags.undefined and default_exports.contains(flags.visibility_hidden)) or
            (is_obj and flags.binding != .local) or
            ((flags.no_strip or !gc_sections) and !flags.undefined);
    }

    pub fn isExported(flags: SymbolFlags, default_exports: DefaultExports) bool {
        if (flags.undefined or flags.binding == .local) return false;
        return flags.exported or default_exports.contains(flags.visibility_hidden);
    }

    /// Returns the name as how it will be output into the final object
    /// file or binary. When `merge` is true, this will return the
    /// short name. i.e. ".rodata". When false, it returns the entire name instead.
    pub fn outputName(flags: SymbolFlags, name: []const u8, merge: bool) []const u8 {
        if (flags.tls) return ".tdata";
        if (!merge) return name;
        if (mem.startsWith(u8, name, ".rodata.")) return ".rodata";
        if (mem.startsWith(u8, name, ".text.")) return ".text";
        if (mem.startsWith(u8, name, ".data.")) return ".data";
        if (mem.startsWith(u8, name, ".bss.")) return ".bss";
        return name;
    }

    /// Masks off the Zig-specific stuff.
    pub fn toAbiInteger(flags: SymbolFlags) u32 {
        var copy = flags;
        copy.initZigSpecific(flags.no_strip);
        return @backingInt(copy);
    }
};

pub const GlobalType4 = packed struct(u4) {
    valtype: Valtype3,
    mutable: bool,

    pub const zero: GlobalType4 = @bitCast(@as(u4, 0));

    pub fn to(gt: GlobalType4) ObjectGlobal.Type {
        return .{
            .valtype = gt.valtype.to(),
            .mutable = gt.mutable,
        };
    }
};

/// Objects can have globals with types that `std.wasm.Valtype` lacks.
pub const GlobalValtype = enum(u8) {
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    v128 = 0x7b,
    funcref = 0x70,
    externref = 0x6f,
    exnref = 0x69,
};

pub const Valtype3 = enum(u3) {
    i32,
    i64,
    f32,
    f64,
    v128,
    funcref,
    externref,
    exnref,

    pub fn from(v: GlobalValtype) Valtype3 {
        return switch (v) {
            inline else => |tag| @field(Valtype3, @tagName(tag)),
        };
    }

    pub fn to(v: Valtype3) GlobalValtype {
        return switch (v) {
            inline else => |tag| @field(GlobalValtype, @tagName(tag)),
        };
    }
};

/// Index into `Wasm.navs_obj`.
pub const NavsObjIndex = enum(u32) {
    _,

    pub fn key(i: @This(), wasm: *const Wasm) *InternPool.Nav.Index {
        return &wasm.navs_obj.keys()[@backingInt(i)];
    }

    pub fn value(i: @This(), wasm: *const Wasm) *ZcuDataObj {
        return &wasm.navs_obj.values()[@backingInt(i)];
    }

    pub fn name(i: @This(), wasm: *const Wasm) [:0]const u8 {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav = ip.getNav(i.key(wasm).*);
        return nav.fqn.toSlice(ip);
    }
};

/// Index into `Wasm.navs_exe`.
pub const NavsExeIndex = enum(u32) {
    _,

    pub fn isTls(i: NavsExeIndex, wasm: *const Wasm) bool {
        return DataSegmentId.pack(wasm, .{ .nav_exe = i }).isTls(wasm);
    }

    pub fn key(i: @This(), wasm: *const Wasm) *InternPool.Nav.Index {
        return &wasm.navs_exe.keys()[@backingInt(i)];
    }

    pub fn value(i: @This(), wasm: *const Wasm) *ZcuDataExe {
        return &wasm.navs_exe.values()[@backingInt(i)];
    }

    pub fn name(i: @This(), wasm: *const Wasm) [:0]const u8 {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav = ip.getNav(i.key(wasm).*);
        return nav.fqn.toSlice(ip);
    }
};

/// Index into `Wasm.uavs_obj`.
pub const UavsObjIndex = enum(u32) {
    _,

    pub fn key(i: @This(), wasm: *const Wasm) *InternPool.Index {
        return &wasm.uavs_obj.keys()[@backingInt(i)];
    }

    pub fn value(i: @This(), wasm: *const Wasm) *ZcuDataObj {
        return &wasm.uavs_obj.values()[@backingInt(i)];
    }
};

/// Index into `Wasm.uavs_exe`.
pub const UavsExeIndex = enum(u32) {
    _,

    pub fn key(i: @This(), wasm: *const Wasm) *InternPool.Index {
        return &wasm.uavs_exe.keys()[@backingInt(i)];
    }

    pub fn value(i: @This(), wasm: *const Wasm) *ZcuDataExe {
        return &wasm.uavs_exe.values()[@backingInt(i)];
    }
};

/// Index into `Wasm.asm_globals`.
pub const AsmGlobalIndex = enum(u32) {
    _,

    pub fn key(i: @This(), wasm: *const Wasm) *String {
        return &wasm.asm_globals.keys()[@backingInt(i)];
    }

    pub fn value(i: @This(), wasm: *const Wasm) *GlobalType4 {
        return &wasm.asm_globals.values()[@backingInt(i)];
    }

    pub fn name(i: @This(), wasm: *const Wasm) []const u8 {
        return i.key(wasm).slice(wasm);
    }
};

/// Used when emitting a relocatable object.
pub const ZcuDataObj = extern struct {
    code: DataPayload,
    relocs: ZcuRelocation.Slice,
    /// See `ZcuDataExe.generation`.
    generation: u32,
};

/// Used when not emitting a relocatable object.
pub const ZcuDataExe = extern struct {
    code: DataPayload,
    /// Tracks how many references there are for the purposes of sorting data segments.
    count: u32,
    /// The last `Zcu.generation` which used this data. Set only for UAVs, see `refUav`.
    generation: u32,
};

/// An abstraction for calling `lowerZcuData` repeatedly until all data entries
/// are populated.
const ZcuDataStarts = struct {
    uavs_i: u32,

    fn init(wasm: *const Wasm) ZcuDataStarts {
        const is_obj = wasm.base.isRelocatable();
        return if (is_obj) initObj(wasm) else initExe(wasm);
    }

    fn initObj(wasm: *const Wasm) ZcuDataStarts {
        return .{
            .uavs_i = @intCast(wasm.uavs_obj.entries.len),
        };
    }

    fn initExe(wasm: *const Wasm) ZcuDataStarts {
        return .{
            .uavs_i = @intCast(wasm.uavs_exe.entries.len),
        };
    }

    fn finish(zds: ZcuDataStarts, wasm: *Wasm, pt: Zcu.PerThread) !void {
        const is_obj = wasm.base.isRelocatable();
        return if (is_obj) finishObj(zds, wasm, pt) else finishExe(zds, wasm, pt);
    }

    fn finishObj(zds: ZcuDataStarts, wasm: *Wasm, pt: Zcu.PerThread) !void {
        var uavs_i = zds.uavs_i;
        while (nextUav(wasm, &uavs_i, wasm.uavs_obj.entries.len)) |i| {
            // Call to `lowerZcuData` here possibly creates more entries in these tables.
            const zcu_data = try lowerZcuData(wasm, pt, wasm.uavs_obj.keys()[i]);
            wasm.uavs_obj.values()[i].code = zcu_data.code;
            wasm.uavs_obj.values()[i].relocs = zcu_data.relocs;
        }
    }

    fn finishExe(zds: ZcuDataStarts, wasm: *Wasm, pt: Zcu.PerThread) !void {
        var uavs_i = zds.uavs_i;
        while (nextUav(wasm, &uavs_i, wasm.uavs_exe.entries.len)) |i| {
            // Call to `lowerZcuData` here possibly creates more entries in these tables.
            const zcu_data = try lowerZcuData(wasm, pt, wasm.uavs_exe.keys()[i]);
            wasm.uavs_exe.values()[i].code = zcu_data.code;
        }
    }

    /// Returns the index of the next UAV to lower: first the new ones, then the outdated ones.
    fn nextUav(wasm: *Wasm, uavs_i: *u32, uavs_len: usize) ?u32 {
        if (uavs_i.* == uavs_len) return wasm.outdated_uavs.pop();
        defer uavs_i.* += 1;
        return uavs_i.*;
    }
};

pub const ZcuFunc = union {
    function: Function,
    tag_name: TagName,

    pub const Function = extern struct {
        /// Index into `Wasm.mir_instructions`.
        instructions_off: u32,
        /// This is unused except for as a safety slice bound and could be removed.
        instructions_len: u32,
        /// Index into `Wasm.mir_extra`.
        extra_off: u32,
        /// This is unused except for as a safety slice bound and could be removed.
        extra_len: u32,
        /// Index into `Wasm.mir_locals`.
        locals_off: u32,
        locals_len: u32,
        prologue: Mir.Prologue,
    };

    pub const TagName = extern struct {
        symbol_name: String,
        type_index: FunctionType.Index,
    };

    /// Index into `Wasm.zcu_funcs`.
    /// Note that swapRemove is sometimes performed on `zcu_funcs`.
    pub const Index = enum(u32) {
        _,

        pub fn key(i: @This(), wasm: *const Wasm) *InternPool.Index {
            return &wasm.zcu_funcs.keys()[@backingInt(i)];
        }

        pub fn value(i: @This(), wasm: *const Wasm) *ZcuFunc {
            return &wasm.zcu_funcs.values()[@backingInt(i)];
        }

        pub fn flags(i: @This(), wasm: *const Wasm) SymbolFlags {
            const zcu = wasm.base.comp.zcu.?;
            const ip = &zcu.intern_pool;
            const ip_index = i.key(wasm).*;
            switch (ip.indexToKey(ip_index)) {
                .func => |func| {
                    const nav = ip.getNav(func.owner_nav);
                    if (nav.getExtern(ip)) |ext| {
                        const name_slice = ext.name.toSlice(ip);
                        const name_string = wasm.getExistingString(name_slice).?;
                        return .{
                            .binding = switch (ext.linkage) {
                                .strong => .strong,
                                .weak => .weak,
                            },
                            .visibility_hidden = switch (ext.visibility) {
                                .default => false,
                                .hidden => true,
                                .protected => false,
                            },
                            .undefined = false,
                            .exported = wasm.missing_exports.contains(name_string),
                            .explicit_name = false,
                            .no_strip = false,
                            .tls = wasm.base.comp.config.any_non_single_threaded and ext.is_threadlocal,
                            .absolute = false,
                        };
                    } else {
                        return .{
                            .binding = .local,
                            .tls = wasm.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal",
                        };
                    }
                },
                .enum_type => {
                    return .{
                        .binding = .local,
                    };
                },
                else => unreachable,
            }
        }

        pub fn name(i: @This(), wasm: *const Wasm) [:0]const u8 {
            const zcu = wasm.base.comp.zcu.?;
            const ip = &zcu.intern_pool;
            const ip_index = i.key(wasm).*;
            switch (ip.indexToKey(ip_index)) {
                .func => |func| {
                    const nav = ip.getNav(func.owner_nav);
                    return nav.fqn.toSlice(ip);
                },
                .enum_type => {
                    return i.value(wasm).tag_name.symbol_name.slice(wasm);
                },
                else => unreachable,
            }
        }

        pub fn typeIndex(i: @This(), wasm: *Wasm) FunctionType.Index {
            const ip = &wasm.base.comp.zcu.?.intern_pool;
            switch (ip.indexToKey(i.key(wasm).*)) {
                .func => |func| return wasm.zcuFunctionType(func.ty),
                .enum_type => {
                    return i.value(wasm).tag_name.type_index;
                },
                else => unreachable,
            }
        }
    };
};

pub const NavExport = extern struct {
    name: String,
    nav_index: InternPool.Nav.Index,
};

pub const UavExport = extern struct {
    name: String,
    uav_index: InternPool.Index,
};

pub const FunctionImport = extern struct {
    flags: SymbolFlags,
    module_name: OptionalString,
    /// May be different than the key which is a symbol name.
    name: String,
    source_location: SourceLocation,
    resolution: Resolution,
    /// Without a definition, this is the type of any use, until `Flush` chooses that of a call.
    type: FunctionType.Index,

    /// Represents a synthetic function, a function from an object, or a
    /// function from the Zcu.
    pub const Resolution = enum(u32) {
        unresolved,
        __wasm_apply_data_relocs,
        __wasm_apply_global_tls_relocs,
        __wasm_call_ctors,
        __wasm_init_memory,
        __wasm_init_tls,
        __wasm_start,
        // Next, index into `object_functions`.
        // Next, index into `zcu_funcs`.
        // Values starting at `first_weak_function` index `weak_functions`.
        // Values starting at `first_mismatch_function` index `mismatch_functions`.
        _,

        const first_object_function = @backingInt(Resolution.__wasm_start) + 1;
        const first_weak_function: u32 = 1 << 31;
        const first_mismatch_function: u32 = first_weak_function + (1 << 30);

        pub const Unpacked = union(enum) {
            unresolved,
            __wasm_apply_data_relocs,
            __wasm_apply_global_tls_relocs,
            __wasm_call_ctors,
            __wasm_init_memory,
            __wasm_init_tls,
            __wasm_start,
            object_function: ObjectFunctionIndex,
            weak_function: WeakFunctionIndex,
            mismatch_function: MismatchFunction.Index,
            zcu_func: ZcuFunc.Index,
        };

        pub fn unpack(r: Resolution, wasm: *const Wasm) Unpacked {
            return switch (r) {
                .unresolved => .unresolved,
                .__wasm_apply_data_relocs => .__wasm_apply_data_relocs,
                .__wasm_apply_global_tls_relocs => .__wasm_apply_global_tls_relocs,
                .__wasm_call_ctors => .__wasm_call_ctors,
                .__wasm_init_memory => .__wasm_init_memory,
                .__wasm_init_tls => .__wasm_init_tls,
                .__wasm_start => .__wasm_start,
                _ => {
                    const value = @backingInt(r);
                    if (value >= first_mismatch_function) {
                        return .{ .mismatch_function = @fromBackingInt(@intCast(value - first_mismatch_function)) };
                    }
                    if (value >= first_weak_function) {
                        return .{ .weak_function = @fromBackingInt(@intCast(value - first_weak_function)) };
                    }

                    const object_function_index = value - first_object_function;
                    const zcu_func_index = if (object_function_index < wasm.object_functions.items.len)
                        return .{ .object_function = @fromBackingInt(@intCast(object_function_index)) }
                    else
                        object_function_index - wasm.object_functions.items.len;

                    return .{ .zcu_func = @fromBackingInt(@intCast(zcu_func_index)) };
                },
            };
        }

        pub fn pack(wasm: *const Wasm, unpacked: Unpacked) Resolution {
            return switch (unpacked) {
                .unresolved => .unresolved,
                .__wasm_apply_data_relocs => .__wasm_apply_data_relocs,
                .__wasm_apply_global_tls_relocs => .__wasm_apply_global_tls_relocs,
                .__wasm_call_ctors => .__wasm_call_ctors,
                .__wasm_init_memory => .__wasm_init_memory,
                .__wasm_init_tls => .__wasm_init_tls,
                .__wasm_start => .__wasm_start,
                .object_function => |i| @fromBackingInt(@intCast(first_object_function + @backingInt(i))),
                .weak_function => |i| @fromBackingInt(@intCast(first_weak_function + @backingInt(i))),
                .mismatch_function => |i| @fromBackingInt(@intCast(first_mismatch_function + @backingInt(i))),
                .zcu_func => |i| @fromBackingInt(@intCast(
                    first_object_function + wasm.object_functions.items.len + @backingInt(i),
                )),
            };
        }

        pub fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) Resolution {
            const zcu = wasm.base.comp.zcu.?;
            const ip = &zcu.intern_pool;
            return fromIpIndex(wasm, ip.getNav(nav_index).resolved.?.value);
        }

        pub fn fromZcuFunc(wasm: *const Wasm, i: ZcuFunc.Index) Resolution {
            return pack(wasm, .{ .zcu_func = i });
        }

        pub fn fromIpIndexOptional(wasm: *const Wasm, ip_index: InternPool.Index) ?Resolution {
            const zcu_func_index = wasm.zcu_funcs.getIndex(ip_index) orelse return null;
            return fromZcuFunc(wasm, @fromBackingInt(@intCast(zcu_func_index)));
        }

        pub fn fromIpIndex(wasm: *const Wasm, ip_index: InternPool.Index) Resolution {
            return fromIpIndexOptional(wasm, ip_index).?;
        }

        pub fn fromObjectFunction(wasm: *const Wasm, object_function: ObjectFunctionIndex) Resolution {
            return pack(wasm, .{ .object_function = object_function });
        }

        pub fn flags(r: Resolution, wasm: *Wasm) SymbolFlags {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__wasm_apply_data_relocs,
                .__wasm_apply_global_tls_relocs,
                .__wasm_call_ctors,
                .__wasm_init_memory,
                .__wasm_init_tls,
                .__wasm_start,
                => unreachable,
                .object_function => |i| i.ptr(wasm).flags,
                .weak_function => unreachable,
                .mismatch_function => .{ .binding = .local },
                .zcu_func => |i| i.flags(wasm),
            };
        }

        pub fn typeIndex(r: Resolution, wasm: *Wasm) FunctionType.Index {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__wasm_apply_data_relocs,
                .__wasm_apply_global_tls_relocs,
                .__wasm_call_ctors,
                .__wasm_init_memory,
                .__wasm_start,
                => getExistingFuncType2(wasm, &.{}, &.{}),
                .__wasm_init_tls => getExistingFuncType2(wasm, &.{if (wasm.pointerSize() == 8) .i64 else .i32}, &.{}),
                .object_function => |i| i.ptr(wasm).type_index,
                .weak_function => |i| i.typeIndex(wasm),
                .mismatch_function => |i| i.ptr(wasm).type,
                .zcu_func => |i| i.typeIndex(wasm),
            };
        }

        pub fn name(r: Resolution, wasm: *const Wasm) ?[]const u8 {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__wasm_apply_data_relocs => @tagName(Unpacked.__wasm_apply_data_relocs),
                .__wasm_apply_global_tls_relocs => @tagName(Unpacked.__wasm_apply_global_tls_relocs),
                .__wasm_call_ctors => @tagName(Unpacked.__wasm_call_ctors),
                .__wasm_init_memory => @tagName(Unpacked.__wasm_init_memory),
                .__wasm_init_tls => @tagName(Unpacked.__wasm_init_tls),
                .__wasm_start => @tagName(Unpacked.__wasm_start),
                .object_function => |i| i.ptr(wasm).name.slice(wasm),
                .weak_function => "undefined_weak",
                .mismatch_function => |i| i.ptr(wasm).name.slice(wasm),
                .zcu_func => |i| i.name(wasm),
            };
        }

        pub fn sourceLocation(r: Resolution, wasm: *const Wasm) SourceLocation {
            return switch (unpack(r, wasm)) {
                .object_function => |i| .fromObject(i.ptr(wasm).object_index, wasm),
                .zcu_func => .zig_object_nofile,
                else => .none,
            };
        }
    };

    /// Index into `object_function_imports`.
    pub const Index = enum(u32) {
        _,

        pub fn key(index: Index, wasm: *const Wasm) *String {
            return &wasm.object_function_imports.keys()[@backingInt(index)];
        }

        pub fn value(index: Index, wasm: *const Wasm) *FunctionImport {
            return &wasm.object_function_imports.values()[@backingInt(index)];
        }

        pub fn symbolName(index: Index, wasm: *const Wasm) String {
            return index.key(wasm).*;
        }

        pub fn importName(index: Index, wasm: *const Wasm) String {
            return index.value(wasm).name;
        }

        pub fn moduleName(index: Index, wasm: *const Wasm) OptionalString {
            return index.value(wasm).module_name;
        }

        pub fn functionType(index: Index, wasm: *const Wasm) FunctionType.Index {
            return value(index, wasm).type;
        }
    };
};

pub const ObjectFunction = extern struct {
    flags: SymbolFlags,
    /// `none` if this function has no symbol describing it.
    name: OptionalString,
    type_index: FunctionType.Index,
    code: Code,
    /// The offset within the code section where the data starts.
    offset: u32,
    /// The object file whose code section contains this function.
    object_index: ObjectIndex,

    pub const Code = ObjectPayload;

    pub fn relocations(of: *const ObjectFunction, wasm: *const Wasm) ObjectRelocation.IterableSlice {
        const code_section_index = of.object_index.ptr(wasm).code_section_index.?;
        const relocs = wasm.object_relocations_table.get(code_section_index) orelse return .empty;
        return .init(relocs, of.offset, of.code.len, wasm);
    }
};

pub const ObjectFunctionExport = extern struct {
    name: String,
    function_index: ObjectFunctionIndex,
    symbol_name: OptionalString,

    pub fn isSelected(exp: ObjectFunctionExport, wasm: *const Wasm) bool {
        const symbol_name = exp.symbol_name.unwrap() orelse return true;
        const import = wasm.object_function_imports.getPtr(symbol_name) orelse return false;
        if (import.resolution == .unresolved) return false;
        return import.resolution == FunctionImport.Resolution.fromObjectFunction(wasm, exp.function_index);
    }

    pub fn functionIndex(exp: ObjectFunctionExport, wasm: *const Wasm) ?FunctionIndex {
        if (!exp.isSelected(wasm)) return null;
        return FunctionIndex.fromResolution(wasm, .fromObjectFunction(wasm, exp.function_index));
    }
};

pub const GlobalImport = extern struct {
    flags: SymbolFlags,
    module_name: OptionalString,
    /// May be different than the key which is a symbol name.
    name: String,
    source_location: SourceLocation,
    resolution: Resolution,

    /// Represents a synthetic global, a global from an object, or a global
    /// from the Zcu.
    pub const Resolution = enum(u32) {
        unresolved,
        __heap_base,
        __heap_end,
        __memory_base,
        __stack_pointer,
        __table_base,
        __tls_align,
        __tls_base,
        __tls_size,
        // Next, index into `object_globals`.
        // Next, index into `uavs_obj` or `uavs_exe` depending on whether emitting an object.
        // Next, index into `navs_obj` or `navs_exe` depending on whether emitting an object.
        // Next, index into `asm_globals`.
        // Values starting at `first_got_global` index `got_globals`, which can still grow after the
        // other values are in use.
        _,

        const first_object_global = @backingInt(Resolution.__tls_size) + 1;
        const first_got_global: u32 = 1 << 31;

        pub const Unpacked = union(enum) {
            unresolved,
            __heap_base,
            __heap_end,
            __memory_base,
            __stack_pointer,
            __table_base,
            __tls_align,
            __tls_base,
            __tls_size,
            object_global: ObjectGlobalIndex,
            uav_exe: UavsExeIndex,
            uav_obj: UavsObjIndex,
            nav_exe: NavsExeIndex,
            nav_obj: NavsObjIndex,
            asm_global: AsmGlobalIndex,
            got_global: GotGlobal.Index,
        };

        pub fn unpack(r: Resolution, wasm: *const Wasm) Unpacked {
            return switch (r) {
                .unresolved => .unresolved,
                .__heap_base => .__heap_base,
                .__heap_end => .__heap_end,
                .__memory_base => .__memory_base,
                .__stack_pointer => .__stack_pointer,
                .__table_base => .__table_base,
                .__tls_align => .__tls_align,
                .__tls_base => .__tls_base,
                .__tls_size => .__tls_size,
                _ => {
                    const i: u32 = @backingInt(r);
                    if (i >= first_got_global) {
                        return .{ .got_global = @fromBackingInt(@intCast(i - first_got_global)) };
                    }
                    const object_global_index = i - first_object_global;
                    if (object_global_index < wasm.object_globals.items.len)
                        return .{ .object_global = @fromBackingInt(@intCast(object_global_index)) };
                    const is_obj = wasm.base.isRelocatable();
                    const uav_index = object_global_index - wasm.object_globals.items.len;
                    if (is_obj) {
                        if (uav_index < wasm.uavs_obj.entries.len) {
                            return .{ .uav_obj = @fromBackingInt(@intCast(uav_index)) };
                        }
                        const nav_index = uav_index - wasm.uavs_obj.entries.len;
                        if (nav_index < wasm.navs_obj.entries.len) {
                            return .{ .nav_obj = @fromBackingInt(@intCast(nav_index)) };
                        }
                        const asm_global_index = nav_index - wasm.navs_obj.entries.len;
                        if (asm_global_index < wasm.asm_globals.entries.len) {
                            return .{ .asm_global = @fromBackingInt(@intCast(asm_global_index)) };
                        }
                        unreachable;
                    } else {
                        if (uav_index < wasm.uavs_exe.entries.len) {
                            return .{ .uav_exe = @fromBackingInt(@intCast(uav_index)) };
                        }
                        const nav_index = uav_index - wasm.uavs_exe.entries.len;
                        if (nav_index < wasm.navs_exe.entries.len) {
                            return .{ .nav_exe = @fromBackingInt(@intCast(nav_index)) };
                        }
                        const asm_global_index = nav_index - wasm.navs_exe.entries.len;
                        if (asm_global_index < wasm.asm_globals.entries.len) {
                            return .{ .asm_global = @fromBackingInt(@intCast(asm_global_index)) };
                        }
                        unreachable;
                    }
                },
            };
        }

        pub fn pack(wasm: *const Wasm, unpacked: Unpacked) Resolution {
            return switch (unpacked) {
                .unresolved => .unresolved,
                .__heap_base => .__heap_base,
                .__heap_end => .__heap_end,
                .__memory_base => .__memory_base,
                .__stack_pointer => .__stack_pointer,
                .__table_base => .__table_base,
                .__tls_align => .__tls_align,
                .__tls_base => .__tls_base,
                .__tls_size => .__tls_size,
                .object_global => |i| @fromBackingInt(@intCast(first_object_global + @backingInt(i))),
                .got_global => |i| @fromBackingInt(@intCast(first_got_global + @backingInt(i))),
                inline .uav_obj, .uav_exe => |i| @fromBackingInt(@intCast(
                    first_object_global + wasm.object_globals.items.len + @backingInt(i),
                )),
                .nav_obj => |i| @fromBackingInt(@intCast(
                    first_object_global + wasm.object_globals.items.len +
                        wasm.uavs_obj.entries.len + @backingInt(i),
                )),
                .nav_exe => |i| @fromBackingInt(@intCast(
                    first_object_global + wasm.object_globals.items.len +
                        wasm.uavs_exe.entries.len + @backingInt(i),
                )),
                .asm_global => |i| @fromBackingInt(@intCast(
                    first_object_global + wasm.object_globals.items.len +
                        (if (wasm.base.isRelocatable())
                            wasm.uavs_obj.entries.len + wasm.navs_obj.entries.len
                        else
                            wasm.uavs_exe.entries.len + wasm.navs_exe.entries.len) + @backingInt(i),
                )),
            };
        }

        pub fn fromIpIndex(wasm: *const Wasm, ip_index: InternPool.Index) Resolution {
            const is_obj = wasm.base.isRelocatable();
            return pack(wasm, if (is_obj) .{
                .uav_obj = @fromBackingInt(@intCast(wasm.uavs_obj.getIndex(ip_index).?)),
            } else .{
                .uav_exe = @fromBackingInt(@intCast(wasm.uavs_exe.getIndex(ip_index).?)),
            });
        }

        pub fn fromIpNav(wasm: *const Wasm, ip_nav: InternPool.Nav.Index) Resolution {
            const is_obj = wasm.base.isRelocatable();
            return pack(wasm, if (is_obj) .{
                .nav_obj = @fromBackingInt(@intCast(wasm.navs_obj.getIndex(ip_nav).?)),
            } else .{
                .nav_exe = @fromBackingInt(@intCast(wasm.navs_exe.getIndex(ip_nav).?)),
            });
        }

        pub fn fromObjectGlobal(wasm: *const Wasm, object_global: ObjectGlobalIndex) Resolution {
            return pack(wasm, .{ .object_global = object_global });
        }

        pub fn flags(r: Resolution, wasm: *const Wasm) SymbolFlags {
            return switch (unpack(r, wasm)) {
                .unresolved,
                .__heap_base,
                .__heap_end,
                .__memory_base,
                .__stack_pointer,
                .__table_base,
                .__tls_align,
                .__tls_base,
                .__tls_size,
                => unreachable,
                .object_global => |i| i.ptr(wasm).flags,
                .uav_obj, .uav_exe, .nav_obj, .nav_exe => unreachable,
                .asm_global => |i| .{
                    .binding = .strong,
                    .global_type = i.value(wasm).*,
                },
                .got_global => unreachable,
            };
        }

        pub fn name(r: Resolution, wasm: *const Wasm, buf: []u8) ?[]const u8 {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__heap_base => @tagName(Unpacked.__heap_base),
                .__heap_end => @tagName(Unpacked.__heap_end),
                .__memory_base => @tagName(Unpacked.__memory_base),
                .__stack_pointer => @tagName(Unpacked.__stack_pointer),
                .__table_base => @tagName(Unpacked.__table_base),
                .__tls_align => @tagName(Unpacked.__tls_align),
                .__tls_base => @tagName(Unpacked.__tls_base),
                .__tls_size => @tagName(Unpacked.__tls_size),
                .object_global => |i| i.name(wasm).slice(wasm),
                inline .uav_obj, .uav_exe => |i| std.mem.print(buf, "__anon_{d}", .{i}) catch unreachable,
                .nav_obj => |i| i.name(wasm),
                .nav_exe => |i| i.name(wasm),
                .asm_global => |i| i.name(wasm),
                .got_global => |i| switch (i.value(wasm)) {
                    .data => |data| data.ptr(wasm).name.slice(wasm),
                    .data_import, .data_export => |symbol_name| symbol_name.slice(wasm),
                    .function => |function| function.ptr(wasm).name.slice(wasm),
                    .function_import => |symbol_name| symbol_name.slice(wasm),
                },
            };
        }
    };

    /// Index into `Wasm.object_global_imports`.
    pub const Index = enum(u32) {
        _,

        pub fn key(index: Index, wasm: *const Wasm) *String {
            return &wasm.object_global_imports.keys()[@backingInt(index)];
        }

        pub fn value(index: Index, wasm: *const Wasm) *GlobalImport {
            return &wasm.object_global_imports.values()[@backingInt(index)];
        }

        pub fn symbolName(index: Index, wasm: *const Wasm) String {
            return index.key(wasm).*;
        }

        pub fn importName(index: Index, wasm: *const Wasm) String {
            return index.value(wasm).name;
        }

        pub fn moduleName(index: Index, wasm: *const Wasm) OptionalString {
            return index.value(wasm).module_name;
        }

        pub fn globalType(index: Index, wasm: *const Wasm) ObjectGlobal.Type {
            return value(index, wasm).type();
        }
    };

    pub fn @"type"(gi: *const GlobalImport) ObjectGlobal.Type {
        return gi.flags.global_type.to();
    }
};

pub const GotGlobal = union(enum) {
    data: ObjectData.Index,
    data_import: String,
    /// The address of an exported variable, or its offset in the block of a thread if it is
    /// thread-local. In a position-independent module, it is relative to `__memory_base`.
    data_export: String,
    function: ObjectFunctionIndex,
    function_import: String,

    pub const Index = enum(u32) {
        _,

        pub fn value(index: Index, wasm: *const Wasm) GotGlobal {
            return wasm.got_globals.keys()[@backingInt(index)];
        }
    };
};

pub const ObjectGlobal = extern struct {
    /// `none` if this function has no symbol describing it.
    name: OptionalString,
    flags: SymbolFlags,
    expr: Expr,
    /// The object file whose global section contains this global.
    object_index: ObjectIndex,
    offset: u32,
    size: u32,

    pub fn @"type"(og: *const ObjectGlobal) Type {
        return og.flags.global_type.to();
    }

    pub const Type = struct {
        valtype: GlobalValtype,
        mutable: bool,
    };

    pub fn relocations(og: *const ObjectGlobal, wasm: *const Wasm) ObjectRelocation.IterableSlice {
        const global_section_index = og.object_index.ptr(wasm).global_section_index.?;
        const relocs = wasm.object_relocations_table.get(global_section_index) orelse return .empty;
        return .init(relocs, og.offset, og.size, wasm);
    }
};

pub const TagImport = extern struct {
    flags: SymbolFlags,
    module_name: OptionalString,
    /// May be different than the key which is a symbol name.
    name: String,
    source_location: SourceLocation,
    resolution: Resolution,
    type: FunctionType.Index,

    pub const Resolution = enum(u32) {
        unresolved,
        _,

        pub fn fromObjectTag(index: ObjectTagIndex) Resolution {
            return @fromBackingInt(@backingInt(index) + 1);
        }

        pub fn unpack(resolution: Resolution) union(enum) {
            unresolved,
            object_tag: ObjectTagIndex,
        } {
            return switch (resolution) {
                .unresolved => .unresolved,
                _ => .{ .object_tag = @fromBackingInt(@backingInt(resolution) - 1) },
            };
        }

        pub fn flags(resolution: Resolution, wasm: *const Wasm) SymbolFlags {
            return switch (resolution.unpack()) {
                .unresolved => unreachable,
                .object_tag => |index| index.ptr(wasm).flags,
            };
        }

        pub fn name(resolution: Resolution, wasm: *const Wasm) OptionalString {
            return switch (resolution.unpack()) {
                .unresolved => unreachable,
                .object_tag => |index| index.ptr(wasm).name,
            };
        }

        pub fn typeIndex(resolution: Resolution, wasm: *const Wasm) FunctionType.Index {
            return switch (resolution.unpack()) {
                .unresolved => unreachable,
                .object_tag => |index| index.ptr(wasm).type_index,
            };
        }
    };

    pub const Index = enum(u32) {
        _,

        pub fn key(index: Index, wasm: *const Wasm) *String {
            return &wasm.object_tag_imports.keys()[@backingInt(index)];
        }

        pub fn value(index: Index, wasm: *const Wasm) *TagImport {
            return &wasm.object_tag_imports.values()[@backingInt(index)];
        }

        pub fn symbolName(index: Index, wasm: *const Wasm) String {
            return index.key(wasm).*;
        }

        pub fn importName(index: Index, wasm: *const Wasm) String {
            return index.value(wasm).name;
        }

        pub fn moduleName(index: Index, wasm: *const Wasm) OptionalString {
            return index.value(wasm).module_name;
        }

        pub fn typeIndex(index: Index, wasm: *const Wasm) FunctionType.Index {
            return index.value(wasm).type;
        }
    };
};

pub const ObjectTag = extern struct {
    name: OptionalString,
    flags: SymbolFlags,
    type_index: FunctionType.Index,
    object_index: ObjectIndex,
};

pub const RefType1 = enum(u2) {
    funcref,
    externref,
    contref,
    nullcontref,

    pub fn from(rt: std.wasm.RefType) RefType1 {
        return switch (rt) {
            .funcref => .funcref,
            .externref => .externref,
            .contref => .contref,
            .nullcontref => .nullcontref,
        };
    }

    pub fn to(rt: RefType1) std.wasm.RefType {
        return switch (rt) {
            .funcref => .funcref,
            .externref => .externref,
            .contref => .contref,
            .nullcontref => .nullcontref,
        };
    }
};

pub const TableImport = extern struct {
    flags: SymbolFlags,
    module_name: String,
    /// May be different than the key which is a symbol name.
    name: String,
    source_location: SourceLocation,
    resolution: Resolution,
    limits_min: u32,
    limits_max: u32,

    /// Represents a synthetic table, or a table from an object.
    pub const Resolution = enum(u32) {
        unresolved,
        __indirect_function_table,
        // Next, index into `object_tables`.
        _,

        const first_object_table = @backingInt(Resolution.__indirect_function_table) + 1;

        pub const Unpacked = union(enum) {
            unresolved,
            __indirect_function_table,
            object_table: ObjectTableIndex,
        };

        pub fn unpack(r: Resolution) Unpacked {
            return switch (r) {
                .unresolved => .unresolved,
                .__indirect_function_table => .__indirect_function_table,
                _ => .{ .object_table = @fromBackingInt(@intCast(@backingInt(r) - first_object_table)) },
            };
        }

        fn pack(unpacked: Unpacked) Resolution {
            return switch (unpacked) {
                .unresolved => .unresolved,
                .__indirect_function_table => .__indirect_function_table,
                .object_table => |i| @fromBackingInt(@intCast(first_object_table + @backingInt(i))),
            };
        }

        fn fromObjectTable(object_table: ObjectTableIndex) Resolution {
            return pack(.{ .object_table = object_table });
        }

        pub fn name(r: Resolution, wasm: *const Wasm) ?[]const u8 {
            return switch (unpack(r)) {
                .unresolved => unreachable,
                .__indirect_function_table => @tagName(Unpacked.__indirect_function_table),
                .object_table => |i| i.ptr(wasm).name.slice(wasm),
            };
        }

        pub fn flags(r: Resolution, wasm: *const Wasm) SymbolFlags {
            return switch (unpack(r)) {
                .unresolved => unreachable,
                .__indirect_function_table => unreachable,
                .object_table => |i| i.ptr(wasm).flags,
            };
        }

        pub fn refType(r: Resolution, wasm: *const Wasm) std.wasm.RefType {
            return switch (unpack(r)) {
                .unresolved => unreachable,
                .__indirect_function_table => .funcref,
                .object_table => |i| i.ptr(wasm).flags.ref_type.to(),
            };
        }

        pub fn limits(r: Resolution, wasm: *const Wasm) std.wasm.Limits {
            return switch (unpack(r)) {
                .unresolved => unreachable,
                .__indirect_function_table => .{
                    .flags = .{
                        .has_max = !wasm.growable_table,
                        .is_shared = false,
                        .is_64 = wasm.base.comp.root_mod.resolved_target.result.cpu.arch == .wasm64,
                    },
                    .min = std.math.add(
                        u32,
                        wasm.functionTableBase(),
                        @intCast(wasm.flush_buffer.indirect_function_table.entries.len),
                    ) catch unreachable,
                    .max = std.math.add(
                        u32,
                        wasm.functionTableBase(),
                        @intCast(wasm.flush_buffer.indirect_function_table.entries.len),
                    ) catch unreachable,
                },
                .object_table => |i| i.ptr(wasm).limits(),
            };
        }
    };

    /// Index into `object_table_imports`.
    pub const Index = enum(u32) {
        _,

        pub fn key(index: Index, wasm: *const Wasm) *String {
            return &wasm.object_table_imports.keys()[@backingInt(index)];
        }

        pub fn value(index: Index, wasm: *const Wasm) *TableImport {
            return &wasm.object_table_imports.values()[@backingInt(index)];
        }

        pub fn name(index: Index, wasm: *const Wasm) String {
            return index.key(wasm).*;
        }

        pub fn moduleName(index: Index, wasm: *const Wasm) OptionalString {
            return index.value(wasm).module_name;
        }
    };

    pub fn limits(ti: *const TableImport, wasm: *const Wasm) std.wasm.Limits {
        return .{
            .flags = .{
                .has_max = ti.flags.limits_has_max,
                .is_shared = ti.flags.limits_is_shared,
                .is_64 = ti.name == wasm.preloaded_strings.__indirect_function_table and
                    wasm.base.comp.root_mod.resolved_target.result.cpu.arch == .wasm64,
            },
            .min = ti.limits_min,
            .max = ti.limits_max,
        };
    }
};

pub const Table = extern struct {
    module_name: OptionalString,
    name: OptionalString,
    flags: SymbolFlags,
    limits_min: u32,
    limits_max: u32,

    pub fn limits(t: *const Table) std.wasm.Limits {
        return .{
            .flags = .{
                .has_max = t.flags.limits_has_max,
                .is_shared = t.flags.limits_is_shared,
            },
            .min = t.limits_min,
            .max = t.limits_max,
        };
    }
};

/// Uniquely identifies a section across all objects. By subtracting
/// `Object.local_section_index_base` from this one, the Object section index
/// is obtained.
pub const ObjectSectionIndex = enum(u32) {
    _,
};

/// Index into `object_tables`.
pub const ObjectTableIndex = enum(u32) {
    _,

    pub fn ptr(index: ObjectTableIndex, wasm: *const Wasm) *Table {
        return &wasm.object_tables.items[@backingInt(index)];
    }

    pub fn chaseWeak(i: ObjectTableIndex, wasm: *const Wasm) ObjectTableIndex {
        const table = ptr(i, wasm);
        if (table.flags.binding != .weak) return i;
        const name = table.name.unwrap().?;
        const import = wasm.object_table_imports.getPtr(name).?;
        assert(import.resolution != .unresolved); // otherwise it should resolve to this one.
        return import.resolution.unpack().object_table;
    }
};

/// A function that traps. The output has it instead of a function that is called with another type.
pub const MismatchFunction = extern struct {
    /// Tells users what is wrong if they see it in a stack trace.
    name: String,
    /// The type of the call.
    type: FunctionType.Index,

    /// Index into `Wasm.mismatch_functions`.
    pub const Index = enum(u32) {
        _,

        pub fn ptr(i: Index, wasm: *const Wasm) *const MismatchFunction {
            return &wasm.mismatch_functions.keys()[@backingInt(i)];
        }
    };
};

pub const WeakFunctionIndex = enum(u32) {
    _,

    pub fn typeIndex(i: WeakFunctionIndex, wasm: *const Wasm) FunctionType.Index {
        return wasm.weak_functions.keys()[@backingInt(i)];
    }
};

/// Index into `Wasm.object_globals`.
pub const ObjectGlobalIndex = enum(u32) {
    _,

    pub fn ptr(index: ObjectGlobalIndex, wasm: *const Wasm) *ObjectGlobal {
        return &wasm.object_globals.items[@backingInt(index)];
    }

    pub fn name(index: ObjectGlobalIndex, wasm: *const Wasm) OptionalString {
        return index.ptr(wasm).name;
    }

    pub fn chaseWeak(i: ObjectGlobalIndex, wasm: *const Wasm) ObjectGlobalIndex {
        const global = ptr(i, wasm);
        if (global.flags.binding != .weak) return i;
        const import_name = global.name.unwrap().?;
        const import = wasm.object_global_imports.getPtr(import_name).?;
        if (import.resolution == .unresolved) return i;
        return import.resolution.unpack(wasm).object_global;
    }
};

/// Index into `Wasm.object_tags`.
pub const ObjectTagIndex = enum(u32) {
    _,

    pub fn ptr(index: ObjectTagIndex, wasm: *const Wasm) *ObjectTag {
        return &wasm.object_tags.items[@backingInt(index)];
    }

    pub fn chaseWeak(index: ObjectTagIndex, wasm: *const Wasm) ObjectTagIndex {
        const tag = index.ptr(wasm);
        if (tag.flags.binding != .weak) return index;
        const import_name = tag.name.unwrap().?;
        const import = wasm.object_tag_imports.getPtr(import_name).?;
        if (import.resolution == .unresolved) return index;
        return import.resolution.unpack().object_tag;
    }
};

pub const ObjectMemory = extern struct {
    flags: SymbolFlags,
    name: OptionalString,
    limits_min: u32,
    limits_max: u32,

    /// Index into `Wasm.object_memories`.
    pub const Index = enum(u32) {
        _,

        pub fn ptr(index: Index, wasm: *const Wasm) *ObjectMemory {
            return &wasm.object_memories.items[@backingInt(index)];
        }
    };

    pub fn limits(om: *const ObjectMemory) std.wasm.Limits {
        return .{
            .flags = .{
                .has_max = om.limits_has_max,
                .is_shared = om.limits_is_shared,
            },
            .min = om.limits_min,
            .max = om.limits_max,
        };
    }
};

/// Index into `Wasm.object_functions`.
pub const ObjectFunctionIndex = enum(u32) {
    _,

    pub fn ptr(index: ObjectFunctionIndex, wasm: *const Wasm) *ObjectFunction {
        return &wasm.object_functions.items[@backingInt(index)];
    }

    pub fn toOptional(i: ObjectFunctionIndex) OptionalObjectFunctionIndex {
        const result: OptionalObjectFunctionIndex = @fromBackingInt(@intCast(@backingInt(i)));
        assert(result != .none);
        return result;
    }

    pub fn chaseWeak(i: ObjectFunctionIndex, wasm: *const Wasm) ObjectFunctionIndex {
        const func = ptr(i, wasm);
        if (func.flags.binding != .weak) return i;
        const name = func.name.unwrap().?;
        const import = wasm.object_function_imports.getPtr(name).?;
        assert(import.resolution != .unresolved); // otherwise it should resolve to this one.
        return import.resolution.unpack(wasm).object_function;
    }
};

/// Index into `object_functions`, or null.
pub const OptionalObjectFunctionIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn unwrap(i: OptionalObjectFunctionIndex) ?ObjectFunctionIndex {
        if (i == .none) return null;
        return @fromBackingInt(@intCast(@backingInt(i)));
    }
};

pub const ObjectDataSegment = extern struct {
    /// `none` if segment info custom subsection is missing.
    name: OptionalString,
    flags: Flags,
    payload: ObjectPayload,
    offset: u32,
    object_index: ObjectIndex,

    pub const Flags = packed struct(u32) {
        alive: bool = false,
        is_passive: bool = false,
        alignment: Alignment = .none,
        /// Signals that the segment contains only null terminated strings allowing
        /// the linker to perform merging.
        strings: bool = false,
        /// The segment contains thread-local data. This means that a unique copy
        /// of this segment will be created for each thread.
        tls: bool = false,
        /// If the object file is included in the final link, the segment should be
        /// retained in the final output regardless of whether it is used by the
        /// program.
        retain: bool = false,
        /// Another file has the COMDAT group of the segment too, and the output has its copy.
        discarded: bool = false,

        _: u20 = 0,
    };

    /// Index into `Wasm.object_data_segments`.
    pub const Index = enum(u32) {
        _,

        pub fn ptr(i: Index, wasm: *const Wasm) *ObjectDataSegment {
            return &wasm.object_data_segments.items[@backingInt(i)];
        }
    };

    /// Whether `__start_x` and `__stop_x` include the segment.
    fn isInSection(ods: *const ObjectDataSegment, wasm: *const Wasm, name: String) bool {
        return ods.name == name.toOptional() and !ods.flags.tls and !ods.flags.discarded and
            ods.object_index.ptr(wasm).is_linked;
    }

    pub fn relocations(ods: *const ObjectDataSegment, wasm: *const Wasm) ObjectRelocation.IterableSlice {
        const data_section_index = ods.object_index.ptr(wasm).data_section_index.?;
        const relocs = wasm.object_relocations_table.get(data_section_index) orelse return .empty;
        return .init(relocs, ods.offset, ods.payload.len, wasm);
    }
};

/// A local or exported global const from an object file.
pub const ObjectData = extern struct {
    segment: ObjectDataSegment.Index,
    /// Index into the object segment payload. Must be <= the segment's size.
    offset: u32,
    /// May be zero. `offset + size` must be <= the segment's size.
    size: u32,
    name: String,
    flags: SymbolFlags,

    /// Index into `Wasm.object_datas`.
    pub const Index = enum(u32) {
        _,

        pub fn ptr(i: Index, wasm: *const Wasm) *ObjectData {
            return &wasm.object_datas.items[@backingInt(i)];
        }

        pub fn chaseWeak(i: Index, wasm: *const Wasm) Index {
            const data = i.ptr(wasm);
            if (data.flags.binding != .weak) return i;
            const import = wasm.object_data_imports.getPtr(data.name).?;
            return switch (import.resolution.unpack(wasm)) {
                .object => |winner| winner,
                else => i,
            };
        }
    };
};

pub const ObjectDataImport = extern struct {
    resolution: Resolution,
    flags: SymbolFlags,
    source_location: SourceLocation,

    pub const Resolution = enum(u32) {
        unresolved,
        __zig_error_names,
        __zig_error_name_table,
        __zig_tag_names,
        __zig_tag_name_table,
        __data_end,
        __dso_handle,
        __global_base,
        __heap_base,
        __heap_end,
        __memory_base,
        __stack_high,
        __stack_low,
        __table_base,
        __wasm_first_page_end,
        /// Next, an `ObjectData.Index`.
        /// Next, index into `uavs_obj` or `uavs_exe` depending on whether emitting an object.
        /// Next, index into `navs_obj` or `navs_exe` depending on whether emitting an object.
        /// If `section_bound_flag` is set, index into `section_bounds`, which can grow at any time.
        _,

        const first_object = @backingInt(Resolution.__wasm_first_page_end) + 1;
        const section_bound_flag = 1 << 31;

        pub const Unpacked = union(enum) {
            unresolved,
            __zig_error_names,
            __zig_error_name_table,
            __zig_tag_names,
            __zig_tag_name_table,
            __data_end,
            __dso_handle,
            __global_base,
            __heap_base,
            __heap_end,
            __memory_base,
            __stack_high,
            __stack_low,
            __table_base,
            __wasm_first_page_end,
            section_bound: SectionBound.Index,
            object: ObjectData.Index,
            uav_exe: UavsExeIndex,
            uav_obj: UavsObjIndex,
            nav_exe: NavsExeIndex,
            nav_obj: NavsObjIndex,
        };

        pub fn unpack(r: Resolution, wasm: *const Wasm) Unpacked {
            return switch (r) {
                .unresolved => .unresolved,
                .__zig_error_names => .__zig_error_names,
                .__zig_error_name_table => .__zig_error_name_table,
                .__zig_tag_names => .__zig_tag_names,
                .__zig_tag_name_table => .__zig_tag_name_table,
                .__data_end => .__data_end,
                .__dso_handle => .__dso_handle,
                .__global_base => .__global_base,
                .__heap_base => .__heap_base,
                .__heap_end => .__heap_end,
                .__memory_base => .__memory_base,
                .__stack_high => .__stack_high,
                .__stack_low => .__stack_low,
                .__table_base => .__table_base,
                .__wasm_first_page_end => .__wasm_first_page_end,
                _ => {
                    if (@backingInt(r) & section_bound_flag != 0) {
                        return .{ .section_bound = @fromBackingInt(@intCast(@backingInt(r) & ~@as(u32, section_bound_flag))) };
                    }
                    const object_index = @backingInt(r) - first_object;

                    const uav_index = if (object_index < wasm.object_datas.items.len)
                        return .{ .object = @fromBackingInt(@intCast(object_index)) }
                    else
                        object_index - wasm.object_datas.items.len;

                    const is_obj = wasm.base.isRelocatable();
                    if (is_obj) {
                        const nav_index = if (uav_index < wasm.uavs_obj.entries.len)
                            return .{ .uav_obj = @fromBackingInt(@intCast(uav_index)) }
                        else
                            uav_index - wasm.uavs_obj.entries.len;

                        return .{ .nav_obj = @fromBackingInt(@intCast(nav_index)) };
                    } else {
                        const nav_index = if (uav_index < wasm.uavs_exe.entries.len)
                            return .{ .uav_exe = @fromBackingInt(@intCast(uav_index)) }
                        else
                            uav_index - wasm.uavs_exe.entries.len;

                        return .{ .nav_exe = @fromBackingInt(@intCast(nav_index)) };
                    }
                },
            };
        }

        pub fn pack(wasm: *const Wasm, unpacked: Unpacked) Resolution {
            return switch (unpacked) {
                .unresolved => .unresolved,
                .__zig_error_names => .__zig_error_names,
                .__zig_error_name_table => .__zig_error_name_table,
                .__zig_tag_names => .__zig_tag_names,
                .__zig_tag_name_table => .__zig_tag_name_table,
                .__data_end => .__data_end,
                .__dso_handle => .__dso_handle,
                .__global_base => .__global_base,
                .__heap_base => .__heap_base,
                .__heap_end => .__heap_end,
                .__memory_base => .__memory_base,
                .__stack_high => .__stack_high,
                .__stack_low => .__stack_low,
                .__table_base => .__table_base,
                .__wasm_first_page_end => .__wasm_first_page_end,
                .section_bound => |i| @fromBackingInt(@backingInt(i) | section_bound_flag),
                .object => |i| @fromBackingInt(@intCast(first_object + @backingInt(i))),
                inline .uav_exe, .uav_obj => |i| @fromBackingInt(@intCast(first_object + wasm.object_datas.items.len + @backingInt(i))),
                .nav_exe => |i| @fromBackingInt(@intCast(first_object + wasm.object_datas.items.len + wasm.uavs_exe.entries.len + @backingInt(i))),
                .nav_obj => |i| @fromBackingInt(@intCast(first_object + wasm.object_datas.items.len + wasm.uavs_obj.entries.len + @backingInt(i))),
            };
        }

        /// The linker defines these symbols if something refers to them and nothing defines them.
        const synthetic = [_]Resolution{
            .__data_end,
            .__dso_handle,
            .__global_base,
            .__heap_base,
            .__heap_end,
            .__memory_base,
            .__stack_high,
            .__stack_low,
            .__table_base,
            .__wasm_first_page_end,
        };

        pub fn isSynthetic(r: Resolution) bool {
            return @backingInt(r) & section_bound_flag != 0 or mem.findScalar(Resolution, &synthetic, r) != null;
        }

        pub fn fromSyntheticName(wasm: *const Wasm, name_string: String) ?Resolution {
            inline for (synthetic) |tag| {
                if (name_string == @field(wasm.preloaded_strings, @tagName(tag))) {
                    // The dynamic linker places the stack and the heap.
                    const has_layout = wasm.pic == .none or tag == .__data_end or tag == .__dso_handle;
                    return if (has_layout) tag else null;
                }
            }
            const i = wasm.section_bounds.getIndex(name_string) orelse return null;
            return .pack(wasm, .{ .section_bound = @fromBackingInt(@intCast(i)) });
        }

        pub fn fromObjectDataIndex(wasm: *const Wasm, object_data_index: ObjectData.Index) Resolution {
            return pack(wasm, .{ .object = object_data_index });
        }

        pub fn fromIpIndex(wasm: *const Wasm, ip_index: InternPool.Index) Resolution {
            const is_obj = wasm.base.isRelocatable();
            return pack(wasm, if (is_obj) .{
                .uav_obj = @fromBackingInt(@intCast(wasm.uavs_obj.getIndex(ip_index).?)),
            } else .{
                .uav_exe = @fromBackingInt(@intCast(wasm.uavs_exe.getIndex(ip_index).?)),
            });
        }

        pub fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) Resolution {
            const is_obj = wasm.base.isRelocatable();
            return pack(wasm, if (is_obj) .{
                .nav_obj = @fromBackingInt(@intCast(wasm.navs_obj.getIndex(nav_index).?)),
            } else .{
                .nav_exe = @fromBackingInt(@intCast(wasm.navs_exe.getIndex(nav_index).?)),
            });
        }

        pub fn objectDataSegment(r: Resolution, wasm: *const Wasm) ?ObjectDataSegment.Index {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .object => |i| i.ptr(wasm).segment,
                .__zig_error_names,
                .__zig_error_name_table,
                .__zig_tag_names,
                .__zig_tag_name_table,
                .__data_end,
                .__dso_handle,
                .__global_base,
                .__heap_base,
                .__heap_end,
                .__memory_base,
                .__stack_high,
                .__stack_low,
                .__table_base,
                .__wasm_first_page_end,
                .section_bound,
                .uav_exe,
                .uav_obj,
                .nav_exe,
                .nav_obj,
                => null,
            };
        }

        pub fn dataLoc(r: Resolution, wasm: *const Wasm) DataLoc {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .object => |i| {
                    const ptr = i.ptr(wasm);
                    return .{
                        .segment = .fromObjectDataSegment(wasm, ptr.segment),
                        .offset = ptr.offset,
                    };
                },
                .__zig_error_names => .{ .segment = .__zig_error_names, .offset = 0 },
                .__zig_error_name_table => .{ .segment = .__zig_error_name_table, .offset = 0 },
                .__zig_tag_names => .{ .segment = .__zig_tag_names, .offset = 0 },
                .__zig_tag_name_table => .{ .segment = .__zig_tag_name_table, .offset = 0 },
                .__data_end,
                .__dso_handle,
                .__global_base,
                .__heap_base,
                .__heap_end,
                .__memory_base,
                .__stack_high,
                .__stack_low,
                .__table_base,
                .__wasm_first_page_end,
                .section_bound,
                => unreachable,
                .uav_exe => |i| .{ .segment = .pack(wasm, .{ .uav_exe = i }), .offset = 0 },
                .uav_obj => |i| .{ .segment = .pack(wasm, .{ .uav_obj = i }), .offset = 0 },
                .nav_exe => |i| .{ .segment = .pack(wasm, .{ .nav_exe = i }), .offset = 0 },
                .nav_obj => |i| .{ .segment = .pack(wasm, .{ .nav_obj = i }), .offset = 0 },
            };
        }

        pub fn flags(r: Resolution, wasm: *const Wasm) SymbolFlags {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__zig_error_names,
                .__zig_error_name_table,
                .__zig_tag_names,
                .__zig_tag_name_table,
                => .{ .binding = .local },
                .__data_end,
                .__dso_handle,
                .__global_base,
                .__heap_base,
                .__heap_end,
                .__memory_base,
                .__stack_high,
                .__stack_low,
                .__table_base,
                .__wasm_first_page_end,
                .section_bound,
                => .{ .visibility_hidden = true, .absolute = true },
                .object => |i| i.ptr(wasm).flags,
                inline .nav_exe, .nav_obj => |i| {
                    const zcu = wasm.base.comp.zcu.?;
                    const ip = &zcu.intern_pool;
                    const nav = ip.getNav(i.key(wasm).*);
                    if (nav.getExtern(ip)) |ext| {
                        const name_slice = ext.name.toSlice(ip);
                        const name_string = wasm.getExistingString(name_slice).?;
                        return .{
                            .binding = switch (ext.linkage) {
                                .strong => .strong,
                                .weak => .weak,
                            },
                            .visibility_hidden = switch (ext.visibility) {
                                .default => false,
                                .hidden => true,
                                .protected => false,
                            },
                            .undefined = false,
                            .exported = wasm.missing_exports.contains(name_string),
                            .explicit_name = false,
                            .no_strip = false,
                            .tls = wasm.base.comp.config.any_non_single_threaded and ext.is_threadlocal,
                            .absolute = false,
                        };
                    } else {
                        return .{
                            .binding = .local,
                            .tls = wasm.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal",
                        };
                    }
                },
                .uav_exe, .uav_obj => .{ .binding = .local },
            };
        }

        pub fn name(r: Resolution, wasm: *const Wasm, buf: []u8) []const u8 {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .object => |i| i.ptr(wasm).name.slice(wasm),
                .__zig_error_names => @tagName(.__zig_error_names),
                .__zig_error_name_table => @tagName(.__zig_error_name_table),
                .__zig_tag_names => @tagName(.__zig_tag_names),
                .__zig_tag_name_table => @tagName(.__zig_tag_name_table),
                .__data_end => @tagName(.__data_end),
                .__dso_handle => @tagName(.__dso_handle),
                .__global_base => @tagName(.__global_base),
                .__heap_base => @tagName(.__heap_base),
                .__heap_end => @tagName(.__heap_end),
                .__memory_base => @tagName(.__memory_base),
                .__stack_high => @tagName(.__stack_high),
                .__stack_low => @tagName(.__stack_low),
                .__table_base => @tagName(.__table_base),
                .__wasm_first_page_end => @tagName(.__wasm_first_page_end),
                .section_bound => |i| i.name(wasm).slice(wasm),
                inline .uav_exe, .uav_obj => |i| std.mem.print(buf, "__anon_{d}", .{i}) catch unreachable,
                inline .nav_exe, .nav_obj => |i| i.name(wasm),
            };
        }

        pub fn size(r: Resolution, wasm: *const Wasm) u32 {
            return switch (unpack(r, wasm)) {
                .unresolved => unreachable,
                .__zig_error_names => @intCast(wasm.error_name_bytes.items.len),
                .__zig_error_name_table => {
                    const comp = wasm.base.comp;
                    const zcu = comp.zcu.?;
                    const errors_len = wasm.error_name_offs.items.len;
                    const elem_size = Zcu.Type.slice_const_u8_sentinel_0.abiSize(zcu);
                    return @intCast(errors_len * elem_size);
                },
                .__zig_tag_names => @intCast(wasm.tag_name_bytes.items.len),
                .__zig_tag_name_table => {
                    const comp = wasm.base.comp;
                    const zcu = comp.zcu.?;
                    const table_len = wasm.tag_name_offs.items.len;
                    const elem_size = Zcu.Type.slice_const_u8_sentinel_0.abiSize(zcu);
                    return @intCast(table_len * elem_size);
                },
                .__data_end,
                .__dso_handle,
                .__global_base,
                .__heap_base,
                .__heap_end,
                .__memory_base,
                .__stack_high,
                .__stack_low,
                .__table_base,
                .__wasm_first_page_end,
                .section_bound,
                => 0,
                .object => |i| i.ptr(wasm).size,
                inline .uav_exe, .uav_obj, .nav_exe, .nav_obj => |i| i.value(wasm).code.len,
            };
        }
    };

    /// Points into `Wasm.object_data_imports`.
    pub const Index = enum(u32) {
        _,

        pub fn value(i: @This(), wasm: *const Wasm) *ObjectDataImport {
            return &wasm.object_data_imports.values()[@backingInt(i)];
        }

        pub fn fromSymbolName(wasm: *const Wasm, name: String) ?Index {
            return @fromBackingInt(@intCast(wasm.object_data_imports.getIndex(name) orelse return null));
        }
    };
};

/// One end of all data in a section whose name is a C identifier.
pub const SectionBound = struct {
    end: enum { start, stop },
    /// Populated in `flush`.
    addr: u64,

    pub const Index = enum(u32) {
        _,

        pub fn name(i: Index, wasm: *const Wasm) String {
            return wasm.section_bounds.keys()[@backingInt(i)];
        }

        pub fn sectionName(i: Index, wasm: *const Wasm) []const u8 {
            const symbol_name = i.name(wasm).slice(wasm);
            return switch (wasm.section_bounds.values()[@backingInt(i)].end) {
                .start => symbol_name["__start_".len..],
                .stop => symbol_name["__stop_".len..],
            };
        }
    };
};

pub const DataPayload = extern struct {
    off: Off,
    /// The size in bytes of the data representing the segment within the section.
    len: u32,

    pub const Off = enum(u32) {
        /// The payload is all zeroes (bss section).
        none = std.math.maxInt(u32),
        /// Points into string_bytes. No corresponding string_table entry.
        _,

        pub fn unwrap(off: Off) ?u32 {
            return if (off == .none) null else @backingInt(off);
        }
    };

    pub fn slice(p: DataPayload, wasm: *const Wasm) []const u8 {
        return wasm.string_bytes.items[p.off.unwrap().?..][0..p.len];
    }
};

/// Like `DataPayload`, but for the code and data of objects, which are in `object_payloads`.
pub const ObjectPayload = extern struct {
    off: DataPayload.Off,
    len: u32,

    pub fn slice(p: ObjectPayload, wasm: *const Wasm) []const u8 {
        return wasm.object_payloads.items[p.off.unwrap().?..][0..p.len];
    }
};

/// A reference to a local or exported global const.
pub const DataSegmentId = enum(u32) {
    __zig_error_names,
    __zig_error_name_table,
    /// All name string bytes for all `@tagName` implementations, concatenated together.
    __zig_tag_names,
    /// All tag name slices for all `@tagName` implementations, concatenated together.
    __zig_tag_name_table,
    /// The strings of several object files, see `MergedStrings`.
    __merged_strings,
    /// First, an `ObjectDataSegment.Index`.
    /// Next, index into `uavs_obj` or `uavs_exe` depending on whether emitting an object.
    /// Next, index into `navs_obj` or `navs_exe` depending on whether emitting an object.
    _,

    const first_object = @backingInt(DataSegmentId.__merged_strings) + 1;

    pub const Category = enum {
        /// Thread-local variables.
        tls,
        /// Data that is not zero initialized and not threadlocal.
        data,
        /// Zero-initialized. Does not require corresponding bytes in the
        /// output file.
        zero,
    };

    pub const Unpacked = union(enum) {
        __zig_error_names,
        __zig_error_name_table,
        __zig_tag_names,
        __zig_tag_name_table,
        __merged_strings,
        object: ObjectDataSegment.Index,
        uav_exe: UavsExeIndex,
        uav_obj: UavsObjIndex,
        nav_exe: NavsExeIndex,
        nav_obj: NavsObjIndex,
    };

    pub fn pack(wasm: *const Wasm, unpacked: Unpacked) DataSegmentId {
        return switch (unpacked) {
            .__zig_error_names => .__zig_error_names,
            .__zig_error_name_table => .__zig_error_name_table,
            .__zig_tag_names => .__zig_tag_names,
            .__zig_tag_name_table => .__zig_tag_name_table,
            .__merged_strings => .__merged_strings,
            .object => |i| @fromBackingInt(@intCast(first_object + @backingInt(i))),
            inline .uav_exe, .uav_obj => |i| @fromBackingInt(@intCast(first_object + wasm.object_data_segments.items.len + @backingInt(i))),
            .nav_exe => |i| @fromBackingInt(@intCast(first_object + wasm.object_data_segments.items.len + wasm.uavs_exe.entries.len + @backingInt(i))),
            .nav_obj => |i| @fromBackingInt(@intCast(first_object + wasm.object_data_segments.items.len + wasm.uavs_obj.entries.len + @backingInt(i))),
        };
    }

    pub fn unpack(id: DataSegmentId, wasm: *const Wasm) Unpacked {
        return switch (id) {
            .__zig_error_names => .__zig_error_names,
            .__zig_error_name_table => .__zig_error_name_table,
            .__zig_tag_names => .__zig_tag_names,
            .__zig_tag_name_table => .__zig_tag_name_table,
            .__merged_strings => .__merged_strings,
            _ => {
                const object_index = @backingInt(id) - first_object;

                const uav_index = if (object_index < wasm.object_data_segments.items.len)
                    return .{ .object = @fromBackingInt(@intCast(object_index)) }
                else
                    object_index - wasm.object_data_segments.items.len;

                const is_obj = wasm.base.isRelocatable();
                if (is_obj) {
                    const nav_index = if (uav_index < wasm.uavs_obj.entries.len)
                        return .{ .uav_obj = @fromBackingInt(@intCast(uav_index)) }
                    else
                        uav_index - wasm.uavs_obj.entries.len;

                    return .{ .nav_obj = @fromBackingInt(@intCast(nav_index)) };
                } else {
                    const nav_index = if (uav_index < wasm.uavs_exe.entries.len)
                        return .{ .uav_exe = @fromBackingInt(@intCast(uav_index)) }
                    else
                        uav_index - wasm.uavs_exe.entries.len;

                    return .{ .nav_exe = @fromBackingInt(@intCast(nav_index)) };
                }
            },
        };
    }

    pub fn fromNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) DataSegmentId {
        const is_obj = wasm.base.isRelocatable();
        return pack(wasm, if (is_obj) .{
            .nav_obj = @fromBackingInt(@intCast(wasm.navs_obj.getIndex(nav_index).?)),
        } else .{
            .nav_exe = @fromBackingInt(@intCast(wasm.navs_exe.getIndex(nav_index).?)),
        });
    }

    pub fn fromObjectDataSegment(wasm: *const Wasm, object_data_segment: ObjectDataSegment.Index) DataSegmentId {
        return pack(wasm, .{ .object = object_data_segment });
    }

    pub fn category(id: DataSegmentId, wasm: *const Wasm) Category {
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .__merged_strings,
            => .data,

            .object => |i| {
                const ptr = i.ptr(wasm);
                if (ptr.flags.tls) return .tls;
                if (wasm.isBss(ptr.name)) return .zero;
                return .data;
            },
            inline .uav_exe, .uav_obj => |i| if (i.value(wasm).code.off == .none) .zero else .data,
            inline .nav_exe, .nav_obj => |i| {
                const zcu = wasm.base.comp.zcu.?;
                const ip = &zcu.intern_pool;
                const nav = ip.getNav(i.key(wasm).*);
                if (wasm.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal") return .tls;
                const code = i.value(wasm).code;
                if (nav.resolved.?.@"linksection".toSlice(ip)) |section| {
                    // All data between `__start_x` and `__stop_x` has to be together.
                    if (isCIdentifier(section)) return .data;
                }
                return if (code.off == .none) .zero else .data;
            },
        };
    }

    /// Compares the link order. Segments of the same input keep their order.
    pub fn linkedBefore(a: DataSegmentId, b: DataSegmentId, wasm: *const Wasm) bool {
        return switch (std.math.order(a.linkPosition(wasm), b.linkPosition(wasm))) {
            .lt => true,
            .gt => false,
            .eq => @backingInt(a) < @backingInt(b),
        };
    }

    fn linkPosition(id: DataSegmentId, wasm: *const Wasm) u64 {
        return switch (unpack(id, wasm)) {
            .object => |i| 2 * @as(u64, i.ptr(wasm).object_index.ptr(wasm).link_index) + 1,
            else => 2 * @as(u64, wasm.zcu_link_index),
        };
    }

    pub fn isTls(id: DataSegmentId, wasm: *const Wasm) bool {
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .__merged_strings,
            => false,

            .object => |i| i.ptr(wasm).flags.tls,
            .uav_exe, .uav_obj => false,
            inline .nav_exe, .nav_obj => |i| {
                const zcu = wasm.base.comp.zcu.?;
                const ip = &zcu.intern_pool;
                const nav = ip.getNav(i.key(wasm).*);
                return wasm.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal";
            },
        };
    }

    pub fn isStrings(id: DataSegmentId, wasm: *const Wasm) bool {
        return switch (unpack(id, wasm)) {
            // These have only strings, but one symbol for all of them, and LLD moves each string on its own.
            .__zig_error_names,
            .__zig_tag_names,
            .__zig_error_name_table,
            .__zig_tag_name_table,
            .__merged_strings,
            => false,

            .object => |i| i.ptr(wasm).flags.strings,
            .uav_exe, .uav_obj => false,
            .nav_exe, .nav_obj => false,
        };
    }

    pub fn isRetain(id: DataSegmentId, wasm: *const Wasm) bool {
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .__merged_strings,
            => false,

            .object => |i| i.ptr(wasm).flags.retain,
            .uav_exe, .uav_obj => false,
            .nav_exe, .nav_obj => false,
        };
    }

    pub fn isBss(id: DataSegmentId, wasm: *const Wasm) bool {
        return id.category(wasm) == .zero;
    }

    pub fn name(id: DataSegmentId, wasm: *const Wasm) []const u8 {
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .uav_exe,
            .uav_obj,
            => ".data",
            .__merged_strings => ".rodata",

            .object => |i| i.ptr(wasm).name.unwrap().?.slice(wasm),
            inline .nav_exe, .nav_obj => |i| {
                const zcu = wasm.base.comp.zcu.?;
                const ip = &zcu.intern_pool;
                const nav = ip.getNav(i.key(wasm).*);
                return nav.resolved.?.@"linksection".toSlice(ip) orelse switch (category(id, wasm)) {
                    .tls => ".tdata",
                    .data => ".data",
                    .zero => ".bss",
                };
            },
        };
    }

    pub fn alignment(id: DataSegmentId, wasm: *const Wasm) Alignment {
        return switch (unpack(id, wasm)) {
            .__zig_error_names, .__zig_tag_names, .__merged_strings => .@"1",
            .__zig_error_name_table, .__zig_tag_name_table => wasm.pointerAlignment(),
            .object => |i| i.ptr(wasm).flags.alignment,
            inline .uav_exe, .uav_obj => |i| {
                const zcu = wasm.base.comp.zcu.?;
                const ip = &zcu.intern_pool;
                const ip_index = i.key(wasm).*;
                if (wasm.overaligned_uavs.get(ip_index)) |a| return a;
                const ty: Zcu.Type = .fromInterned(ip.typeOf(ip_index));
                const result = ty.abiAlignment(zcu);
                assert(result != .none);
                return result;
            },
            inline .nav_exe, .nav_obj => |i| {
                const zcu = wasm.base.comp.zcu.?;
                const ip = &zcu.intern_pool;
                const nav = ip.getNav(i.key(wasm).*);
                const explicit = nav.resolved.?.@"align";
                if (explicit != .none) return explicit;
                const ty: Zcu.Type = .fromInterned(nav.resolved.?.type);
                const result = ty.abiAlignment(zcu);
                assert(result != .none);
                return result;
            },
        };
    }

    pub fn refCount(id: DataSegmentId, wasm: *const Wasm) u32 {
        return switch (unpack(id, wasm)) {
            .__zig_error_names => @intCast(wasm.error_name_offs.items.len),
            .__zig_error_name_table => wasm.error_name_table_ref_count,
            .__zig_tag_names => @intCast(wasm.tag_name_offs.items.len),
            .__zig_tag_name_table => wasm.tag_name_table_ref_count,
            .__merged_strings, .object, .uav_obj, .nav_obj => 0,
            inline .uav_exe, .nav_exe => |i| i.value(wasm).count,
        };
    }

    pub fn isPassive(id: DataSegmentId, wasm: *const Wasm) bool {
        const comp = wasm.base.comp;
        if (wasm.base.isRelocatable()) {
            return comp.config.any_non_single_threaded and
                comp.root_mod.resolved_target.result.cpu.has(.wasm, .bulk_memory);
        }
        if (wasm.hasPassiveData()) return true;
        if (wasm.pic != .none) return false;
        if (wasm.hasCooperativeTls() and id.isTls(wasm)) return true;
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .__merged_strings,
            => false,

            .object => |i| i.ptr(wasm).flags.is_passive,
            .uav_exe, .uav_obj, .nav_exe, .nav_obj => false,
        };
    }

    pub fn isEmpty(id: DataSegmentId, wasm: *const Wasm) bool {
        return switch (unpack(id, wasm)) {
            .__zig_error_names,
            .__zig_error_name_table,
            .__zig_tag_names,
            .__zig_tag_name_table,
            .__merged_strings,
            => false,

            .object => |i| i.ptr(wasm).payload.off == .none,
            inline .uav_exe, .uav_obj, .nav_exe, .nav_obj => |i| i.value(wasm).code.off == .none,
        };
    }

    pub fn size(id: DataSegmentId, wasm: *const Wasm) u32 {
        return switch (unpack(id, wasm)) {
            .__zig_error_names => @intCast(wasm.error_name_bytes.items.len),
            .__zig_error_name_table => {
                const comp = wasm.base.comp;
                const zcu = comp.zcu.?;
                const errors_len = wasm.error_name_offs.items.len;
                const elem_size = Zcu.Type.slice_const_u8_sentinel_0.abiSize(zcu);
                return @intCast(errors_len * elem_size);
            },
            .__zig_tag_names => @intCast(wasm.tag_name_bytes.items.len),
            .__zig_tag_name_table => {
                const comp = wasm.base.comp;
                const zcu = comp.zcu.?;
                const table_len = wasm.tag_name_offs.items.len;
                const elem_size = Zcu.Type.slice_const_u8_sentinel_0.abiSize(zcu);
                return @intCast(table_len * elem_size);
            },
            .__merged_strings => @intCast(wasm.flush_buffer.merged_strings.bytes.items.len),
            .object => |i| i.ptr(wasm).payload.len,
            inline .uav_exe, .uav_obj, .nav_exe, .nav_obj => |i| i.value(wasm).code.len,
        };
    }
};

pub const DataLoc = struct {
    segment: Wasm.DataSegmentId,
    offset: u32,

    pub fn fromObjectDataIndex(wasm: *const Wasm, i: Wasm.ObjectData.Index) DataLoc {
        const ptr = i.chaseWeak(wasm).ptr(wasm);
        return .{
            .segment = .fromObjectDataSegment(wasm, ptr.segment),
            .offset = ptr.offset,
        };
    }

    pub fn fromDataImportId(wasm: *const Wasm, id: Wasm.DataImportId) DataLoc {
        return switch (id.unpack(wasm)) {
            .object_data_import => |i| .fromObjectDataImportIndex(wasm, i),
            .zcu_import => |i| .fromZcuImport(wasm, i),
        };
    }

    pub fn fromObjectDataImportIndex(wasm: *const Wasm, i: Wasm.ObjectDataImport.Index) DataLoc {
        return i.value(wasm).resolution.dataLoc(wasm);
    }

    pub fn fromZcuImport(wasm: *const Wasm, zcu_import: ZcuImportIndex) DataLoc {
        const nav_index = zcu_import.ptr(wasm).*;
        return .{
            .segment = .fromNav(wasm, nav_index),
            .offset = 0,
        };
    }
};

/// Index into `Wasm.uavs`.
pub const UavIndex = enum(u32) {
    _,
};

pub const CustomSegment = struct {
    name: String,
    object_index: ObjectIndex,
    /// Points into `input_contents`.
    payload: []const u8,
    /// Points into `input_contents`.
    relocation_bytes: []const u8 = &.{},
    relocations_len: u32 = 0,

    /// The position in the output section of the same name. Populated by `flush`, null if the output
    /// does not have it.
    output_offset: ?u32 = null,
    /// Whether another object has the same section. Populated by `flush`.
    is_duplicate: bool = false,
    /// The part of `CustomSections.moved_strings` that is for this section. Populated by `flush`.
    moved_strings_start: u32 = 0,
    moved_strings_len: u32 = 0,

    pub fn relocations(cs: *const CustomSegment) Object.RelocationIterator {
        return .{
            .bytes = cs.relocation_bytes,
            .remaining = cs.relocations_len,
            .section_len = @intCast(cs.payload.len),
        };
    }
};

/// See https://github.com/WebAssembly/tool-conventions/blob/main/ProducersSection.md
pub const Producer = extern struct {
    /// Such as `language` or `processed-by`.
    field: String,
    name: String,
    /// Can be empty.
    version: String,
};

/// An index into `object_payloads` where a wasm expression is found.
pub const Expr = enum(u32) {
    _,

    pub const end = @backingInt(std.wasm.Opcode.end);

    pub fn slice(index: Expr, wasm: *const Wasm) [:end]const u8 {
        const start_slice = wasm.object_payloads.items[@backingInt(index)..];
        const end_pos = Object.exprEndPos(start_slice, 0) catch |err| switch (err) {
            // Validated when the expression was added.
            error.InvalidInitOpcode, error.MalformedObject => unreachable,
        };
        return start_slice[0..end_pos :end];
    }
};

pub const FunctionType = extern struct {
    params: ValtypeList,
    returns: ValtypeList,

    /// Index into func_types
    pub const Index = enum(u32) {
        _,

        pub fn ptr(i: Index, wasm: *const Wasm) *FunctionType {
            return &wasm.func_types.keys()[@backingInt(i)];
        }

        pub fn fmt(i: Index, wasm: *const Wasm) Formatter {
            return i.ptr(wasm).fmt(wasm);
        }
    };

    pub const format = @compileError("can't format without *Wasm reference");

    pub fn isEmpty(ft: FunctionType, wasm: *const Wasm) bool {
        return ft.params.slice(wasm).len == 0 and ft.returns.slice(wasm).len == 0;
    }

    pub fn eql(a: FunctionType, b: FunctionType) bool {
        return a.params == b.params and a.returns == b.returns;
    }

    pub fn fmt(ft: FunctionType, wasm: *const Wasm) Formatter {
        return .{ .wasm = wasm, .ft = ft };
    }

    const Formatter = struct {
        wasm: *const Wasm,
        ft: FunctionType,

        /// Object files can use types that `std.wasm.Valtype` lacks.
        fn valtypeName(byte: u8) []const u8 {
            if (std.enums.fromInt(std.wasm.Valtype, byte)) |valtype| return @tagName(valtype);
            if (std.enums.fromInt(std.wasm.RefType, byte)) |ref_type| return @tagName(ref_type);
            return "unknown";
        }

        pub fn format(self: Formatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const params = self.ft.params.slice(self.wasm);
            const returns = self.ft.returns.slice(self.wasm);

            try writer.writeByte('(');
            for (@as([]const u8, @ptrCast(params)), 0..) |param, i| {
                try writer.writeAll(valtypeName(param));
                if (i + 1 != params.len) {
                    try writer.writeAll(", ");
                }
            }
            try writer.writeAll(") -> ");
            if (returns.len == 0) {
                try writer.writeAll("void");
            } else {
                for (@as([]const u8, @ptrCast(returns)), 0..) |return_ty, i| {
                    try writer.writeAll(valtypeName(return_ty));
                    if (i + 1 != returns.len) {
                        try writer.writeAll(", ");
                    }
                }
            }
        }
    };
};

/// Represents a function entry, holding the index to its type
pub const Func = extern struct {
    type_index: FunctionType.Index,
};

/// Type reflection is used on the field names to autopopulate each field
/// during initialization.
const PreloadedStrings = struct {
    __data_end: String,
    __dso_handle: String,
    __global_base: String,
    __heap_base: String,
    __heap_end: String,
    __indirect_function_table: String,
    __linear_memory: String,
    __memory_base: String,
    __stack_high: String,
    __stack_low: String,
    __stack_pointer: String,
    __table_base: String,
    __tls_align: String,
    __tls_base: String,
    __tls_size: String,
    __wasm_apply_data_relocs: String,
    __wasm_apply_global_tls_relocs: String,
    __wasm_call_ctors: String,
    __wasm_call_dtors: String,
    __wasm_init_memory: String,
    __wasm_init_memory_flag: String,
    __wasm_init_tls: String,
    __wasm_first_page_end: String,
    __zig_error_names: String,
    __zig_error_name_table: String,
    __zig_errors_len: String,
    _initialize: String,
    _start: String,
    @"wasi:cli/run@0.2.6#run": String,
    @"wasi:cli/run@0.3.0#run": String,
    memory: String,
    env: String,
};

/// Index into string_bytes
pub const String = enum(u32) {
    _,

    const Table = std.HashMapUnmanaged(String, void, TableContext, std.hash_map.default_max_load_percentage);

    const TableContext = struct {
        bytes: []const u8,

        pub fn eql(_: @This(), a: String, b: String) bool {
            return a == b;
        }

        pub fn hash(ctx: @This(), key: String) u64 {
            return std.hash_map.hashString(mem.sliceTo(ctx.bytes[@backingInt(key)..], 0));
        }
    };

    const TableIndexAdapter = struct {
        bytes: []const u8,

        pub fn eql(ctx: @This(), a: []const u8, b: String) bool {
            return mem.eql(u8, a, mem.sliceTo(ctx.bytes[@backingInt(b)..], 0));
        }

        pub fn hash(_: @This(), adapted_key: []const u8) u64 {
            assert(mem.findScalar(u8, adapted_key, 0) == null);
            return std.hash_map.hashString(adapted_key);
        }
    };

    pub fn slice(index: String, wasm: *const Wasm) [:0]const u8 {
        const start_slice = wasm.string_bytes.items[@backingInt(index)..];
        return start_slice[0..mem.findScalar(u8, start_slice, 0).? :0];
    }

    /// For the name of a symbol in a message.
    pub fn fmtSymbol(index: String, wasm: *const Wasm) SymbolFormatter {
        return .{ .name = index.slice(wasm) };
    }

    pub const SymbolFormatter = struct {
        name: []const u8,

        pub fn format(formatter: SymbolFormatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const demangled: DemangledName = .init(formatter.name);
            defer demangled.deinit();
            try writer.writeAll(demangled.name);
        }
    };

    pub fn toOptional(i: String) OptionalString {
        const result: OptionalString = @fromBackingInt(@intCast(@backingInt(i)));
        assert(result != .none);
        return result;
    }
};

/// The name of a symbol as in the source code, also for C++ and Rust.
pub const DemangledName = struct {
    name: []const u8,
    allocation: ?[*:0]u8 = null,

    pub fn init(name: []const u8) DemangledName {
        // Clang calls `main` differently if it has parameters.
        if (mem.eql(u8, name, "__main_argc_argv")) return .{ .name = "main" };
        if (build_options.have_llvm and (mem.startsWith(u8, name, "_Z") or mem.startsWith(u8, name, "_R"))) {
            if (llvm.Demangle(name.ptr, name.len)) |demangled| {
                return .{ .name = mem.span(demangled), .allocation = demangled };
            }
        }
        return .{ .name = name };
    }

    pub fn deinit(demangled: DemangledName) void {
        if (build_options.have_llvm) std.c.free(demangled.allocation);
    }
};

pub const OptionalString = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn unwrap(i: OptionalString) ?String {
        if (i == .none) return null;
        return @fromBackingInt(@intCast(@backingInt(i)));
    }

    pub fn slice(index: OptionalString, wasm: *const Wasm) ?[:0]const u8 {
        return (index.unwrap() orelse return null).slice(wasm);
    }
};

/// Stored identically to `String`. The bytes are reinterpreted as
/// `std.wasm.Valtype` elements.
pub const ValtypeList = enum(u32) {
    _,

    pub fn fromString(s: String) ValtypeList {
        return @fromBackingInt(@intCast(@backingInt(s)));
    }

    pub fn slice(index: ValtypeList, wasm: *const Wasm) []const std.wasm.Valtype {
        return @ptrCast(String.slice(@fromBackingInt(@intCast(@backingInt(index))), wasm));
    }
};

/// Index into `Wasm.imports`.
pub const ZcuImportIndex = enum(u32) {
    _,

    pub fn ptr(index: ZcuImportIndex, wasm: *const Wasm) *InternPool.Nav.Index {
        return &wasm.imports.keys()[@backingInt(index)];
    }

    pub fn symbolName(index: ZcuImportIndex, wasm: *const Wasm) String {
        return wasm.imports.values()[@backingInt(index)];
    }

    pub fn flags(index: ZcuImportIndex, wasm: *const Wasm) SymbolFlags {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav_index = index.ptr(wasm).*;
        const ext = ip.indexToKey(ip.getNav(nav_index).resolved.?.value).@"extern";
        const name_slice = ext.name.toSlice(ip);
        const name_string = wasm.getExistingString(name_slice).?;
        return .{
            .binding = switch (ext.linkage) {
                .strong => .strong,
                .weak => .weak,
            },
            .visibility_hidden = switch (ext.visibility) {
                .default => false,
                .hidden => true,
                .protected => false,
            },
            .undefined = true,
            .exported = wasm.missing_exports.contains(name_string),
            .explicit_name = wasm.base.isRelocatable() or index.symbolName(wasm) != name_string,
            .no_strip = false,
            .tls = wasm.base.comp.config.any_non_single_threaded and ext.is_threadlocal,
            .absolute = false,
        };
    }

    pub fn importName(index: ZcuImportIndex, wasm: *const Wasm) String {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav_index = index.ptr(wasm).*;
        const ext = ip.indexToKey(ip.getNav(nav_index).resolved.?.value).@"extern";
        const name_slice = ext.name.toSlice(ip);
        return wasm.getExistingString(name_slice).?;
    }

    pub fn moduleName(index: ZcuImportIndex, wasm: *const Wasm) OptionalString {
        const zcu = wasm.base.comp.zcu.?;
        const ip = &zcu.intern_pool;
        const nav_index = index.ptr(wasm).*;
        const ext = ip.indexToKey(ip.getNav(nav_index).resolved.?.value).@"extern";
        const lib_name = ext.lib_name.toSlice(ip) orelse return .none;
        if (mem.eql(u8, lib_name, "c")) return .none;
        return wasm.getExistingString(lib_name).?.toOptional();
    }

    pub fn functionType(index: ZcuImportIndex, wasm: *Wasm) FunctionType.Index {
        const ip = &wasm.base.comp.zcu.?.intern_pool;
        const ext = ip.indexToKey(ip.getNav(index.ptr(wasm).*).resolved.?.value).@"extern";
        return wasm.zcuFunctionType(ext.ty);
    }

    pub fn globalType(index: ZcuImportIndex, wasm: *const Wasm) ObjectGlobal.Type {
        _ = index;
        _ = wasm;
        unreachable; // Zig has no way to create Wasm globals yet.
    }
};

/// 0. Index into `Wasm.object_function_imports`.
/// 1. Index into `Wasm.imports`.
pub const FunctionImportId = enum(u32) {
    _,

    pub const Unpacked = union(enum) {
        object_function_import: FunctionImport.Index,
        zcu_import: ZcuImportIndex,
    };

    pub fn pack(unpacked: Unpacked, wasm: *const Wasm) FunctionImportId {
        return switch (unpacked) {
            .object_function_import => |i| @fromBackingInt(@intCast(@backingInt(i))),
            .zcu_import => |i| @fromBackingInt(@intCast(@backingInt(i) + wasm.object_function_imports.entries.len)),
        };
    }

    pub fn unpack(id: FunctionImportId, wasm: *const Wasm) Unpacked {
        const i = @backingInt(id);
        if (i < wasm.object_function_imports.entries.len) return .{ .object_function_import = @fromBackingInt(@intCast(i)) };
        const zcu_import_i = i - wasm.object_function_imports.entries.len;
        return .{ .zcu_import = @fromBackingInt(@intCast(zcu_import_i)) };
    }

    pub fn fromObject(function_import_index: FunctionImport.Index, wasm: *const Wasm) FunctionImportId {
        return pack(.{ .object_function_import = function_import_index }, wasm);
    }

    pub fn fromZcuImport(zcu_import: ZcuImportIndex, wasm: *const Wasm) FunctionImportId {
        return pack(.{ .zcu_import = zcu_import }, wasm);
    }

    pub fn sourceLocation(id: FunctionImportId, wasm: *const Wasm) SourceLocation {
        switch (id.unpack(wasm)) {
            .object_function_import => |i| return i.value(wasm).source_location,
            .zcu_import => return .zig_object_nofile, // TODO give a better source location
        }
    }

    pub fn flags(id: FunctionImportId, wasm: *const Wasm) SymbolFlags {
        return switch (id.unpack(wasm)) {
            .object_function_import => |i| i.value(wasm).flags,
            .zcu_import => |i| i.flags(wasm),
        };
    }

    pub fn importName(id: FunctionImportId, wasm: *const Wasm) String {
        return switch (unpack(id, wasm)) {
            inline .object_function_import, .zcu_import => |i| i.importName(wasm),
        };
    }

    pub fn moduleName(id: FunctionImportId, wasm: *const Wasm) OptionalString {
        return switch (unpack(id, wasm)) {
            inline .object_function_import, .zcu_import => |i| i.moduleName(wasm),
        };
    }

    /// Whether the function creates a thread of WASI 0.3. `build_component.zig` accepts these names.
    pub fn createsThread(id: FunctionImportId, wasm: *const Wasm) bool {
        const module_name = (id.moduleName(wasm).unwrap() orelse return false).slice(wasm);
        const name = id.importName(wasm).slice(wasm);
        return (mem.startsWith(u8, module_name, "[thread]") and mem.eql(u8, name, "new-indirect")) or
            (mem.eql(u8, module_name, "$root") and mem.eql(u8, name, "[thread-new-indirect-v0]"));
    }

    pub fn functionType(id: FunctionImportId, wasm: *Wasm) FunctionType.Index {
        return switch (unpack(id, wasm)) {
            inline .object_function_import, .zcu_import => |i| i.functionType(wasm),
        };
    }

    /// Asserts not emitting an object, and `Wasm.import_symbols` is false.
    pub fn undefinedAllowed(id: FunctionImportId, wasm: *const Wasm) bool {
        assert(!wasm.import_symbols);
        assert(!wasm.base.isRelocatable());
        return switch (unpack(id, wasm)) {
            .object_function_import => |i| {
                const import = i.value(wasm);
                return import.flags.binding == .weak or wasm.isFromHost(import.flags, import.module_name);
            },
            // Not a weak one, see `addZcuImports`.
            .zcu_import => true,
        };
    }
};

/// 0. Synthetic globals (`__heap_base`..`__tls_size`).
/// 1. Index into `object_global_imports`.
/// 2. Index into `imports`.
pub const GlobalImportId = enum(u32) {
    __heap_base,
    __heap_end,
    __memory_base,
    __stack_pointer,
    __table_base,
    __tls_align,
    __tls_base,
    __tls_size,
    _,

    const first_object_global = @backingInt(GlobalImportId.__tls_size) + 1;

    pub const Unpacked = union(enum) {
        __heap_base,
        __heap_end,
        __memory_base,
        __stack_pointer,
        __table_base,
        __tls_align,
        __tls_base,
        __tls_size,
        object_global_import: GlobalImport.Index,
        zcu_import: ZcuImportIndex,
    };

    pub fn pack(unpacked: Unpacked, wasm: *const Wasm) GlobalImportId {
        return switch (unpacked) {
            .__heap_base => .__heap_base,
            .__heap_end => .__heap_end,
            .__memory_base => .__memory_base,
            .__stack_pointer => .__stack_pointer,
            .__table_base => .__table_base,
            .__tls_align => .__tls_align,
            .__tls_base => .__tls_base,
            .__tls_size => .__tls_size,
            .object_global_import => |i| @fromBackingInt(@intCast(@backingInt(i) + first_object_global)),
            .zcu_import => |i| @fromBackingInt(@intCast(@backingInt(i) + wasm.object_global_imports.entries.len + first_object_global)),
        };
    }

    pub fn unpack(id: GlobalImportId, wasm: *const Wasm) Unpacked {
        return switch (id) {
            .__heap_base => .__heap_base,
            .__heap_end => .__heap_end,
            .__memory_base => .__memory_base,
            .__stack_pointer => .__stack_pointer,
            .__table_base => .__table_base,
            .__tls_align => .__tls_align,
            .__tls_base => .__tls_base,
            .__tls_size => .__tls_size,
            _ => {
                const i = @backingInt(id) - first_object_global;
                if (i < wasm.object_global_imports.entries.len) {
                    return .{ .object_global_import = @fromBackingInt(@intCast(i)) };
                }
                const zcu_import_i = i - wasm.object_global_imports.entries.len;
                return .{ .zcu_import = @fromBackingInt(@intCast(zcu_import_i)) };
            },
        };
    }

    /// The globals that a position-independent module gets from the dynamic linker.
    pub fn fromDynamicLinker(wasm: *const Wasm, name: String) ?GlobalImportId {
        inline for (.{ .__memory_base, .__stack_pointer, .__table_base }) |tag| {
            if (name == @field(wasm.preloaded_strings, @tagName(tag))) return tag;
        }
        return null;
    }

    pub fn fromObject(object_global_import: GlobalImport.Index, wasm: *const Wasm) GlobalImportId {
        return pack(.{ .object_global_import = object_global_import }, wasm);
    }

    pub fn flags(id: GlobalImportId, wasm: *const Wasm) SymbolFlags {
        return switch (id.unpack(wasm)) {
            .__heap_base,
            .__heap_end,
            .__memory_base,
            .__stack_pointer,
            .__table_base,
            .__tls_align,
            .__tls_base,
            .__tls_size,
            => .{
                .binding = .strong,
                .undefined = true,
            },
            .object_global_import => |i| i.value(wasm).flags,
            .zcu_import => |i| i.flags(wasm),
        };
    }

    pub fn sourceLocation(id: GlobalImportId, wasm: *const Wasm) SourceLocation {
        switch (id.unpack(wasm)) {
            .__heap_base,
            .__heap_end,
            .__memory_base,
            .__stack_pointer,
            .__table_base,
            .__tls_align,
            .__tls_base,
            .__tls_size,
            => return .zig_object_nofile,
            .object_global_import => |i| return i.value(wasm).source_location,
            .zcu_import => return .zig_object_nofile, // TODO give a better source location
        }
    }

    pub fn importName(id: GlobalImportId, wasm: *const Wasm) String {
        return switch (unpack(id, wasm)) {
            .__heap_base => wasm.preloaded_strings.__heap_base,
            .__heap_end => wasm.preloaded_strings.__heap_end,
            .__memory_base => wasm.preloaded_strings.__memory_base,
            .__stack_pointer => wasm.preloaded_strings.__stack_pointer,
            .__table_base => wasm.preloaded_strings.__table_base,
            .__tls_align => wasm.preloaded_strings.__tls_align,
            .__tls_base => wasm.preloaded_strings.__tls_base,
            .__tls_size => wasm.preloaded_strings.__tls_size,
            inline .object_global_import, .zcu_import => |i| i.importName(wasm),
        };
    }

    pub fn moduleName(id: GlobalImportId, wasm: *const Wasm) OptionalString {
        return switch (unpack(id, wasm)) {
            .__heap_base,
            .__heap_end,
            .__memory_base,
            .__stack_pointer,
            .__table_base,
            .__tls_align,
            .__tls_base,
            .__tls_size,
            => wasm.preloaded_strings.env.toOptional(),
            inline .object_global_import, .zcu_import => |i| i.moduleName(wasm),
        };
    }

    pub fn globalType(id: GlobalImportId, wasm: *Wasm) ObjectGlobal.Type {
        const ptr_valtype: GlobalValtype = switch (wasm.pointerSize()) {
            4 => .i32,
            8 => .i64,
            else => unreachable,
        };
        return switch (unpack(id, wasm)) {
            .__stack_pointer, .__tls_base => .{
                .valtype = ptr_valtype,
                .mutable = true,
            },
            .__heap_base, .__heap_end, .__memory_base, .__table_base, .__tls_align, .__tls_size => .{
                .valtype = ptr_valtype,
                .mutable = false,
            },
            inline .object_global_import, .zcu_import => |i| i.globalType(wasm),
        };
    }
};

/// 0. Index into `Wasm.object_data_imports`.
/// 1. Index into `Wasm.imports`.
pub const DataImportId = enum(u32) {
    _,

    pub const Unpacked = union(enum) {
        object_data_import: ObjectDataImport.Index,
        zcu_import: ZcuImportIndex,
    };

    pub fn pack(unpacked: Unpacked, wasm: *const Wasm) DataImportId {
        return switch (unpacked) {
            .object_data_import => |i| @fromBackingInt(@intCast(@backingInt(i))),
            .zcu_import => |i| @fromBackingInt(@intCast(@backingInt(i) + wasm.object_data_imports.entries.len)),
        };
    }

    pub fn unpack(id: DataImportId, wasm: *const Wasm) Unpacked {
        const i = @backingInt(id);
        if (i < wasm.object_data_imports.entries.len) return .{ .object_data_import = @fromBackingInt(@intCast(i)) };
        const zcu_import_i = i - wasm.object_data_imports.entries.len;
        return .{ .zcu_import = @fromBackingInt(@intCast(zcu_import_i)) };
    }

    pub fn fromZcuImport(zcu_import: ZcuImportIndex, wasm: *const Wasm) DataImportId {
        return pack(.{ .zcu_import = zcu_import }, wasm);
    }

    pub fn fromObject(object_data_import: ObjectDataImport.Index, wasm: *const Wasm) DataImportId {
        return pack(.{ .object_data_import = object_data_import }, wasm);
    }

    pub fn flags(id: DataImportId, wasm: *const Wasm) SymbolFlags {
        return switch (id.unpack(wasm)) {
            .object_data_import => |i| i.value(wasm).flags,
            .zcu_import => |i| i.flags(wasm),
        };
    }

    pub fn sourceLocation(id: DataImportId, wasm: *const Wasm) SourceLocation {
        switch (id.unpack(wasm)) {
            .object_data_import => |i| return i.value(wasm).source_location,
            .zcu_import => return .zig_object_nofile, // TODO give a better source location
        }
    }
};

pub const ZcuRelocation = struct {
    tag: Object.RelocationType,
    offset: u32,
    pointee: Pointee,
    addend: i64,

    pub const Pointee = union(enum) {
        function_nav: InternPool.Nav.Index,
        function_name: String,
        tag_function: InternPool.Index,
        data_uav: InternPool.Index,
        data_nav: InternPool.Nav.Index,
        data_resolution: ObjectDataImport.Resolution,
        global_name: String,
        stack_pointer,
        indirect_function_table,
        type_index: FunctionType.Index,
    };

    pub const Slice = extern struct {
        /// Index into `zcu_relocations`.
        off: u32,
        len: u32,

        pub fn tags(s: Slice, wasm: *const Wasm) []const Object.RelocationType {
            return wasm.zcu_relocations.items(.tag)[s.off..][0..s.len];
        }

        pub fn offsets(s: Slice, wasm: *const Wasm) []const u32 {
            return wasm.zcu_relocations.items(.offset)[s.off..][0..s.len];
        }

        pub fn pointees(s: Slice, wasm: *const Wasm) []const Pointee {
            return wasm.zcu_relocations.items(.pointee)[s.off..][0..s.len];
        }

        pub fn addends(s: Slice, wasm: *const Wasm) []const i64 {
            return wasm.zcu_relocations.items(.addend)[s.off..][0..s.len];
        }
    };
};

pub const ObjectRelocation = struct {
    tag: Tag,
    /// Offset of the value to rewrite relative to the relevant section's contents.
    /// When `offset` is zero, its position is immediately after the id and size of the section.
    offset: u32,
    pointee: Pointee,
    /// Populated only for `memory_addr_*`.
    addend: i64,

    /// Relocations of custom sections are not here. See `CustomSections`.
    pub const Tag = enum(u8) {
        // These use `Pointee.function`.
        function_index_i32,
        function_index_leb,
        table_index_i32,
        table_index_i64,
        table_index_rel_sleb,
        table_index_rel_sleb64,
        table_index_sleb,
        table_index_sleb64,
        // These use `Pointee.symbol_name`.
        function_import_index_i32,
        function_import_index_leb,
        table_import_index_i32,
        table_import_index_i64,
        table_import_index_rel_sleb,
        table_import_index_rel_sleb64,
        table_import_index_sleb,
        table_import_index_sleb64,
        // These use `Pointee.global`.
        global_index_i32,
        global_index_leb,
        // These use `Pointee.symbol_name`.
        global_import_index_i32,
        global_import_index_leb,
        // These use `Pointee.data`.
        global_data_index_i32,
        global_data_index_leb,
        // These use `Pointee.symbol_name`.
        global_data_import_index_i32,
        global_data_import_index_leb,
        // These use `Pointee.function`.
        global_function_index_i32,
        global_function_index_leb,
        // These use `Pointee.symbol_name`.
        global_function_import_index_i32,
        global_function_import_index_leb,
        // These use `Pointee.tag`.
        tag_index_leb,
        // These use `Pointee.symbol_name`.
        tag_import_index_leb,
        // These use `Pointee.data`.
        memory_addr_i32,
        memory_addr_i64,
        memory_addr_leb,
        memory_addr_leb64,
        memory_addr_locrel_i32,
        memory_addr_rel_sleb,
        memory_addr_rel_sleb64,
        memory_addr_sleb,
        memory_addr_sleb64,
        memory_addr_tls_sleb,
        memory_addr_tls_sleb64,
        // These use `Pointee.symbol_name`.
        memory_addr_import_i32,
        memory_addr_import_i64,
        memory_addr_import_leb,
        memory_addr_import_leb64,
        memory_addr_import_locrel_i32,
        memory_addr_import_rel_sleb,
        memory_addr_import_rel_sleb64,
        memory_addr_import_sleb,
        memory_addr_import_sleb64,
        memory_addr_import_tls_sleb,
        memory_addr_import_tls_sleb64,
        /// Uses `Pointee.table`.
        table_number_leb,
        /// Uses `Pointee.symbol_name`.
        table_import_number_leb,
        /// Uses `Pointee.type_index`.
        type_index_leb,

        pub fn fromType(t: Object.RelocationType) Tag {
            return switch (t) {
                .tag_index_leb => .tag_index_leb,
                .function_index_i32 => .function_index_i32,
                .function_index_leb => .function_index_leb,
                .global_index_i32 => .global_index_i32,
                .global_index_leb => .global_index_leb,
                .memory_addr_i32 => .memory_addr_i32,
                .memory_addr_i64 => .memory_addr_i64,
                .memory_addr_leb => .memory_addr_leb,
                .memory_addr_leb64 => .memory_addr_leb64,
                .memory_addr_locrel_i32 => .memory_addr_locrel_i32,
                .memory_addr_rel_sleb => .memory_addr_rel_sleb,
                .memory_addr_rel_sleb64 => .memory_addr_rel_sleb64,
                .memory_addr_sleb => .memory_addr_sleb,
                .memory_addr_sleb64 => .memory_addr_sleb64,
                .memory_addr_tls_sleb => .memory_addr_tls_sleb,
                .memory_addr_tls_sleb64 => .memory_addr_tls_sleb64,
                .table_index_i32 => .table_index_i32,
                .table_index_i64 => .table_index_i64,
                .table_index_rel_sleb => .table_index_rel_sleb,
                .table_index_rel_sleb64 => .table_index_rel_sleb64,
                .table_index_sleb => .table_index_sleb,
                .table_index_sleb64 => .table_index_sleb64,
                .table_number_leb => .table_number_leb,
                .type_index_leb => .type_index_leb,
                .function_offset_i32, .function_offset_i64, .section_offset_i32 => unreachable,
            };
        }

        /// Whether the relocation writes an address, which position-independent code cannot know.
        pub fn isAbsolute(t: Tag) bool {
            return t.absoluteKind() != null;
        }

        const AbsoluteKind = enum { data, function, symbol_name };

        fn absoluteKind(t: Tag) ?AbsoluteKind {
            return switch (t) {
                .memory_addr_i32,
                .memory_addr_i64,
                .memory_addr_leb,
                .memory_addr_leb64,
                .memory_addr_sleb,
                .memory_addr_sleb64,
                => .data,
                .table_index_i32,
                .table_index_i64,
                .table_index_sleb,
                .table_index_sleb64,
                => .function,
                .memory_addr_import_i32,
                .memory_addr_import_i64,
                .memory_addr_import_leb,
                .memory_addr_import_leb64,
                .memory_addr_import_sleb,
                .memory_addr_import_sleb64,
                .table_import_index_i32,
                .table_import_index_i64,
                .table_import_index_sleb,
                .table_import_index_sleb64,
                => .symbol_name,
                else => null,
            };
        }

        /// The size of the address if it is stored in data.
        pub fn addressSize(t: Tag) ?u32 {
            return switch (t) {
                .memory_addr_i32,
                .memory_addr_import_i32,
                .table_index_i32,
                .table_import_index_i32,
                => 4,
                .memory_addr_i64,
                .memory_addr_import_i64,
                .table_index_i64,
                .table_import_index_i64,
                => 8,
                else => null,
            };
        }

        /// A 64-bit module can also store the lower half of an address.
        fn isPointer(t: Tag, wasm: *const Wasm) bool {
            return (t.addressSize() orelse return false) <= wasm.pointerSize();
        }

        /// Asserts `isAbsolute`.
        fn symbolName(t: Tag, pointee: Pointee, wasm: *const Wasm) []const u8 {
            return switch (t.absoluteKind().?) {
                .data => pointee.data.ptr(wasm).name.slice(wasm),
                .function => pointee.function.ptr(wasm).name.slice(wasm) orelse "(unnamed)",
                .symbol_name => pointee.symbol_name.slice(wasm),
            };
        }

        pub fn fromTypeImport(t: Object.RelocationType) Tag {
            return switch (t) {
                .tag_index_leb => .tag_import_index_leb,
                .function_index_i32 => .function_import_index_i32,
                .function_index_leb => .function_import_index_leb,
                .global_index_i32 => .global_import_index_i32,
                .global_index_leb => .global_import_index_leb,
                .memory_addr_i32 => .memory_addr_import_i32,
                .memory_addr_i64 => .memory_addr_import_i64,
                .memory_addr_leb => .memory_addr_import_leb,
                .memory_addr_leb64 => .memory_addr_import_leb64,
                .memory_addr_locrel_i32 => .memory_addr_import_locrel_i32,
                .memory_addr_rel_sleb => .memory_addr_import_rel_sleb,
                .memory_addr_rel_sleb64 => .memory_addr_import_rel_sleb64,
                .memory_addr_sleb => .memory_addr_import_sleb,
                .memory_addr_sleb64 => .memory_addr_import_sleb64,
                .memory_addr_tls_sleb => .memory_addr_import_tls_sleb,
                .memory_addr_tls_sleb64 => .memory_addr_import_tls_sleb64,
                .function_offset_i32, .function_offset_i64, .section_offset_i32 => unreachable,
                .table_index_i32 => .table_import_index_i32,
                .table_index_i64 => .table_import_index_i64,
                .table_index_rel_sleb => .table_import_index_rel_sleb,
                .table_index_rel_sleb64 => .table_import_index_rel_sleb64,
                .table_index_sleb => .table_import_index_sleb,
                .table_index_sleb64 => .table_import_index_sleb64,
                .table_number_leb => .table_import_number_leb,
                .type_index_leb => unreachable,
            };
        }
    };

    pub const Pointee = union {
        symbol_name: String,
        data: ObjectData.Index,
        type_index: FunctionType.Index,
        function: ObjectFunctionIndex,
        global: ObjectGlobalIndex,
        tag: ObjectTagIndex,
        table: ObjectTableIndex,
    };

    pub const Slice = extern struct {
        /// Index into `relocations`.
        off: u32,
        len: u32,

        const empty: Slice = .{ .off = 0, .len = 0 };

        pub fn tags(s: Slice, wasm: *const Wasm) []const ObjectRelocation.Tag {
            return wasm.object_relocations.items(.tag)[s.off..][0..s.len];
        }

        pub fn offsets(s: Slice, wasm: *const Wasm) []const u32 {
            return wasm.object_relocations.items(.offset)[s.off..][0..s.len];
        }

        pub fn pointees(s: Slice, wasm: *const Wasm) []const Pointee {
            return wasm.object_relocations.items(.pointee)[s.off..][0..s.len];
        }

        pub fn addends(s: Slice, wasm: *const Wasm) []const i64 {
            return wasm.object_relocations.items(.addend)[s.off..][0..s.len];
        }
    };

    pub const IterableSlice = struct {
        slice: Slice,
        /// Offset at which point to stop iterating.
        end: u32,

        const empty: IterableSlice = .{ .slice = .empty, .end = 0 };

        fn init(relocs: Slice, offset: u32, size: u32, wasm: *const Wasm) IterableSlice {
            const offsets = relocs.offsets(wasm);
            const start = std.sort.lowerBound(u32, offsets, offset, order);
            return .{
                .slice = .{
                    .off = @intCast(relocs.off + start),
                    .len = @intCast(relocs.len - start),
                },
                .end = offset + size,
            };
        }

        fn order(lhs: u32, rhs: u32) std.math.Order {
            return std.math.order(lhs, rhs);
        }
    };
};

pub const MemoryImport = extern struct {
    module_name: String,
    limits_min: u64,
    limits_max: u64,
    source_location: SourceLocation,
    limits_has_max: bool,
    limits_is_shared: bool,
    limits_is_64: bool = false,
    limits_has_page_size: bool = false,

    pub fn limits(mi: *const MemoryImport) MemoryLimits {
        return .{
            .flags = .{
                .has_max = mi.limits_has_max,
                .is_shared = mi.limits_is_shared,
                .is_64 = mi.limits_is_64,
                .has_page_size = mi.limits_has_page_size,
            },
            .min = mi.limits_min,
            .max = mi.limits_max,
        };
    }
};

pub const Memory = struct {
    limits: MemoryLimits,

    pub const empty: Memory = .{ .limits = .{
        .min = 0,
        .max = 0,
        .flags = .{ .has_max = false, .is_shared = false },
    } };
};

pub const MemoryLimits = struct {
    flags: std.wasm.Limits.Flags,
    min: u64,
    max: u64,
};

pub const Alignment = InternPool.Alignment;

pub const InitFunc = extern struct {
    priority: u32,
    /// `none` if the object does not define the function.
    function_index: OptionalObjectFunctionIndex,
    /// `none` for a local symbol, because other symbols can have the same name.
    symbol_name: OptionalString,

    pub fn lessThan(ctx: void, lhs: InitFunc, rhs: InitFunc) bool {
        _ = ctx;
        return lhs.priority < rhs.priority;
    }

    /// As with `wasm-ld`, a constructor that is not local runs once for each object that has it, although
    /// the function itself is only there once.
    pub fn isDiscarded(init_func: InitFunc, wasm: *const Wasm) bool {
        if (init_func.symbol_name != .none) return false;
        return init_func.function_index.unwrap().?.ptr(wasm).flags.discarded;
    }

    /// The function that the symbol stands for, which can come from another object or from Zig code.
    pub fn outputFunction(init_func: InitFunc, wasm: *const Wasm) OutputFunctionIndex {
        if (init_func.symbol_name.unwrap()) |name| return .fromSymbolName(wasm, name);
        return .fromObjectFunction(wasm, init_func.function_index.unwrap().?);
    }

    pub fn functionType(init_func: InitFunc, wasm: *Wasm) *FunctionType {
        const f = &wasm.flush_buffer;
        const name = init_func.symbol_name.unwrap() orelse
            return init_func.function_index.unwrap().?.ptr(wasm).type_index.ptr(wasm);
        const type_index = if (f.function_imports.get(f.merged_imports.get(name) orelse name)) |id|
            id.functionType(wasm)
        else
            FunctionIndex.fromSymbolName(wasm, name).?.ptr(wasm).typeIndex(wasm);
        return type_index.ptr(wasm);
    }
};

const ComdatOwner = union(enum) {
    object: ObjectIndex,
    bitcode: Lto.File.Index,
};

pub const Comdat = struct {
    name: String,
    /// Must be zero, no flags are currently defined by the tool-convention.
    flags: u32,
    symbols: Comdat.Symbol.Slice,

    pub const Symbol = struct {
        kind: Comdat.Symbol.Type,
        /// For a function, an `ObjectFunctionIndex`. For data, an `ObjectDataSegment.Index`. Otherwise
        /// an index in the object, which must not be an import.
        index: u32,

        pub const Slice = struct {
            /// Index into Wasm object_comdat_symbols
            off: u32,
            len: u32,
        };

        pub const Type = enum(u8) {
            data = 0,
            function = 1,
            global = 2,
            tag = 3,
            table = 4,
            section = 5,
        };
    };
};

/// Stored as a u8 so it can reuse the string table mechanism.
pub const Feature = packed struct(u8) {
    prefix: Prefix,
    /// Type of the feature, must be unique in the sequence of features.
    tag: Tag,

    pub const sentinel: Feature = @bitCast(@as(u8, 0));

    /// Stored identically to `String`. The bytes are reinterpreted as `Feature`
    /// elements. Elements must be sorted before string-interning.
    pub const Set = enum(u32) {
        _,

        pub fn fromString(s: String) Set {
            return @fromBackingInt(@intCast(@backingInt(s)));
        }

        pub fn string(s: Set) String {
            return @fromBackingInt(@intCast(@backingInt(s)));
        }

        pub fn slice(s: Set, wasm: *const Wasm) [:sentinel]const Feature {
            return @ptrCast(string(s).slice(wasm));
        }
    };

    /// Unlike `std.Target.wasm.Feature` this also contains linker-features such as shared-mem.
    /// Additionally the name uses convention matching the wasm binary format.
    pub const Tag = enum(u6) {
        atomics,
        @"bulk-memory",
        @"bulk-memory-opt",
        @"call-indirect-overlong",
        @"exception-handling",
        @"extended-const",
        fp16,
        gc,
        memory64,
        multimemory,
        multivalue,
        @"mutable-globals",
        @"nontrapping-bulk-memory-len0",
        @"nontrapping-fptoint",
        @"reference-types",
        @"relaxed-simd",
        @"sign-ext",
        simd128,
        @"stack-switching",
        @"tail-call",
        @"shared-mem",
        @"wide-arithmetic",

        pub fn fromCpuFeature(feature: std.Target.wasm.Feature) Tag {
            return switch (feature) {
                .atomics => .atomics,
                .bulk_memory => .@"bulk-memory",
                .bulk_memory_opt => .@"bulk-memory-opt",
                .call_indirect_overlong => .@"call-indirect-overlong",
                .exception_handling => .@"exception-handling",
                .extended_const => .@"extended-const",
                .fp16 => .fp16,
                .gc => .gc,
                .multimemory => .multimemory,
                .multivalue => .multivalue,
                .mutable_globals => .@"mutable-globals",
                .nontrapping_bulk_memory_len0 => .@"nontrapping-bulk-memory-len0", // Zig extension.
                .nontrapping_fptoint => .@"nontrapping-fptoint",
                .reference_types => .@"reference-types",
                .relaxed_simd => .@"relaxed-simd",
                .sign_ext => .@"sign-ext",
                .simd128 => .simd128,
                .stack_switching => .@"stack-switching",
                .tail_call => .@"tail-call",
                .wide_arithmetic => .@"wide-arithmetic",
            };
        }

        pub fn toCpuFeature(tag: Tag) ?std.Target.wasm.Feature {
            return switch (tag) {
                .atomics => .atomics,
                .@"bulk-memory" => .bulk_memory,
                .@"bulk-memory-opt" => .bulk_memory_opt,
                .@"call-indirect-overlong" => .call_indirect_overlong,
                .@"exception-handling" => .exception_handling,
                .@"extended-const" => .extended_const,
                .fp16 => .fp16,
                .gc => .gc,
                .memory64 => null, // Linker-only feature.
                .multimemory => .multimemory,
                .multivalue => .multivalue,
                .@"mutable-globals" => .mutable_globals,
                .@"nontrapping-bulk-memory-len0" => .nontrapping_bulk_memory_len0, // Zig extension.
                .@"nontrapping-fptoint" => .nontrapping_fptoint,
                .@"reference-types" => .reference_types,
                .@"relaxed-simd" => .relaxed_simd,
                .@"sign-ext" => .sign_ext,
                .simd128 => .simd128,
                .@"stack-switching" => .stack_switching,
                .@"tail-call" => .tail_call,
                .@"shared-mem" => null, // Linker-only feature.
                .@"wide-arithmetic" => .wide_arithmetic,
            };
        }

        pub const format = @compileError("use @tagName instead");
    };

    /// Provides information about the usage of the feature.
    pub const Prefix = enum(u2) {
        /// Reserved so that a 0-byte Feature is invalid and therefore can be a sentinel.
        invalid,
        /// Object uses this feature, and the link fails if feature is not in
        /// the allowed set.
        @"+",
        /// Object does not use this feature, and the link fails if this
        /// feature is in the allowed set.
        @"-",
        /// Object uses this feature, and the link fails if this feature is not
        /// in the allowed set, or if any object does not use this feature.
        @"=",
    };

    pub fn format(feature: Feature, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s} {s}", .{ @tagName(feature.prefix), @tagName(feature.tag) });
    }

    pub fn lessThan(_: void, a: Feature, b: Feature) bool {
        assert(a != b);
        const a_int: u8 = @bitCast(a);
        const b_int: u8 = @bitCast(b);
        return a_int < b_int;
    }
};

pub fn open(
    arena: Allocator,
    comp: *Compilation,
    emit: Path,
    options: link.File.OpenOptions,
) !*Wasm {
    // TODO: restore saved linker state, don't truncate the file, and
    // participate in incremental compilation.
    return createEmpty(arena, comp, emit, options);
}

pub fn createEmpty(
    arena: Allocator,
    comp: *Compilation,
    emit: Path,
    options: link.File.OpenOptions,
) !*Wasm {
    const target = &comp.root_mod.resolved_target.result;
    assert(target.ofmt == .wasm);

    const output_mode = comp.config.output_mode;
    const is_relocatable = output_mode == .Obj or (output_mode == .Lib and comp.config.link_mode == .static);
    const wasi_exec_model = comp.config.wasi_exec_model;

    const wasm = try arena.create(Wasm);
    wasm.* = .{
        .base = .{
            .tag = .wasm,
            .comp = comp,
            .emit = emit,
            // Garbage collection is so crucial to WebAssembly that we design
            // the linker around the assumption that it will be on in the vast
            // majority of cases, and therefore express "no garbage collection"
            // in terms of keeping all symbols.
            .gc_sections = options.gc_sections orelse !is_relocatable,
            .print_gc_sections = options.print_gc_sections,
            .stack_size = options.stack_size orelse switch (target.os.tag) {
                .freestanding => 1 * 1024 * 1024, // 1 MiB
                else => 16 * 1024 * 1024, // 16 MiB
            },
            .allow_shlib_undefined = options.allow_shlib_undefined orelse false,
            .file = null,
            .build_id = options.build_id,
        },
        .name = undefined,
        .string_table = .empty,
        .wit_path = options.wit_path,
        .wit_world = options.wit_world,
        .component_types = options.component_types,
        .wit_string_encoding = options.wit_string_encoding,
        .wit_prune = options.wit_prune,
        .wasi_adapter_path = options.wasi_adapter_path,

        .string_bytes = .empty,
        .import_table = options.import_table or Pic.init(comp) != .none,
        .keeps_table = options.import_table or options.export_table,
        .binds_locally = options.bind_global_refs_locally,
        .rpath_list = options.rpath_list,
        .pic = .init(comp),
        .export_table = options.export_table,
        .growable_table = options.growable_table,
        .import_symbols = options.import_symbols,
        .fatal_warnings = options.fatal_warnings,
        .options = options.wasm_ld,
        .export_symbol_names = options.export_symbol_names,
        .global_base = options.global_base,
        .table_base = options.table_base,
        .initial_memory = options.initial_memory,
        .max_memory = options.max_memory,

        .entry_name = undefined,
        .thin_member_arena = .init(comp.gpa),
        .dump_argv_list = .empty,
        .object_host_name = .none,
        .preloaded_strings = undefined,
    };
    errdefer wasm.base.destroy();

    if (options.object_host_name) |name| wasm.object_host_name = (try wasm.internString(name)).toOptional();
    try wasm.allowed_undefined.ensureUnusedCapacity(comp.gpa, wasm.options.allow_undefined.len);
    for (wasm.options.allow_undefined) |name| wasm.allowed_undefined.putAssumeCapacity(try wasm.internString(name), {});

    inline for (@typeInfo(PreloadedStrings).@"struct".field_names) |field_name| {
        @field(wasm.preloaded_strings, field_name) = try wasm.internString(field_name);
    }

    wasm.entry_name = switch (options.entry) {
        .disabled => .none,
        .default => if (output_mode != .Exe) .none else defaultEntrySymbolName(&wasm.preloaded_strings, target.os.tag, wasi_exec_model).toOptional(),
        .enabled => defaultEntrySymbolName(&wasm.preloaded_strings, target.os.tag, wasi_exec_model).toOptional(),
        .named => |name| (try wasm.internString(name)).toOptional(),
    };

    wasm.name = emit.sub_path;
    if (comp.cache_use == .none) {
        if (emit.root_dir.handle.statFile(comp.io, emit.sub_path, .{})) |stat| {
            wasm.old_output = stat.inode;
        } else |err| switch (err) {
            error.Canceled => |e| return e,
            else => {}, // Usually, there is none. `openOutput` reports other problems.
        }
    }

    return wasm;
}

/// The linker calls this when it has the whole output, so that a failed build keeps the old file.
pub fn openOutput(wasm: *Wasm) link.Error!Io.File {
    if (wasm.base.file) |file| return file;
    const comp = wasm.base.comp;
    const emit = wasm.base.emit;
    const is_program = comp.root_mod.resolved_target.result.os.tag.isWasi() and comp.config.output_mode == .Exe;
    const file = emit.root_dir.handle.createFile(comp.io, emit.sub_path, .{
        // The output can also be an input.
        .truncate = false,
        .read = true,
        .permissions = if (Io.File.Permissions.has_executable_bit and is_program) .executable_file else .default_file,
    }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return comp.link_diags.fail("failed to open '{f}': {t}", .{ emit, e }),
    };
    wasm.base.file = file;
    if (Io.File.Permissions.has_executable_bit and is_program) makeExecutable(file, comp.io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return comp.link_diags.fail("failed to make '{f}' executable: {t}", .{ emit, e }),
    };
    return file;
}

/// A file that existed before keeps its permissions.
fn makeExecutable(file: Io.File, io: Io) !void {
    const stat = try file.stat(io);
    const mode = stat.permissions.toMode();
    if (stat.kind == .file and mode & 0o100 == 0) try file.setPermissions(io, .fromMode(mode | 0o100));
}

pub fn writeOutput(wasm: *Wasm, bytes: []const u8) link.Error!void {
    const comp = wasm.base.comp;
    var writer = (try wasm.openOutput()).writer(comp.io, &.{});
    writer.interface.writeAll(bytes) catch return wasm.failWrite(writer.err.?);
    writer.end() catch |err| return wasm.failWrite(switch (err) {
        error.WriteFailed => writer.err.?,
        else => |e| e,
    });
}

fn failWrite(wasm: *Wasm, err: anyerror) link.Error {
    if (err == error.Canceled) return error.Canceled;
    return wasm.base.comp.link_diags.fail("failed to write '{f}': {t}", .{ wasm.base.emit, err });
}

/// Whether the output will replace this input. Windows cannot shorten a file that is mapped.
fn isOldOutput(wasm: *const Wasm, file: Io.File) !bool {
    const inode = wasm.old_output orelse return false;
    return (try file.stat(wasm.base.comp.io)).inode == inode;
}

/// Reads the input, which `prelink` parses when it knows all of them.
fn addPendingInput(wasm: *Wasm, kind: @FieldType(PendingInput, "kind"), obj: link.Input.Object) !void {
    log.debug("add {t} {f}", .{ kind, obj.path });
    const gpa = wasm.base.comp.gpa;
    const io = wasm.base.comp.io;

    var file_reader = obj.file.reader(io, &.{});
    const size = std.math.cast(usize, try file_reader.getSize()) orelse return error.FileTooBig;

    try wasm.pending_inputs.ensureUnusedCapacity(gpa, 1);
    // Much of the inputs is not used, such as the debug information if the output is stripped. In an
    // incremental build, others may change the files while we still need the old contents.
    const can_map = !builtin.os.tag.isWasi() and wasm.base.comp.cache_use != .incremental and
        !wasm.base.isStaticLib() and size > 0 and !try wasm.isOldOutput(obj.file);
    const map: ?Io.File.MemoryMap = if (can_map) Io.File.MemoryMap.create(io, obj.file, .{
        .len = size,
        .protection = .{ .read = true, .write = false },
        .populate = false,
    }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => null,
    } else null;

    const contents = if (map) |m| m.memory else contents: {
        const contents = try gpa.alloc(u8, size);
        errdefer gpa.free(contents);
        const n = file_reader.interface.readSliceShort(contents) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err.?,
        };
        if (n != contents.len) return error.UnexpectedEndOfFile;
        break :contents contents;
    };

    wasm.pending_inputs.appendAssumeCapacity(.{
        .kind = kind,
        .path = obj.path,
        .contents = .{ .bytes = contents, .map = map },
        .must_link = obj.must_link,
        .is_lazy = obj.lazy,
        .rank = undefined,
        .is_runtime = undefined,
        .is_llvm = undefined,
    });
    obj.file.close(io);
}

/// The libraries that wazig adds after all other inputs, in link order.
pub fn runtimeLibraries(comp: *const Compilation) [7]?Path {
    const is_exe_or_dyn_lib = switch (comp.config.output_mode) {
        .Obj => false,
        .Lib => comp.config.link_mode == .dynamic,
        .Exe => true,
    };
    const files: [7]?Compilation.CrtFile = .{
        if (is_exe_or_dyn_lib) comp.libcxxabi_static_lib else null,
        if (is_exe_or_dyn_lib) comp.libcxx_static_lib else null,
        if (is_exe_or_dyn_lib and comp.config.link_libunwind) comp.libunwind_static_lib else null,
        if (is_exe_or_dyn_lib) comp.zigc_static_lib else null,
        // Has only `setjmp`.
        if (is_exe_or_dyn_lib) comp.crt_files.get("libc.a") else null,
        comp.compiler_rt_lib orelse comp.compiler_rt_obj,
        comp.ubsan_rt_lib orelse comp.ubsan_rt_obj,
    };
    var paths: [files.len]?Path = undefined;
    for (files, &paths) |file, *path| path.* = if (file) |f| f.full_object_path else null;
    return paths;
}

/// Inputs arrive as soon as they are compiled. Puts them into the order in which LLD gets them, so
/// that the output does not depend on timing. Returns the rank of the first library that wazig adds.
fn sortPendingInputs(wasm: *Wasm) Allocator.Error!u32 {
    const comp = wasm.base.comp;
    var arena_allocator: std.heap.ArenaAllocator = .init(comp.gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // The index is the rank. The first entry stands for an unknown object.
    var order: std.array_hash_map.Custom(Path, void, Path.TableAdapter, true) = .empty;
    try order.put(arena, .initCwd(""), {});
    if (comp.crt_files.get(wasi_libc.execModelCrtFileFullName(comp.config.wasi_exec_model))) |crt_file| {
        try order.put(arena, crt_file.full_object_path, {});
    }
    for (comp.link_inputs) |input| try order.put(arena, input.path(), {});
    for (comp.c_objects.items) |c_object| switch (c_object.status) {
        .success => |success| try order.put(arena, success.object_path, {}),
        else => {},
    };
    var llvm_rank: ?u32 = null;
    if (comp.zcu) |zcu| if (zcu.llvm_object) |llvm_object| {
        llvm_rank = @intCast(order.count());
        try order.put(arena, try comp.resolveEmitPathFlush(arena, .temp, llvm_object.out_bin_basename), {});
    };
    const first_library_rank: u32 = @intCast(order.count());
    for (runtimeLibraries(comp)) |library| {
        if (library) |path| try order.put(arena, path, {});
    }

    for (wasm.pending_inputs.items) |*input| {
        input.rank = if (order.getIndex(input.path)) |i| @intCast(i) else switch (input.kind) {
            // Startup code of a libc that wazig does not build.
            .object => 0,
            .archive, .shared_library => std.math.maxInt(u32),
        };
        input.is_runtime = input.rank >= first_library_rank and input.rank < order.count();
        input.is_llvm = input.rank == llvm_rank;
    }
    mem.sort(PendingInput, wasm.pending_inputs.items, {}, PendingInput.lessThan);
    return first_library_rank;
}

/// Takes ownership of `input.contents`.
fn parsePendingInput(wasm: *Wasm, input: PendingInput) !void {
    var input_contents = input.contents;
    const contents = input_contents.bytes;
    log.debug("parse {t} {f}", .{ input.kind, input.path });
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    var owns_contents = true;
    defer if (owns_contents) input_contents.deinit(comp);

    if (comp.verbose_link and !wasm.base.post_prelink) {
        comp.mutex.lockUncancelable(comp.io); // protect comp.arena
        defer comp.mutex.unlock(comp.io);
        try wasm.dump_argv_list.append(gpa, try input.path.toString(comp.arena));
    }

    if (mem.startsWith(u8, contents, StubLibrary.magic)) {
        try wasm.input_contents.append(gpa, input_contents);
        owns_contents = false;
        return wasm.addStubLibrary(input.path, contents, .stub);
    }
    switch (input.kind) {
        .object => if (wasm.base.isStaticLib()) {
            var symbols: std.ArrayList([]const u8) = .empty;
            errdefer symbols.deinit(gpa);
            if (link.isLlvmBitcode(contents)) {
                const file = try wasm.lto.addFile(wasm, input.path, null, false, 0, contents, input.isForeign());
                try file.ptr(&wasm.lto).definedSymbols(wasm, &symbols);
            } else {
                try Archive.definedSymbols(gpa, contents, &symbols);
            }
            try wasm.inputs.append(gpa, .{ .member = .{
                .name = std.fs.path.basename(input.path.sub_path),
                .contents = contents,
                .symbols = symbols,
            } });
            owns_contents = false;
        } else if (input.is_lazy) {
            try wasm.input_contents.append(gpa, input_contents);
            owns_contents = false;
            try wasm.parseLazyObject(input);
        } else if (link.isLlvmBitcode(contents)) {
            const file = try wasm.lto.addFile(wasm, input.path, null, false, 0, contents, input.isForeign());
            try wasm.inputs.append(gpa, .{ .bitcode = file });
        } else {
            try wasm.input_contents.ensureUnusedCapacity(gpa, 1);
            const object = try wasm.parseObject(input.path, null, contents, true);
            object.ptr(wasm).is_runtime = input.is_runtime;
            if (object.ptr(wasm).custom_segments.len != 0) {
                wasm.input_contents.appendAssumeCapacity(input_contents);
                owns_contents = false;
            }
            try wasm.inputs.append(gpa, .{ .object = object });
        },
        .shared_library => {
            if (wasm.pic == .none) return comp.link_diags.failParse(input.path, "{s}", .{
                if (wasm.base.isRelocatable())
                    "an object cannot use a shared library"
                else
                    "only a position-independent program or library can use a shared library; add -fPIE",
            });
            try wasm.shared_libraries.ensureUnusedCapacity(gpa, 1);
            wasm.shared_libraries.appendAssumeCapacity(try SharedLibrary.parse(wasm, contents, input.path));
            try wasm.inputs.append(gpa, .{ .shared_library = @intCast(wasm.shared_libraries.items.len - 1) });
        },
        .archive => {
            try wasm.input_contents.append(gpa, input_contents);
            owns_contents = false;
            try wasm.parseArchive(input);
            if (!input.is_runtime) try wasm.readImportsFile(input.path);
        },
    }
}

fn addStubLibrary(wasm: *Wasm, path: Path, contents: []const u8, format: StubLibrary.Format) !void {
    const gpa = wasm.base.comp.gpa;
    try wasm.stub_libraries.ensureUnusedCapacity(gpa, 1);
    wasm.stub_libraries.appendAssumeCapacity(try StubLibrary.parse(gpa, path, contents, format));
}

/// Next to a static library, there can be a list of symbols that the host defines.
fn readImportsFile(wasm: *Wasm, archive_path: Path) !void {
    const comp = wasm.base.comp;
    const io = comp.io;
    var arena_allocator: std.heap.ArenaAllocator = .init(comp.gpa);
    defer arena_allocator.deinit();
    const path = try StubLibrary.importsPath(arena_allocator.allocator(), archive_path);
    path.root_dir.handle.access(io, path.sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        error.Canceled => |e| return e,
        else => {}, // reported below
    };
    // First, so that a later update notices a change of the file while this reads it.
    if (comp.config.incremental) try wasm.watchLibraryFile(path);
    const contents = path.root_dir.handle.readFileAlloc(io, path.sub_path, comp.gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return comp.link_diags.failParse(path, "failed to read the symbols of the host: {t}", .{e}),
    };
    {
        errdefer comp.gpa.free(contents);
        try wasm.input_contents.append(comp.gpa, .{ .bytes = contents });
    }
    wasm.addStubLibrary(archive_path, contents, .imports) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return comp.link_diags.failParse(path, "failed to parse the symbols of the host: {t}", .{e}),
    };
}

/// Finds the symbols of an object that is only linked if something needs one of them.
fn parseLazyObject(wasm: *Wasm, input: PendingInput) !void {
    const gpa = wasm.base.comp.gpa;
    const contents = input.contents.bytes;
    var symbols: std.ArrayList([]const u8) = .empty;
    errdefer symbols.deinit(gpa);
    const bitcode = if (link.isLlvmBitcode(contents)) bitcode: {
        const file = try wasm.lto.addFile(wasm, input.path, null, false, 0, contents, input.isForeign());
        try file.ptr(&wasm.lto).definedSymbols(wasm, &symbols);
        break :bitcode file;
    } else null;
    if (bitcode == null) try Archive.definedSymbols(gpa, contents, &symbols);

    const index: u32 = @intCast(wasm.lazy_members.items.len);
    try wasm.inputs.ensureUnusedCapacity(gpa, 1);
    try wasm.lazy_members.append(gpa, .{
        .path = input.path,
        .name = null,
        .contents = contents,
        .kind = if (bitcode == null) .object else .bitcode,
        .offset = 0,
        .symbols = symbols,
        .bitcode = bitcode,
    });
    wasm.inputs.appendAssumeCapacity(.{ .lazy_members = .{ .start = index, .end = index + 1 } });
}

pub fn parseObject(
    wasm: *Wasm,
    path: Path,
    archive_member_name: ?[]const u8,
    contents: []const u8,
    is_root: bool,
) !ObjectIndex {
    const gpa = wasm.base.comp.gpa;
    var object = try Object.parse(wasm, contents, path, archive_member_name, is_root);
    errdefer object.linking.deinit(gpa);
    try wasm.objects.append(gpa, object);
    return @fromBackingInt(@intCast(wasm.objects.items.len - 1));
}

/// Finds the members of a static library, and which symbols they define.
fn parseArchive(wasm: *Wasm, input: PendingInput) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    const start: u32 = @intCast(wasm.lazy_members.items.len);
    var has_bitcode = false;

    var it: Archive.Iterator = try .init(input.contents.bytes);
    while (try it.next()) |member| {
        const contents = if (it.is_thin) contents: {
            const contents = wasm.readThinMember(input.path, member.name) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => |e| return comp.link_diags.failParse(
                    input.path,
                    "failed to read '{s}', a member of a thin archive: {t}",
                    .{ member.name, e },
                ),
            };
            errdefer gpa.free(contents);
            try wasm.input_contents.append(gpa, .{ .bytes = contents });
            break :contents contents;
        } else member.contents;

        switch (Archive.Kind.of(contents)) {
            .other => log.warn("{f}: member '{s}' is neither a WebAssembly object nor LLVM bitcode", .{
                input.path, member.name,
            }),
            .object => if (input.must_link) {
                const object = wasm.parseObject(input.path, member.name, contents, true) catch |err|
                    return wasm.failParseMember(input.path, member.name, err);
                try wasm.inputs.append(gpa, .{ .object = object });
            } else {
                var symbols: std.ArrayList([]const u8) = .empty;
                errdefer symbols.deinit(gpa);
                Archive.definedSymbols(gpa, contents, &symbols) catch |err| switch (err) {
                    // A module that is linked already. `wasm-ld` ignores it, too.
                    error.MissingLinkingSection => continue,
                    else => |e| return wasm.failParseMember(input.path, member.name, e),
                };
                try wasm.lazy_members.append(gpa, .{
                    .path = input.path,
                    .name = member.name,
                    .contents = contents,
                    .kind = .object,
                    .is_runtime = input.is_runtime,
                    .offset = member.offset,
                    .symbols = symbols,
                });
            },
            .bitcode => if (build_options.have_llvm) {
                const file = if (it.is_thin) file: {
                    comp.mutex.lockUncancelable(comp.io); // protect comp.arena
                    defer comp.mutex.unlock(comp.io);
                    const path = try Archive.thinMemberPath(comp.arena, input.path, member.name);
                    break :file try wasm.lto.addFile(wasm, path, null, true, 0, contents, input.isForeign());
                } else file: {
                    const offset = contents.ptr - input.contents.bytes.ptr;
                    break :file try wasm.lto.addFile(wasm, input.path, member.name, true, offset, contents, input.isForeign());
                };
                if (input.must_link) {
                    try wasm.inputs.append(gpa, .{ .bitcode = file });
                    continue;
                }
                var symbols: std.ArrayList([]const u8) = .empty;
                errdefer symbols.deinit(gpa);
                try file.ptr(&wasm.lto).definedSymbols(wasm, &symbols);
                try wasm.lazy_members.append(gpa, .{
                    .path = input.path,
                    .name = member.name,
                    .contents = contents,
                    .kind = .bitcode,
                    .offset = member.offset,
                    .symbols = symbols,
                    .bitcode = file,
                });
            } else {
                if (input.must_link) return Lto.failWithoutLlvm(wasm, input.path, member.name);
                if (it.symbol_table.bytes.len == 0) return comp.link_diags.failParse(
                    input.path,
                    "'{s}' is LLVM bitcode, but the archive has no symbol table: run ranlib",
                    .{member.name},
                );
                has_bitcode = true;
                try wasm.lazy_members.append(gpa, .{
                    .path = input.path,
                    .name = member.name,
                    .contents = contents,
                    .kind = .bitcode,
                    .offset = member.offset,
                });
            },
        }
    }
    if (has_bitcode) {
        // Only LLVM can read the symbols of bitcode, but `ar` did that.
        const S = struct {
            fn order(offset: u64, member: LazyMember) std.math.Order {
                return std.math.order(offset, member.offset);
            }
        };
        const entries = try it.symbol_table.read(gpa);
        defer gpa.free(entries);
        const members = wasm.lazy_members.items[start..];
        for (entries) |entry| {
            const index = std.sort.binarySearch(LazyMember, members, entry.offset, S.order) orelse continue;
            if (members[index].kind == .bitcode) try members[index].symbols.append(gpa, entry.name);
        }
    }

    const end: u32 = @intCast(wasm.lazy_members.items.len);
    if (start != end) try wasm.inputs.append(gpa, .{ .lazy_members = .{ .start = start, .end = end } });
}

fn readThinMember(wasm: *Wasm, archive_path: Path, name: []const u8) ![]const u8 {
    const comp = wasm.base.comp;
    const io = comp.io;
    var arena_allocator: std.heap.ArenaAllocator = .init(comp.gpa);
    defer arena_allocator.deinit();
    const path = try Archive.thinMemberPath(arena_allocator.allocator(), archive_path, name);
    if (comp.config.incremental) try wasm.watchLibraryFile(path);
    return path.root_dir.handle.readFileAlloc(io, path.sub_path, comp.gpa, .unlimited);
}

fn watchLibraryFile(wasm: *Wasm, path: Path) (Allocator.Error || Io.Cancelable)!void {
    const comp = wasm.base.comp;
    const stat: ?Io.File.Stat = path.root_dir.handle.statFile(comp.io, path.sub_path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => null, // The caller reports it.
    };
    try wasm.thin_members.append(comp.gpa, .{
        .path = try path.clone(wasm.thin_member_arena.allocator()),
        .stat = stat,
    });
    try comp.appendLinkerFileSystemInput(path);
}

fn thinMembersChanged(wasm: *Wasm) Io.Cancelable!bool {
    for (wasm.thin_members.items) |member| {
        const stat = member.path.root_dir.handle.statFile(wasm.base.comp.io, member.path.sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return true, // reported when the archive is read
        };
        const old_stat = member.stat orelse return true;
        if (link.isFileChanged(old_stat, stat)) return true;
    }
    return false;
}

fn failParseMember(wasm: *Wasm, path: Path, member_name: ?[]const u8, err: anyerror) error{ OutOfMemory, AlreadyReported } {
    const diags = &wasm.base.comp.link_diags;
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AlreadyReported => error.AlreadyReported,
        else => if (member_name) |name|
            diags.failParse(path, "failed to parse archive member '{s}': {t}", .{ name, err })
        else
            diags.failParse(path, "failed to parse object: {t}", .{err}),
    };
}

/// Builds the symbol table with the rules and in the order of `wasm-ld`: an input adds its symbols
/// when it is its turn, and a member of a static library is linked as soon as something needs one of
/// its symbols, but not for a weak reference. If nothing needs it yet, later inputs still can.
fn resolveSymbols(wasm: *Wasm) link.Error!void {
    const comp = wasm.base.comp;
    wasm.lto.startResolve();
    for (wasm.inputs.items) |input| switch (input) {
        .object => |object| try wasm.linkObject(object),
        .bitcode => |file| try wasm.lto.linkFile(wasm, file),
        .member => {},
        .lazy_members => |range| for (range.start..range.end) |i| try wasm.addLazyMember(@intCast(i)),
        .shared_library => |i| wasm.shared_libraries.items[i].is_linked = true,
        .zcu => try wasm.linkZcu(),
    };

    // These link a member also if there are only weak references.
    for (comp.force_undefined_symbols.keys()) |name| try wasm.linkMemberUnlessDefined(name, "--undefined");
    for (wasm.export_symbol_names) |name| try wasm.linkMemberUnlessDefined(name, "--export");
    for (wasm.options.export_if_defined) |name| try wasm.linkMemberUnlessDefined(name, "--export-if-defined");
    if (!wasm.base.isRelocatable()) {
        for (wasm.optional_exports.items) |name| try wasm.linkMemberUnlessDefined(name.slice(wasm), "<component>");
        if (wasm.entry_name.unwrap()) |name| {
            try wasm.linkMemberUnlessDefined(name.slice(wasm), "--entry");
            if (wasm.symbolState(name) != .defined and wasm.isComponentEntry(name)) {
                try wasm.linkMemberUnlessDefined("_start", "--entry");
            }
        }
        if (!wasm.objectCallsConstructors()) try wasm.linkMemberUnlessDefined("__wasm_call_dtors", "<internal>");
    }
    for (wasm.lto.needed_later.keys()) |name| try wasm.linkMemberUnlessDefined(name.slice(wasm), "<libcall>");
    try wasm.linkMembersForDiscarded();
    try wasm.resolveHostSymbols();
}

/// Finds the undefined symbols that the host defines, and links what it needs for them. That can need
/// more of its symbols.
pub fn resolveHostSymbols(wasm: *Wasm) link.Error!void {
    if (wasm.base.isRelocatable()) return; // The next link does it.
    while (true) {
        const len = wasm.host_symbols.count();
        for (wasm.stub_libraries.items, 0..) |*library, library_index| {
            for (library.symbols.keys(), library.symbols.values()) |name, dependencies| {
                const symbol = wasm.getExistingString(name) orelse continue;
                if (!wasm.isMissing(symbol)) continue;
                try wasm.addHostSymbol(@intCast(library_index), symbol, dependencies);
            }
            // A stub library can also have the name of the import instead of that of the symbol.
            var i: usize = 0;
            while (i < wasm.object_function_imports.count()) : (i += 1) {
                const import = &wasm.object_function_imports.values()[i];
                if (!import.flags.explicit_name) continue;
                const dependencies = library.symbols.get(import.name.slice(wasm)) orelse continue;
                const symbol = wasm.object_function_imports.keys()[i];
                if (!wasm.isMissing(symbol)) continue;
                try wasm.addHostSymbol(@intCast(library_index), symbol, dependencies);
            }
        }
        if (wasm.host_symbols.count() == len) return;
        try wasm.linkMembersForDiscarded();
    }
}

/// Whether the output needs the host to define the symbol. Without a dynamic linker, an undefined weak
/// symbol is null.
fn isMissing(wasm: *const Wasm, name: String) bool {
    return switch (wasm.symbolState(name)) {
        .undefined => true,
        .weak_undefined => wasm.pic != .none and !wasm.isHiddenReference(name),
        .absent, .defined => false,
    };
}

fn addHostSymbol(wasm: *Wasm, library: u32, symbol: String, dependencies: []const []const u8) link.Error!void {
    const comp = wasm.base.comp;
    if ((try wasm.host_symbols.getOrPut(comp.gpa, symbol)).found_existing) return; // The first library wins.
    for (dependencies) |name| {
        const string = try wasm.internString(name);
        try wasm.lto.addRoot(wasm, name);
        if (wasm.symbolState(string) != .defined) {
            const member = wasm.lazy_symbols.get(name);
            if (wasm.lto.stage == .objects) {
                const lazy_member = if (member) |i| &wasm.lazy_members.items[i] else null;
                if (try wasm.lto.needLater(comp.gpa, string, lazy_member)) continue;
            }
            if (member) |i| try wasm.linkMember(i, name, .{ .file = .{ .stub_library = library } });
        }
        if (wasm.symbolState(string) == .defined or wasm.definesIfExported(string)) {
            try wasm.host_dependencies.put(comp.gpa, string, {});
        } else {
            comp.link_diags.addError("{f}: undefined symbol: {f}, which the host needs for {f}", .{
                wasm.stub_libraries.items[library].path, string.fmtSymbol(wasm), symbol.fmtSymbol(wasm),
            });
        }
    }
}

/// Whether the linker defines the symbol if no input does.
fn definesIfExported(wasm: *const Wasm, name: String) bool {
    inline for (.{ "__stack_pointer", "__wasm_call_ctors", "__tls_base", "__tls_size", "__tls_align", "__wasm_init_tls" }) |field| {
        if (name == @field(wasm.preloaded_strings, field)) return true;
    }
    return ObjectDataImport.Resolution.fromSyntheticName(wasm, name) != null;
}

/// Whether an option or a library says that the host can define the symbol.
pub fn isAllowedUndefined(wasm: *const Wasm, name: String) bool {
    return wasm.allowed_undefined.contains(name) or wasm.host_symbols.contains(name);
}

/// Looks in the static libraries for symbols that the owner of a COMDAT group did not define.
pub fn linkMembersForDiscarded(wasm: *Wasm) link.Error!void {
    var i: usize = 0;
    while (i < wasm.discarded_symbols.items.len) : (i += 1) {
        try wasm.linkMemberIfNeeded(wasm.discarded_symbols.items[i]);
    }
    wasm.discarded_symbols.clearRetainingCapacity();
}

const SymbolKind = enum {
    function,
    data,
    global,
    tag,
    table,

    fn description(kind: SymbolKind) []const u8 {
        return switch (kind) {
            .function => "a function",
            .data => "a variable",
            .global => "a global",
            .tag => "a tag",
            .table => "a table",
        };
    }
};

/// A name can only stand for one kind of symbol, also if nothing uses it.
fn checkSymbolKinds(wasm: *Wasm) link.Error!void {
    const kinds = comptime std.enums.values(SymbolKind);
    inline for (kinds[1..], 1..) |kind, i| {
        const imports = &@field(wasm, "object_" ++ @tagName(kind) ++ "_imports");
        for (imports.keys(), imports.values()) |name, import| {
            const is_defined = import.resolution != .unresolved;
            try wasm.checkSymbolKind(name, kind, is_defined, import.source_location, kinds[0..i]);
        }
    }

    const zcu = wasm.base.comp.zcu orelse return;
    const ip = &zcu.intern_pool;
    for (wasm.nav_exports.keys()) |exp| {
        const is_function = ip.isFunctionType(ip.getNav(exp.nav_index).resolved.?.type);
        try wasm.checkSymbolKind(exp.name, if (is_function) .function else .data, true, .zig_object_nofile, kinds);
    }
    for (wasm.uav_exports.keys()) |exp| {
        try wasm.checkSymbolKind(exp.name, .data, true, .zig_object_nofile, kinds);
    }
    for (wasm.zcu_externs.keys()) |nav_index| {
        if (wasm.isWeakExtern(nav_index)) continue; // It is in the tables of the objects.
        const is_function = ip.isFunctionType(ip.getNav(nav_index).resolved.?.type);
        const name = wasm.imports.get(nav_index).?;
        try wasm.checkSymbolKind(name, if (is_function) .function else .data, false, .zig_object_nofile, kinds);
    }
}

fn checkSymbolKind(
    wasm: *Wasm,
    name: String,
    kind: SymbolKind,
    is_defined: bool,
    location: SourceLocation,
    /// What to compare with, besides `kind` itself.
    comptime object_kinds: []const SymbolKind,
) link.Error!void {
    inline for (object_kinds) |object_kind| if (object_kind != kind) {
        const imports = &@field(wasm, "object_" ++ @tagName(object_kind) ++ "_imports");
        if (imports.getPtr(name)) |import| {
            var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
            try err.addMsg("symbol type mismatch: {f}", .{name.fmtSymbol(wasm)});
            location.addNote(&err, "{s} as {s} here", .{
                if (is_defined) "defined" else "used", kind.description(),
            });
            import.source_location.addNote(&err, "{s} as {s} here", .{
                if (import.resolution != .unresolved) "defined" else "used", object_kind.description(),
            });
            return;
        }
    };
}

/// Decides between the exports of the Zcu and the definitions of the objects.
fn resolveZcuCollisions(wasm: *Wasm) link.Error!void {
    const zcu = wasm.base.comp.zcu orelse return;
    const ip = &zcu.intern_pool;
    for (wasm.nav_exports.keys(), wasm.nav_exports.values()) |exp, export_index| {
        const linkage = export_index.ptr(zcu).opts.linkage;
        if (ip.isFunctionType(ip.getNav(exp.nav_index).resolved.?.type)) {
            const import = wasm.object_function_imports.getPtr(exp.name) orelse continue;
            try wasm.resolveZcuCollision(exp.name, linkage, import);
        } else {
            const import = wasm.object_data_imports.getPtr(exp.name) orelse continue;
            try wasm.resolveZcuCollision(exp.name, linkage, import);
        }
    }
    for (wasm.uav_exports.keys(), wasm.uav_exports.values()) |exp, export_index| {
        const import = wasm.object_data_imports.getPtr(exp.name) orelse continue;
        try wasm.resolveZcuCollision(exp.name, export_index.ptr(zcu).opts.linkage, import);
    }
}

fn resolveZcuCollision(
    wasm: *Wasm,
    name: String,
    linkage: std.lang.GlobalLinkage,
    /// `FunctionImport` or `ObjectDataImport`
    import: anytype,
) link.Error!void {
    if (import.resolution == .unresolved) return;
    if (linkage == .strong and import.flags.binding == .strong) {
        var err = try wasm.base.comp.link_diags.addErrorWithNotes(1);
        try err.addMsg("symbol collision: {f}", .{name.fmtSymbol(wasm)});
        import.source_location.addNote(&err, "defined here and in the Zig code", .{});
        return;
    }
    const object = import.source_location.unpack(wasm).object_index;
    const is_first = if (wasm.lto.isOutput(object)) wasm.lto.prevails(name) else object.ptr(wasm).precedes_zcu;
    if (import.flags.binding == .strong or (linkage == .weak and is_first)) {
        try wasm.zcu_overridden.put(wasm.base.comp.gpa, name, {});
        return;
    }
    import.resolution = .unresolved;
    import.flags.undefined = true;
    import.flags.exported = false;
}

/// For a component, `_start` can take the place of the entry.
fn isComponentEntry(wasm: *const Wasm, name: String) bool {
    return name == wasm.preloaded_strings.@"wasi:cli/run@0.2.6#run" or
        name == wasm.preloaded_strings.@"wasi:cli/run@0.3.0#run";
}

/// The startup code of WASI SDK exports the entry of its own version of WASI.
pub fn hasOtherComponentEntry(wasm: *const Wasm, name: String) bool {
    if (!wasm.isComponentEntry(name)) return false;
    const minor_version = name.slice(wasm)[0.."wasi:cli/run@0.2.".len];
    for (wasm.object_function_exports.items) |exp| {
        const patch_version = mem.cutPrefix(u8, exp.name.slice(wasm), minor_version) orelse continue;
        if (mem.endsWith(u8, patch_version, "#run") and exp.isSelected(wasm)) return true;
    }
    return false;
}

/// Adds the symbols of the objects that LLVM compiled from the bitcode.
pub fn replaceBitcode(wasm: *Wasm, lto_objects: []const ObjectIndex, position: usize) link.Error!void {
    assert(wasm.lto.stage == .replacing);
    for (lto_objects) |object| try wasm.resolveObject(object);
    try wasm.linked_objects.insertSlice(wasm.base.comp.gpa, position, lto_objects);
    if (wasm.lto.precedes_zcu) wasm.zcu_link_index += @intCast(lto_objects.len);
}

fn linkObject(wasm: *Wasm, object: ObjectIndex) link.Error!void {
    try wasm.resolveObject(object);
    // Members that the object needs come before it.
    try wasm.linked_objects.append(wasm.base.comp.gpa, object);
}

fn resolveObject(wasm: *Wasm, object: ObjectIndex) link.Error!void {
    object.ptr(wasm).is_linked = true;
    const comdats = object.ptr(wasm).comdats;
    if (!wasm.lto.isOutput(object)) for (wasm.object_comdats.items[comdats.off..][0..comdats.len]) |comdat| {
        _ = try wasm.comdat_owners.getOrPutValue(wasm.base.comp.gpa, comdat.name, .{ .object = object });
    };
    try Object.resolve(object, wasm);
}

/// Whether the output has the copy of the COMDAT group that is in the object.
pub fn ownsComdat(wasm: *const Wasm, object: ObjectIndex, name: String) bool {
    // LLVM only wrote the groups of bitcode files that own them.
    if (wasm.lto.isOutput(object)) return true;
    return switch (wasm.comdat_owners.get(name).?) {
        .object => |owner| owner == object,
        .bitcode => false,
    };
}

fn linkZcu(wasm: *Wasm) link.Error!void {
    const gpa = wasm.base.comp.gpa;
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    for (wasm.linked_objects.items) |object| object.ptr(wasm).precedes_zcu = true;
    wasm.zcu_link_index = @intCast(wasm.linked_objects.items.len);
    for (wasm.nav_exports.keys()) |exp| try wasm.zcu_defined.put(gpa, exp.name, {});
    for (wasm.uav_exports.keys()) |exp| try wasm.zcu_defined.put(gpa, exp.name, {});
    // Like a weak reference in C, a weak extern is null if nothing defines it.
    if (!wasm.base.isRelocatable()) for (wasm.zcu_externs.keys()) |nav_index| {
        const nav = ip.getNav(nav_index);
        if (nav.getExtern(ip).?.linkage != .weak) continue;
        const zcu_import: ZcuImportIndex = @fromBackingInt(@intCast(wasm.imports.getIndex(nav_index).?));
        const name = zcu_import.symbolName(wasm);
        const flags: SymbolFlags = .{
            .binding = .weak,
            .undefined = true,
            .visibility_hidden = nav.getExtern(ip).?.visibility == .hidden,
        };
        if (ip.isFunctionType(nav.resolved.?.type)) {
            const gop = try wasm.object_function_imports.getOrPut(gpa, name);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .flags = flags,
                .module_name = (zcu_import.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).toOptional(),
                .name = zcu_import.importName(wasm),
                .source_location = .zig_object_nofile,
                .resolution = .unresolved,
                .type = zcu_import.functionType(wasm),
            };
        } else {
            const gop = try wasm.object_data_imports.getOrPut(gpa, name);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .flags = flags,
                .source_location = .zig_object_nofile,
                .resolution = .unresolved,
            };
        }
    };
    wasm.is_zcu_linked = true;
    for (wasm.zcu_undefined.keys()) |name| try wasm.linkMemberIfNeeded(name);
}

const SymbolState = enum { absent, weak_undefined, undefined, defined };

fn symbolState(wasm: *const Wasm, name: String) SymbolState {
    if (wasm.is_zcu_linked and wasm.zcu_defined.contains(name)) return .defined;
    const lto_state = wasm.lto.symbolState(name);
    if (lto_state == .defined) return .defined;
    if (!wasm.isHiddenReference(name)) for (wasm.shared_libraries.items) |*library| {
        if (library.is_linked and library.symbols.contains(name)) return .defined;
    };
    var state: SymbolState = if (lto_state == .undefined or (wasm.is_zcu_linked and wasm.zcu_undefined.contains(name)))
        .undefined
    else
        .absent;
    if (wasm.object_function_imports.getPtr(name)) |import| {
        if (import.resolution != .unresolved) return .defined;
        if (state == .absent) state = if (import.flags.binding == .weak) .weak_undefined else .undefined;
    }
    if (wasm.object_data_imports.getPtr(name)) |import| {
        if (import.resolution != .unresolved) return .defined;
        if (state != .undefined) state = if (import.flags.binding == .weak) .weak_undefined else .undefined;
    }
    // For these, a weak reference is like any other.
    inline for (.{ &wasm.object_global_imports, &wasm.object_tag_imports, &wasm.object_table_imports }) |imports| {
        if (imports.getPtr(name)) |import| {
            if (import.resolution != .unresolved) return .defined;
            state = .undefined;
        }
    }
    return state;
}

/// Whether an object or the Zcu defines the symbol. LTO needs this to choose between definitions.
pub fn regularDefinition(wasm: *const Wasm, name: String) ?enum { weak, strong } {
    var is_defined = false;
    inline for (.{
        &wasm.object_function_imports,
        &wasm.object_data_imports,
        &wasm.object_global_imports,
        &wasm.object_tag_imports,
        &wasm.object_table_imports,
    }) |imports| {
        if (imports.getPtr(name)) |import| if (import.resolution != .unresolved) {
            if (import.flags.binding != .weak) return .strong;
            is_defined = true;
        };
    }
    if (wasm.is_zcu_linked and wasm.zcu_defined.contains(name)) {
        const zcu = wasm.base.comp.zcu.?;
        inline for (.{ &wasm.nav_exports, &wasm.uav_exports }) |exports| {
            for (exports.keys(), exports.values()) |key, exp| {
                if (key.name == name and exp.ptr(zcu).opts.linkage != .weak) return .strong;
            }
        }
        is_defined = true;
    }
    return if (is_defined) .weak else null;
}

/// Whether an object or the Zcu defines the symbol or refers to it.
pub fn isUsedByRegularCode(wasm: *const Wasm, name: String) bool {
    return wasm.object_function_imports.contains(name) or
        wasm.object_data_imports.contains(name) or
        wasm.object_global_imports.contains(name) or
        wasm.object_tag_imports.contains(name) or
        wasm.object_table_imports.contains(name) or
        wasm.zcu_defined.contains(name) or
        wasm.zcu_undefined.contains(name);
}

fn addLazyMember(wasm: *Wasm, index: u32) link.Error!void {
    const gpa = wasm.base.comp.gpa;
    for (wasm.lazy_members.items[index].symbols.items) |name| {
        const state = if (wasm.getExistingString(name)) |string| wasm.symbolState(string) else .absent;
        switch (state) {
            .undefined => return wasm.linkMember(index, name, null),
            .defined => {},
            .absent, .weak_undefined => {
                const gop = try wasm.lazy_symbols.getOrPut(gpa, name);
                if (!gop.found_existing) gop.value_ptr.* = index;
            },
        }
    }
}

/// Links the member that defines the symbol, if there is one and nothing else defines it.
pub fn linkMemberIfNeeded(wasm: *Wasm, name: String) link.Error!void {
    const state = wasm.symbolState(name);
    if (state == .defined) return;
    const member: ?u32 = if (state == .undefined) wasm.lazy_symbols.get(name.slice(wasm)) else null;
    switch (wasm.lto.stage) {
        .bitcode => {},
        .replacing => return,
        .objects => {
            const lazy_member = if (member) |i| &wasm.lazy_members.items[i] else null;
            if (try wasm.lto.needLater(wasm.base.comp.gpa, name, lazy_member)) return;
        },
    }
    try wasm.linkMember(member orelse return, name.slice(wasm), null);
}

/// Like `linkMemberIfNeeded`, but even if there is no reference or only a weak one.
fn linkMemberUnlessDefined(wasm: *Wasm, name: []const u8, reason: []const u8) link.Error!void {
    try wasm.lto.addRoot(wasm, name);
    const index = wasm.lazy_symbols.get(name) orelse return;
    if (wasm.getExistingString(name)) |string| {
        if (wasm.symbolState(string) == .defined) return;
    }
    try wasm.linkMember(index, name, .{ .option = reason });
}

/// Without a `reason`, it is the file that needs the symbol.
fn linkMember(wasm: *Wasm, index: u32, name: []const u8, reason: ?Report.Reason) link.Error!void {
    const member = wasm.lazy_members.items[index];
    const is_linked = if (member.object) |object|
        object.ptr(wasm).is_linked
    else if (member.bitcode) |file|
        file.ptr(&wasm.lto).is_linked
    else
        false;
    if (is_linked) return;
    if (wasm.options.why_extract != null) try wasm.extractions.append(wasm.base.comp.gpa, .{
        .member = index,
        .symbol = try wasm.internString(name),
        .reason = reason orelse .{ .file = .ofReference(wasm, try wasm.internString(name)) },
    });
    if (member.kind == .bitcode) return if (member.bitcode) |file|
        wasm.lto.linkFile(wasm, file)
    else
        Lto.failWithoutLlvm(wasm, member.path, member.name);
    const object = member.object orelse object: {
        // Constructors of an object after `--start-lib` run if it is linked, even if nothing needs it then.
        const object = wasm.parseObject(member.path, member.name, member.contents, member.name == null) catch |err|
            return wasm.failParseMember(member.path, member.name, err);
        object.ptr(wasm).is_runtime = member.is_runtime;
        wasm.lazy_members.items[index].object = object;
        break :object object;
    };
    log.debug("link {f}({s})", .{ member.path, member.name orelse "" });
    if (wasm.lto.stage == .objects) for (member.symbols.items) |symbol| {
        // LLVM can have removed a definition that wins against this one.
        const string = wasm.getExistingString(symbol) orelse continue;
        if (wasm.symbolState(string) != .defined) _ = try wasm.lto.needLater(wasm.base.comp.gpa, string, null);
    };
    try wasm.linkObject(object);
}

/// Whether the output has a custom section that the linker writes itself.
pub fn keepsSection(wasm: *const Wasm, name: []const u8) bool {
    if (wasm.base.comp.config.debug_format != .strip) return true;
    return for (wasm.options.keep_sections) |kept| {
        if (mem.eql(u8, kept, name)) break true;
    } else false;
}

pub fn componentExecModel(wasm: *const Wasm) std.builtin.WasiExecModel {
    const config = &wasm.base.comp.config;
    return if (config.output_mode == .Lib) .reactor else config.wasi_exec_model;
}

/// Finds the functions that are exported if something defines them: those that every component can
/// have, and those that the WIT world exports.
fn findOptionalExports(wasm: *Wasm) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const os_tag = comp.root_mod.resolved_target.result.os.tag;
    if (wasm.base.isRelocatable() or (os_tag != .wasip2 and os_tag != .wasip3)) return;

    const exec_model = wasm.componentExecModel();
    try wasm.optional_exports.append(gpa, try wasm.internString("cabi_realloc"));
    if (exec_model == .reactor) try wasm.optional_exports.append(gpa, wasm.preloaded_strings._initialize);
    if (wasm.hasCooperativeTls()) try wasm.optional_exports.append(gpa, try wasm.internString(component.task_hook_name));
    if (wasm.wit_path == null and wasm.wit_world == null and wasm.component_types.len == 0) return;

    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    const sources = try WitFiles.read(comp, arena, wasm.wit_path, wasm.component_types);
    var component_error: []const u8 = undefined;
    const names = component.worldExportSymbols(arena, .{
        .exec_model = exec_model,
        .wasi_version = if (os_tag == .wasip3) .p3 else .p2,
        .wit_source = sources.wit_source,
        .wit_world = wasm.wit_world,
        .component_types = sources.component_types,
        .wit_deps = sources.wit_deps,
        .component_error = &component_error,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.IncompleteWit => return comp.link_diags.fail("{s}", .{component_error}),
        else => |e| return comp.link_diags.fail("failed to read the WIT world: {t}", .{e}),
    };
    try wasm.optional_exports.ensureUnusedCapacity(gpa, names.len);
    for (names) |name| wasm.optional_exports.appendAssumeCapacity(try wasm.internString(name));
}

pub fn deinit(wasm: *Wasm) void {
    const gpa = wasm.base.comp.gpa;

    wasm.navs_exe.deinit(gpa);
    wasm.navs_obj.deinit(gpa);
    wasm.uavs_exe.deinit(gpa);
    wasm.uavs_obj.deinit(gpa);
    wasm.outdated_uavs.deinit(gpa);
    wasm.overaligned_uavs.deinit(gpa);
    wasm.zcu_funcs.deinit(gpa);
    wasm.nav_exports.deinit(gpa);
    wasm.uav_exports.deinit(gpa);
    wasm.imports.deinit(gpa);
    wasm.zcu_externs.deinit(gpa);
    wasm.zcu_tls_accesses.deinit(gpa);

    wasm.flush_buffer.deinit(gpa);

    wasm.mir_instructions.deinit(gpa);
    wasm.mir_extra.deinit(gpa);
    wasm.mir_locals.deinit(gpa);

    if (wasm.dwarf) |*dwarf| dwarf.deinit();

    wasm.object_function_imports.deinit(gpa);
    wasm.object_payloads.deinit(gpa);
    wasm.object_functions.deinit(gpa);
    wasm.object_function_exports.deinit(gpa);
    wasm.weak_functions.deinit(gpa);
    wasm.mismatch_functions.deinit(gpa);
    wasm.object_global_imports.deinit(gpa);
    wasm.object_globals.deinit(gpa);
    wasm.object_tag_imports.deinit(gpa);
    wasm.object_tags.deinit(gpa);
    wasm.object_table_imports.deinit(gpa);
    wasm.object_tables.deinit(gpa);
    wasm.object_memories.deinit(gpa);
    wasm.object_relocations.deinit(gpa);
    wasm.object_data_imports.deinit(gpa);
    wasm.object_data_segments.deinit(gpa);
    wasm.object_datas.deinit(gpa);
    wasm.object_custom_segments.deinit(gpa);
    wasm.object_producers.deinit(gpa);
    wasm.object_init_funcs.deinit(gpa);
    wasm.object_comdats.deinit(gpa);
    wasm.object_relocations_table.deinit(gpa);
    wasm.object_comdat_symbols.deinit(gpa);
    for (wasm.objects.items) |*object| object.linking.deinit(gpa);
    wasm.objects.deinit(gpa);
    for (wasm.inputs.items) |*input| switch (input.*) {
        .member => |*member| member.deinit(gpa),
        else => {},
    };
    for (wasm.pending_inputs.items) |*input| input.contents.deinit(wasm.base.comp);
    wasm.optimizer_cache.deinit(gpa);
    wasm.pending_inputs.deinit(gpa);
    wasm.input_files.deinit(gpa);
    wasm.thin_members.deinit(gpa);
    wasm.thin_member_arena.deinit();
    wasm.inputs.deinit(gpa);
    for (wasm.lazy_members.items) |*member| member.symbols.deinit(gpa);
    wasm.lazy_members.deinit(gpa);
    wasm.extractions.deinit(gpa);
    for (wasm.input_contents.items) |*contents| contents.deinit(wasm.base.comp);
    wasm.input_contents.deinit(gpa);
    wasm.linked_objects.deinit(gpa);
    wasm.lto.deinit(gpa);
    wasm.comdat_owners.deinit(gpa);
    wasm.discarded_symbols.deinit(gpa);
    wasm.lazy_symbols.deinit(gpa);
    wasm.zcu_defined.deinit(gpa);
    wasm.zcu_undefined.deinit(gpa);
    wasm.zcu_overridden.deinit(gpa);
    wasm.optional_exports.deinit(gpa);
    for (wasm.shared_libraries.items) |*library| library.deinit(gpa);
    wasm.shared_libraries.deinit(gpa);
    for (wasm.stub_libraries.items) |*library| library.deinit(gpa);
    wasm.stub_libraries.deinit(gpa);
    wasm.host_symbols.deinit(gpa);
    wasm.host_dependencies.deinit(gpa);

    wasm.func_types.deinit(gpa);
    wasm.function_exports.deinit(gpa);
    wasm.hidden_function_exports.deinit(gpa);
    wasm.function_imports.deinit(gpa);
    wasm.functions.deinit(gpa);
    wasm.globals.deinit(gpa);
    wasm.asm_globals.deinit(gpa);
    wasm.global_exports.deinit(gpa);
    wasm.global_imports.deinit(gpa);
    wasm.tag_exports.deinit(gpa);
    wasm.tag_imports.deinit(gpa);
    wasm.tags.deinit(gpa);
    wasm.table_imports.deinit(gpa);
    wasm.tables.deinit(gpa);
    wasm.data_imports.deinit(gpa);
    wasm.datas.deinit(gpa);
    wasm.data_segments.deinit(gpa);
    wasm.zcu_relocations.deinit(gpa);
    wasm.uav_fixups.deinit(gpa);
    wasm.nav_fixups.deinit(gpa);
    wasm.func_table_fixups.deinit(gpa);

    wasm.zcu_indirect_function_set.deinit(gpa);
    wasm.object_indirect_function_import_set.deinit(gpa);
    wasm.object_indirect_function_set.deinit(gpa);
    wasm.got_globals.deinit(gpa);
    wasm.tls_accesses.deinit(gpa);
    wasm.relative_accesses.deinit(gpa);
    wasm.data_pointers.deinit(gpa);
    wasm.fixed_accesses.deinit(gpa);
    wasm.section_bounds.deinit(gpa);

    wasm.string_bytes.deinit(gpa);
    wasm.string_table.deinit(gpa);
    wasm.dump_argv_list.deinit(gpa);

    wasm.params_scratch.deinit(gpa);
    wasm.zcu_function_types.deinit(gpa);
    wasm.returns_scratch.deinit(gpa);

    wasm.error_name_bytes.deinit(gpa);
    wasm.error_name_offs.deinit(gpa);
    wasm.tag_name_bytes.deinit(gpa);
    wasm.tag_name_offs.deinit(gpa);

    wasm.missing_exports.deinit(gpa);
    wasm.exports_if_defined.deinit(gpa);
    wasm.allowed_undefined.deinit(gpa);
}

pub fn updateFunc(
    wasm: *Wasm,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    any_mir: *const codegen.AnyMir,
) !void {
    // This linker implementation only works with codegen backend `.stage2_wasm`.
    const mir = &any_mir.wasm;
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const owner_nav = zcu.funcInfo(func_index).owner_nav;
    log.debug("updateFunc {f}", .{ip.getNav(owner_nav).fqn.fmt(ip)});

    // For Wasm, we do not lower the MIR to code just yet. That lowering happens during `flush`,
    // after garbage collection, which can affect function and global indexes, which affects the
    // LEB integer encoding, which affects the output binary size.

    // However, we do move the MIR into a more efficient in-memory representation, where the arrays
    // for all functions are packed together rather than keeping them each in their own `Mir`.
    const mir_instructions_off: u32 = @intCast(wasm.mir_instructions.len);
    const mir_extra_off: u32 = @intCast(wasm.mir_extra.items.len);
    const mir_locals_off: u32 = @intCast(wasm.mir_locals.items.len);
    {
        // Copying MultiArrayList data is a little non-trivial. Resize, then memcpy both slices.
        const old_len = wasm.mir_instructions.len;
        try wasm.mir_instructions.resize(gpa, old_len + mir.instructions.len);
        const dest_slice = wasm.mir_instructions.slice().subslice(old_len, mir.instructions.len);
        const src_slice = mir.instructions;
        @memcpy(dest_slice.items(.tag), src_slice.items(.tag));
        @memcpy(dest_slice.items(.data), src_slice.items(.data));
    }
    try wasm.mir_extra.appendSlice(gpa, mir.extra);
    try wasm.mir_locals.appendSlice(gpa, mir.locals);

    // We also need to populate some global state from `mir`.
    try wasm.zcu_indirect_function_set.ensureUnusedCapacity(gpa, mir.indirect_function_set.count());
    for (mir.indirect_function_set.keys()) |nav| wasm.zcu_indirect_function_set.putAssumeCapacity(nav, {});
    for (mir.func_tys.keys()) |func_ty| {
        const fn_info = zcu.typeToFunc(.fromInterned(func_ty)).?;
        _ = try wasm.internFunctionType(fn_info.cc, fn_info.param_types.get(ip), .fromInterned(fn_info.return_type), fn_info.is_var_args);
    }
    wasm.error_name_table_ref_count += mir.error_name_table_ref_count;
    // We need to populate UAV data. In theory, we can lower the UAV values while we fill `mir.uavs`.
    // However, lowering the data might cause *more* UAVs to be created, and mixing them up would be
    // a headache. So instead, just write `undefined` placeholder code and use the `ZcuDataStarts`.
    const zds: ZcuDataStarts = .init(wasm);
    for (mir.uavs.keys(), mir.uavs.values()) |uav_val, uav_align| {
        if (uav_align != .none) {
            const gop = try wasm.overaligned_uavs.getOrPut(gpa, uav_val);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.maxStrict(uav_align) else uav_align;
        }
        _ = try wasm.refUav(uav_val);
    }
    try zds.finish(wasm, pt); // actually generates the UAVs

    try wasm.zcu_funcs.ensureUnusedCapacity(gpa, 1);

    // This converts AIR to MIR but does not yet lower to wasm code.
    wasm.zcu_funcs.putAssumeCapacity(func_index, .{ .function = .{
        .instructions_off = mir_instructions_off,
        .instructions_len = @intCast(mir.instructions.len),
        .extra_off = mir_extra_off,
        .extra_len = @intCast(mir.extra.len),
        .locals_off = mir_locals_off,
        .locals_len = @intCast(mir.locals.len),
        .prologue = mir.prologue,
    } });
}

// Generate code for the "Nav", storing it in memory to be later written to
// the file on flush().
pub fn updateNav(wasm: *Wasm, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) !void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();

    switch (ip.indexToKey(nav.resolved.?.value)) {
        else => {},
        .func => return, // global const which is a function alias
        .@"extern" => |ext| {
            if (is_obj) {
                assert(!wasm.navs_obj.contains(ext.owner_nav));
            } else {
                assert(!wasm.navs_exe.contains(ext.owner_nav));
            }
            const name_slice = ext.name.toSlice(ip);
            const name = try wasm.internString(name_slice);
            const symbol_name = if (ip.isFunctionType(nav.resolved.?.type)) symbol_name: {
                const lib_name = ext.lib_name.toSlice(ip) orelse break :symbol_name name;
                _ = try wasm.internString(lib_name);
                // match llvm backend behavior
                if (mem.eql(u8, lib_name, "c")) break :symbol_name name;
                const qualified_name = try std.fmt.allocPrint(gpa, "{s}|{s}", .{ name_slice, lib_name });
                defer gpa.free(qualified_name);
                break :symbol_name try wasm.internString(qualified_name);
            } else name;
            try wasm.imports.ensureUnusedCapacity(gpa, 1);
            _ = wasm.addZcuImportReserved(ext.owner_nav, symbol_name);
            if (ip.isFunctionType(nav.resolved.?.type)) {
                // Ensure there is a corresponding function type table entry.
                const fn_info = zcu.typeToFunc(.fromInterned(ext.ty)).?;
                _ = try internFunctionType(wasm, fn_info.cc, fn_info.param_types.get(ip), .fromInterned(fn_info.return_type), fn_info.is_var_args);
            }
            return;
        },
    }
    //log.debug("updateNav {f} {d}", .{ nav.fqn.fmt(ip), nav_index });
    assert(!wasm.imports.contains(nav_index));

    if (!Zcu.Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) {
        // An earlier update may have lowered data for it. Keep the entry, because old data that
        // nothing uses anymore can still refer to it. In an object file, the old data stays too, like
        // that of declarations which are gone.
        if (wasm.navs_exe.getPtr(nav_index)) |data| data.code = .{ .off = .none, .len = 0 };
        return;
    }

    if (is_obj) {
        const zcu_data_starts: ZcuDataStarts = .initObj(wasm);
        const navs_i = try refNavObj(wasm, nav_index);
        const zcu_data = try lowerZcuData(wasm, pt, nav.resolved.?.value);
        navs_i.value(wasm).* = zcu_data;
        try zcu_data_starts.finishObj(wasm, pt);
    } else {
        const zcu_data_starts: ZcuDataStarts = .initExe(wasm);
        const navs_i = try refNavExe(wasm, nav_index);
        const zcu_data = try lowerZcuData(wasm, pt, nav.resolved.?.value);
        navs_i.value(wasm).code = zcu_data.code;
        try zcu_data_starts.finishExe(wasm, pt);
    }
}

pub fn updateLineNumber(wasm: *Wasm, pt: Zcu.PerThread, ti_id: InternPool.TrackedInst.Index, line: u32) link.Error!void {
    const comp = wasm.base.comp;
    const diags = &comp.link_diags;
    if (wasm.dwarf) |*dw| {
        dw.updateLineNumber(pt.zcu, ti_id, line) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("failed to update dwarf line numbers: {s}", .{@errorName(e)}),
        };
    }
}

pub fn updateExports(
    wasm: *Wasm,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) !void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;

    // `export_indices` has every export of the Zig code, not only those that changed.
    wasm.nav_exports.clearRetainingCapacity();
    wasm.uav_exports.clearRetainingCapacity();

    // A strong export wins over weak ones with the same name. Otherwise, the first one wins.
    var definitions: std.array_hash_map.Auto(InternPool.NullTerminatedString, Zcu.Export.Index) = .empty;
    defer definitions.deinit(gpa);
    for (export_indices) |export_idx| {
        const opts = &export_idx.ptr(zcu).opts;
        const gop = try definitions.getOrPut(gpa, opts.name);
        if (!gop.found_existing or (opts.linkage == .strong and gop.value_ptr.ptr(zcu).opts.linkage == .weak))
            gop.value_ptr.* = export_idx;
    }

    for (definitions.values()) |export_idx| {
        const exp = export_idx.ptr(zcu);
        const name_slice = exp.opts.name.toSlice(ip);
        const name = try wasm.internString(name_slice);
        switch (exp.exported) {
            .nav => |nav_index| {
                log.debug("updateExports '{s}' nav={d}", .{ name_slice, @backingInt(nav_index) });
                try wasm.nav_exports.put(gpa, .{ .nav_index = nav_index, .name = name }, export_idx);
            },
            .uav => |uav_index| {
                // Lower the UAV, as the export may be the only reference.
                if (exp.uav_align != .none) {
                    const gop = try wasm.overaligned_uavs.getOrPut(gpa, uav_index);
                    gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.maxStrict(exp.uavAlignment(zcu)) else exp.uavAlignment(zcu);
                }
                const zds: ZcuDataStarts = .init(wasm);
                _ = try wasm.refUav(uav_index);
                try zds.finish(wasm, pt);
                try wasm.uav_exports.put(gpa, .{ .uav_index = uav_index, .name = name }, export_idx);
            },
        }
    }
}

pub fn loadInput(wasm: *Wasm, input: link.Input) !void {
    errdefer wasm.needs_inputs = true;
    const comp = wasm.base.comp;
    const kind: @FieldType(PendingInput, "kind"), const obj: link.Input.Object = switch (input) {
        .res => unreachable,
        .tbd => unreachable,
        .dso => |dso| .{ .shared_library, .{
            .path = dso.path,
            .file = dso.file,
            .must_link = false,
            .hidden = false,
        } },
        .object => |obj| .{ .object, obj },
        .archive => |obj| .{ .archive, obj },
    };
    if (wasm.base.isStaticLib()) switch (kind) {
        .object => {},
        // Ignore them like LLVM.
        .archive, .shared_library => return obj.file.close(comp.io),
    };
    if (comp.config.incremental) try wasm.input_files.append(comp.gpa, .{
        .kind = kind,
        .path = obj.path,
        .must_link = obj.must_link,
    });
    try wasm.addPendingInput(kind, obj);
}
/// The lengths of the lists that grow when an object is parsed.
const Checkpoint = struct {
    lengths: [list_names.len]usize,
    object_total_sections: u32,
    lto_files: usize,
    lto_results: usize,

    const list_names = [_][]const u8{
        "string_bytes",
        "func_types",
        "object_payloads",
        "objects",
        "object_functions",
        "object_globals",
        "object_tags",
        "object_tables",
        "object_memories",
        "object_relocations",
        "object_relocations_table",
        "object_init_funcs",
        "object_data_segments",
        "object_datas",
        "object_custom_segments",
        "object_producers",
        "object_comdats",
        "object_comdat_symbols",
        "input_contents",
    };

    fn init(wasm: *const Wasm) Checkpoint {
        var lengths: [list_names.len]usize = undefined;
        inline for (list_names, &lengths) |name, *len| {
            const list = &@field(wasm, name);
            len.* = if (@hasField(@TypeOf(list.*), "items"))
                list.items.len
            else if (@hasField(@TypeOf(list.*), "len"))
                list.len
            else
                list.count();
        }
        return .{
            .lengths = lengths,
            .object_total_sections = wasm.object_total_sections,
            .lto_files = wasm.lto.files.items.len,
            .lto_results = wasm.lto.results.items.len,
        };
    }

    fn length(checkpoint: *const Checkpoint, comptime name: []const u8) usize {
        return inline for (list_names, checkpoint.lengths) |list_name, len| {
            if (comptime mem.eql(u8, list_name, name)) break len;
        } else comptime unreachable;
    }

    /// Forgets what was parsed since then.
    fn restore(checkpoint: *const Checkpoint, wasm: *Wasm) Allocator.Error!void {
        const gpa = wasm.base.comp.gpa;

        // Names are found by their bytes, so do this while the bytes still exist.
        var names: std.ArrayList(String) = try .initCapacity(gpa, wasm.string_table.count());
        defer names.deinit(gpa);
        var it = wasm.string_table.keyIterator();
        while (it.next()) |name| {
            if (@backingInt(name.*) < checkpoint.length("string_bytes")) names.appendAssumeCapacity(name.*);
        }
        wasm.string_table.clearRetainingCapacity();
        const context: String.TableContext = .{ .bytes = wasm.string_bytes.items };
        for (names.items) |name| wasm.string_table.putAssumeCapacityNoClobberContext(name, {}, context);

        const objects_len = checkpoint.length("objects");
        for (wasm.objects.items[objects_len..]) |*object| object.linking.deinit(gpa);
        for (wasm.input_contents.items[checkpoint.length("input_contents")..]) |*contents| contents.deinit(wasm.base.comp);
        for (wasm.lazy_members.items) |*member| {
            if (member.object) |object| if (@backingInt(object) >= objects_len) {
                member.object = null;
            };
        }
        wasm.lto.restore(gpa, checkpoint.lto_files, checkpoint.lto_results);
        inline for (list_names, checkpoint.lengths) |name, len| @field(wasm, name).shrinkRetainingCapacity(len);
        wasm.object_total_sections = checkpoint.object_total_sections;
    }
};

/// In an incremental build, takes the inputs that changed since the previous update, and the object
/// that LLVM wrote in this update.
pub fn updateInputs(wasm: *Wasm, llvm_object: ?Path) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;

    // The next update tries again.
    const first_msg = diags.msgs.items.len;
    defer diags.markUpdateErrors(first_msg);

    if (try wasm.thinMembersChanged()) wasm.needs_inputs = true;
    switch (try comp.checkLinkInputs(.contents)) {
        .unchanged => {},
        .changed => wasm.needs_inputs = true,
        .failed => return error.AlreadyReported,
    }
    if (diags.hasErrors()) return error.AlreadyReported;

    if (wasm.needs_inputs) {
        // Something of an input is in many lists, so it is easier to read all of them.
        wasm.forgetInputs();

        var files: std.ArrayList(InputFile) = try .initCapacity(gpa, wasm.input_files.items.len + comp.c_objects.items.len);
        defer files.deinit(gpa);
        for (wasm.input_files.items) |file| {
            const is_c_object = for (comp.c_objects.items) |c_object| {
                const linked_path = c_object.linked_path orelse continue;
                if (file.path.eql(linked_path)) break true;
            } else false;
            if (!is_c_object) files.appendAssumeCapacity(file);
        }
        for (comp.c_objects.items) |c_object| {
            const path = c_object.status.success.object_path;
            files.appendAssumeCapacity(.{ .kind = .object, .path = path, .must_link = false });
            c_object.linked_path = path;
        }
        std.mem.swap(std.ArrayList(InputFile), &files, &wasm.input_files);
        for (wasm.input_files.items) |file| try wasm.openPendingInput(file);
    } else if (llvm_object != null and wasm.base.post_prelink) {
        if (wasm.checkpoint) |*checkpoint| try checkpoint.restore(wasm) else wasm.checkpoint = .init(wasm);
    } else if (wasm.base.post_prelink) return;

    if (llvm_object) |path| try wasm.openPendingInput(.{ .kind = .object, .path = path, .must_link = false });
    try wasm.prelink(comp.link_prog_node);
    wasm.base.post_prelink = true;
    wasm.needs_inputs = false;
}

fn openPendingInput(wasm: *Wasm, input_file: InputFile) link.Error!void {
    const comp = wasm.base.comp;
    const path = input_file.path;
    const file = path.root_dir.handle.openFile(comp.io, path.sub_path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return comp.link_diags.failParse(path, "failed to open {t}: {t}", .{ input_file.kind, e }),
    };
    wasm.addPendingInput(input_file.kind, .{
        .path = path,
        .file = file,
        .must_link = input_file.must_link,
        .hidden = false,
    }) catch |err| {
        file.close(comp.io);
        switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return comp.link_diags.failParse(path, "failed to read {t}: {t}", .{ input_file.kind, e }),
        }
    };
}

/// Forgets everything that came from an input. Keeps strings and types, because the Zcu uses them, too.
fn forgetInputs(wasm: *Wasm) void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    for (wasm.pending_inputs.items) |*input| input.contents.deinit(comp);
    wasm.pending_inputs.clearRetainingCapacity();
    wasm.thin_members.clearRetainingCapacity();
    _ = wasm.thin_member_arena.reset(.retain_capacity);
    for (wasm.objects.items) |*object| object.linking.deinit(gpa);
    for (wasm.inputs.items) |*input| switch (input.*) {
        .member => |*member| member.deinit(gpa),
        else => {},
    };
    wasm.inputs.clearRetainingCapacity();
    for (wasm.lazy_members.items) |*member| member.symbols.deinit(gpa);
    wasm.lazy_members.clearRetainingCapacity();
    for (wasm.shared_libraries.items) |*library| library.deinit(gpa);
    wasm.shared_libraries.clearRetainingCapacity();
    for (wasm.stub_libraries.items) |*library| library.deinit(gpa);
    wasm.stub_libraries.clearRetainingCapacity();
    for (wasm.input_contents.items) |*contents| contents.deinit(comp);
    wasm.lto.restore(gpa, 0, 0);
    inline for (Checkpoint.list_names) |name| {
        if (comptime mem.eql(u8, name, "string_bytes") or mem.eql(u8, name, "func_types")) continue;
        @field(wasm, name).shrinkRetainingCapacity(0);
    }
    wasm.object_total_sections = 0;
    wasm.llvm_input = null;
    wasm.checkpoint = null;
}
pub fn prelink(wasm: *Wasm, prog_node: std.Progress.Node) link.Error!void {
    const tracy = trace(@src());
    defer tracy.end();

    const sub_prog_node = prog_node.start("Wasm Prelink", wasm.pending_inputs.items.len);
    defer sub_prog_node.end();

    const comp = wasm.base.comp;

    // In an incremental build, `updateInputs` tries again.
    errdefer wasm.needs_inputs = true;
    const first_msg = comp.link_diags.msgs.items.len;
    defer comp.link_diags.markUpdateErrors(first_msg);

    const first_library_rank = try wasm.sortPendingInputs();
    var needs_zcu = comp.zcu != null and comp.zcu.?.llvm_object == null;
    var failed = false;
    for (wasm.pending_inputs.items) |*pending_input| {
        if (needs_zcu and pending_input.rank >= first_library_rank) {
            try wasm.inputs.append(comp.gpa, .zcu);
            needs_zcu = false;
        }
        const input = pending_input.*;
        pending_input.contents = .{ .bytes = &.{} };
        wasm.parsePendingInput(input) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.AlreadyReported => failed = true,
            else => |e| {
                comp.link_diags.addParseError(input.path, "failed to parse {t}: {t}", .{ input.kind, e });
                failed = true;
            },
        };
        if (!failed and input.is_llvm) {
            if (wasm.llvm_input) |i| {
                switch (wasm.inputs.items[i]) {
                    .member => |*member| member.deinit(comp.gpa),
                    else => {},
                }
                _ = wasm.inputs.swapRemove(i);
            } else {
                wasm.llvm_input = @intCast(wasm.inputs.items.len - 1);
            }
        }
        sub_prog_node.completeOne();
    }
    if (needs_zcu) try wasm.inputs.append(comp.gpa, .zcu);
    wasm.pending_inputs.clearAndFree(comp.gpa);
    if (failed) return error.AlreadyReported;
}

/// The features of the target, and those that the objects in the output use.
pub fn cpuFeatures(wasm: *const Wasm) std.Target.Cpu.Feature.Set {
    const comp = wasm.base.comp;
    const target = if (comp.zcu) |zcu| &zcu.common_target else &comp.root_mod.resolved_target.result;
    var result = target.cpu.features;
    for (wasm.objects.items) |*object| {
        if (!object.is_included) continue;
        for (object.features.slice(wasm)) |feature| {
            if (feature.prefix == .@"-") continue;
            const cpu_feature = feature.tag.toCpuFeature() orelse continue;
            result.addFeature(@backingInt(cpu_feature));
        }
    }
    return result;
}

/// Forgets the symbol table of the previous update, and what its output contained.
fn resetSymbols(wasm: *Wasm) void {
    inline for (.{
        "object_function_imports",
        "object_function_exports",
        "object_global_imports",
        "object_tag_imports",
        "object_table_imports",
        "object_data_imports",
        "weak_functions",
        "mismatch_functions",
        "missing_exports",
        "exports_if_defined",
        "function_exports",
        "hidden_function_exports",
        "global_exports",
        "tag_exports",
        "functions",
        "function_imports",
        "globals",
        "got_globals",
        "tls_accesses",
        "relative_accesses",
        "data_pointers",
        "fixed_accesses",
        "section_bounds",
        "global_imports",
        "tags",
        "tag_imports",
        "tables",
        "table_imports",
        "datas",
        "data_segments",
        "data_imports",
        "object_indirect_function_import_set",
        "object_indirect_function_set",
        "linked_objects",
        "comdat_owners",
        "discarded_symbols",
        "lazy_symbols",
        "extractions",
        "zcu_defined",
        "zcu_undefined",
        "zcu_overridden",
        "host_symbols",
        "host_dependencies",
        "optional_exports",
        "zcu_function_types",
    }) |field_name| @field(wasm, field_name).clearRetainingCapacity();
    wasm.is_zcu_linked = false;
    wasm.zcu_link_index = 0;
    for (wasm.shared_libraries.items) |*library| library.is_linked = false;
    for (wasm.objects.items) |*object| {
        object.is_linked = false;
        object.precedes_zcu = false;
        object.is_included = false;
    }
    for (wasm.object_data_segments.items) |*segment| segment.flags.alive = false;
    wasm.memories = .empty;
    wasm.entry_resolution = .unresolved;
    wasm.any_passive_inits = wasm.zcu_passive_inits;
    wasm.any_function_type_mismatch = false;
    wasm.any_function_index_in_data = false;
}

/// Whether an undefined symbol has its own import name or module, so that the host provides it.
pub fn isFromHost(wasm: *const Wasm, flags: SymbolFlags, module_name: OptionalString) bool {
    if (flags.explicit_name) return true;
    return (module_name.unwrap() orelse return false) != wasm.preloaded_strings.env;
}

fn markExport(wasm: *Wasm, name: String) Allocator.Error!void {
    if (wasm.object_function_imports.getPtr(name)) |import| {
        if (import.resolution != .unresolved) {
            import.flags.exported = true;
            if (import.resolution.unpack(wasm) == .object_function) return;
        }
    }
    if (wasm.object_global_imports.getPtr(name)) |import| {
        import.flags.exported = true;
        if (import.resolution != .unresolved and import.resolution.unpack(wasm) == .object_global) return;
    }
    if (wasm.object_tag_imports.getPtr(name)) |import| {
        import.flags.exported = true;
        if (import.resolution != .unresolved) return;
    }
    if (wasm.object_table_imports.getPtr(name)) |import| {
        if (import.resolution != .unresolved) {
            import.flags.exported = true;
            return;
        }
    }
    try wasm.missing_exports.put(wasm.base.comp.gpa, name, {});
}

fn markExportIfDefined(wasm: *Wasm, name: []const u8) Allocator.Error!void {
    const interned = try wasm.internString(name);
    if (wasm.missing_exports.contains(interned)) return; // `--export` is stronger.
    try wasm.exports_if_defined.put(wasm.base.comp.gpa, interned, {});
    try wasm.markExport(interned);
}

/// Each of `runtimeLibraries` has only a few objects, for example one with most of the C library. So
/// `--no-gc-sections` is not for them, or else each program would contain almost everything, and import
/// functions of the host that not every host has.
fn isOnlyForRuntime(wasm: *const Wasm, name: String, location: SourceLocation) bool {
    const object = switch (location.unpack(wasm)) {
        .object_index => |object| object.ptr(wasm),
        else => return false,
    };
    return object.is_runtime and !wasm.base.comp.force_undefined_symbols.contains(name.slice(wasm));
}

/// Marks what the output needs, as far as the objects and the options decide it.
fn markInputs(wasm: *Wasm) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const default_exports = wasm.defaultExports();
    const is_obj = wasm.base.isRelocatable();
    const gc_sections = wasm.base.gc_sections;

    if (wasm.pic != .none) {
        const diags = &comp.link_diags;
        if (wasm.export_table) diags.addError("a position-independent module cannot export its table", .{});
        if (wasm.global_base != null) diags.addError("--global-base has no meaning for a position-independent module", .{});
        if (wasm.table_base != null) diags.addError("--table-base has no meaning for a position-independent module", .{});
        if (diags.hasErrors()) return error.AlreadyReported;

        if (comp.zcu != null and !comp.config.use_llvm) {
            // The self-hosted backend expects it at index 0.
            try wasm.global_imports.put(gpa, wasm.preloaded_strings.__stack_pointer, .__stack_pointer);
            assert(wasm.global_imports.entries.len - 1 == @backingInt(GlobalIndex.stack_pointer));
        }
        try wasm.global_imports.put(gpa, wasm.preloaded_strings.__memory_base, .__memory_base);
        try wasm.global_imports.put(gpa, wasm.preloaded_strings.__table_base, .__table_base);
    }

    for (wasm.export_symbol_names) |name| try wasm.markExport(try wasm.internString(name));
    for (wasm.host_dependencies.keys()) |name| try wasm.markExport(name);
    if (!is_obj) {
        for (wasm.options.export_if_defined) |name| try wasm.markExportIfDefined(name);
        // As `wasm-ld`, export what the linker defines.
        if (default_exports == .all) for ([_][]const u8{
            "__stack_pointer", "__wasm_call_ctors", "__dso_handle",  "__data_end",
            "__stack_low",     "__stack_high",      "__global_base", "__heap_base",
            "__heap_end",      "__memory_base",     "__table_base",  "__wasm_first_page_end",
        }) |name| try wasm.markExportIfDefined(name);
    }

    if (wasm.entry_name.unwrap()) |entry_name| {
        if (wasm.object_function_imports.getPtr(entry_name)) |import| {
            if (import.resolution != .unresolved) {
                import.flags.exported = true;
                wasm.entry_resolution = import.resolution;
            }
        } else if (wasm.isComponentEntry(entry_name)) {
            if (wasm.object_function_imports.getPtr(wasm.preloaded_strings._start)) |import| {
                if (import.resolution != .unresolved) {
                    import.flags.exported = true;
                    wasm.entry_resolution = import.resolution;
                }
            }
        }
    }

    for (wasm.optional_exports.items) |name| {
        const import = wasm.object_function_imports.getPtr(name) orelse continue;
        if (import.resolution == .unresolved) continue;
        // A function that has the name as its `export_name` wins.
        for (wasm.object_function_exports.items) |exp| {
            if (exp.name == name and exp.isSelected(wasm)) break;
        } else import.flags.exported = true;
    }

    if (wasm.pic != .none) {
        // Imported if something uses it.
    } else if (comp.zcu != null) {
        // Zig always depends on a stack pointer global.
        // If emitting an object, it's an import. Otherwise, the linker synthesizes it.
        if (is_obj) {
            try wasm.global_imports.putNoClobber(
                gpa,
                wasm.preloaded_strings.__stack_pointer,
                .__stack_pointer,
            );
            if (comp.root_mod.pic) {
                try wasm.global_imports.put(gpa, wasm.preloaded_strings.__memory_base, .__memory_base);
                try wasm.global_imports.put(gpa, wasm.preloaded_strings.__table_base, .__table_base);
            }
        } else {
            try wasm.globals.put(gpa, .__stack_pointer, {});
            assert(wasm.globals.entries.len - 1 == @backingInt(GlobalIndex.stack_pointer));
        }
    } else if (!is_obj) {
        const sp_defined_by_object = if (wasm.object_global_imports.get(wasm.preloaded_strings.__stack_pointer)) |imp|
            imp.resolution != .unresolved and imp.resolution.unpack(wasm) == .object_global
        else
            false;
        if (!sp_defined_by_object and
            (wasm.object_global_imports.contains(wasm.preloaded_strings.__stack_pointer) or
                wasm.missing_exports.contains(wasm.preloaded_strings.__stack_pointer) or
                wasm.shouldExportStackPointer()))
        {
            try wasm.globals.put(gpa, .__stack_pointer, {});
            assert(wasm.globals.entries.len - 1 == @backingInt(GlobalIndex.stack_pointer));
        }
    }

    // These loops do both recursive marking of alive symbols well as checking for undefined symbols.
    // At the end, output functions and globals will be populated.
    for (wasm.object_function_imports.keys(), wasm.object_function_imports.values(), 0..) |name, *import, i| {
        if (import.flags.isIncluded(default_exports, is_obj, gc_sections or wasm.isOnlyForRuntime(name, import.source_location))) {
            try markFunctionImport(wasm, name, import, @fromBackingInt(@intCast(i)));
        }
    }
    for (wasm.object_function_exports.items) |exp| {
        if (!exp.isSelected(wasm)) continue;
        try markFunction(wasm, exp.function_index, false);
    }
    for (wasm.object_global_imports.keys(), wasm.object_global_imports.values(), 0..) |name, *import, i| {
        if (import.flags.isIncluded(default_exports, is_obj, gc_sections or wasm.isOnlyForRuntime(name, import.source_location))) {
            try markGlobalImport(wasm, name, import, @fromBackingInt(@intCast(i)));
        }
    }

    for (wasm.object_tag_imports.keys(), wasm.object_tag_imports.values(), 0..) |name, *import, i| {
        if (import.flags.isIncluded(default_exports, is_obj, gc_sections or wasm.isOnlyForRuntime(name, import.source_location))) {
            try markTagImport(wasm, name, import, @fromBackingInt(@intCast(i)));
        }
    }

    for (wasm.object_table_imports.keys(), wasm.object_table_imports.values(), 0..) |name, *import, i| {
        if (import.flags.isIncluded(default_exports, is_obj, gc_sections or wasm.isOnlyForRuntime(name, import.source_location))) {
            try markTableImport(wasm, name, import, @fromBackingInt(@intCast(i)));
        }
    }

    for (wasm.object_data_imports.keys(), wasm.object_data_imports.values(), 0..) |name, *import, i| {
        if (import.flags.isIncluded(default_exports, is_obj, gc_sections or wasm.isOnlyForRuntime(name, import.source_location))) {
            try markDataImport(wasm, name, import, @fromBackingInt(@intCast(i)));
            if (!is_obj and import.resolution != .unresolved and import.flags.isExported(default_exports)) {
                const got: GotGlobal = .{ .data_export = name };
                try markGotGlobal(wasm, got);
                try wasm.appendGlobalExportUnique(gpa, .{
                    .name = name,
                    .resolution = .pack(wasm, .{ .got_global = @fromBackingInt(@intCast(wasm.got_globals.getIndex(got).?)) }),
                });
            }
        }
    }

    // Constructors run even if nothing refers to their object, unless it is a member of a static
    // library.
    for (wasm.linked_objects.items) |index| {
        const object = index.ptr(wasm);
        if (object.is_root) try markObject(wasm, index);
        if (gc_sections or object.is_runtime) continue;
        if (is_obj) {
            // The loops above did this for all other symbols.
            for (object.linking.symbol_table.items) |symbol| if (symbol.flags.binding == .local) switch (symbol.pointee) {
                .function => |i| if (!i.ptr(wasm).flags.discarded) try markFunction(wasm, i, false),
                .data => |i| if (!i.ptr(wasm).segment.ptr(wasm).flags.discarded) try markData(wasm, i),
                .global => |i| try markGlobal(wasm, i, false),
                else => {},
            };
            continue;
        }
        for (object.functions.off..object.functions.off + object.functions.len) |i| {
            const function: ObjectFunctionIndex = @fromBackingInt(@intCast(i));
            if (!function.ptr(wasm).flags.discarded) try markFunction(wasm, function, false);
        }
        for (object.data_segments.off..object.data_segments.off + object.data_segments.len) |i| {
            const segment: ObjectDataSegment.Index = @fromBackingInt(@intCast(i));
            if (!segment.ptr(wasm).flags.discarded) try markDataSegment(wasm, segment);
        }
    }

    if (!is_obj) {
        for (wasm.missing_exports.keys()) |name| {
            const synthetic = try wasm.resolveSyntheticData(name);
            if (synthetic) |resolution| switch (resolution) {
                // These are globals already.
                .__heap_base, .__heap_end => {},
                else => {
                    const gop = try wasm.object_data_imports.getOrPut(gpa, name);
                    if (!gop.found_existing) gop.value_ptr.* = .{
                        .flags = .{ .undefined = true },
                        .source_location = .none,
                        .resolution = .unresolved,
                    };
                },
            };
            const import_index_usize = wasm.object_data_imports.getIndex(name) orelse continue;
            const import_index: ObjectDataImport.Index = @fromBackingInt(@intCast(import_index_usize));
            const import = import_index.value(wasm);
            if (import.resolution == .unresolved and synthetic == null) continue;
            try markDataImport(wasm, name, import, import_index);
            try markGotGlobal(wasm, .{ .data_export = name });
        }

        // The other externs of the Zcu are not in the symbol table, see `addZcuImports`.
        for (wasm.zcu_externs.keys(), wasm.zcu_externs.values()) |nav_index, use| {
            const ip = &comp.zcu.?.intern_pool;
            if (ip.getNav(nav_index).getExtern(ip).?.linkage != .weak) continue;
            const name = wasm.imports.get(nav_index).?;
            if (ip.isFunctionType(ip.getNav(nav_index).resolved.?.type)) {
                const import_index: FunctionImport.Index = @fromBackingInt(@intCast(wasm.object_function_imports.getIndex(name).?));
                // Only a call needs an import of the function itself.
                if (!use.is_called and wasm.isDynamicSymbol(.{ .function_import = name }) and
                    import_index.value(wasm).resolution == .unresolved) continue;
                try markFunctionImport(wasm, name, import_index.value(wasm), import_index);
            } else {
                const import_index: ObjectDataImport.Index = @fromBackingInt(@intCast(wasm.object_data_imports.getIndex(name).?));
                try markDataImport(wasm, name, import_index.value(wasm), import_index);
            }
        }
    }

    // The next link decides which of these sections it needs.
    if (is_obj) for (wasm.object_data_segments.items, 0..) |segment, i| {
        const name = segment.name.slice(wasm) orelse continue;
        if (!isCIdentifier(name) or segment.flags.discarded or !segment.object_index.ptr(wasm).is_linked) continue;
        try markDataSegment(wasm, @fromBackingInt(@intCast(i)));
    };

    if (!is_obj and !wasm.objectCallsConstructors()) {
        if (wasm.object_function_imports.getIndex(wasm.preloaded_strings.__wasm_call_dtors)) |i| {
            const import_index: FunctionImport.Index = @fromBackingInt(@intCast(i));
            const import = import_index.value(wasm);
            if (import.resolution != .unresolved) {
                try markFunctionImport(wasm, wasm.preloaded_strings.__wasm_call_dtors, import, import_index);
            }
        }
    }
}

/// Whether only this module can define the symbol.
fn isHiddenReference(wasm: *const Wasm, name: String) bool {
    if (wasm.object_function_imports.getPtr(name)) |import| if (import.flags.visibility_hidden) return true;
    if (wasm.object_data_imports.getPtr(name)) |import| if (import.flags.visibility_hidden) return true;
    return false;
}

/// The first shared library that defines the symbol, if it is a function there, and its type.
pub fn sharedFunction(wasm: *const Wasm, name: String) ?struct { FunctionType.Index, *const SharedLibrary } {
    if (wasm.isHiddenReference(name)) return null;
    for (wasm.shared_libraries.items) |*library| switch (library.symbols.get(name) orelse continue) {
        .function => |function_type| return .{ function_type, library },
        .data => return null,
    };
    return null;
}

pub fn definesSharedData(wasm: *const Wasm, name: String) bool {
    if (wasm.isHiddenReference(name)) return false;
    for (wasm.shared_libraries.items) |*library| {
        if (library.symbols.get(name)) |symbol| return symbol == .data;
    }
    return false;
}

/// Whether a dynamic linker can define an undefined symbol.
fn allowsDynamicSymbol(wasm: *const Wasm, flags: SymbolFlags) bool {
    return wasm.pic != .none and !flags.visibility_hidden;
}

/// Whether position-independent code has to get the address from an import, because another
/// module can define the symbol.
pub fn isDynamicSymbol(wasm: *const Wasm, got: GotGlobal) bool {
    if (wasm.pic == .none) {
        if (got != .data_import or !wasm.importsData()) return false;
        const name = got.data_import;
        const import = wasm.object_data_imports.getPtr(name) orelse return false;
        return import.resolution == .unresolved and !import.flags.visibility_hidden and
            !wasm.fixed_accesses.contains(name) and !wasm.flush_buffer.data_exports.contains(name);
    }
    const flags: SymbolFlags, const defined = switch (got) {
        .data, .function, .data_export => return false,
        .data_import => |name| symbol: {
            if (wasm.flush_buffer.data_exports.get(name)) |symbol| break :symbol .{ symbol.flags, true };
            const import = wasm.object_data_imports.getPtr(name) orelse {
                if (ObjectDataImport.Resolution.fromSyntheticName(wasm, name) != null) return false;
                break :symbol .{ .{}, false };
            };
            if (import.resolution.isSynthetic()) return false;
            break :symbol .{ import.flags, import.resolution != .unresolved };
        },
        .function_import => |name| symbol: {
            if (wasm.hidden_function_exports.contains(name)) return false;
            const has_export = wasm.function_exports.contains(name);
            const import = wasm.object_function_imports.getPtr(name) orelse break :symbol .{ .{}, has_export };
            switch (import.resolution.unpack(wasm)) {
                .unresolved => break :symbol .{ import.flags, has_export },
                .object_function => break :symbol .{ import.flags, true },
                else => return false,
            }
        },
    };
    return !flags.visibility_hidden and (!defined or (wasm.pic == .shared_library and !wasm.binds_locally));
}

/// The import that holds the address of an extern of Zig code, if there is one.
pub fn navGotImport(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?GotGlobal {
    if (wasm.pic == .none) return null;
    const got = wasm.externGot(nav_index) orelse return null;
    return if (wasm.flush_buffer.got_imports.contains(got)) got else null;
}

/// Returns null if the nav is not an extern.
pub fn externGot(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?GotGlobal {
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    const nav = ip.getNav(nav_index);
    const ext = nav.getExtern(ip) orelse return null;
    const name = wasm.imports.get(ext.owner_nav) orelse return null;
    return if (ip.isFunctionType(nav.resolved.?.type)) .{ .function_import = name } else .{ .data_import = name };
}

/// If so, the program runs constructors and destructors by itself. Otherwise the linker does it.
pub fn objectCallsConstructors(wasm: *const Wasm) bool {
    const name = wasm.preloaded_strings.__wasm_call_ctors;
    if (wasm.symbolState(name) != .absent or wasm.entry_name == name.toOptional()) return true;
    if (wasm.host_dependencies.contains(name)) return true;
    for (wasm.export_symbol_names) |exp_name| if (mem.eql(u8, exp_name, "__wasm_call_ctors")) return true;
    return false;
}

pub fn markFunctionImport(
    wasm: *Wasm,
    name: String,
    import: *FunctionImport,
    func_index: FunctionImport.Index,
) link.Error!void {
    import.flags.alive = true;

    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();

    try wasm.functions.ensureUnusedCapacity(gpa, 1);

    if (import.resolution == .unresolved) {
        if (!is_obj) {
            if (name == wasm.preloaded_strings.__wasm_init_memory) {
                try wasm.resolveFunctionSynthetic(import, .__wasm_init_memory, &.{}, &.{});
            } else if (name == wasm.preloaded_strings.__wasm_apply_global_tls_relocs) {
                try wasm.resolveFunctionSynthetic(import, .__wasm_apply_global_tls_relocs, &.{}, &.{});
            } else if (name == wasm.preloaded_strings.__wasm_call_ctors) {
                try wasm.resolveFunctionSynthetic(import, .__wasm_call_ctors, &.{}, &.{});
            } else if (name == wasm.preloaded_strings.__wasm_init_tls) {
                try wasm.resolveFunctionSynthetic(import, .__wasm_init_tls, &.{if (wasm.pointerSize() == 8) .i64 else .i32}, &.{});
            } else if (import.flags.binding == .weak and !wasm.allowsDynamicSymbol(import.flags)) {
                return;
            } else {
                try wasm.function_imports.put(gpa, name, .fromObject(func_index, wasm));
            }
        } else {
            try wasm.function_imports.put(gpa, name, .fromObject(func_index, wasm));
        }
    } else switch (import.resolution.unpack(wasm)) {
        .object_function => |object_function| {
            try markFunction(wasm, object_function, false);
            if (!is_obj and import.flags.isExported(wasm.defaultExports())) {
                const function_index = FunctionIndex.fromResolution(wasm, import.resolution).?;
                try wasm.function_exports.put(gpa, name, function_index);
            }
        },
        .weak_function => try wasm.functions.put(gpa, import.resolution, {}),
        else => return,
    }
}

pub fn resolveWeakFunctionStub(wasm: *Wasm, import: *FunctionImport) link.Error!void {
    assert(import.flags.binding == .weak);
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.weak_functions.getOrPut(gpa, import.type);
    const weak_index: WeakFunctionIndex = @fromBackingInt(@intCast(gop.index));
    import.resolution = .pack(wasm, .{ .weak_function = weak_index });
    try wasm.functions.put(gpa, import.resolution, {});
}

/// Recursively mark alive everything referenced by the function.
fn markFunction(wasm: *Wasm, i: ObjectFunctionIndex, override_export: bool) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const gop = try wasm.functions.getOrPut(gpa, .fromObjectFunction(wasm, i));
    if (gop.found_existing) return;

    const default_exports = wasm.defaultExports();
    const is_obj = wasm.base.isRelocatable();
    const function = i.ptr(wasm);
    try markObject(wasm, function.object_index);

    if (!is_obj and (override_export or (function.flags.isExported(default_exports) and wasm.isPrevailing(i)))) {
        const symbol_name = function.name.unwrap().?;
        if (!override_export and !default_exports.contains(function.flags.visibility_hidden) and function.flags.visibility_hidden) {
            try wasm.hidden_function_exports.put(gpa, symbol_name, @fromBackingInt(@intCast(gop.index)));
        } else {
            try wasm.function_exports.put(gpa, symbol_name, @fromBackingInt(@intCast(gop.index)));
        }
    }

    try wasm.markRelocations(function.relocations(wasm), .code, function.object_index);
}

/// Whether the symbol of the function stands for it, and not for a definition in another object.
fn isPrevailing(wasm: *const Wasm, i: ObjectFunctionIndex) bool {
    const name = i.ptr(wasm).name.unwrap() orelse return false;
    const import = wasm.object_function_imports.getPtr(name) orelse return false;
    return import.resolution == FunctionImport.Resolution.fromObjectFunction(wasm, i);
}

fn markObject(wasm: *Wasm, i: ObjectIndex) link.Error!void {
    const object = i.ptr(wasm);
    if (object.is_included) return;
    object.is_included = true;

    const init_funcs = wasm.object_init_funcs.items[object.init_funcs.off..][0..object.init_funcs.len];
    for (init_funcs) |init_func| {
        if (init_func.symbol_name.unwrap()) |name| {
            const index: FunctionImport.Index = @fromBackingInt(@intCast(wasm.object_function_imports.getIndex(name).?));
            try wasm.markFunctionImport(name, index.value(wasm), index);
        } else if (!init_func.isDiscarded(wasm)) {
            try markFunction(wasm, init_func.function_index.unwrap().?, false);
        }
    }
    const data_segments = object.data_segments;
    for (data_segments.off..data_segments.off + data_segments.len) |segment_index| {
        const segment: ObjectDataSegment.Index = @fromBackingInt(@intCast(segment_index));
        const flags = segment.ptr(wasm).flags;
        if (flags.retain and !flags.discarded) try markDataSegment(wasm, segment);
    }
}

/// Recursively mark alive everything referenced by the global.
pub fn markGlobalImport(
    wasm: *Wasm,
    name: String,
    import: *GlobalImport,
    global_index: GlobalImport.Index,
) link.Error!void {
    import.flags.alive = true;

    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();

    try wasm.globals.ensureUnusedCapacity(gpa, 1);

    const is_tls_global = name == wasm.preloaded_strings.__tls_base or
        name == wasm.preloaded_strings.__tls_size or
        name == wasm.preloaded_strings.__tls_align;
    if (import.resolution == .unresolved and wasm.pic != .none and !is_tls_global) {
        const id = GlobalImportId.fromDynamicLinker(wasm, name) orelse GlobalImportId.fromObject(global_index, wasm);
        try wasm.global_imports.put(gpa, name, id);
    } else if (import.resolution == .unresolved) {
        if (!is_obj) {
            if (name == wasm.preloaded_strings.__heap_base) {
                import.resolution = .__heap_base;
                wasm.globals.putAssumeCapacity(.__heap_base, {});
            } else if (name == wasm.preloaded_strings.__heap_end) {
                import.resolution = .__heap_end;
                wasm.globals.putAssumeCapacity(.__heap_end, {});
            } else if (name == wasm.preloaded_strings.__memory_base) {
                import.resolution = .__memory_base;
                wasm.globals.putAssumeCapacity(.__memory_base, {});
            } else if (name == wasm.preloaded_strings.__stack_pointer) {
                import.resolution = .__stack_pointer;
                wasm.globals.putAssumeCapacity(.__stack_pointer, {});
            } else if (name == wasm.preloaded_strings.__table_base) {
                import.resolution = .__table_base;
                wasm.globals.putAssumeCapacity(.__table_base, {});
            } else if (name == wasm.preloaded_strings.__tls_align) {
                import.resolution = .__tls_align;
                wasm.globals.putAssumeCapacity(.__tls_align, {});
            } else if (name == wasm.preloaded_strings.__tls_base) {
                import.resolution = .__tls_base;
                wasm.globals.putAssumeCapacity(.__tls_base, {});
            } else if (name == wasm.preloaded_strings.__tls_size) {
                import.resolution = .__tls_size;
                wasm.globals.putAssumeCapacity(.__tls_size, {});
            } else {
                try wasm.global_imports.put(gpa, name, .fromObject(global_index, wasm));
            }
        } else {
            try wasm.global_imports.put(gpa, name, .fromObject(global_index, wasm));
        }
    } else switch (import.resolution.unpack(wasm)) {
        .object_global => try markGlobal(wasm, import.resolution.unpack(wasm).object_global, import.flags.exported),
        .__heap_base,
        .__heap_end,
        .__memory_base,
        .__stack_pointer,
        .__table_base,
        .__tls_align,
        .__tls_base,
        .__tls_size,
        => if (!is_obj) wasm.globals.putAssumeCapacity(import.resolution, {}),
        else => return,
    }
}

fn markGlobal(wasm: *Wasm, i: ObjectGlobalIndex, override_export: bool) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const gop = try wasm.globals.getOrPut(gpa, .fromObjectGlobal(wasm, i));

    const default_exports = wasm.defaultExports();
    const is_obj = wasm.base.isRelocatable();
    const global = i.ptr(wasm);
    if (!is_obj and (override_export or global.flags.isExported(default_exports))) try wasm.appendGlobalExportUnique(gpa, .{
        .name = global.name.unwrap().?,
        .resolution = .fromObjectGlobal(wasm, i),
    });
    if (gop.found_existing) return;

    try markObject(wasm, global.object_index);
    try wasm.markRelocations(global.relocations(wasm), .code, global.object_index);
}

pub fn markTagImport(
    wasm: *Wasm,
    name: String,
    import: *TagImport,
    tag_index: TagImport.Index,
) link.Error!void {
    if (import.flags.alive) return;
    import.flags.alive = true;

    const gpa = wasm.base.comp.gpa;
    try wasm.tags.ensureUnusedCapacity(gpa, 1);

    if (import.resolution == .unresolved) {
        try wasm.tag_imports.put(gpa, name, tag_index);
    } else {
        try markTag(wasm, import.resolution.unpack().object_tag, import.flags.exported);
    }
}

fn markTag(wasm: *Wasm, index: ObjectTagIndex, override_export: bool) link.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const tag = index.ptr(wasm);
    const should_export = !wasm.base.isRelocatable() and
        (override_export or tag.flags.isExported(wasm.defaultExports()));
    const gop = try wasm.tags.getOrPut(gpa, .fromObjectTag(index));
    if (should_export) {
        const name = tag.name.unwrap().?;
        for (wasm.tag_exports.items) |existing| {
            if (existing.name == name) break;
        } else try wasm.tag_exports.append(gpa, .{
            .name = name,
            .resolution = .fromObjectTag(index),
        });
    }
    if (gop.found_existing) return;

    try markObject(wasm, tag.object_index);
}

pub fn markTableImport(
    wasm: *Wasm,
    name: String,
    import: *TableImport,
    table_index: TableImport.Index,
) link.Error!void {
    if (import.flags.alive) return;
    import.flags.alive = true;

    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();

    try wasm.tables.ensureUnusedCapacity(gpa, 1);

    if (import.resolution == .unresolved) {
        if (!is_obj and !wasm.import_table) {
            if (name == wasm.preloaded_strings.__indirect_function_table) {
                import.resolution = .__indirect_function_table;
                wasm.tables.putAssumeCapacity(.__indirect_function_table, {});
            } else {
                try wasm.table_imports.put(gpa, name, table_index);
            }
        } else {
            try wasm.table_imports.put(gpa, name, table_index);
        }
    } else {
        wasm.tables.putAssumeCapacity(import.resolution, {});
        // Tables have no relocations.
    }
}

fn markDataSegment(wasm: *Wasm, segment_index: ObjectDataSegment.Index) link.Error!void {
    const comp = wasm.base.comp;
    const segment = segment_index.ptr(wasm);
    if (segment.flags.alive) return;
    segment.flags.alive = true;
    try markObject(wasm, segment.object_index);

    wasm.any_passive_inits = wasm.any_passive_inits or (wasm.pic == .none and segment.flags.is_passive) or
        (wasm.hasPassiveData() and !wasm.isBss(segment.name));

    try wasm.data_segments.put(comp.gpa, .pack(wasm, .{ .object = segment_index }), {});
    try wasm.markRelocations(segment.relocations(wasm), .data, segment.object_index);
}

pub fn markDataImport(
    wasm: *Wasm,
    name: String,
    import: *ObjectDataImport,
    data_index: ObjectDataImport.Index,
) link.Error!void {
    if (import.flags.alive) return;
    import.flags.alive = true;

    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();

    if (import.resolution == .unresolved) {
        if (!is_obj) {
            if (try wasm.resolveSyntheticData(name)) |resolution| {
                import.resolution = resolution;
            } else if (import.flags.binding == .weak) {
                return;
            } else {
                try wasm.data_imports.put(gpa, name, .fromObject(data_index, wasm));
            }
        } else {
            try wasm.data_imports.put(gpa, name, .fromObject(data_index, wasm));
        }
    } else switch (import.resolution.unpack(wasm)) {
        .object => |object_data_index| try markData(wasm, object_data_index),
        else => {},
    }
}

/// Defines `__start_x` or `__stop_x` if there is data in the section `x`, and keeps that data.
/// The other synthetic symbols are always defined.
pub fn resolveSyntheticData(wasm: *Wasm, name: String) link.Error!?ObjectDataImport.Resolution {
    if (ObjectDataImport.Resolution.fromSyntheticName(wasm, name)) |resolution| return resolution;

    const name_slice = name.slice(wasm);
    const start = mem.cutPrefix(u8, name_slice, "__start_");
    const section_name = start orelse mem.cutPrefix(u8, name_slice, "__stop_") orelse return null;
    if (!isCIdentifier(section_name)) return null;
    if (!try wasm.hasDataSection(section_name)) return null;

    try wasm.section_bounds.put(wasm.base.comp.gpa, name, .{
        .end = if (start != null) .start else .stop,
        .addr = undefined,
    });
    if (wasm.getExistingString(section_name)) |section| {
        for (wasm.object_data_segments.items, 0..) |segment, i| {
            if (segment.isInSection(wasm, section)) try markDataSegment(wasm, @fromBackingInt(@intCast(i)));
        }
    }
    return ObjectDataImport.Resolution.fromSyntheticName(wasm, name).?;
}

fn hasDataSection(wasm: *const Wasm, name: []const u8) Allocator.Error!bool {
    if (wasm.getExistingString(name)) |section| for (wasm.object_data_segments.items) |segment| {
        if (segment.isInSection(wasm, section)) return true;
    };
    const zcu = wasm.base.comp.zcu orelse return false;
    const ip = &zcu.intern_pool;
    const references = try zcu.resolveReferences();
    for (wasm.navs_exe.keys(), 0..) |nav_index, i| {
        const nav_section = ip.getNav(nav_index).resolved.?.@"linksection".toSlice(ip) orelse continue;
        if (!mem.eql(u8, nav_section, name) or !references.contains(.wrap(.{ .nav_val = nav_index }))) continue;
        if (!DataSegmentId.pack(wasm, .{ .nav_exe = @fromBackingInt(@intCast(i)) }).isTls(wasm)) return true;
    }
    return false;
}

/// Whether the variable is in a section that programs use as an array.
pub fn isInArraySection(wasm: *const Wasm, nav_index: InternPool.Nav.Index) bool {
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    return isCIdentifier(ip.getNav(nav_index).resolved.?.@"linksection".toSlice(ip) orelse return false);
}

pub fn isCIdentifier(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

fn markData(wasm: *Wasm, i: ObjectData.Index) link.Error!void {
    const resolved = i.chaseWeak(wasm);
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.datas.getOrPut(gpa, .fromObjectDataIndex(wasm, resolved));
    if (gop.found_existing) return;

    try markDataSegment(wasm, resolved.ptr(wasm).segment);
}

fn markRelocations(
    wasm: *Wasm,
    relocs: ObjectRelocation.IterableSlice,
    location: enum { code, data },
    object_index: ObjectIndex,
) link.Error!void {
    const gpa = wasm.base.comp.gpa;
    const imports_data = wasm.importsData();
    for (relocs.slice.tags(wasm), relocs.slice.pointees(wasm), relocs.slice.offsets(wasm)) |tag, pointee, offset| {
        if (offset >= relocs.end) break;
        const supported = switch (tag) {
            .memory_addr_locrel_i32, .memory_addr_import_locrel_i32 => location == .data,
            else => true,
        };
        if (!supported) return wasm.base.comp.link_diags.fail("relocation '{t}' is not supported in {t}", .{ tag, location });
        if (wasm.pic != .none and tag.isAbsolute() and !(location == .data and tag.isPointer(wasm))) {
            SourceLocation.fromObject(object_index, wasm).addError(
                wasm,
                "relocation '{t}' against '{f}' needs a fixed address; recompile with -fPIC",
                .{ tag, String.SymbolFormatter{ .name = tag.symbolName(pointee, wasm) } },
            );
            continue;
        }
        if (location == .data) switch (tag) {
            .function_index_leb,
            .function_index_i32,
            .function_import_index_leb,
            .function_import_index_i32,
            => wasm.any_function_index_in_data = true,
            else => {},
        };
        switch (tag) {
            .function_import_index_leb,
            .function_import_index_i32,
            => {
                const name = pointee.symbol_name;
                const i: FunctionImport.Index = @fromBackingInt(@intCast(wasm.object_function_imports.getIndex(name).?));
                try markFunctionImport(wasm, name, i.value(wasm), i);
            },
            .table_import_index_sleb,
            .table_import_index_i32,
            .table_import_index_sleb64,
            .table_import_index_i64,
            .table_import_index_rel_sleb,
            .table_import_index_rel_sleb64,
            => {
                const name = pointee.symbol_name;
                switch (tag) {
                    .table_import_index_rel_sleb, .table_import_index_rel_sleb64 => {
                        try wasm.markRelativeAccess(.{ .function_import = name }, object_index);
                    },
                    else => {},
                }
                if (location == .data) try wasm.markDataPointer(.{ .function_import = name });
                try wasm.markFunctionAddress(name);
            },
            .global_import_index_leb, .global_import_index_i32 => {
                const name = pointee.symbol_name;
                const i: GlobalImport.Index = @fromBackingInt(@intCast(wasm.object_global_imports.getIndex(name).?));
                try markGlobalImport(wasm, name, i.value(wasm), i);
            },
            .global_data_import_index_leb, .global_data_import_index_i32 => {
                const name = pointee.symbol_name;
                const i = ObjectDataImport.Index.fromSymbolName(wasm, name).?;
                try markDataImport(wasm, name, i.value(wasm), i);
                try markGotGlobal(wasm, .{ .data_import = name });
            },
            .global_function_import_index_leb, .global_function_import_index_i32 => {
                const name = pointee.symbol_name;
                try wasm.markFunctionAddress(name);
                try markGotGlobal(wasm, .{ .function_import = name });
            },
            .tag_import_index_leb => {
                const name = pointee.symbol_name;
                const i: TagImport.Index = @fromBackingInt(@intCast(wasm.object_tag_imports.getIndex(name).?));
                try markTagImport(wasm, name, i.value(wasm), i);
            },
            .table_import_number_leb => {
                const name = pointee.symbol_name;
                const i: TableImport.Index = @fromBackingInt(@intCast(wasm.object_table_imports.getIndex(name).?));
                try markTableImport(wasm, name, i.value(wasm), i);
            },
            .memory_addr_import_leb,
            .memory_addr_import_sleb,
            .memory_addr_import_i32,
            .memory_addr_import_rel_sleb,
            .memory_addr_import_leb64,
            .memory_addr_import_sleb64,
            .memory_addr_import_i64,
            .memory_addr_import_rel_sleb64,
            .memory_addr_import_tls_sleb,
            .memory_addr_import_locrel_i32,
            .memory_addr_import_tls_sleb64,
            => {
                const name = pointee.symbol_name;
                switch (tag) {
                    .memory_addr_import_tls_sleb, .memory_addr_import_tls_sleb64 => {
                        const gop = try wasm.tls_accesses.getOrPut(gpa, name);
                        if (!gop.found_existing) gop.value_ptr.* = object_index;
                    },
                    .memory_addr_import_rel_sleb,
                    .memory_addr_import_rel_sleb64,
                    => try wasm.markRelativeAccess(.{ .data_import = name }, object_index),
                    // This one is zero if the symbol is weak and undefined.
                    .memory_addr_import_locrel_i32 => if (wasm.object_data_imports.getPtr(name).?.flags.binding != .weak) {
                        try wasm.markRelativeAccess(.{ .data_import = name }, object_index);
                    },
                    else => {},
                }
                if (location == .data) try wasm.markDataPointer(.{ .data_import = name });
                if (imports_data and !(location == .data and tag.isPointer(wasm))) try wasm.fixed_accesses.put(gpa, name, {});
                const i = ObjectDataImport.Index.fromSymbolName(wasm, name).?;
                try markDataImport(wasm, name, i.value(wasm), i);
            },

            .function_index_leb,
            .function_index_i32,
            => try markFunction(wasm, pointee.function, false),
            .table_index_sleb,
            .table_index_i32,
            .table_index_sleb64,
            .table_index_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            => {
                const function = pointee.function;
                try wasm.object_indirect_function_set.put(gpa, function, {});
                try markFunction(wasm, function, false);
            },
            .global_index_leb,
            .global_index_i32,
            => try markGlobal(wasm, pointee.global.chaseWeak(wasm), false),
            .global_data_index_leb,
            .global_data_index_i32,
            => {
                const data = pointee.data;
                try markData(wasm, data);
                try markGotGlobal(wasm, .{ .data = data });
            },
            .global_function_index_leb,
            .global_function_index_i32,
            => {
                const function = pointee.function;
                try wasm.object_indirect_function_set.put(gpa, function, {});
                try markFunction(wasm, function, false);
                try markGotGlobal(wasm, .{ .function = function });
            },
            .tag_index_leb => try markTag(wasm, pointee.tag.chaseWeak(wasm), false),
            .table_number_leb,
            => try markTable(wasm, pointee.table.chaseWeak(wasm)),

            .memory_addr_leb,
            .memory_addr_sleb,
            .memory_addr_i32,
            .memory_addr_rel_sleb,
            .memory_addr_leb64,
            .memory_addr_sleb64,
            .memory_addr_i64,
            .memory_addr_rel_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_locrel_i32,
            .memory_addr_tls_sleb64,
            => try markData(wasm, pointee.data),

            .type_index_leb => continue,
        }
    }
}

fn markFunctionAddress(wasm: *Wasm, name: String) link.Error!void {
    // Zig code can still define it, so `Flush` decides whether the table gets an entry.
    try wasm.object_indirect_function_import_set.put(wasm.base.comp.gpa, name, {});
    const i: FunctionImport.Index = @fromBackingInt(@intCast(wasm.object_function_imports.getIndex(name).?));
    // Only a call needs an import of the function itself.
    const only_address = wasm.isDynamicSymbol(.{ .function_import = name }) and i.value(wasm).resolution == .unresolved;
    if (!only_address) try markFunctionImport(wasm, name, i.value(wasm), i);
}

fn markRelativeAccess(wasm: *Wasm, symbol: GotGlobal, object_index: ObjectIndex) Allocator.Error!void {
    if (wasm.pic == .none) return;
    const gop = try wasm.relative_accesses.getOrPut(wasm.base.comp.gpa, symbol);
    if (!gop.found_existing) gop.value_ptr.* = object_index;
}

fn markDataPointer(wasm: *Wasm, got: GotGlobal) Allocator.Error!void {
    if (wasm.pic == .none and !wasm.importsData()) return;
    try wasm.data_pointers.put(wasm.base.comp.gpa, got, {});
}

fn markGotGlobal(wasm: *Wasm, got: GotGlobal) link.Error!void {
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.got_globals.getOrPut(gpa, got);
    // An object imports all of them.
    if (gop.found_existing or wasm.base.isRelocatable() or wasm.isDynamicSymbol(got)) return;
    try wasm.globals.put(gpa, .pack(wasm, .{
        .got_global = @fromBackingInt(@intCast(gop.index)),
    }), {});
}

fn markTable(wasm: *Wasm, i: ObjectTableIndex) link.Error!void {
    try wasm.tables.put(wasm.base.comp.gpa, .fromObjectTable(i), {});
}

/// Finds the externs and the other undefined symbols that the Zig code of this update uses.
/// `imports` never forgets an extern, and an extern has no `AnalUnit` that could tell whether
/// something still refers to it. So follow the references from the code and from the exports.
fn collectZcuReferences(wasm: *Wasm) Allocator.Error!void {
    wasm.zcu_externs.clearRetainingCapacity();
    wasm.zcu_tls_accesses.clearRetainingCapacity();
    const gpa = wasm.base.comp.gpa;
    const zcu = wasm.base.comp.zcu orelse return;
    const ip = &zcu.intern_pool;

    var navs: std.array_hash_map.Auto(InternPool.Nav.Index, ExternUse) = .empty;
    defer navs.deinit(gpa);
    var uavs: std.array_hash_map.Auto(InternPool.Index, void) = .empty;
    defer uavs.deinit(gpa);

    const references = try zcu.resolveReferences();
    for (wasm.zcu_funcs.keys(), wasm.zcu_funcs.values()) |func_index, zcu_func| {
        if (!references.contains(.wrap(.{ .func = func_index }))) continue;
        const func = zcu_func.function;
        const insts = wasm.mir_instructions.slice().subslice(func.instructions_off, func.instructions_len);
        const extra = wasm.mir_extra.items[func.extra_off..][0..func.extra_len];
        for (insts.items(.tag), insts.items(.data)) |tag, data| switch (tag) {
            .call_nav, .return_call_nav => {
                (try navs.getOrPutValue(gpa, data.nav_index, .{})).value_ptr.is_called = true;
            },
            .func_ref => (try navs.getOrPutValue(gpa, data.nav_index, .{})).value_ptr.needs_address = true,
            .nav_ref => _ = try navs.getOrPutValue(gpa, data.nav_index, .{}),
            .tls_nav_ref => {
                _ = try navs.getOrPutValue(gpa, data.nav_index, .{});
                try wasm.zcu_tls_accesses.put(gpa, data.nav_index, {});
            },
            .nav_ref_off => {
                const field_index = std.meta.fieldIndex(Mir.NavRefOff, "nav_index").?;
                const nav_index: InternPool.Nav.Index = @fromBackingInt(@intCast(extra[data.payload + field_index]));
                _ = try navs.getOrPutValue(gpa, nav_index, .{});
            },
            .call_intrinsic => try wasm.zcu_undefined.put(gpa, try wasm.internString(@tagName(data.intrinsic)), {}),
            .global_get, .global_set => try wasm.zcu_undefined.put(gpa, try wasm.internString(data.str.toSlice(ip)), {}),
            .uav_ref => try uavs.put(gpa, data.ip_index, {}),
            .uav_ref_off => {
                const field_index = std.meta.fieldIndex(Mir.UavRefOff, "value").?;
                try uavs.put(gpa, @fromBackingInt(extra[data.payload + field_index]), {});
            },
            else => {},
        };
    }
    if (wasm.base.isRelocatable()) {
        // The data has relocations instead of fixups.
        for (wasm.imports.keys(), wasm.imports.values()) |nav_index, name| {
            try wasm.zcu_externs.put(gpa, nav_index, .{});
            try wasm.zcu_undefined.put(gpa, name, {});
        }
        for (navs.keys(), navs.values()) |nav_index, use| {
            const ext = ip.getNav(nav_index).getExtern(ip) orelse continue;
            wasm.zcu_externs.getPtr(ext.owner_nav).?.add(use);
        }
        return;
    }
    for (wasm.nav_exports.keys()) |exp| _ = try navs.getOrPutValue(gpa, exp.nav_index, .{});
    for (wasm.uav_exports.keys()) |exp| try uavs.put(gpa, exp.uav_index, {});
    for (wasm.navs_exe.keys()) |nav_index| {
        if (!wasm.isInArraySection(nav_index) or !references.contains(.wrap(.{ .nav_val = nav_index }))) continue;
        _ = try navs.getOrPutValue(gpa, nav_index, .{});
    }

    var navs_i: usize = 0;
    var uavs_i: usize = 0;
    while (true) {
        const code = if (navs_i < navs.count()) code: {
            const nav_index = navs.keys()[navs_i];
            navs_i += 1;
            // Functions, externs, and values without runtime bits have no data.
            const data = wasm.navs_exe.get(nav_index) orelse continue;
            break :code data.code;
        } else if (uavs_i < uavs.count()) code: {
            const uav = uavs.keys()[uavs_i];
            uavs_i += 1;
            const data = wasm.uavs_exe.get(uav) orelse continue;
            break :code data.code;
        } else break;

        for (fixupsOf(NavFixup, wasm.nav_fixups.items, code)) |fixup|
            _ = try navs.getOrPutValue(gpa, fixup.nav_index, .{});
        for (fixupsOf(FuncTableFixup, wasm.func_table_fixups.items, code)) |fixup|
            (try navs.getOrPutValue(gpa, fixup.nav_index, .{})).value_ptr.needs_address = true;
        for (fixupsOf(UavFixup, wasm.uav_fixups.items, code)) |fixup|
            try uavs.put(gpa, fixup.uavs_exe_index.key(wasm).*, {});
    }
    for (navs.keys(), navs.values()) |nav_index, use| {
        const ext = ip.getNav(nav_index).getExtern(ip) orelse continue;
        (try wasm.zcu_externs.getOrPutValue(gpa, ext.owner_nav, .{})).value_ptr.add(use);
    }
    for (wasm.zcu_externs.keys()) |nav_index| {
        if (ip.getNav(nav_index).getExtern(ip).?.linkage == .weak) continue;
        try wasm.zcu_undefined.put(gpa, wasm.imports.get(nav_index).?, {});
    }
}

/// `all` is sorted by offset, because values are lowered to the end of `string_bytes`.
pub fn fixupsOf(comptime Fixup: type, all: []const Fixup, code: DataPayload) []const Fixup {
    const start = code.off.unwrap() orelse return &.{};
    const S = struct {
        fn order(offset: u32, fixup: Fixup) std.math.Order {
            return std.math.order(offset, fixup.offset);
        }
    };
    const first = std.sort.lowerBound(Fixup, all, start, S.order);
    const len = std.sort.lowerBound(Fixup, all[first..], start + code.len, S.order);
    return all[first..][0..len];
}

/// Adds the externs that the Zig code uses to the tables of `flush_buffer`. Weak ones are part of the
/// symbol table instead.
fn addZcuImports(wasm: *Wasm) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const zcu = wasm.base.comp.zcu orelse return;
    const ip = &zcu.intern_pool;
    const f = &wasm.flush_buffer;
    for (wasm.imports.keys(), wasm.imports.values(), 0..) |nav_index, name, i| {
        const use = wasm.zcu_externs.get(nav_index) orelse continue;
        const zcu_import: ZcuImportIndex = @fromBackingInt(@intCast(i));
        const nav = ip.getNav(nav_index);
        const is_weak = nav.getExtern(ip).?.linkage == .weak;
        if (is_weak and !wasm.base.isRelocatable()) continue;
        if (ip.isFunctionType(nav.resolved.?.type)) {
            // Only a call needs an import of the function itself.
            if (!use.is_called and wasm.isDynamicSymbol(.{ .function_import = name })) continue;
            const gop = try f.function_imports.getOrPut(gpa, name);
            if (gop.found_existing and is_weak) continue; // One strong reference is enough.
            gop.value_ptr.* = .fromZcuImport(zcu_import, wasm);
        } else {
            const gop = try f.data_imports.getOrPut(gpa, name);
            if (gop.found_existing and is_weak) continue;
            gop.value_ptr.* = .fromZcuImport(zcu_import, wasm);
        }
    }
}
pub fn flush(
    wasm: *Wasm,
    arena: Allocator,
    tid: Zcu.PerThread.Id,
    prog_node: std.Progress.Node,
) link.Error!void {
    _ = arena;
    // The goal is to never use this because it's only needed if we need to
    // write to InternPool, but flush is too late to be writing to the
    // InternPool.
    _ = tid;
    const comp = wasm.base.comp;
    const diags = &comp.link_diags;
    const gpa = comp.gpa;
    const io = comp.io;

    if (comp.verbose_link) try Compilation.dumpArgv(io, wasm.dump_argv_list.items);

    const tracy = trace(@src());
    defer tracy.end();

    const sub_prog_node = prog_node.start("Wasm Flush", 0);
    defer sub_prog_node.end();

    // The next update finds these errors again if they still exist.
    const first_msg = diags.msgs.items.len;
    defer for (diags.msgs.items[first_msg..]) |*msg| {
        msg.until_next_update = true;
    };

    const zcu_funcs_end_zcu: u32 = @intCast(wasm.zcu_funcs.entries.len);
    defer wasm.zcu_funcs.shrinkRetainingCapacity(zcu_funcs_end_zcu);

    if (try wasm.lto.copyOnlyInput(wasm)) return;
    defer wasm.zcu_function_types.clearRetainingCapacity();
    wasm.lto.reset();
    while (true) {
        wasm.resetSymbols();
        try wasm.collectZcuReferences();
        try wasm.findOptionalExports();
        try wasm.resolveSymbols();
        if (diags.hasErrors() or try wasm.lto.compile(wasm)) break;
    }
    try Report.writeSymbols(wasm);
    if (diags.hasErrors()) return error.AlreadyReported;
    for (wasm.linked_objects.items, 0..) |object, i| object.ptr(wasm).link_index = @intCast(i);
    try wasm.checkSymbolKinds();
    try wasm.resolveZcuCollisions();
    if (diags.hasErrors()) return error.AlreadyReported;
    wasm.flush_buffer.clear();
    try wasm.markInputs();
    wasm.asm_globals.clearRetainingCapacity();
    wasm.tag_name_bytes.clearRetainingCapacity();
    wasm.tag_name_offs.clearRetainingCapacity();
    wasm.tag_name_table_ref_count = 0;
    try wasm.flush_buffer.missing_exports.reinit(gpa, wasm.missing_exports.keys(), &.{});
    try wasm.flush_buffer.function_imports.reinit(gpa, wasm.function_imports.keys(), wasm.function_imports.values());
    try wasm.flush_buffer.global_imports.reinit(gpa, wasm.global_imports.keys(), wasm.global_imports.values());
    try wasm.flush_buffer.tag_imports.reinit(gpa, wasm.tag_imports.keys(), wasm.tag_imports.values());
    try wasm.flush_buffer.data_imports.reinit(gpa, wasm.data_imports.keys(), wasm.data_imports.values());
    try wasm.addZcuImports();

    return wasm.flush_buffer.finish(wasm) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to flush wasm: {s}", .{@errorName(e)}),
    };
}

fn defaultEntrySymbolName(
    preloaded_strings: *const PreloadedStrings,
    os_tag: std.Target.Os.Tag,
    wasi_exec_model: std.lang.WasiExecModel,
) String {
    return switch (wasi_exec_model) {
        .reactor => preloaded_strings._initialize,
        .command => switch (os_tag) {
            .wasip2 => preloaded_strings.@"wasi:cli/run@0.2.6#run",
            .wasip3 => preloaded_strings.@"wasi:cli/run@0.3.0#run",
            else => preloaded_strings._start,
        },
    };
}

pub fn internOptionalString(wasm: *Wasm, optional_bytes: ?[]const u8) Allocator.Error!OptionalString {
    const bytes = optional_bytes orelse return .none;
    const string = try internString(wasm, bytes);
    return string.toOptional();
}

pub fn internString(wasm: *Wasm, bytes: []const u8) Allocator.Error!String {
    assert(mem.findScalar(u8, bytes, 0) == null);
    wasm.string_bytes_lock.lock();
    defer wasm.string_bytes_lock.unlock();
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.string_table.getOrPutContextAdapted(
        gpa,
        @as([]const u8, bytes),
        @as(String.TableIndexAdapter, .{ .bytes = wasm.string_bytes.items }),
        @as(String.TableContext, .{ .bytes = wasm.string_bytes.items }),
    );
    if (gop.found_existing) return gop.key_ptr.*;

    try wasm.string_bytes.ensureUnusedCapacity(gpa, bytes.len + 1);
    const new_off: String = @fromBackingInt(@intCast(wasm.string_bytes.items.len));

    wasm.string_bytes.appendSliceAssumeCapacity(bytes);
    wasm.string_bytes.appendAssumeCapacity(0);

    gop.key_ptr.* = new_off;

    return new_off;
}

// TODO implement instead by appending to string_bytes
pub fn internStringFmt(wasm: *Wasm, comptime format: []const u8, args: anytype) Allocator.Error!String {
    var buffer: [32]u8 = undefined;
    const slice = std.mem.print(&buffer, format, args) catch unreachable;
    return internString(wasm, slice);
}

pub fn getExistingString(wasm: *const Wasm, bytes: []const u8) ?String {
    assert(mem.findScalar(u8, bytes, 0) == null);
    return wasm.string_table.getKeyAdapted(bytes, @as(String.TableIndexAdapter, .{
        .bytes = wasm.string_bytes.items,
    }));
}

pub fn internValtypeList(wasm: *Wasm, valtype_list: []const std.wasm.Valtype) Allocator.Error!ValtypeList {
    return .fromString(try internString(wasm, @ptrCast(valtype_list)));
}

pub fn getExistingValtypeList(wasm: *const Wasm, valtype_list: []const std.wasm.Valtype) ?ValtypeList {
    return .fromString(getExistingString(wasm, @ptrCast(valtype_list)) orelse return null);
}

pub fn addFuncType(wasm: *Wasm, ft: FunctionType) Allocator.Error!FunctionType.Index {
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.func_types.getOrPut(gpa, ft);
    return @fromBackingInt(@intCast(gop.index));
}

pub fn getExistingFuncType(wasm: *const Wasm, ft: FunctionType) ?FunctionType.Index {
    const index = wasm.func_types.getIndex(ft) orelse return null;
    return @fromBackingInt(@intCast(index));
}

pub fn getExistingFuncType2(wasm: *const Wasm, params: []const std.wasm.Valtype, returns: []const std.wasm.Valtype) FunctionType.Index {
    return getExistingFuncType(wasm, .{
        .params = getExistingValtypeList(wasm, params).?,
        .returns = getExistingValtypeList(wasm, returns).?,
    }).?;
}

pub fn internFunctionType(
    wasm: *Wasm,
    cc: std.lang.CallingConvention,
    params: []const InternPool.Index,
    return_type: Zcu.Type,
    is_var_args: bool,
) Allocator.Error!FunctionType.Index {
    try convertZcuFnType(wasm.base.comp, cc, params, return_type, is_var_args, &wasm.params_scratch, &wasm.returns_scratch);
    return wasm.addFuncType(.{
        .params = try wasm.internValtypeList(wasm.params_scratch.items),
        .returns = try wasm.internValtypeList(wasm.returns_scratch.items),
    });
}

/// The type of a function of the Zcu, which `internFunctionType` has added before.
pub fn zcuFunctionType(wasm: *Wasm, ty: InternPool.Index) FunctionType.Index {
    if (wasm.zcu_function_types.get(ty)) |index| return index;
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const fn_info = zcu.typeToFunc(.fromInterned(ty)).?;
    const index = wasm.getExistingFunctionType(
        fn_info.cc,
        fn_info.param_types.get(&zcu.intern_pool),
        .fromInterned(fn_info.return_type),
        fn_info.is_var_args,
    ).?;
    wasm.zcu_function_types.put(comp.gpa, ty, index) catch {}; // It is only slower without that.
    return index;
}

pub fn getExistingFunctionType(
    wasm: *Wasm,
    cc: std.lang.CallingConvention,
    params: []const InternPool.Index,
    return_type: Zcu.Type,
    is_var_args: bool,
) ?FunctionType.Index {
    convertZcuFnType(wasm.base.comp, cc, params, return_type, is_var_args, &wasm.params_scratch, &wasm.returns_scratch) catch |err| switch (err) {
        error.OutOfMemory => return null,
    };
    return wasm.getExistingFuncType(.{
        .params = wasm.getExistingValtypeList(wasm.params_scratch.items) orelse return null,
        .returns = wasm.getExistingValtypeList(wasm.returns_scratch.items) orelse return null,
    });
}

fn internIntrinsicType(
    wasm: *Wasm,
    params: []const InternPool.Index,
    return_type: Zcu.Type,
) Allocator.Error!FunctionType.Index {
    return wasm.internFunctionType(.{ .wasm_mvp = .{} }, params, return_type, false);
}

pub fn intrinsicFunctionType(wasm: *Wasm, intrinsic: Mir.Intrinsic) Allocator.Error!FunctionType.Index {
    return switch (intrinsic) {
        .__addhf3 => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__addtf3 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .__addxf3 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__bitreversedi2 => internIntrinsicType(wasm, &.{.u64_type}, .u64),
        .__bitreversesi2 => internIntrinsicType(wasm, &.{.u32_type}, .u32),
        .__bswapdi2 => internIntrinsicType(wasm, &.{.u64_type}, .u64),
        .__bswapsi2 => internIntrinsicType(wasm, &.{.u32_type}, .u32),
        .__ceilh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__ceilx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__cosh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__cosx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__divei5 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type }, .void),
        .__divhf3 => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__divtf3 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .__divti3 => internIntrinsicType(wasm, &.{ .i128_type, .i128_type }, .i128),
        .__divxf3 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__eqtf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__eqxf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__exp2h => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__exp2x => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__exph => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__expx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__extenddftf2 => internIntrinsicType(wasm, &.{.f64_type}, .f128),
        .__extenddfxf2 => internIntrinsicType(wasm, &.{.f64_type}, .f80),
        .__extendhfsf2 => internIntrinsicType(wasm, &.{.f16_type}, .f32),
        .__extendhftf2 => internIntrinsicType(wasm, &.{.f16_type}, .f128),
        .__extendhfxf2 => internIntrinsicType(wasm, &.{.f16_type}, .f80),
        .__extendsftf2 => internIntrinsicType(wasm, &.{.f32_type}, .f128),
        .__extendsfxf2 => internIntrinsicType(wasm, &.{.f32_type}, .f80),
        .__extendxftf2 => internIntrinsicType(wasm, &.{.f80_type}, .f128),
        .__fabsh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__fabsx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__fixdfdi => internIntrinsicType(wasm, &.{.f64_type}, .i64),
        .__fixdfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f64_type }, .void),
        .__fixdfsi => internIntrinsicType(wasm, &.{.f64_type}, .i32),
        .__fixdfti => internIntrinsicType(wasm, &.{.f64_type}, .i128),
        .__fixhfdi => internIntrinsicType(wasm, &.{.f16_type}, .i64),
        .__fixhfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f16_type }, .void),
        .__fixhfsi => internIntrinsicType(wasm, &.{.f16_type}, .i32),
        .__fixhfti => internIntrinsicType(wasm, &.{.f16_type}, .i128),
        .__fixsfdi => internIntrinsicType(wasm, &.{.f32_type}, .i64),
        .__fixsfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f32_type }, .void),
        .__fixsfsi => internIntrinsicType(wasm, &.{.f32_type}, .i32),
        .__fixsfti => internIntrinsicType(wasm, &.{.f32_type}, .i128),
        .__fixtfdi => internIntrinsicType(wasm, &.{.f128_type}, .i64),
        .__fixtfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f128_type }, .void),
        .__fixtfsi => internIntrinsicType(wasm, &.{.f128_type}, .i32),
        .__fixtfti => internIntrinsicType(wasm, &.{.f128_type}, .i128),
        .__fixunsdfdi => internIntrinsicType(wasm, &.{.f64_type}, .u64),
        .__fixunsdfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f64_type }, .void),
        .__fixunsdfsi => internIntrinsicType(wasm, &.{.f64_type}, .u32),
        .__fixunsdfti => internIntrinsicType(wasm, &.{.f64_type}, .u128),
        .__fixunshfdi => internIntrinsicType(wasm, &.{.f16_type}, .u64),
        .__fixunshfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f16_type }, .void),
        .__fixunshfsi => internIntrinsicType(wasm, &.{.f16_type}, .u32),
        .__fixunshfti => internIntrinsicType(wasm, &.{.f16_type}, .u128),
        .__fixunssfdi => internIntrinsicType(wasm, &.{.f32_type}, .u64),
        .__fixunssfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f32_type }, .void),
        .__fixunssfsi => internIntrinsicType(wasm, &.{.f32_type}, .u32),
        .__fixunssfti => internIntrinsicType(wasm, &.{.f32_type}, .u128),
        .__fixunstfdi => internIntrinsicType(wasm, &.{.f128_type}, .u64),
        .__fixunstfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f128_type }, .void),
        .__fixunstfsi => internIntrinsicType(wasm, &.{.f128_type}, .u32),
        .__fixunstfti => internIntrinsicType(wasm, &.{.f128_type}, .u128),
        .__fixunsxfdi => internIntrinsicType(wasm, &.{.f80_type}, .u64),
        .__fixunsxfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f80_type }, .void),
        .__fixunsxfsi => internIntrinsicType(wasm, &.{.f80_type}, .u32),
        .__fixunsxfti => internIntrinsicType(wasm, &.{.f80_type}, .u128),
        .__fixxfdi => internIntrinsicType(wasm, &.{.f80_type}, .i64),
        .__fixxfei => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .f80_type }, .void),
        .__fixxfsi => internIntrinsicType(wasm, &.{.f80_type}, .i32),
        .__fixxfti => internIntrinsicType(wasm, &.{.f80_type}, .i128),
        .__floatdidf => internIntrinsicType(wasm, &.{.i64_type}, .f64),
        .__floatdihf => internIntrinsicType(wasm, &.{.i64_type}, .f16),
        .__floatdisf => internIntrinsicType(wasm, &.{.i64_type}, .f32),
        .__floatditf => internIntrinsicType(wasm, &.{.i64_type}, .f128),
        .__floatdixf => internIntrinsicType(wasm, &.{.i64_type}, .f80),
        .__floateidf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f64),
        .__floateihf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f16),
        .__floateisf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f32),
        .__floateitf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f128),
        .__floateixf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f80),
        .__floatsidf => internIntrinsicType(wasm, &.{.i32_type}, .f64),
        .__floatsihf => internIntrinsicType(wasm, &.{.i32_type}, .f16),
        .__floatsisf => internIntrinsicType(wasm, &.{.i32_type}, .f32),
        .__floatsitf => internIntrinsicType(wasm, &.{.i32_type}, .f128),
        .__floatsixf => internIntrinsicType(wasm, &.{.i32_type}, .f80),
        .__floattidf => internIntrinsicType(wasm, &.{.i128_type}, .f64),
        .__floattihf => internIntrinsicType(wasm, &.{.i128_type}, .f16),
        .__floattisf => internIntrinsicType(wasm, &.{.i128_type}, .f32),
        .__floattitf => internIntrinsicType(wasm, &.{.i128_type}, .f128),
        .__floattixf => internIntrinsicType(wasm, &.{.i128_type}, .f80),
        .__floatundidf => internIntrinsicType(wasm, &.{.u64_type}, .f64),
        .__floatundihf => internIntrinsicType(wasm, &.{.u64_type}, .f16),
        .__floatundisf => internIntrinsicType(wasm, &.{.u64_type}, .f32),
        .__floatunditf => internIntrinsicType(wasm, &.{.u64_type}, .f128),
        .__floatundixf => internIntrinsicType(wasm, &.{.u64_type}, .f80),
        .__floatuneidf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f64),
        .__floatuneihf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f16),
        .__floatuneisf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f32),
        .__floatuneitf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f128),
        .__floatuneixf => internIntrinsicType(wasm, &.{ .usize_type, .usize_type }, .f80),
        .__floatunsidf => internIntrinsicType(wasm, &.{.u32_type}, .f64),
        .__floatunsihf => internIntrinsicType(wasm, &.{.u32_type}, .f16),
        .__floatunsisf => internIntrinsicType(wasm, &.{.u32_type}, .f32),
        .__floatunsitf => internIntrinsicType(wasm, &.{.u32_type}, .f128),
        .__floatunsixf => internIntrinsicType(wasm, &.{.u32_type}, .f80),
        .__floatuntidf => internIntrinsicType(wasm, &.{.u128_type}, .f64),
        .__floatuntihf => internIntrinsicType(wasm, &.{.u128_type}, .f16),
        .__floatuntisf => internIntrinsicType(wasm, &.{.u128_type}, .f32),
        .__floatuntitf => internIntrinsicType(wasm, &.{.u128_type}, .f128),
        .__floatuntixf => internIntrinsicType(wasm, &.{.u128_type}, .f80),
        .__floorh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__floorx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__fmah => internIntrinsicType(wasm, &.{ .f16_type, .f16_type, .f16_type }, .f16),
        .__fmax => internIntrinsicType(wasm, &.{ .f80_type, .f80_type, .f80_type }, .f80),
        .__fmaxh => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__fmaxx => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__fminh => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__fminx => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__fmodh => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__fmodx => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__getf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__gexf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__gttf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__gtxf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__letf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__lexf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__log10h => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__log10x => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__log2h => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__log2x => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__logh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__logx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__lttf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__ltxf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__modei5 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type }, .void),
        .__modti3 => internIntrinsicType(wasm, &.{ .i128_type, .i128_type }, .i128),
        .__mulhf3 => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__mulodi4 => internIntrinsicType(wasm, &.{ .i64_type, .i64_type, .usize_type }, .i64),
        .__muloti4 => internIntrinsicType(wasm, &.{ .i128_type, .i128_type, .usize_type }, .i128),
        .__multf3 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .__mulxf3 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__netf2 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .bool),
        .__nexf2 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .bool),
        .__roundh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__roundx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__sinh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__sinx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__sqrth => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__sqrtx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__subhf3 => internIntrinsicType(wasm, &.{ .f16_type, .f16_type }, .f16),
        .__subtf3 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .__subxf3 => internIntrinsicType(wasm, &.{ .f80_type, .f80_type }, .f80),
        .__tanh => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__tanx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__trunch => internIntrinsicType(wasm, &.{.f16_type}, .f16),
        .__truncsfhf2 => internIntrinsicType(wasm, &.{.f32_type}, .f16),
        .__trunctfdf2 => internIntrinsicType(wasm, &.{.f128_type}, .f64),
        .__trunctfhf2 => internIntrinsicType(wasm, &.{.f128_type}, .f16),
        .__trunctfsf2 => internIntrinsicType(wasm, &.{.f128_type}, .f32),
        .__trunctfxf2 => internIntrinsicType(wasm, &.{.f128_type}, .f80),
        .__truncx => internIntrinsicType(wasm, &.{.f80_type}, .f80),
        .__truncxfdf2 => internIntrinsicType(wasm, &.{.f80_type}, .f64),
        .__truncxfhf2 => internIntrinsicType(wasm, &.{.f80_type}, .f16),
        .__truncxfsf2 => internIntrinsicType(wasm, &.{.f80_type}, .f32),
        .__udivei5 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type }, .void),
        .__udivti3 => internIntrinsicType(wasm, &.{ .u128_type, .u128_type }, .u128),
        .__umodei5 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type }, .void),
        .__umodti3 => internIntrinsicType(wasm, &.{ .u128_type, .u128_type }, .u128),
        .ceilf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .cos => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .cosf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .cosf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .exp => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .exp2 => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .exp2f => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .exp2f128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .expf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .expf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .fabsf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .floorf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .fma => internIntrinsicType(wasm, &.{ .f64_type, .f64_type, .f64_type }, .f64),
        .fmaf => internIntrinsicType(wasm, &.{ .f32_type, .f32_type, .f32_type }, .f32),
        .fmaf128 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type, .f128_type }, .f128),
        .fmaxf128 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .fminf128 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .fmod => internIntrinsicType(wasm, &.{ .f64_type, .f64_type }, .f64),
        .fmodf => internIntrinsicType(wasm, &.{ .f32_type, .f32_type }, .f32),
        .fmodf128 => internIntrinsicType(wasm, &.{ .f128_type, .f128_type }, .f128),
        .log => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .log10 => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .log10f => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .log10f128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .log2 => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .log2f => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .log2f128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .logf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .logf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .round => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .roundf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .roundf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .sin => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .sinf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .sinf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .sqrtf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .tan => internIntrinsicType(wasm, &.{.f64_type}, .f64),
        .tanf => internIntrinsicType(wasm, &.{.f32_type}, .f32),
        .tanf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .truncf128 => internIntrinsicType(wasm, &.{.f128_type}, .f128),
        .memcpy => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type }, .usize),
        .memmove => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type }, .usize),
        .memset => internIntrinsicType(wasm, &.{ .usize_type, .i32_type, .usize_type }, .usize),
        .__addo_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .bool_type, .u16_type }, .bool),
        .__subo_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .bool_type, .u16_type }, .bool),
        .__cmp_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .bool_type, .u16_type }, .i8),
        .__and_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .u16_type }, .void),
        .__or_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .u16_type }, .void),
        .__xor_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .u16_type }, .void),
        .__not_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .bool_type, .u16_type }, .void),
        .__shlo_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .u16_type, .bool_type, .u16_type }, .bool),
        .__shr_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .u16_type, .bool_type, .u16_type }, .void),
        .__clz_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .u16_type }, .u16),
        .__ctz_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .u16_type }, .u16),
        .__popcount_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .u16_type }, .u16),
        .__bitreverse_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .bool_type, .u16_type }, .void),
        .__byteswap_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .bool_type, .u16_type }, .void),
        .__mulo_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .usize_type, .bool_type, .u16_type }, .bool),
        .__abs_limb64 => internIntrinsicType(wasm, &.{ .usize_type, .usize_type, .u16_type }, .void),
    };
}

pub fn addExpr(wasm: *Wasm, bytes: []const u8) Allocator.Error!Expr {
    const gpa = wasm.base.comp.gpa;
    // We can't use string table deduplication here since these expressions can
    // have null bytes in them however it may be interesting to explore since
    // it is likely for globals to share initialization values. Then again
    // there may not be very many globals in total.
    try wasm.object_payloads.appendSlice(gpa, bytes);
    return @fromBackingInt(@intCast(wasm.object_payloads.items.len - bytes.len));
}

pub fn addObjectPayload(wasm: *Wasm, bytes: []const u8) Allocator.Error!ObjectPayload {
    const gpa = wasm.base.comp.gpa;
    try wasm.object_payloads.appendSlice(gpa, bytes);
    return .{
        .off = @fromBackingInt(@intCast(wasm.object_payloads.items.len - bytes.len)),
        .len = @intCast(bytes.len),
    };
}

/// The addend of a relocation in an object file that points `offset` bytes past a symbol. For a
/// 32-bit address it has 32 bits and a sign, so an offset of 2 GiB or more wraps around.
pub fn relocAddend(wasm: *const Wasm, offset: u64) i64 {
    return switch (wasm.pointerSize()) {
        4 => @as(i32, @bitCast(@as(u32, @truncate(offset)))),
        8 => @bitCast(offset),
        else => unreachable,
    };
}

pub fn addNavReloc(
    wasm: *Wasm,
    reloc_offset: usize,
    nav_index: InternPool.Nav.Index,
    nav_ty: Zcu.Type,
    addend: u64,
) !void {
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const gpa = comp.gpa;

    const is_obj = wasm.base.isRelocatable();

    if (nav_ty.zigTypeTag(zcu) == .@"fn") {
        const gop = try wasm.zcu_indirect_function_set.getOrPut(gpa, nav_index);
        if (!gop.found_existing) gop.value_ptr.* = {};
        if (is_obj) {
            assert(addend == 0);
            try wasm.zcu_relocations.append(gpa, .{
                .offset = @intCast(reloc_offset),
                .pointee = .{ .function_nav = nav_index },
                .tag = switch (wasm.pointerSize()) {
                    4 => .table_index_i32,
                    8 => .table_index_i64,
                    else => unreachable,
                },
                .addend = 0,
            });
        } else {
            try wasm.func_table_fixups.append(gpa, .{
                .nav_index = nav_index,
                .offset = @intCast(reloc_offset),
            });
        }
    } else {
        if (is_obj) {
            if (ip.getNav(nav_index).getExtern(ip) == null) _ = try wasm.refNavObj(nav_index);
            try wasm.zcu_relocations.append(gpa, .{
                .offset = @intCast(reloc_offset),
                .pointee = .{ .data_nav = nav_index },
                .tag = switch (wasm.pointerSize()) {
                    4 => .memory_addr_i32,
                    8 => .memory_addr_i64,
                    else => unreachable,
                },
                .addend = wasm.relocAddend(addend),
            });
        } else {
            try wasm.nav_fixups.ensureUnusedCapacity(gpa, 1);
            wasm.nav_fixups.appendAssumeCapacity(.{
                .nav_index = nav_index,
                .offset = @intCast(reloc_offset),
                .addend = addend,
            });
        }
    }
}

pub fn addUavReloc(
    wasm: *Wasm,
    reloc_offset: usize,
    uav_val: InternPool.Index,
    orig_ptr_ty: InternPool.Index,
    addend: u64,
) !void {
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const gpa = comp.gpa;

    @"align": {
        const ptr_type = ip.indexToKey(orig_ptr_ty).ptr_type;
        const this_align = ptr_type.flags.alignment;
        if (this_align == .none) break :@"align";
        const abi_align = Zcu.Type.fromInterned(ptr_type.child).abiAlignment(zcu);
        if (this_align.compare(.lte, abi_align)) break :@"align";
        const gop = try wasm.overaligned_uavs.getOrPut(gpa, uav_val);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.maxStrict(this_align) else this_align;
    }

    const uav_index = try wasm.refUav(uav_val);
    if (wasm.base.isRelocatable()) {
        try wasm.zcu_relocations.append(gpa, .{
            .offset = @intCast(reloc_offset),
            .pointee = .{ .data_uav = uav_val },
            .tag = switch (wasm.pointerSize()) {
                4 => .memory_addr_i32,
                8 => .memory_addr_i64,
                else => unreachable,
            },
            .addend = wasm.relocAddend(addend),
        });
    } else {
        try wasm.uav_fixups.append(gpa, .{
            .uavs_exe_index = @fromBackingInt(uav_index),
            .offset = @intCast(reloc_offset),
            .addend = addend,
        });
    }
}

/// Adds a use of `uav_val`, and returns its index in `uavs_obj` or `uavs_exe`. If its data has to be
/// lowered, the caller does that later with `ZcuDataStarts`, to avoid recursion.
fn refUav(wasm: *Wasm, uav_val: InternPool.Index) Allocator.Error!u32 {
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const gpa = comp.gpa;
    const index: usize, const found_existing: bool, const generation: *u32 = if (wasm.base.isRelocatable()) ref: {
        const gop = try wasm.uavs_obj.getOrPut(gpa, uav_val);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .code = undefined,
            .relocs = undefined,
            .generation = zcu.generation,
        };
        break :ref .{ gop.index, gop.found_existing, &gop.value_ptr.generation };
    } else ref: {
        const gop = try wasm.uavs_exe.getOrPut(gpa, uav_val);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .code = undefined,
            .count = 0,
            .generation = zcu.generation,
        };
        gop.value_ptr.count += 1;
        break :ref .{ gop.index, gop.found_existing, &gop.value_ptr.generation };
    };
    // A type layout may have changed since an earlier update. Everything which uses this UAV depends
    // on the same layouts, so if one did change then we are certain to get here.
    if (found_existing and generation.* != zcu.generation) {
        if (zcu.layout_changes.affect(comp.io, &zcu.intern_pool, uav_val, generation.*)) {
            try wasm.outdated_uavs.append(gpa, @intCast(index));
        }
        generation.* = zcu.generation;
    }
    return @intCast(index);
}

pub fn refNavObj(wasm: *Wasm, nav_index: InternPool.Nav.Index) !NavsObjIndex {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    assert(wasm.base.isRelocatable());
    const gop = try wasm.navs_obj.getOrPut(gpa, nav_index);
    if (!gop.found_existing) gop.value_ptr.* = .{
        // Lowering the value is delayed to avoid recursion.
        .code = undefined,
        .relocs = undefined,
        .generation = undefined,
    };
    return @fromBackingInt(@intCast(gop.index));
}

pub fn refNavExe(wasm: *Wasm, nav_index: InternPool.Nav.Index) !NavsExeIndex {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    assert(!wasm.base.isRelocatable());
    const gop = try wasm.navs_exe.getOrPut(gpa, nav_index);
    if (gop.found_existing) {
        gop.value_ptr.count += 1;
    } else {
        gop.value_ptr.* = .{
            // Lowering the value is delayed to avoid recursion.
            .code = undefined,
            .count = 0,
            .generation = undefined,
        };
    }
    return @fromBackingInt(@intCast(gop.index));
}

/// Asserts it is called after `Flush.data_segments` is fully populated and sorted.
pub fn uavAddr(wasm: *const Wasm, ip_index: InternPool.Index) u64 {
    assert(wasm.flush_buffer.memory_layout_finished);
    assert(!wasm.base.isRelocatable());
    const uav_index: UavsExeIndex = @fromBackingInt(@intCast(wasm.uavs_exe.getIndex(ip_index).?));
    const ds_id: DataSegmentId = .pack(wasm, .{ .uav_exe = uav_index });
    return wasm.flush_buffer.data_segments.get(ds_id).?;
}

pub fn syntheticDataAddr(wasm: *const Wasm, resolution: ObjectDataImport.Resolution) ?u64 {
    const virtual_addrs = wasm.flush_buffer.virtual_addrs;
    return switch (resolution.unpack(wasm)) {
        .__data_end => virtual_addrs.data_end,
        // Any address that is unique to the module will do. `wasm-ld` uses the same one.
        .__dso_handle => virtual_addrs.global_base,
        .__global_base => virtual_addrs.global_base,
        .__heap_base => virtual_addrs.heap_base,
        .__heap_end => virtual_addrs.heap_end,
        // Code that is not position-independent can add them too.
        .__memory_base => 0,
        .__table_base => wasm.functionTableBase(),
        .__stack_high => virtual_addrs.stack_pointer,
        .__stack_low => virtual_addrs.stack_low,
        .__wasm_first_page_end => virtual_addrs.wasm_first_page_end,
        .section_bound => |i| wasm.section_bounds.values()[@backingInt(i)].addr,
        else => null,
    };
}

/// Asserts it is called after `Flush.data_segments` is fully populated and sorted.
pub fn navTlsOffset(wasm: *const Wasm, nav_index: InternPool.Nav.Index) u64 {
    return wasm.tlsOffset(wasm.navAddr(nav_index));
}

/// The offset from `__tls_base`. Without shared memory, that is the start of the thread-local data,
/// or zero if there is none. So then this is also right for data that is not thread-local.
pub fn tlsOffset(wasm: *const Wasm, addr: u64) u64 {
    const tls_start_addr = if (wasm.base.comp.config.shared_memory)
        wasm.flush_buffer.data_segments.values()[0]
    else
        wasm.flush_buffer.virtual_addrs.tls_base orelse 0;
    return addr -% tls_start_addr;
}

/// Asserts it is called after `Flush.data_segments` is fully populated and sorted.
pub fn navAddr(wasm: *const Wasm, nav_index: InternPool.Nav.Index) u64 {
    assert(wasm.flush_buffer.memory_layout_finished);
    const comp = wasm.base.comp;
    assert(!wasm.base.isRelocatable());
    if (wasm.navs_exe.getIndex(nav_index)) |i| {
        const navs_exe_index: NavsExeIndex = @fromBackingInt(@intCast(i));
        log.debug("navAddr {s} {}", .{ navs_exe_index.name(wasm), nav_index });
        const ds_id: DataSegmentId = .pack(wasm, .{ .nav_exe = navs_exe_index });
        return wasm.flush_buffer.data_segments.get(ds_id) orelse {
            // Only data of an earlier update can refer to it.
            assert(wasm.isInArraySection(nav_index));
            return 0;
        };
    }
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    switch (ip.indexToKey(ip.getNav(nav_index).resolved.?.value)) {
        .@"extern" => |ext| if (wasm.getExistingString(ext.name.toSlice(ip))) |symbol_name| {
            // Only data that nothing uses can refer to it.
            if (!wasm.zcu_externs.contains(ext.owner_nav)) return 0;
            if (wasm.dataResolutionByName(symbol_name)) |resolution| {
                if (wasm.syntheticDataAddr(resolution)) |addr| return addr;
                const data_loc = resolution.dataLoc(wasm);
                return wasm.flush_buffer.dataLocAddress(data_loc).?;
            }
            if (ObjectDataImport.Resolution.fromSyntheticName(wasm, symbol_name)) |resolution| {
                return wasm.syntheticDataAddr(resolution).?;
            }
        },
        else => {},
    }
    // Otherwise it's a zero bit type; any address will do.
    return 0;
}

/// Asserts it is called after `Flush.data_segments` is fully populated and sorted.
pub fn errorNameTableAddr(wasm: *Wasm) u64 {
    assert(wasm.flush_buffer.memory_layout_finished);
    assert(!wasm.base.isRelocatable());
    return wasm.flush_buffer.data_segments.get(.__zig_error_name_table).?;
}

pub fn tagIndexTableAddr(wasm: *Wasm, ip_index: InternPool.Index) u64 {
    assert(wasm.flush_buffer.memory_layout_finished);
    assert(!wasm.base.isRelocatable());
    const f = &wasm.flush_buffer;
    const table_base_addr = f.data_segments.get(.__zig_tag_name_table).?;
    return table_base_addr + wasm.tagIndexTableOffset(ip_index);
}

pub fn tagIndexTableOffset(wasm: *const Wasm, ip_index: InternPool.Index) u32 {
    const table_index = wasm.flush_buffer.enum_tag_name_table.get(ip_index).?;
    return table_index * wasm.pointerSize() * 2;
}

fn convertZcuFnType(
    comp: *Compilation,
    cc: std.lang.CallingConvention,
    params: []const InternPool.Index,
    return_type: Zcu.Type,
    is_var_args: bool,
    params_buffer: *std.ArrayList(std.wasm.Valtype),
    returns_buffer: *std.ArrayList(std.wasm.Valtype),
) Allocator.Error!void {
    params_buffer.clearRetainingCapacity();
    returns_buffer.clearRetainingCapacity();

    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const target = &zcu.common_target;
    const ptr_valtype: std.wasm.Valtype = switch (target.cpu.arch) {
        .wasm32 => .i32,
        .wasm64 => .i64,
        else => unreachable,
    };

    if (CodeGen.firstParamSRet(cc, return_type, zcu, target)) {
        try params_buffer.append(gpa, ptr_valtype);
    } else if (return_type.hasRuntimeBits(zcu)) {
        if (cc == .wasm_mvp) {
            switch (abi.classifyType(return_type, zcu, target)) {
                .direct => |scalar_type| {
                    try returns_buffer.append(gpa, CodeGen.typeToValtype(scalar_type, zcu, target));
                },
                .small_vector, .bool_vector => try returns_buffer.append(gpa, .v128),
                .double_i64, .indirect => unreachable,
                .unrolled => |vector| {
                    assert(vector.len == 1);
                    try returns_buffer.append(gpa, CodeGen.typeToValtype(vector.elem_type, zcu, target));
                },
            }
        } else if (cc == .wasm_multivalue) {
            switch (abi.classifyReturnMultiValue(return_type, zcu, target)) {
                .direct => |scalar_type| {
                    try returns_buffer.append(gpa, CodeGen.typeToValtype(scalar_type, zcu, target));
                },
                .small_vector, .bool_vector => try returns_buffer.append(gpa, .v128),
                .fields => |fields| {
                    for (fields.items[0..fields.len]) |field| {
                        try returns_buffer.append(gpa, CodeGen.typeToValtype(field.ty, zcu, target));
                    }
                },
                .indirect => unreachable,
                .unrolled => |vector| try returns_buffer.appendNTimes(
                    gpa,
                    CodeGen.typeToValtype(vector.elem_type, zcu, target),
                    vector.len,
                ),
            }
        } else if (cc == .auto) {
            switch (CodeGen.classifyAutoReturn(return_type, zcu, target)) {
                .scalar => try returns_buffer.append(gpa, CodeGen.typeToValtype(return_type, zcu, target)),
                .one_field => |f| try returns_buffer.append(gpa, CodeGen.typeToValtype(f.ty, zcu, target)),
                inline .two_fields, .three_fields, .four_fields => |fields| {
                    for (fields) |field| {
                        try returns_buffer.append(gpa, CodeGen.typeToValtype(field.ty, zcu, target));
                    }
                },
                .sret => unreachable,
            }
        } else {
            try returns_buffer.append(gpa, CodeGen.typeToValtype(return_type, zcu, target));
        }
    } else if (return_type.isError(zcu)) {
        try returns_buffer.append(gpa, .i32);
    }

    // param types
    for (params) |param_type_ip| {
        const param_type = Zcu.Type.fromInterned(param_type_ip);
        if (!param_type.hasRuntimeBits(zcu)) continue;

        switch (cc) {
            .wasm_mvp => {
                switch (abi.classifyType(param_type, zcu, target)) {
                    .direct => |scalar_type| {
                        try params_buffer.append(gpa, CodeGen.typeToValtype(scalar_type, zcu, target));
                    },
                    .small_vector, .bool_vector => try params_buffer.append(gpa, .v128),
                    .double_i64 => {
                        try params_buffer.append(gpa, .i64);
                        try params_buffer.append(gpa, .i64);
                    },
                    .indirect => {
                        try params_buffer.append(gpa, CodeGen.typeToValtype(param_type, zcu, target));
                    },
                    .unrolled => |vector| {
                        for (0..vector.len) |_| {
                            try params_buffer.append(gpa, CodeGen.typeToValtype(vector.elem_type, zcu, target));
                        }
                    },
                }
            },
            .wasm_multivalue => {
                switch (abi.classifyParamMultiValue(param_type, zcu, target)) {
                    .direct => |scalar_type| {
                        try params_buffer.append(gpa, CodeGen.typeToValtype(scalar_type, zcu, target));
                    },
                    .small_vector, .bool_vector => try params_buffer.append(gpa, .v128),
                    .double_i64 => {
                        try params_buffer.append(gpa, .i64);
                        try params_buffer.append(gpa, .i64);
                    },
                    .fields => |fields| {
                        for (fields.items[0..fields.len]) |f| {
                            try params_buffer.append(gpa, CodeGen.typeToValtype(f.ty, zcu, target));
                        }
                    },
                    .indirect => {
                        try params_buffer.append(gpa, CodeGen.typeToValtype(param_type, zcu, target));
                    },
                    .unrolled => |vector| {
                        for (0..vector.len) |_| {
                            try params_buffer.append(gpa, CodeGen.typeToValtype(vector.elem_type, zcu, target));
                        }
                    },
                }
            },
            .auto => {
                switch (CodeGen.classifyAutoParam(param_type, zcu, target)) {
                    .scalars => |sc| {
                        for (sc.fields[0..sc.len]) |f| {
                            try params_buffer.append(gpa, CodeGen.typeToValtype(f.ty, zcu, target));
                        }
                    },
                    .by_ref => try params_buffer.append(gpa, CodeGen.typeToValtype(param_type, zcu, target)),
                }
            },
            else => try params_buffer.append(gpa, CodeGen.typeToValtype(param_type, zcu, target)),
        }
    }

    if (is_var_args) {
        try params_buffer.append(gpa, ptr_valtype);
    }
}

pub fn isBss(wasm: *const Wasm, optional_name: OptionalString) bool {
    const s = optional_name.slice(wasm) orelse return false;
    return mem.eql(u8, s, ".bss") or mem.startsWith(u8, s, ".bss.");
}

/// After this function is called, there may be additional entries in
/// `Wasm.uavs_obj`, `Wasm.uavs_exe`, `Wasm.navs_obj`, and `Wasm.navs_exe`
/// which have uninitialized code and relocations. This function is
/// non-recursive, so callers must coordinate additional calls to populate
/// those entries.
fn lowerZcuData(wasm: *Wasm, pt: Zcu.PerThread, ip_index: InternPool.Index) !ZcuDataObj {
    const code_start: u32 = @intCast(wasm.string_bytes.items.len);
    const relocs_start: u32 = @intCast(wasm.zcu_relocations.len);
    const uav_fixups_start: u32 = @intCast(wasm.uav_fixups.items.len);
    const nav_fixups_start: u32 = @intCast(wasm.nav_fixups.items.len);
    const func_table_fixups_start: u32 = @intCast(wasm.func_table_fixups.items.len);
    wasm.string_bytes_lock.lock();

    {
        var aw: std.Io.Writer.Allocating = .fromArrayList(wasm.base.comp.gpa, &wasm.string_bytes);
        defer wasm.string_bytes = aw.toArrayList();
        codegen.generateSymbol(&wasm.base, pt, .fromInterned(ip_index), &aw.writer, .none) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
    }

    const code_len: u32 = @intCast(wasm.string_bytes.items.len - code_start);
    const relocs_len: u32 = @intCast(wasm.zcu_relocations.len - relocs_start);
    const any_fixups =
        relocs_len != 0 or
        uav_fixups_start != wasm.uav_fixups.items.len or
        nav_fixups_start != wasm.nav_fixups.items.len or
        func_table_fixups_start != wasm.func_table_fixups.items.len;
    wasm.string_bytes_lock.unlock();

    const naive_code: DataPayload = .{
        .off = @fromBackingInt(@intCast(code_start)),
        .len = code_len,
    };

    // Only nonzero init values need to take up space in the output.
    // If any fixups are present, we still need the string bytes allocated since
    // that is the staging area for the fixups.
    const code: DataPayload = if (!any_fixups and std.mem.allEqual(u8, naive_code.slice(wasm), 0)) c: {
        wasm.string_bytes.shrinkRetainingCapacity(code_start);
        // Indicate empty by making off and len the same value, however, still
        // transmit the data size by using the size as that value.
        break :c .{
            .off = .none,
            .len = naive_code.len,
        };
    } else c: {
        wasm.zcu_passive_inits = wasm.zcu_passive_inits or wasm.hasPassiveData();
        break :c naive_code;
    };

    return .{
        .code = code,
        .relocs = .{
            .off = relocs_start,
            .len = relocs_len,
        },
        .generation = undefined,
    };
}

fn pointerAlignment(wasm: *const Wasm) Alignment {
    const target = &wasm.base.comp.root_mod.resolved_target.result;
    return switch (target.cpu.arch) {
        .wasm32 => .@"4",
        .wasm64 => .@"8",
        else => unreachable,
    };
}

pub fn pointerSize(wasm: *const Wasm) u32 {
    const target = &wasm.base.comp.root_mod.resolved_target.result;
    return switch (target.cpu.arch) {
        .wasm32 => 4,
        .wasm64 => 8,
        else => unreachable,
    };
}

fn addZcuImportReserved(wasm: *Wasm, nav_index: InternPool.Nav.Index, symbol_name: String) ZcuImportIndex {
    const gop = wasm.imports.getOrPutAssumeCapacity(nav_index);
    gop.value_ptr.* = symbol_name;
    return @fromBackingInt(@intCast(gop.index));
}

fn resolveFunctionSynthetic(
    wasm: *Wasm,
    import: *FunctionImport,
    res: FunctionImport.Resolution,
    params: []const std.wasm.Valtype,
    returns: []const std.wasm.Valtype,
) link.Error!void {
    import.resolution = res;
    wasm.functions.putAssumeCapacity(res, {});
    // This is not only used for type-checking but also ensures the function
    // type index is interned so that it is guaranteed to exist during `flush`.
    const correct_func_type = try addFuncType(wasm, .{
        .params = try internValtypeList(wasm, params),
        .returns = try internValtypeList(wasm, returns),
    });
    if (import.type != correct_func_type) {
        const diags = &wasm.base.comp.link_diags;
        return import.source_location.fail(diags, "synthetic function {s} {f} imported with incorrect signature {f}", .{
            @tagName(res), correct_func_type.fmt(wasm), import.type.fmt(wasm),
        });
    }
}

pub fn addFunction(
    wasm: *Wasm,
    resolution: FunctionImport.Resolution,
    params: []const std.wasm.Valtype,
    returns: []const std.wasm.Valtype,
) Allocator.Error!void {
    try wasm.functions.put(wasm.base.comp.gpa, resolution, {});
    _ = try wasm.addFuncType(.{
        .params = try wasm.internValtypeList(params),
        .returns = try wasm.internValtypeList(returns),
    });
}

test "exportSyntheticObjectGlobals and appendGlobalExportUnique export __stack_pointer and __heap_base without duplicates" {
    const gpa = std.testing.allocator;
    const sp_name: String = @fromBackingInt(1);
    const hb_name: String = @fromBackingInt(2);

    var preloaded: PreloadedStrings = undefined;
    inline for (@typeInfo(PreloadedStrings).@"struct".field_names) |field_name| {
        @field(preloaded, field_name) = @fromBackingInt(100);
    }
    preloaded.__stack_pointer = sp_name;
    preloaded.__heap_base = hb_name;

    var wasm: Wasm = .{
        .base = undefined,
        .string_bytes = .empty,
        .string_table = .empty,
        .entry_name = .none,
        .import_symbols = false,
        .export_symbol_names = &.{},
        .global_base = null,
        .initial_memory = null,
        .max_memory = null,
        .import_table = false,
        .export_table = false,
        .growable_table = false,
        .options = .{},
        .table_base = null,
        .name = "test.wasm",
        .object_host_name = .none,
        .thin_member_arena = .init(gpa),
        .dump_argv_list = .empty,
        .preloaded_strings = preloaded,
    };
    defer wasm.global_exports.deinit(gpa);
    defer wasm.globals.deinit(gpa);
    defer wasm.object_global_imports.deinit(gpa);
    defer wasm.flush_buffer.missing_exports.deinit(gpa);

    try wasm.globals.put(gpa, .__stack_pointer, {});
    try wasm.object_global_imports.put(gpa, sp_name, .{
        .source_location = undefined,
        .module_name = .none,
        .name = sp_name,
        .flags = .{ .exported = true },
        .resolution = .__stack_pointer,
    });
    try wasm.object_global_imports.put(gpa, hb_name, .{
        .source_location = undefined,
        .module_name = .none,
        .name = hb_name,
        .flags = .{ .exported = true },
        .resolution = .unresolved,
    });
    try wasm.flush_buffer.missing_exports.put(gpa, sp_name, {});
    try wasm.flush_buffer.missing_exports.put(gpa, hb_name, {});

    try wasm.exportSyntheticObjectGlobals(gpa, &wasm.flush_buffer.missing_exports);

    // Duplicate appendGlobalExportUnique calls must not create duplicate export entries.
    try wasm.appendGlobalExportUnique(gpa, .{
        .name = sp_name,
        .resolution = .__stack_pointer,
    });

    try std.testing.expectEqual(@as(usize, 0), wasm.flush_buffer.missing_exports.entries.len);
    try std.testing.expectEqual(@as(usize, 2), wasm.global_exports.items.len);
    try std.testing.expectEqual(sp_name, wasm.global_exports.items[0].name);
    try std.testing.expectEqual(.__stack_pointer, wasm.global_exports.items[0].resolution);
    try std.testing.expectEqual(hb_name, wasm.global_exports.items[1].name);
    try std.testing.expectEqual(.__heap_base, wasm.global_exports.items[1].resolution);
}

test "shouldExportStackPointerForConfig" {
    try std.testing.expect(shouldExportStackPointerForConfig(.Exe, .static, true, .command, .freestanding));
    try std.testing.expect(shouldExportStackPointerForConfig(.Exe, .static, false, .reactor, .wasi));
    try std.testing.expect(shouldExportStackPointerForConfig(.Exe, .static, false, .reactor, .wasip2));
    try std.testing.expect(shouldExportStackPointerForConfig(.Lib, .dynamic, false, .command, .wasi));
    try std.testing.expect(shouldExportStackPointerForConfig(.Exe, .static, false, .command, .wasip3));

    try std.testing.expect(!shouldExportStackPointerForConfig(.Exe, .static, false, .command, .freestanding));
    try std.testing.expect(!shouldExportStackPointerForConfig(.Exe, .static, false, .command, .wasi));
    try std.testing.expect(!shouldExportStackPointerForConfig(.Exe, .static, false, .command, .wasip2));
    try std.testing.expect(!shouldExportStackPointerForConfig(.Obj, .static, true, .reactor, .wasip3));
    try std.testing.expect(!shouldExportStackPointerForConfig(.Lib, .static, true, .reactor, .wasip3));
}

test "shouldExportTableForConfig" {
    try std.testing.expect(shouldExportTableForConfig(.Exe, .static, false, false, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Exe, .static, true, false, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Lib, .dynamic, false, false, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Exe, .static, false, true, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Obj, .static, false, false, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Lib, .static, false, false, .wasip3));
    try std.testing.expect(!shouldExportTableForConfig(.Exe, .static, false, false, .wasip2));
    try std.testing.expect(!shouldExportTableForConfig(.Exe, .static, false, false, .wasi));
}

test {
    _ = Archive;
    _ = Object;
}
