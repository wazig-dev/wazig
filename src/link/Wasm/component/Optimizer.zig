//! WebAssembly module optimizer.
//!
//! Performs deterministic intrafunction optimizations (constant folding,
//! control-flow simplification, dead-code elimination) and module-level
//! dead-function removal with function index remapping.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("core_types.zig");
const Mod = @import("Module.zig");
const leb128 = @import("leb128.zig");
const instr = @import("binary/instr.zig");
const reader = @import("binary/reader.zig");
const shortener = @import("binary/shorten.zig");
const writer = @import("binary/writer.zig");

pub const CustomSectionPolicy = enum {
    reject,
    strip,
    preserve,
};

pub const OptimizeMode = enum {
    small,
    fast,
};

pub const Options = struct {
    custom_sections: CustomSectionPolicy = .reject,
    optimize_mode: OptimizeMode = .small,
    /// To optimize several functions at once. The result does not depend on it, but the allocator
    /// has to be thread-safe.
    io: ?std.Io = null,
    /// Makes it faster to optimize a module again after a small change. The result does not depend on it.
    cache: ?*Cache = null,
    /// For each function that is not an import: whether to leave its code as it is. It can be inlined into
    /// others. Empty: no function.
    keeps_code: []const bool = &.{},
    /// Writes the numbers in the code in their shortest form, except in functions that keep it.
    short_numbers: bool = false,
};

/// What `Options.cache` keeps from one module to the next: functions before and after `runPasses`.
pub const Cache = struct {
    entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    const Hasher = std.crypto.auth.siphash.SipHash128(1, 3);
    const Key = [Hasher.mac_length]u8;

    const Entry = struct {
        body: OptimizedBody,
        local_types: []const types.ValType,
        local_type_idxs: []const u32,
        questions: []const Question,
        is_used: bool,

        fn deinit(entry: *const Entry, gpa: std.mem.Allocator) void {
            gpa.free(entry.body.code_bytes);
            gpa.free(entry.local_types);
            gpa.free(entry.local_type_idxs);
            gpa.free(entry.questions);
        }
    };

    pub fn deinit(cache: *Cache, gpa: std.mem.Allocator) void {
        var it = cache.entries.valueIterator();
        while (it.next()) |entry| entry.deinit(gpa);
        cache.entries.deinit(gpa);
        cache.* = undefined;
    }

    /// Hashes everything that the passes look at, except other functions.
    fn moduleHasher(module: *const Mod.Module, optimize_mode: OptimizeMode, is_post_inline: bool, uses_simd: bool) Hasher {
        var h: Hasher = .init(&@splat(0));
        h.update(&.{ @backingInt(optimize_mode), @intFromBool(is_post_inline), @intFromBool(uses_simd) });
        hashInt(&h, module.module_types.items.len);
        for (module.module_types.items) |entry| switch (entry) {
            .func_type => |ft| {
                h.update("f");
                hashSlice(&h, ft.params);
                hashSlice(&h, ft.results);
                hashSlice(&h, ft.param_type_idxs);
                hashSlice(&h, ft.result_type_idxs);
            },
            else => h.update("-"), // See `preflightDeclarations`.
        };
        hashInt(&h, module.num_func_imports);
        hashInt(&h, module.funcs.items.len);
        for (module.funcs.items) |*func| {
            hashInt(&h, func.decl.type_var.index);
            hashSlice(&h, func.decl.sig.params);
            hashSlice(&h, func.decl.sig.results);
        }
        hashInt(&h, module.globals.items.len);
        for (module.globals.items) |global| {
            hashInt(&h, @as(u32, @bitCast(@as(i32, @backingInt(global.type.val_type)))));
            hashInt(&h, @backingInt(global.type.mutability));
        }
        h.update(&.{ @intFromBool(moduleIsMemory64(module)), @intFromBool(moduleHasSharedMemory(module)) });
        return h;
    }

    fn key(module_hasher: Hasher, func: *const Mod.Func) Key {
        var h = module_hasher;
        hashInt(&h, func.decl.type_var.index);
        hashSlice(&h, func.decl.sig.params);
        hashSlice(&h, func.decl.sig.results);
        hashSlice(&h, func.local_types.items);
        hashSlice(&h, func.local_type_idxs.items);
        hashSlice(&h, func.code_bytes);
        return h.finalResult();
    }

    fn hashInt(h: *Hasher, int: anytype) void {
        h.update(std.mem.asBytes(&@as(u64, int)));
    }

    fn hashSlice(h: *Hasher, slice: anytype) void {
        hashInt(h, slice.len);
        h.update(std.mem.sliceAsBytes(slice));
    }

    /// Fills in the result of the job, if the cache has it.
    fn load(cache: *Cache, gpa: std.mem.Allocator, job: *OptimizeJob, func: *const Mod.Func) Error!bool {
        const entry = cache.entries.getPtr(job.key) orelse return false;
        entry.is_used = true;
        job.questions.appendSlice(gpa, entry.questions) catch return error.OutOfMemory;
        job.func = func.*;
        job.func.local_types = .empty;
        job.func.local_type_idxs = .empty;
        errdefer job.func.local_types.deinit(gpa);
        errdefer job.func.local_type_idxs.deinit(gpa);
        job.func.local_types.appendSlice(gpa, entry.local_types) catch return error.OutOfMemory;
        job.func.local_type_idxs.appendSlice(gpa, entry.local_type_idxs) catch return error.OutOfMemory;
        var body = entry.body;
        body.code_bytes = gpa.dupe(u8, body.code_bytes) catch return error.OutOfMemory;
        job.result = body;
        return true;
    }

    fn store(cache: *Cache, gpa: std.mem.Allocator, job: *const OptimizeJob) Error!void {
        // `optimizeFuncs` returns the error.
        var body = (job.result orelse return) catch return;
        cache.entries.ensureUnusedCapacity(gpa, 1) catch return error.OutOfMemory;
        const local_types = gpa.dupe(types.ValType, job.func.local_types.items) catch return error.OutOfMemory;
        errdefer gpa.free(local_types);
        const local_type_idxs = gpa.dupe(u32, job.func.local_type_idxs.items) catch return error.OutOfMemory;
        errdefer gpa.free(local_type_idxs);
        const questions = gpa.dupe(Question, job.questions.items) catch return error.OutOfMemory;
        errdefer gpa.free(questions);
        body.code_bytes = gpa.dupe(u8, body.code_bytes) catch return error.OutOfMemory;
        const gop = cache.entries.getOrPutAssumeCapacity(job.key);
        if (gop.found_existing) gop.value_ptr.deinit(gpa); // Two functions are equal.
        gop.value_ptr.* = .{
            .body = body,
            .local_types = local_types,
            .local_type_idxs = local_type_idxs,
            .questions = questions,
            .is_used = true,
        };
    }

    /// Forgets what this module did not need, so that the cache does not grow.
    fn removeUnused(cache: *Cache, gpa: std.mem.Allocator) void {
        const old_count = cache.entries.count();
        var it = cache.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.is_used) {
                entry.value_ptr.is_used = false;
            } else {
                entry.value_ptr.deinit(gpa);
                cache.entries.removeByPtr(entry.key_ptr);
            }
        }
        // Removed entries make the map slow until then.
        if (cache.entries.count() != old_count) cache.entries.rehash(std.hash_map.AutoContext(Key){});
    }
};

pub const Error = error{
    ComponentNotSupported,
    CustomSectionsPresent,
    UnsupportedFeature,
    UnsupportedOpcode,
    InvalidInput,
    InvalidOutput,
    OutOfMemory,
};

const component_version: u32 = 0x0001_000d;
/// More rounds take twice the time and three times the memory, and make code less than 1% smaller.
const max_pass_rounds: usize = 2;
/// Engines reject functions with more locals than this. Parameters count too.
pub const max_function_locals = 50_000;

/// Optimize a binary WebAssembly module and return the optimized binary bytes.
pub fn optimize(allocator: std.mem.Allocator, wasm_bytes: []const u8, options: Options) Error![]u8 {
    if (wasm_bytes.len >= 8 and
        std.mem.eql(u8, wasm_bytes[0..4], &reader.magic) and
        std.mem.readInt(u32, wasm_bytes[4..8], .little) == component_version)
    {
        return error.ComponentNotSupported;
    }

    var module = reader.readModule(allocator, wasm_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidInput,
    };
    defer module.deinit();

    try optimizeModule(allocator, &module, options);

    const out_bytes = writer.writeModule(allocator, &module) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidOutput,
    };
    errdefer allocator.free(out_bytes);

    if (std.debug.runtime_safety) {
        var out_mod = reader.readModule(allocator, out_bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidOutput,
        };
        defer out_mod.deinit();
    }

    return out_bytes;
}

/// Merges the locals of a function that has too many for engines, and changes nothing else. LLVM makes
/// such functions without optimization, because it does not reuse locals then. `params` has the types of
/// the parameters, and `body` the locals and the code. Returns the new body.
pub fn compactLargeFunction(
    allocator: std.mem.Allocator,
    params: []const std.wasm.Valtype,
    is_64: bool,
    body: []const u8,
) Error![]u8 {
    // A module that has only the function.
    var bytes: std.Io.Writer.Allocating = .init(allocator);
    defer bytes.deinit();
    writeSingleFunction(&bytes.writer, params, is_64, body) catch return error.OutOfMemory;
    var module = reader.readModule(allocator, bytes.written()) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidInput,
    };
    defer module.deinit();
    const func = &module.funcs.items[0];
    try preflightDeclarations(&module);
    try preflightInstrBytes(null, func.code_bytes);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_list = try parseFuncBody(arena, func);
    if (try compactLocals(arena, &module, func, &root_list, is_64)) {
        replaceFuncCode(allocator, func, try encodeFuncBody(allocator, root_list.items));
    }

    const new_module = writer.writeModule(allocator, &module) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidOutput,
    };
    defer allocator.free(new_module);
    var pos = (shortener.findCode(new_module) orelse return error.InvalidOutput).first_function;
    const len = readU32(new_module, &pos) catch return error.InvalidOutput;
    return allocator.dupe(u8, new_module[pos..][0..len]) catch return error.OutOfMemory;
}

fn writeSingleFunction(
    w: *std.Io.Writer,
    params: []const std.wasm.Valtype,
    is_64: bool,
    body: []const u8,
) std.Io.Writer.Error!void {
    try w.writeAll("\x00asm\x01\x00\x00\x00");
    var buffer: [5]u8 = undefined;
    const params_len = buffer[0..leb128.writeU32Leb128(&buffer, @intCast(params.len))];
    try w.writeByte(1); // One type: a function with the parameters, and no results.
    try w.writeUleb128(3 + params_len.len + params.len);
    try w.writeAll(&.{ 1, 0x60 });
    try w.writeAll(params_len);
    try w.writeAll(@ptrCast(params));
    try w.writeByte(0);
    try w.writeAll(&.{ 3, 2, 1, 0 }); // One function, of this type.
    try w.writeAll(&.{ 5, 3, 1, if (is_64) 4 else 0, 0 }); // One memory.
    const body_len = buffer[0..leb128.writeU32Leb128(&buffer, @intCast(body.len))];
    try w.writeByte(10); // The code.
    try w.writeUleb128(1 + body_len.len + body.len);
    try w.writeByte(1);
    try w.writeAll(body_len);
    try w.writeAll(body);
}

/// Optimize a parsed WebAssembly module in place. `allocator` must be the one of the module.
pub fn optimizeModule(allocator: std.mem.Allocator, module: *Mod.Module, options: Options) Error!void {
    defer if (options.cache) |cache| cache.removeUnused(allocator);
    try preflightModule(options.io, module);

    if (module.customs.items.len > 0) {
        switch (options.custom_sections) {
            .reject => return error.CustomSectionsPresent,
            .strip => {
                for (module.customs.items) |custom| {
                    if (custom.owns_data and custom.data.len > 0) {
                        module.allocator.free(custom.data);
                    }
                }
                module.customs.clearRetainingCapacity();
            },
            .preserve => {
                for (module.customs.items) |custom| {
                    if (std.mem.startsWith(u8, custom.name, "reloc.") or
                        std.mem.startsWith(u8, custom.name, ".debug_"))
                    {
                        return error.CustomSectionsPresent;
                    }
                }
            },
        }
    }

    const locals_compacted = allocator.alloc(bool, module.funcs.items.len) catch return error.OutOfMemory;
    defer allocator.free(locals_compacted);
    @memset(locals_compacted, false);

    const keeps_code = allocator.alloc(bool, module.funcs.items.len) catch return error.OutOfMemory;
    defer allocator.free(keeps_code);
    for (keeps_code, module.funcs.items, 0..) |*keeps, *func, i| {
        keeps.* = func.is_import or func.code_bytes.len == 0 or
            (options.keeps_code.len > 0 and options.keeps_code[i - module.num_func_imports]);
    }
    const refs = allocator.alloc(?FuncRefs, module.funcs.items.len) catch return error.OutOfMemory;
    @memset(refs, null);
    defer {
        for (refs) |r| if (r) |func_refs| allocator.free(func_refs.list);
        allocator.free(refs);
    }
    if (options.keeps_code.len > 0) {
        try forEachDefinedFunc(options.io, module, FuncRefs.Collector{
            .allocator = allocator,
            .module = module,
            .keeps_code = keeps_code,
            .refs = refs,
        }, FuncRefs.Collector.collect);
    }

    const uses_simd = moduleUsesSimd(module);
    const ro_callee_cache = allocator.alloc(u8, module.funcs.items.len) catch return error.OutOfMemory;
    defer allocator.free(ro_callee_cache);
    @memset(ro_callee_cache, 0);
    var param_range_cache: ParamRangeCache = .empty;
    defer param_range_cache.deinit(allocator);
    // One for each worker. They keep their memory, because to return it takes as long as all passes together.
    var arenas: [max_workers]std.heap.ArenaAllocator = @splat(.init(allocator));
    defer for (&arenas) |*arena| arena.deinit();

    var jobs: std.ArrayListUnmanaged(OptimizeJob) = .empty;
    defer jobs.deinit(allocator);
    for (keeps_code, 0..) |keeps, i| {
        if (!keeps) jobs.append(allocator, .{ .index = @intCast(i) }) catch return error.OutOfMemory;
    }
    try optimizeFuncs(allocator, &arenas, module, options, jobs.items, false, uses_simd, ro_callee_cache, &param_range_cache, locals_compacted);

    // Post-Round-0 read-only stack-copy call elision sweep: now that all internal callees
    // have been optimized, re-check only functions still containing `memory.copy` (`0xfc 0x0a`)
    // so callers ordered before their callees benefit from exact callee parameter ranges.
    param_range_cache.clearRetainingCapacity();
    @memset(ro_callee_cache, 0);
    const callees: Callees = .{ .read_only = ro_callee_cache, .param_ranges = &param_range_cache };
    for (module.num_func_imports..module.funcs.items.len) |i| {
        const func = &module.funcs.items[i];
        if (keeps_code[i]) continue;
        if (std.mem.indexOf(u8, func.code_bytes, &.{ 0xfc, 0x0a, 0x00, 0x00 }) == null) continue;
        defer _ = arenas[0].reset(.retain_capacity);
        if (try runPostRound0RoCopyElision(allocator, arenas[0].allocator(), module, func, options.optimize_mode, &callees)) {
            locals_compacted[i] = true;
        }
    }

    const max_inline_rounds: usize = switch (options.optimize_mode) {
        .small => 2,
        .fast => 4,
    };
    if (module.funcs.items.len > module.num_func_imports) {
        const modified_funcs = allocator.alloc(bool, module.funcs.items.len) catch return error.OutOfMemory;
        defer allocator.free(modified_funcs);

        for (0..max_inline_rounds) |round| {
            @memset(modified_funcs, false);
            const any_inlined = try inlineTrivialFunctions(allocator, options.io, module, options.optimize_mode, round > 0, keeps_code, refs, modified_funcs);
            if (!any_inlined) break;
            param_range_cache.clearRetainingCapacity();
            jobs.clearRetainingCapacity();
            for (modified_funcs, 0..) |modified, i| {
                if (modified) jobs.append(allocator, .{ .index = @intCast(i) }) catch return error.OutOfMemory;
            }
            try optimizeFuncs(allocator, &arenas, module, options, jobs.items, true, uses_simd, ro_callee_cache, &param_range_cache, locals_compacted);
        }
    }

    if (options.short_numbers) {
        try forEachDefinedFunc(options.io, module, Shortener{ .module = module, .keeps_code = keeps_code }, Shortener.shorten);
    }
    try removeDeadFunctions(allocator, options.io, module, refs, locals_compacted);
}

const Shortener = struct {
    module: *Mod.Module,
    keeps_code: []const bool,

    fn shorten(s: Shortener, i: usize) Error!void {
        const func = &s.module.funcs.items[i];
        if (s.keeps_code[i]) return;
        const allocator = s.module.allocator;
        const code = allocator.dupe(u8, func.code_bytes) catch return error.OutOfMemory;
        errdefer allocator.free(code);
        const short = allocator.realloc(code, shortener.shortenCode(code)) catch return error.OutOfMemory;
        replaceFuncCode(allocator, func, short);
    }
};

/// Which functions the code of a function refers to. This is for functions that keep their code, so that
/// it has to be decoded only once.
const FuncRefs = struct {
    list: []const Ref,
    /// See `usesTable`.
    uses_table: bool,

    const Ref = struct {
        /// Where the code has the index.
        pos: u32,
        func: u32,
        is_call: bool,
    };

    const Collector = struct {
        allocator: std.mem.Allocator,
        module: *const Mod.Module,
        keeps_code: []const bool,
        refs: []?FuncRefs,

        fn collect(c: Collector, i: usize) Error!void {
            if (!c.keeps_code[i]) return;
            const code = c.module.funcs.items[i].code_bytes;
            var list: std.ArrayListUnmanaged(Ref) = .empty;
            errdefer list.deinit(c.allocator);
            var uses_table = false;
            var pos: usize = 0;
            while (pos < code.len) {
                const decoded = instr.decode(code, &pos) catch return error.InvalidInput;
                const immediates = pos;
                instr.skipImmediates(decoded.shape, code, &pos) catch return error.InvalidInput;
                if (refersToFunc(decoded)) {
                    var func_pos = immediates;
                    list.append(c.allocator, .{
                        .pos = @intCast(immediates),
                        .func = readU32(code, &func_pos) catch return error.InvalidInput,
                        .is_call = decoded.code != 0xd2,
                    }) catch return error.OutOfMemory;
                }
                if (usesTable(decoded)) uses_table = true;
            }
            c.refs[i] = .{
                .list = list.toOwnedSlice(c.allocator) catch return error.OutOfMemory,
                .uses_table = uses_table,
            };
        }
    };

    /// The same as `rewriteExprFuncIndices`.
    fn renumber(refs: *const FuncRefs, allocator: std.mem.Allocator, code: []const u8, old_to_new: []const u32) Error![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        out.ensureTotalCapacity(allocator, code.len) catch return error.OutOfMemory;
        var end: usize = 0;
        for (refs.list) |ref| {
            if (ref.func >= old_to_new.len) return error.InvalidInput;
            out.appendSlice(allocator, code[end..ref.pos]) catch return error.OutOfMemory;
            try appendU32Leb(allocator, &out, old_to_new[ref.func]);
            end = ref.pos;
            _ = readU32(code, &end) catch return error.InvalidInput;
        }
        out.appendSlice(allocator, code[end..]) catch return error.OutOfMemory;
        return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }
};

/// Whether the instruction is `call`, `return_call` or `ref.func`.
fn refersToFunc(decoded: instr.Decoded) bool {
    return decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12 or decoded.code == 0xd2);
}

/// Whether the instruction needs the element segments, or the tables.
fn usesTable(decoded: instr.Decoded) bool {
    return switch (decoded.prefix) {
        0 => switch (decoded.code) {
            0x11, 0x13, 0x25, 0x26 => true, // call_indirect, return_call_indirect, table.get, table.set
            0xd2 => true, // `ref.func`: a segment has to declare the function.
            else => false,
        },
        0xfc => decoded.code >= 12 and decoded.code <= 17,
        else => false,
    };
}

const OptimizedBody = struct {
    code_bytes: []const u8,
    locals_compacted: bool,
    /// Whether the code has a block with the results of the function, and the module had no type for
    /// that. The code uses the number that the next new type would get.
    has_new_type: bool,
};

const OptimizeJob = struct {
    index: u32,
    key: Cache.Key = undefined,
    /// The function with its new code and locals.
    func: Mod.Func = undefined,
    /// Null: not optimized yet.
    result: ?Error!OptimizedBody = null,
    /// The result is right only if these have the same answers when it is the turn of the function.
    questions: std.ArrayListUnmanaged(Question) = .empty,

    /// Forgets the result.
    fn clear(job: *OptimizeJob, allocator: std.mem.Allocator) void {
        if (job.result) |result| if (result) |body| {
            allocator.free(body.code_bytes);
            job.func.local_types.deinit(allocator);
            job.func.local_type_idxs.deinit(allocator);
        } else |_| {};
        job.result = null;
        job.questions.clearRetainingCapacity();
    }

    fn deinit(job: *OptimizeJob, allocator: std.mem.Allocator) void {
        job.clear(allocator);
        job.questions.deinit(allocator);
        job.* = undefined;
    }
};

/// Optimizes the functions of the jobs, whose indexes ascend. The result is the same as if one was
/// optimized after the other: a function sees the new code of those before it, and the old code of
/// those after it. First all are optimized at once, and see only old code. Then, in their order, each
/// result is put into the module. If it would be different now, the function is optimized again.
fn optimizeFuncs(
    allocator: std.mem.Allocator,
    arenas: *[max_workers]std.heap.ArenaAllocator,
    module: *Mod.Module,
    options: Options,
    jobs: []OptimizeJob,
    is_post_inline: bool,
    uses_simd: bool,
    ro_callee_cache: []u8,
    param_range_cache: *ParamRangeCache,
    locals_compacted: []bool,
) Error!void {
    var done: usize = 0;
    defer for (jobs[done..]) |*job| job.deinit(allocator);

    const old_types_len: u32 = @intCast(module.module_types.items.len);

    // Those that have to be optimized now, the largest first, so that no worker starts with a large one
    // when the others are done.
    var order: std.ArrayListUnmanaged(u32) = .empty;
    defer order.deinit(allocator);
    order.ensureTotalCapacity(allocator, jobs.len) catch return error.OutOfMemory;
    if (options.cache) |cache| {
        const module_hasher = Cache.moduleHasher(module, options.optimize_mode, is_post_inline, uses_simd);
        for (jobs, 0..) |*job, i| {
            const func = &module.funcs.items[job.index];
            job.key = Cache.key(module_hasher, func);
            if (!try cache.load(allocator, job, func)) order.appendAssumeCapacity(@intCast(i));
        }
    } else for (0..jobs.len) |i| order.appendAssumeCapacity(@intCast(i));

    var workers: OptimizeWorkers = .{
        .allocator = allocator,
        .arenas = arenas,
        .module = module,
        .optimize_mode = options.optimize_mode,
        .jobs = jobs,
        .order = order.items,
        .read_only = ro_callee_cache,
        .is_post_inline = is_post_inline,
        .uses_simd = uses_simd,
    };
    var code_len: usize = 0;
    for (order.items) |i| code_len += module.funcs.items[jobs[i].index].code_bytes.len;
    const worker_count = workerCount(options.io, code_len, 4096);
    if (worker_count > 1) {
        std.mem.sortUnstable(u32, order.items, OptimizeWorkers.Context{ .module = module, .jobs = jobs }, OptimizeWorkers.Context.largerFirst);
        runWorkers(options.io.?, worker_count, OptimizeWorkers.run, &workers);
        if (options.cache) |cache| for (order.items) |i| try cache.store(allocator, &jobs[i]);
    }

    const is_64 = moduleIsMemory64(module);
    const callees: Callees = .{ .read_only = ro_callee_cache, .param_ranges = param_range_cache };
    var module_view = try ModuleView.init(allocator, module);
    defer module_view.deinit(allocator);
    for (jobs) |*job| {
        const func = &module.funcs.items[job.index];
        if (is_post_inline) ro_callee_cache[job.index] = 0;
        const is_right = job.result != null and for (job.questions.items) |question| {
            if (!try question.hasSameAnswer(allocator, module, &callees, is_64)) break false;
        } else true;
        if (!is_right) {
            job.clear(allocator);
            defer _ = arenas[0].reset(.retain_capacity);
            job.result = workers.optimizeJob(arenas[0].allocator(), &module_view, job, .{
                .read_only = ro_callee_cache,
                .param_ranges = param_range_cache,
                .questions = &job.questions,
            });
            if (options.cache) |cache| try cache.store(allocator, job);
        }

        const body = try job.result.?;
        var code_bytes = body.code_bytes;
        if (body.has_new_type) {
            const type_idx = try findOrAddResultType(module, getFuncSignature(module, func).?.results);
            if (type_idx != old_types_len) {
                code_bytes = try renumberBlockType(allocator, body.code_bytes, old_types_len, type_idx);
                allocator.free(body.code_bytes);
            }
        }
        job.result = null; // It is not ours any more.
        replaceFuncCode(allocator, func, code_bytes);
        func.local_types.deinit(allocator);
        func.local_type_idxs.deinit(allocator);
        func.local_types = job.func.local_types;
        func.local_type_idxs = job.func.local_type_idxs;
        if (body.locals_compacted) locals_compacted[job.index] = true;
        job.deinit(allocator);
        done += 1;
    }
}

/// The module, with a list of types of its own for new ones. Others look at the list of the module.
const ModuleView = struct {
    module: Mod.Module,

    fn init(allocator: std.mem.Allocator, module: *const Mod.Module) Error!ModuleView {
        var view: ModuleView = .{ .module = module.* };
        view.module.module_types = module.module_types.clone(allocator) catch return error.OutOfMemory;
        errdefer view.module.module_types.deinit(allocator);
        view.module.type_meta = module.type_meta.clone(allocator) catch return error.OutOfMemory;
        return view;
    }

    fn deinit(view: *ModuleView, allocator: std.mem.Allocator) void {
        view.module.module_types.deinit(allocator);
        view.module.type_meta.deinit(allocator);
        view.* = undefined;
    }
};

/// Replaces the type `old` of blocks.
fn renumberBlockType(allocator: std.mem.Allocator, code: []const u8, old: u32, new: u32) Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    out.ensureTotalCapacity(allocator, code.len + 8) catch return error.OutOfMemory;
    var pos: usize = 0;
    while (pos < code.len) {
        const start = pos;
        const decoded = instr.decode(code, &pos) catch return error.InvalidInput;
        const immediates = pos;
        instr.skipImmediates(decoded.shape, code, &pos) catch return error.InvalidInput;
        if (decoded.prefix == 0 and decoded.code >= 0x02 and decoded.code <= 0x04) {
            var type_pos = immediates;
            const block_type = readS33(code, &type_pos) catch return error.InvalidInput;
            if (block_type == old) {
                out.appendSlice(allocator, code[start..immediates]) catch return error.OutOfMemory;
                out.appendSlice(allocator, blockTypeBytes(new).slice()) catch return error.OutOfMemory;
                continue;
            }
        }
        out.appendSlice(allocator, code[start..pos]) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

const OptimizeWorkers = struct {
    allocator: std.mem.Allocator,
    arenas: *[max_workers]std.heap.ArenaAllocator,
    module: *Mod.Module,
    optimize_mode: OptimizeMode,
    jobs: []OptimizeJob,
    order: []const u32,
    read_only: []const u8,
    is_post_inline: bool,
    uses_simd: bool,
    next: std.atomic.Value(usize) = .init(0),

    const Context = struct {
        module: *const Mod.Module,
        jobs: []const OptimizeJob,

        fn largerFirst(c: Context, a: u32, b: u32) bool {
            const a_len = c.module.funcs.items[c.jobs[a].index].code_bytes.len;
            const b_len = c.module.funcs.items[c.jobs[b].index].code_bytes.len;
            return a_len > b_len;
        }
    };

    fn run(w: *OptimizeWorkers, worker: usize) void {
        const arena_state = &w.arenas[worker];
        // If there is no memory, the functions are optimized later.
        const read_only = w.allocator.dupe(u8, w.read_only) catch return;
        defer w.allocator.free(read_only);
        if (w.is_post_inline) for (w.jobs) |*job| {
            read_only[job.index] = 0;
        };
        var param_ranges: ParamRangeCache = .empty;
        defer param_ranges.deinit(w.allocator);
        var module_view = ModuleView.init(w.allocator, w.module) catch return;
        defer module_view.deinit(w.allocator);
        while (true) {
            const next = w.next.fetchAdd(1, .monotonic);
            if (next >= w.order.len) return;
            const job = &w.jobs[w.order[next]];
            job.result = w.optimizeJob(arena_state.allocator(), &module_view, job, .{
                .read_only = read_only,
                .param_ranges = &param_ranges,
                .questions = &job.questions,
                .old = .{ .func = job.index, .read_only = w.read_only },
            });
            _ = arena_state.reset(.retain_capacity);
        }
    }

    fn optimizeJob(
        w: *OptimizeWorkers,
        arena: std.mem.Allocator,
        view: *ModuleView,
        job: *OptimizeJob,
        callees: Callees,
    ) Error!OptimizedBody {
        // The function in the module must not change, because other workers may look at it.
        job.func = w.module.funcs.items[job.index];
        job.func.local_types = job.func.local_types.clone(w.allocator) catch return error.OutOfMemory;
        errdefer job.func.local_types.deinit(w.allocator);
        job.func.local_type_idxs = job.func.local_type_idxs.clone(w.allocator) catch return error.OutOfMemory;
        errdefer job.func.local_type_idxs.deinit(w.allocator);

        const module = &view.module;
        const types_len = module.module_types.items.len;
        const type_meta_len = module.type_meta.items.len;
        defer if (module.module_types.items.len > types_len) {
            // Only that of its own results.
            std.debug.assert(module.module_types.items.len == types_len + 1);
            module.allocator.free(module.module_types.items[types_len].func_type.results);
            module.module_types.shrinkRetainingCapacity(types_len);
            module.type_meta.shrinkRetainingCapacity(type_meta_len);
        };
        var has_simd_cache: ?bool = w.uses_simd;
        return runPasses(w.allocator, arena, module, &job.func, w.optimize_mode, w.is_post_inline, &has_simd_cache, &callees);
    }
};

/// What the passes know about the functions that a function calls.
const Callees = struct {
    /// For `isFuncReadOnly`.
    read_only: []u8,
    param_ranges: *ParamRangeCache,
    /// Lists every question, so that it can be asked again later.
    questions: ?*std.ArrayListUnmanaged(Question) = null,
    /// Set if several functions are optimized at once, so the answers are about their old code.
    old: ?struct {
        /// The index of the function that asks.
        func: u32,
        /// `read_only` as it was before. When it is the turn of the function, this is still the answer
        /// for the functions after it.
        read_only: []const u8,
    } = null,

    fn isReadOnly(callees: *const Callees, gpa: std.mem.Allocator, module: *const Mod.Module, func: u32) Error!bool {
        const answer = if (callees.old) |old|
            if (func > old.func and func < old.read_only.len and old.read_only[func] != 0)
                old.read_only[func] == 1
            else
                isFuncReadOnly(module, func, callees.read_only)
        else
            isFuncReadOnly(module, func, callees.read_only);
        try callees.addQuestion(gpa, .{ .func = func, .param = 0, .answer = .{ .read_only = answer } });
        return answer;
    }

    fn paramRange(callees: *const Callees, gpa: std.mem.Allocator, module: *const Mod.Module, func: u32, param: u32, is_64: bool) Error!?ParamAccessRange {
        var visiting: [4]u64 = undefined;
        const answer = try analyzeCalleeParamRange(gpa, module, func, param, 0, is_64, &visiting, 0, callees.param_ranges);
        try callees.addQuestion(gpa, .{ .func = func, .param = param, .answer = .{ .param_range = answer } });
        return answer;
    }

    fn addQuestion(callees: *const Callees, gpa: std.mem.Allocator, question: Question) Error!void {
        const questions = callees.questions orelse return;
        questions.append(gpa, question) catch return error.OutOfMemory;
    }
};

const Question = struct {
    func: u32,
    param: u32,
    answer: union(enum) {
        read_only: bool,
        param_range: ?ParamAccessRange,
    },

    fn hasSameAnswer(question: Question, gpa: std.mem.Allocator, module: *const Mod.Module, callees: *const Callees, is_64: bool) Error!bool {
        return switch (question.answer) {
            .read_only => |answer| try callees.isReadOnly(gpa, module, question.func) == answer,
            .param_range => |answer| std.meta.eql(answer, try callees.paramRange(gpa, module, question.func, question.param, is_64)),
        };
    }
};

/// How many threads are worth it for `code_len` bytes of code, if each gets at least `code_per_worker`.
fn workerCount(io: ?std.Io, code_len: usize, code_per_worker: usize) usize {
    if (builtin.single_threaded or io == null) return 1;
    const min_len = if (builtin.is_test) 512 else code_per_worker;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    return std.math.clamp(code_len / min_len, 1, @min(cpu_count, max_workers));
}

const max_workers = 32;

/// Runs `func(context, worker)` for each worker, at the same time.
fn runWorkers(io: std.Io, worker_count: usize, comptime func: anytype, context: anytype) void {
    // Without this, a cancelation would leave workers behind that still use the memory of the caller.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var group: std.Io.Group = .init;
    for (0..worker_count) |worker| group.async(io, func, .{ context, worker });
    group.await(io) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
}

/// Calls `func` for each function that the module defines, for several at once if there is an `Io`.
/// If there are errors, returns that of the first function.
fn forEachDefinedFunc(
    io: ?std.Io,
    module: *const Mod.Module,
    context: anytype,
    comptime func: fn (@TypeOf(context), usize) Error!void,
) Error!void {
    const Loop = struct {
        const Self = @This();
        const chunk_len = 32;

        context: @TypeOf(context),
        next: std.atomic.Value(usize),
        end: usize,
        failures: [max_workers]?Failure = @splat(null),

        const Failure = struct { index: usize, err: Error };

        fn run(loop: *Self, worker: usize) void {
            while (true) {
                const first = loop.next.fetchAdd(chunk_len, .monotonic);
                if (first >= loop.end) return;
                for (first..@min(first + chunk_len, loop.end)) |i| {
                    func(loop.context, i) catch |err| {
                        loop.failures[worker] = .{ .index = i, .err = err };
                        return;
                    };
                }
            }
        }
    };

    var code_len: usize = 0;
    for (module.funcs.items[module.num_func_imports..]) |f| code_len += f.code_bytes.len;
    const worker_count = workerCount(io, code_len, 32768);
    if (worker_count == 1) {
        for (module.num_func_imports..module.funcs.items.len) |i| try func(context, i);
        return;
    }

    var loop: Loop = .{ .context = context, .next = .init(module.num_func_imports), .end = module.funcs.items.len };
    runWorkers(io.?, worker_count, Loop.run, &loop);
    var first_failure: ?Loop.Failure = null;
    for (loop.failures) |failure| {
        const f = failure orelse continue;
        if (first_failure == null or f.index < first_failure.?.index) first_failure = f;
    }
    if (first_failure) |f| return f.err;
}

// ── Preflight validation ─────────────────────────────────────────────────

fn isAllowedValType(vt: types.ValType, type_idx: u32) bool {
    if (type_idx != types.invalid_index) return false;
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128, .funcref, .externref => true,
        else => false,
    };
}

fn isAllowedValTypeByte(byte: u8) bool {
    return switch (byte) {
        0x7f, // i32
        0x7e, // i64
        0x7d, // f32
        0x7c, // f64
        0x7b, // v128
        0x70, // funcref
        0x6f, // externref
        => true,
        else => false,
    };
}

fn preflightDeclarations(module: *const Mod.Module) Error!void {
    if (module.tags.items.len > 0 or module.num_tag_imports > 0) {
        return error.UnsupportedFeature;
    }
    for (module.imports.items) |imp| {
        if (imp.kind == .tag or imp.tag != null) return error.UnsupportedFeature;
    }
    for (module.exports.items) |exp| {
        if (exp.kind == .tag) return error.UnsupportedFeature;
    }

    if (module.empty_rec_group_positions.items.len > 0) {
        return error.UnsupportedFeature;
    }
    for (module.type_meta.items) |meta| {
        if (meta.kind != .func or meta.is_sub or !meta.is_final or meta.in_rec_group or meta.parent != types.invalid_index) {
            return error.UnsupportedFeature;
        }
    }
    for (module.module_types.items) |entry| {
        switch (entry) {
            .struct_type, .array_type, .cont_type => return error.UnsupportedFeature,
            .func_type => |ft| {
                for (ft.params, 0..) |p, i| {
                    if (!isAllowedValType(p, Mod.FuncSignature.concreteIdxAt(ft.param_type_idxs, i))) {
                        return error.UnsupportedFeature;
                    }
                }
                for (ft.results, 0..) |r, i| {
                    if (!isAllowedValType(r, Mod.FuncSignature.concreteIdxAt(ft.result_type_idxs, i))) {
                        return error.UnsupportedFeature;
                    }
                }
            },
        }
    }

    for (module.funcs.items) |func| {
        for (func.decl.sig.params, 0..) |p, i| {
            const tidx = if (i < func.decl.sig.param_type_idxs.len) func.decl.sig.param_type_idxs[i] else types.invalid_index;
            if (!isAllowedValType(p, tidx)) return error.UnsupportedFeature;
        }
        for (func.decl.sig.results, 0..) |r, i| {
            const tidx = if (i < func.decl.sig.result_type_idxs.len) func.decl.sig.result_type_idxs[i] else types.invalid_index;
            if (!isAllowedValType(r, tidx)) return error.UnsupportedFeature;
        }
        for (func.local_types.items, 0..) |lt, i| {
            const tidx = if (i < func.local_type_idxs.items.len) func.local_type_idxs.items[i] else types.invalid_index;
            if (!isAllowedValType(lt, tidx)) return error.UnsupportedFeature;
        }
    }

    for (module.globals.items) |global| {
        if (!isAllowedValType(global.type.val_type, global.type_idx)) {
            return error.UnsupportedFeature;
        }
    }

    for (module.tables.items) |table| {
        if (!isAllowedValType(table.type.elem_type, table.type_idx)) {
            return error.UnsupportedFeature;
        }
        if (table.type.limits.is_shared or table.type.limits.usesCustomPageSize()) {
            return error.UnsupportedFeature;
        }
    }

    for (module.memories.items) |mem| {
        if (mem.type.limits.usesCustomPageSize()) {
            return error.UnsupportedFeature;
        }
    }

    for (module.imports.items) |imp| {
        switch (imp.kind) {
            .func => if (imp.func) |f| {
                for (f.sig.params, 0..) |p, i| {
                    const tidx = if (i < f.sig.param_type_idxs.len) f.sig.param_type_idxs[i] else types.invalid_index;
                    if (!isAllowedValType(p, tidx)) return error.UnsupportedFeature;
                }
                for (f.sig.results, 0..) |r, i| {
                    const tidx = if (i < f.sig.result_type_idxs.len) f.sig.result_type_idxs[i] else types.invalid_index;
                    if (!isAllowedValType(r, tidx)) return error.UnsupportedFeature;
                }
            },
            .table => if (imp.table) |t| {
                if (!isAllowedValType(t.elem_type, imp.table_type_idx)) return error.UnsupportedFeature;
                if (t.limits.is_shared or t.limits.usesCustomPageSize()) return error.UnsupportedFeature;
            },
            .memory => if (imp.memory) |m| {
                if (m.limits.usesCustomPageSize()) return error.UnsupportedFeature;
            },
            .global => if (imp.global) |g| {
                if (!isAllowedValType(g.val_type, imp.global_type_idx)) return error.UnsupportedFeature;
            },
            .tag => return error.UnsupportedFeature,
        }
    }

    for (module.elem_segments.items) |seg| {
        if (seg.elem_type_idx != types.invalid_index) return error.UnsupportedFeature;
        if (seg.uses_elem_exprs) {
            if (!isAllowedValType(seg.elem_type, seg.elem_type_idx)) return error.UnsupportedFeature;
        } else {
            if (seg.elem_type != .funcref and seg.elem_type != .ref_func and seg.elem_type != .externref) {
                return error.UnsupportedFeature;
            }
        }
    }
}

fn preflightModule(io: ?std.Io, module: *const Mod.Module) Error!void {
    try preflightDeclarations(module);
    try forEachDefinedFunc(io, module, module, preflightFunc);

    for (module.globals.items) |global| {
        if (!global.is_import and global.init_expr_bytes.len > 0) {
            try preflightInstrBytes(module, global.init_expr_bytes);
        }
    }

    for (module.tables.items) |table| {
        if (!table.is_import and table.hasInitExpr() and table.init_expr_bytes.len > 0) {
            try preflightInstrBytes(module, table.init_expr_bytes);
        }
    }

    for (module.elem_segments.items) |seg| {
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            try preflightInstrBytes(module, seg.offset_expr_bytes);
        }
        if (seg.elem_expr_bytes.len > 0) {
            try preflightInstrBytes(module, seg.elem_expr_bytes);
        }
    }

    for (module.data_segments.items) |seg| {
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            try preflightInstrBytes(module, seg.offset_expr_bytes);
        }
    }
}

fn preflightFunc(module: *const Mod.Module, i: usize) Error!void {
    try preflightInstrBytes(module, module.funcs.items[i].code_bytes);
}

/// `module`: null if the types are not known.
fn preflightInstrBytes(module: ?*const Mod.Module, bytes: []const u8) Error!void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const byte = bytes[pos];
        pos += 1;

        switch (byte) {
            0xfb => return error.UnsupportedOpcode,
            0xfd, 0xfe => {
                pos -= 1;
                const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
                instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
            },
            0xfc => {
                const sub = readU32(bytes, &pos) catch return error.InvalidInput;
                switch (sub) {
                    0x00...0x07, 0x13...0x16 => {},
                    0x08, 0x0a, 0x0c, 0x0e => {
                        _ = readU32(bytes, &pos) catch return error.InvalidInput;
                        _ = readU32(bytes, &pos) catch return error.InvalidInput;
                    },
                    0x09, 0x0b, 0x0d, 0x0f, 0x10, 0x11 => {
                        _ = readU32(bytes, &pos) catch return error.InvalidInput;
                    },
                    else => return error.UnsupportedOpcode,
                }
            },
            0x00, 0x01, 0x05, 0x0b, 0x0f, 0x1a, 0x1b, 0xd1 => {},
            0x02, 0x03, 0x04 => {
                try preflightBlockType(module, bytes, &pos);
            },
            0x0c, 0x0d, 0x10, 0x12, 0x20...0x26, 0x3f, 0x40, 0xd2 => {
                _ = readU32(bytes, &pos) catch return error.InvalidInput;
            },
            0x0e => {
                const count = readU32(bytes, &pos) catch return error.InvalidInput;
                for (0..@as(usize, count) + 1) |_| {
                    _ = readU32(bytes, &pos) catch return error.InvalidInput;
                }
            },
            0x11, 0x13 => {
                _ = readU32(bytes, &pos) catch return error.InvalidInput;
                _ = readU32(bytes, &pos) catch return error.InvalidInput;
            },
            0x1c => {
                const count = readU32(bytes, &pos) catch return error.InvalidInput;
                if (count != 1) return error.InvalidInput;
                if (pos >= bytes.len) return error.InvalidInput;
                const vt_byte = bytes[pos];
                pos += 1;
                if (!isAllowedValTypeByte(vt_byte)) {
                    return error.UnsupportedFeature;
                }
            },
            0x28...0x3e => {
                const align_flags = readU32(bytes, &pos) catch return error.InvalidInput;
                if ((align_flags & 0x40) != 0) {
                    _ = readU32(bytes, &pos) catch return error.InvalidInput;
                }
                _ = readU64(bytes, &pos) catch return error.InvalidInput;
            },
            0x41 => {
                _ = readS32(bytes, &pos) catch return error.InvalidInput;
            },
            0x42 => {
                _ = readS64(bytes, &pos) catch return error.InvalidInput;
            },
            0x43 => {
                if (pos + 4 > bytes.len) return error.InvalidInput;
                pos += 4;
            },
            0x44 => {
                if (pos + 8 > bytes.len) return error.InvalidInput;
                pos += 8;
            },
            0x45...0xc4 => {},
            0xd0 => {
                const ht = readS33(bytes, &pos) catch return error.InvalidInput;
                if (ht != -0x10 and ht != -0x11) {
                    return error.UnsupportedFeature;
                }
            },
            0x06...0x0a, 0x14, 0x15, 0x18, 0x19, 0x1f, 0xd3...0xd6, 0xe0...0xe6 => {
                return error.UnsupportedOpcode;
            },
            else => return error.InvalidInput,
        }
    }
}

fn preflightBlockType(module: ?*const Mod.Module, bytes: []const u8, pos: *usize) Error!void {
    if (pos.* >= bytes.len) return error.InvalidInput;
    const byte = bytes[pos.*];
    if (byte == 0x40 or isAllowedValTypeByte(byte)) {
        pos.* += 1;
        return;
    }
    if (byte == reader.ref_null_prefix or byte == reader.ref_prefix) {
        return error.UnsupportedFeature;
    }
    if (byte >= 0x40 and byte < 0x80) {
        return error.UnsupportedFeature;
    }
    const s33 = readS33(bytes, pos) catch return error.InvalidInput;
    if (s33 < 0 or s33 > std.math.maxInt(u32)) return error.InvalidInput;
    const type_idx: u32 = @intCast(s33);
    const module_types = (module orelse return).module_types.items;
    if (type_idx >= module_types.len) return error.InvalidInput;
    switch (module_types[type_idx]) {
        .func_type => {},
        else => return error.UnsupportedFeature,
    }
}

// ── LEB128 helpers ───────────────────────────────────────────────────────

fn readU32(bytes: []const u8, pos: *usize) leb128.ReadError!u32 {
    const r = try leb128.readU32Leb128(bytes[pos.*..]);
    pos.* += r.bytes_read;
    return r.value;
}

fn readU64(bytes: []const u8, pos: *usize) leb128.ReadError!u64 {
    const r = try leb128.readU64Leb128(bytes[pos.*..]);
    pos.* += r.bytes_read;
    return r.value;
}

fn readS32(bytes: []const u8, pos: *usize) leb128.ReadError!i32 {
    const r = try leb128.readS32Leb128(bytes[pos.*..]);
    pos.* += r.bytes_read;
    return r.value;
}

fn readS33(bytes: []const u8, pos: *usize) leb128.ReadError!i64 {
    const r = try leb128.readS33Leb128(bytes[pos.*..]);
    pos.* += r.bytes_read;
    return r.value;
}

fn readS64(bytes: []const u8, pos: *usize) leb128.ReadError!i64 {
    const r = try leb128.readS64Leb128(bytes[pos.*..]);
    pos.* += r.bytes_read;
    return r.value;
}

fn appendU32Leb(allocator: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: u32) std.mem.Allocator.Error!void {
    var tmp: [leb128.max_u32_bytes]u8 = undefined;
    const n = leb128.writeU32Leb128(&tmp, v);
    try buf.appendSlice(allocator, tmp[0..n]);
}

fn appendS32Leb(allocator: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: i32) std.mem.Allocator.Error!void {
    var tmp: [leb128.max_s32_bytes]u8 = undefined;
    const n = leb128.writeS32Leb128(&tmp, v);
    try buf.appendSlice(allocator, tmp[0..n]);
}

fn appendS64Leb(allocator: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), v: i64) std.mem.Allocator.Error!void {
    var tmp: [leb128.max_s64_bytes]u8 = undefined;
    const n = leb128.writeS64Leb128(&tmp, v);
    try buf.appendSlice(allocator, tmp[0..n]);
}

// ── Intrafunction AST & Passes ───────────────────────────────────────────

const BlockTypeBytes = struct {
    bytes: [leb128.max_s33_bytes]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const BlockTypeBytes) []const u8 {
        return self.bytes[0..self.len];
    }

    fn isEmpty(self: BlockTypeBytes) bool {
        return self.len == 1 and self.bytes[0] == 0x40;
    }
};

const InstrList = std.ArrayListUnmanaged(Instr);

/// Every pass makes new lists. This leaves out what safe builds do for each allocation: they fill
/// it with 0xaa, which took a fifth of the time.
fn newInstrList(arena: std.mem.Allocator, capacity: usize) Error!InstrList {
    if (capacity == 0) return .empty;
    const bytes = arena.rawAlloc(capacity * @sizeOf(Instr), .of(Instr), @returnAddress()) orelse return error.OutOfMemory;
    const items: [*]Instr = @ptrCast(@alignCast(bytes));
    var list: InstrList = .fromOwnedSlice(items[0..capacity]);
    list.items.len = 0;
    return list;
}

fn create(arena: std.mem.Allocator, value: anytype) Error!*@TypeOf(value) {
    const ptr = arena.create(@TypeOf(value)) catch return error.OutOfMemory;
    ptr.* = value;
    return ptr;
}

const BlockInstr = struct {
    block_type: BlockTypeBytes,
    body: InstrList = .empty,
};

const IfInstr = struct {
    block_type: BlockTypeBytes,
    then_body: InstrList = .empty,
    has_else: bool = false,
    else_body: InstrList = .empty,
};

const Instr = union(enum) {
    unreachable_,
    nop,
    // Pointers, because most instructions are small, and all passes copy lists of them.
    block: *BlockInstr,
    loop: *BlockInstr,
    if_: *IfInstr,
    br: u32,
    br_if: u32,
    br_table: []u32,
    return_,
    call: u32,
    return_call: u32,
    return_call_indirect: []const u8,
    local_get: u32,
    local_set: u32,
    local_tee: u32,
    i32_const: i32,
    i64_const: i64,
    ref_func: u32,
    numeric_op: u8,
    raw: []const u8,

    fn isUnconditionalTransfer(self: Instr) bool {
        return switch (self) {
            .unreachable_,
            .br,
            .br_table,
            .return_,
            .return_call,
            .return_call_indirect,
            => true,
            else => false,
        };
    }
};

const EndKind = enum {
    end,
    else_,
};

fn readBlockTypeBytes(bytes: []const u8, pos: *usize) Error!BlockTypeBytes {
    if (pos.* >= bytes.len) return error.InvalidInput;
    const start = pos.*;
    const b = bytes[pos.*];
    if (b < 0x80) {
        pos.* += 1;
    } else {
        _ = readS33(bytes, pos) catch return error.InvalidInput;
    }
    const len = pos.* - start;
    if (len > leb128.max_s33_bytes) return error.InvalidInput;
    var bt = BlockTypeBytes{ .len = @intCast(len) };
    @memcpy(bt.bytes[0..len], bytes[start..pos.*]);
    return bt;
}

fn parseInstrBlock(
    arena: std.mem.Allocator,
    bytes: []const u8,
    pos: *usize,
    allow_else: bool,
    out_list: *InstrList,
) Error!EndKind {
    var stack: InstrList = .empty;
    return parseInstrs(arena, bytes, pos, allow_else, &stack, out_list);
}

/// `stack` has the instructions of all blocks that have not ended yet, so that only it has to grow.
fn parseInstrs(
    arena: std.mem.Allocator,
    bytes: []const u8,
    pos: *usize,
    allow_else: bool,
    stack: *InstrList,
    out_list: *InstrList,
) Error!EndKind {
    const stack_start = stack.items.len;
    const end: EndKind = while (pos.* < bytes.len) {
        const instr_start = pos.*;
        const b = bytes[pos.*];
        pos.* += 1;

        switch (b) {
            0x0b => break .end,
            0x05 => {
                if (!allow_else) return error.InvalidInput;
                break .else_;
            },
            0x00 => try pushInstr(arena, stack, .unreachable_),
            0x01 => try pushInstr(arena, stack, .nop),
            0x02 => {
                const bt = try readBlockTypeBytes(bytes, pos);
                var body: InstrList = .empty;
                const end_kind = try parseInstrs(arena, bytes, pos, false, stack, &body);
                if (end_kind != .end) return error.InvalidInput;
                try pushInstr(arena, stack, .{ .block = try create(arena, BlockInstr{ .block_type = bt, .body = body }) });
            },
            0x03 => {
                const bt = try readBlockTypeBytes(bytes, pos);
                var body: InstrList = .empty;
                const end_kind = try parseInstrs(arena, bytes, pos, false, stack, &body);
                if (end_kind != .end) return error.InvalidInput;
                try pushInstr(arena, stack, .{ .loop = try create(arena, BlockInstr{ .block_type = bt, .body = body }) });
            },
            0x04 => {
                const bt = try readBlockTypeBytes(bytes, pos);
                var then_body: InstrList = .empty;
                var else_body: InstrList = .empty;
                const end_kind = try parseInstrs(arena, bytes, pos, true, stack, &then_body);
                var has_else = false;
                if (end_kind == .else_) {
                    has_else = true;
                    const else_end = try parseInstrs(arena, bytes, pos, false, stack, &else_body);
                    if (else_end != .end) return error.InvalidInput;
                }
                try pushInstr(arena, stack, .{
                    .if_ = try create(arena, IfInstr{
                        .block_type = bt,
                        .then_body = then_body,
                        .has_else = has_else,
                        .else_body = else_body,
                    }),
                });
            },
            0x0c => {
                const label = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .br = label });
            },
            0x0d => {
                const label = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .br_if = label });
            },
            0x0e => {
                const count = readU32(bytes, pos) catch return error.InvalidInput;
                const total = @as(usize, count) + 1;
                const targets = arena.alloc(u32, total) catch return error.OutOfMemory;
                for (0..total) |i| {
                    targets[i] = readU32(bytes, pos) catch return error.InvalidInput;
                }
                try pushInstr(arena, stack, .{ .br_table = targets });
            },
            0x0f => try pushInstr(arena, stack, .return_),
            0x10 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .call = idx });
            },
            0x12 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .return_call = idx });
            },
            0x13 => {
                _ = readU32(bytes, pos) catch return error.InvalidInput;
                _ = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .return_call_indirect = bytes[instr_start..pos.*] });
            },
            0x20 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .local_get = idx });
            },
            0x21 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .local_set = idx });
            },
            0x22 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .local_tee = idx });
            },
            0x41 => {
                const val = readS32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .i32_const = val });
            },
            0x42 => {
                const val = readS64(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .i64_const = val });
            },
            0x45...0xc4 => {
                try pushInstr(arena, stack, .{ .numeric_op = b });
            },
            0xd2 => {
                const idx = readU32(bytes, pos) catch return error.InvalidInput;
                try pushInstr(arena, stack, .{ .ref_func = idx });
            },
            else => {
                var probe = instr_start;
                const decoded = instr.decode(bytes, &probe) catch return error.InvalidInput;
                instr.skipImmediates(decoded.shape, bytes, &probe) catch return error.InvalidInput;
                pos.* = probe;
                try pushInstr(arena, stack, .{ .raw = bytes[instr_start..pos.*] });
            },
        }
    } else return error.InvalidInput;

    out_list.* = try newInstrList(arena, stack.items.len - stack_start);
    out_list.appendSliceAssumeCapacity(stack.items[stack_start..]);
    stack.items.len = stack_start; // `shrinkRetainingCapacity` fills the rest with 0xaa in safe builds.
    return end;
}

fn pushInstr(arena: std.mem.Allocator, list: *InstrList, inst: Instr) Error!void {
    if (list.items.len == list.capacity) {
        var larger = try newInstrList(arena, @max(64, list.capacity * 2));
        larger.appendSliceAssumeCapacity(list.items);
        list.* = larger;
    }
    list.appendAssumeCapacity(inst);
}

fn encodeInstrList(allocator: std.mem.Allocator, list: []const Instr, buf: *std.ArrayListUnmanaged(u8)) Error!void {
    for (list) |inst| {
        switch (inst) {
            .unreachable_ => buf.append(allocator, 0x00) catch return error.OutOfMemory,
            .nop => buf.append(allocator, 0x01) catch return error.OutOfMemory,
            .block => |b| {
                buf.append(allocator, 0x02) catch return error.OutOfMemory;
                buf.appendSlice(allocator, b.block_type.slice()) catch return error.OutOfMemory;
                try encodeInstrList(allocator, b.body.items, buf);
                buf.append(allocator, 0x0b) catch return error.OutOfMemory;
            },
            .loop => |l| {
                buf.append(allocator, 0x03) catch return error.OutOfMemory;
                buf.appendSlice(allocator, l.block_type.slice()) catch return error.OutOfMemory;
                try encodeInstrList(allocator, l.body.items, buf);
                buf.append(allocator, 0x0b) catch return error.OutOfMemory;
            },
            .if_ => |i| {
                buf.append(allocator, 0x04) catch return error.OutOfMemory;
                buf.appendSlice(allocator, i.block_type.slice()) catch return error.OutOfMemory;
                try encodeInstrList(allocator, i.then_body.items, buf);
                if (i.has_else) {
                    buf.append(allocator, 0x05) catch return error.OutOfMemory;
                    try encodeInstrList(allocator, i.else_body.items, buf);
                }
                buf.append(allocator, 0x0b) catch return error.OutOfMemory;
            },
            .br => |label| {
                buf.append(allocator, 0x0c) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, label);
            },
            .br_if => |label| {
                buf.append(allocator, 0x0d) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, label);
            },
            .br_table => |targets| {
                buf.append(allocator, 0x0e) catch return error.OutOfMemory;
                const count: u32 = @intCast(targets.len - 1);
                try appendU32Leb(allocator, buf, count);
                for (targets) |t| {
                    try appendU32Leb(allocator, buf, t);
                }
            },
            .return_ => buf.append(allocator, 0x0f) catch return error.OutOfMemory,
            .call => |idx| {
                buf.append(allocator, 0x10) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .return_call => |idx| {
                buf.append(allocator, 0x12) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .return_call_indirect => |raw| {
                buf.appendSlice(allocator, raw) catch return error.OutOfMemory;
            },
            .local_get => |idx| {
                buf.append(allocator, 0x20) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .local_set => |idx| {
                buf.append(allocator, 0x21) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .local_tee => |idx| {
                buf.append(allocator, 0x22) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .i32_const => |val| {
                buf.append(allocator, 0x41) catch return error.OutOfMemory;
                try appendS32Leb(allocator, buf, val);
            },
            .i64_const => |val| {
                buf.append(allocator, 0x42) catch return error.OutOfMemory;
                try appendS64Leb(allocator, buf, val);
            },
            .ref_func => |idx| {
                buf.append(allocator, 0xd2) catch return error.OutOfMemory;
                try appendU32Leb(allocator, buf, idx);
            },
            .numeric_op => |op| {
                buf.append(allocator, op) catch return error.OutOfMemory;
            },
            .raw => |raw| {
                buf.appendSlice(allocator, raw) catch return error.OutOfMemory;
            },
        }
    }
}

fn moduleIsMemory64(module: *const Mod.Module) bool {
    for (module.imports.items) |imp| {
        if (imp.kind == .memory) {
            if (imp.memory) |m| return m.limits.is_64;
        }
    }
    if (module.memories.items.len > 0) {
        return module.memories.items[0].type.limits.is_64;
    }
    return false;
}

/// Other threads can read and write shared memory at any time, and C code marks loads and stores
/// for them with `volatile`, which WebAssembly does not have. So no load or store may be moved,
/// merged, repeated or removed.
fn moduleHasSharedMemory(module: *const Mod.Module) bool {
    for (module.memories.items) |memory| {
        if (memory.type.limits.is_shared) return true;
    }
    return false;
}

fn parseFuncBody(arena: std.mem.Allocator, func: *const Mod.Func) Error!InstrList {
    var pos: usize = 0;
    var root_list: InstrList = .empty;
    const end_kind = try parseInstrBlock(arena, func.code_bytes, &pos, false, &root_list);
    if (end_kind != .end or pos != func.code_bytes.len) return error.InvalidInput;
    return root_list;
}

fn encodeFuncBody(allocator: std.mem.Allocator, list: []const Instr) Error![]const u8 {
    var out_buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out_buf.deinit(allocator);
    try encodeInstrList(allocator, list, &out_buf);
    out_buf.append(allocator, 0x0b) catch return error.OutOfMemory;
    return out_buf.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn replaceFuncCode(allocator: std.mem.Allocator, func: *Mod.Func, code_bytes: []const u8) void {
    if (func.owns_code_bytes and func.code_bytes.len > 0) {
        allocator.free(func.code_bytes);
    }
    func.code_bytes = code_bytes;
    func.owns_code_bytes = true;
}

inline fn matchPtrConst(inst: Instr, is_64: bool) ?i64 {
    return if (is_64)
        (if (inst == .i64_const) inst.i64_const else null)
    else
        (if (inst == .i32_const) @as(i64, inst.i32_const) else null);
}

inline fn makePtrConst(val: i64, is_64: bool) Instr {
    return if (is_64) .{ .i64_const = val } else .{ .i32_const = @intCast(val) };
}

inline fn ptrAddOp(is_64: bool) u8 {
    return if (is_64) 0x7c else 0x6a;
}

inline fn ptrSubOp(is_64: bool) u8 {
    return if (is_64) 0x7d else 0x6b;
}

inline fn maxMemArgOffset(is_64: bool) u64 {
    return if (is_64) std.math.maxInt(u64) else std.math.maxInt(u32);
}

/// Returns the new code, and changes only the locals of `func`.
fn runPasses(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *Mod.Module,
    func: *Mod.Func,
    optimize_mode: OptimizeMode,
    is_post_inline: bool,
    has_simd_cache: *?bool,
    callees: *const Callees,
) Error!OptimizedBody {
    const is_64 = moduleIsMemory64(module);
    const shared_memory = moduleHasSharedMemory(module);
    const old_types_len = module.module_types.items.len;

    var root_list = try parseFuncBody(arena, func);

    var had_offset_fold = false;
    var coalesced_once = false;
    for (0..max_pass_rounds) |_| {
        var changed = false;
        if (!shared_memory) {
            if (eliminateLeafStackCopy(&root_list, is_64)) changed = true;
            if (try forwardDeadStackCopyLoads(arena, &root_list, is_64)) changed = true;
            if (try eliminateReadOnlyStackCopyCalls(allocator, arena, module, func, &root_list, is_64, callees)) changed = true;
            if (try forwardAndEliminateMemoryOps(allocator, arena, module, func, &root_list, is_64)) changed = true;
        }
        if (try simplifyLocals(allocator, arena, module, func, &root_list, optimize_mode)) changed = true;
        if (try foldConstants(arena, &root_list, optimize_mode)) changed = true;
        if (try foldDerivedPtrOffsets(allocator, arena, module, func, &root_list, is_post_inline, is_64, &had_offset_fold)) {
            changed = true;
            if (!shared_memory) _ = try forwardDeadStackCopyLoads(arena, &root_list, is_64);
        }
        if (!shared_memory and
            try scalarizeShadowStackSlots(arena, module, func, &root_list, is_post_inline, is_64, had_offset_fold)) changed = true;
        if (try hoistLoopInvariantCode(arena, module, func, &root_list, optimize_mode, is_64)) changed = true;
        if (try simplifyControlFlow(arena, module, &root_list)) changed = true;
        if (eliminateDeadCode(&root_list)) changed = true;
        if (changed) {
            coalesced_once = false;
        } else {
            if (!coalesced_once) {
                coalesced_once = true;
                if (!shared_memory and
                    try coalesceConstantStores(arena, module, &root_list, is_post_inline, is_64, has_simd_cache)) continue;
            }
            break;
        }
    }

    if (try outlineAndMergeSharedExits(arena, module, func, &root_list, is_64)) {
        // Post-outline cleanup folds `block { <cond>; br_if 0; br @err_C }` into
        // `<cond>; i32.eqz; br_if @err_C`, inverts comparisons, and forwards newly adjacent loads.
        for (0..2) |_| {
            var post_changed = false;
            if (try simplifyControlFlow(arena, module, &root_list)) post_changed = true;
            if (try foldConstants(arena, &root_list, optimize_mode)) post_changed = true;
            if (!shared_memory and
                try forwardAndEliminateMemoryOps(allocator, arena, module, func, &root_list, is_64)) post_changed = true;
            if (try simplifyLocals(allocator, arena, module, func, &root_list, optimize_mode)) post_changed = true;
            if (eliminateDeadCode(&root_list)) post_changed = true;
            if (!post_changed) break;
        }
    }

    const compacted = compactLocals(arena, module, func, &root_list, is_64) catch return error.OutOfMemory;
    return .{
        .code_bytes = try encodeFuncBody(allocator, root_list.items),
        .locals_compacted = compacted,
        .has_new_type = module.module_types.items.len > old_types_len,
    };
}

fn runPostRound0RoCopyElision(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *Mod.Module,
    func: *Mod.Func,
    optimize_mode: OptimizeMode,
    callees: *const Callees,
) Error!bool {
    if (moduleHasSharedMemory(module)) return false;
    const is_64 = moduleIsMemory64(module);
    var root_list = try parseFuncBody(arena, func);

    if (!try eliminateReadOnlyStackCopyCalls(allocator, arena, module, func, &root_list, is_64, callees)) return false;

    for (0..2) |_| {
        var changed = false;
        if (try forwardAndEliminateMemoryOps(allocator, arena, module, func, &root_list, is_64)) changed = true;
        if (try simplifyLocals(allocator, arena, module, func, &root_list, optimize_mode)) changed = true;
        if (try simplifyControlFlow(arena, module, &root_list)) changed = true;
        if (eliminateDeadCode(&root_list)) changed = true;
        if (!changed) break;
    }
    const compacted = compactLocals(arena, module, func, &root_list, is_64) catch return error.OutOfMemory;

    replaceFuncCode(allocator, func, try encodeFuncBody(allocator, root_list.items));
    return compacted;
}

// ── Pass L: Local Simplification and Compaction ──────────────────────────

const MemAccessInfo = struct {
    opcode: u8,
    simd_sub: u32 = 0,
    align_val: u32,
    mem_idx: u32,
    offset: u64,
    size: u32,
};

fn decodeLoadAccess(inst: Instr) ?MemAccessInfo {
    if (inst != .raw) return null;
    const r = inst.raw;
    if (r.len == 0) return null;
    var pos: usize = 1;
    var simd_sub: u32 = 0;
    const size: u32 = switch (r[0]) {
        0x28, 0x2a, 0x34, 0x35 => 4,
        0x29, 0x2b => 8,
        0x2c, 0x2d, 0x30, 0x31 => 1,
        0x2e, 0x2f, 0x32, 0x33 => 2,
        0xfd => blk: {
            simd_sub = readU32(r, &pos) catch return null;
            break :blk switch (simd_sub) {
                0x00 => 16,
                0x01...0x06, 0x0a, 0x5d => 8,
                0x07 => 1,
                0x08 => 2,
                0x09, 0x5c => 4,
                else => return null,
            };
        },
        else => return null,
    };
    const align_raw = readU32(r, &pos) catch return null;
    const mem_idx = if ((align_raw & 0x40) != 0) (readU32(r, &pos) catch return null) else 0;
    const off_r = leb128.readU64Leb128(r[pos..]) catch return null;
    pos += off_r.bytes_read;
    if (pos != r.len) return null;
    return .{
        .opcode = r[0],
        .simd_sub = simd_sub,
        .align_val = align_raw & ~@as(u32, 0x40),
        .mem_idx = mem_idx,
        .offset = off_r.value,
        .size = size,
    };
}

fn decodeStoreAccess(inst: Instr) ?MemAccessInfo {
    if (inst != .raw) return null;
    const r = inst.raw;
    if (r.len == 0) return null;
    var pos: usize = 1;
    var simd_sub: u32 = 0;
    const size: u32 = switch (r[0]) {
        0x36, 0x38, 0x3e => 4,
        0x37, 0x39 => 8,
        0x3a, 0x3c => 1,
        0x3b, 0x3d => 2,
        0xfd => blk: {
            simd_sub = readU32(r, &pos) catch return null;
            break :blk switch (simd_sub) {
                0x0b => 16,
                0x58 => 1,
                0x59 => 2,
                0x5a => 4,
                0x5b => 8,
                else => return null,
            };
        },
        else => return null,
    };
    const align_raw = readU32(r, &pos) catch return null;
    const mem_idx = if ((align_raw & 0x40) != 0) (readU32(r, &pos) catch return null) else 0;
    const off_r = leb128.readU64Leb128(r[pos..]) catch return null;
    pos += off_r.bytes_read;
    if (r[0] == 0xfd and simd_sub >= 0x58 and simd_sub <= 0x5b) {
        if (pos >= r.len) return null;
        pos += 1;
    }
    if (pos != r.len) return null;
    return .{
        .opcode = r[0],
        .simd_sub = simd_sub,
        .align_val = align_raw & ~@as(u32, 0x40),
        .mem_idx = mem_idx,
        .offset = off_r.value,
        .size = size,
    };
}

fn encodeLoadInstr(
    arena: std.mem.Allocator,
    access: MemAccessInfo,
    new_align: u32,
    new_offset: u64,
) Error!Instr {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    buf.append(arena, access.opcode) catch return error.OutOfMemory;
    if (access.opcode == 0xfd) {
        appendU32Leb(arena, &buf, access.simd_sub) catch return error.OutOfMemory;
    }
    appendU32Leb(arena, &buf, new_align) catch return error.OutOfMemory;
    var off_tmp: [leb128.max_u64_bytes]u8 = undefined;
    const off_n = leb128.writeU64Leb128(&off_tmp, new_offset);
    buf.appendSlice(arena, off_tmp[0..off_n]) catch return error.OutOfMemory;
    return .{ .raw = buf.items };
}

fn encodeStoreInstr(
    arena: std.mem.Allocator,
    access: MemAccessInfo,
    new_align: u32,
    new_offset: u64,
) Error!Instr {
    return encodeLoadInstr(arena, access, new_align, new_offset);
}

fn canEliminateLeafStackCopyInSlice(
    slice: []const Instr,
    tmp_local: u32,
    src_param: u32,
    copy_size: u64,
    allow_return: bool,
    is_64: bool,
) bool {
    const add_op = ptrAddOp(is_64);
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b| {
                if (!canEliminateLeafStackCopyInSlice(b.body.items, tmp_local, src_param, copy_size, allow_return, is_64)) return false;
            },
            .loop => |l| {
                if (!canEliminateLeafStackCopyInSlice(l.body.items, tmp_local, src_param, copy_size, allow_return, is_64)) return false;
            },
            .if_ => |i| {
                if (!canEliminateLeafStackCopyInSlice(i.then_body.items, tmp_local, src_param, copy_size, allow_return, is_64)) return false;
                if (i.has_else and !canEliminateLeafStackCopyInSlice(i.else_body.items, tmp_local, src_param, copy_size, allow_return, is_64)) return false;
            },
            .return_ => if (!allow_return) return false,
            .unreachable_, .call, .return_call, .return_call_indirect => return false,
            .local_set, .local_tee => |lidx| if (lidx == tmp_local or lidx == src_param) return false,
            .local_get => |lidx| if (lidx == tmp_local) {
                if (idx + 1 < slice.len) {
                    if (decodeLoadAccess(slice[idx + 1])) |access| {
                        if (access.mem_idx == 0 and access.offset + access.size <= copy_size) continue;
                    }
                }
                if (idx + 3 < slice.len and
                    slice[idx + 2] == .numeric_op and slice[idx + 2].numeric_op == add_op)
                {
                    if (matchPtrConst(slice[idx + 1], is_64)) |off_c| {
                        if (off_c >= 0) {
                            if (decodeLoadAccess(slice[idx + 3])) |access| {
                                const add_off: u64 = @intCast(off_c);
                                if (access.mem_idx == 0 and add_off + access.offset + access.size <= copy_size) continue;
                            }
                        }
                    }
                }
                return false;
            },
            .raw => |r| {
                if (r.len == 0) return false;
                switch (r[0]) {
                    0x10...0x15, 0x24, 0x26, 0x36...0x3e, 0x40, 0xfb, 0xfe => return false,
                    0xfc => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return false;
                        if (sub > 0x07 and !(sub >= 0x13 and sub <= 0x16)) return false;
                    },
                    0xfd => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return false;
                        if (sub == 0x0b or (sub >= 0x58 and sub <= 0x5b)) return false;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return true;
}

fn rewriteLocalGetInSlice(slice: []Instr, from_local: u32, to_local: u32) void {
    for (slice) |*inst| {
        switch (inst.*) {
            .local_get => |*idx| if (idx.* == from_local) {
                idx.* = to_local;
            },
            .block => |b| rewriteLocalGetInSlice(b.body.items, from_local, to_local),
            .loop => |l| rewriteLocalGetInSlice(l.body.items, from_local, to_local),
            .if_ => |i| {
                rewriteLocalGetInSlice(i.then_body.items, from_local, to_local);
                if (i.has_else) rewriteLocalGetInSlice(i.else_body.items, from_local, to_local);
            },
            else => {},
        }
    }
}

fn eliminateLeafStackCopy(root_list: *InstrList, is_64: bool) bool {
    const items = root_list.items;
    if (items.len < 8) return false;

    const add_op = ptrAddOp(is_64);
    const sub_op = ptrSubOp(is_64);

    // Match stage2_wasm leaf by-value aggregate copy prologue:
    //   0: global.get _          (.raw { 0x23, 0x00 })
    //   1: i32/i64.const stack_sz (stack_sz > 0)
    //   2: i32/i64.sub
    //   3: local.tee tmp         (.local_tee tmp_local)
    //   [optional 4..6: global.set 0; local.get tmp]
    //   local.get src            (.local_get src_param, src_param != tmp_local)
    //   i32/i64.const copy_sz    (0 < copy_sz <= stack_sz)
    //   memory.copy 0 0          (.raw { 0xfc, 0x0a, 0x00, 0x00 })
    if (items[0] != .raw or !std.mem.eql(u8, items[0].raw, &.{ 0x23, 0x00 })) return false;
    const stack_size = matchPtrConst(items[1], is_64) orelse return false;
    if (stack_size <= 0) return false;
    if (items[2] != .numeric_op or items[2].numeric_op != sub_op) return false;
    if (items[3] != .local_tee) return false;
    const tmp_local = items[3].local_tee;

    var prologue_len: usize = 7;
    var has_global_set_in_prologue = false;
    if (items.len >= 10 and
        items[4] == .raw and std.mem.eql(u8, items[4].raw, &.{ 0x24, 0x00 }) and
        items[5] == .local_get and items[5].local_get == tmp_local)
    {
        prologue_len = 9;
        has_global_set_in_prologue = true;
    }

    if (items.len <= prologue_len) return false;
    if (items[prologue_len - 3] != .local_get) return false;
    const src_param = items[prologue_len - 3].local_get;
    if (src_param == tmp_local) return false;
    const copy_size = matchPtrConst(items[prologue_len - 2], is_64) orelse return false;
    if (copy_size <= 0 or copy_size > stack_size) return false;
    if (items[prologue_len - 1] != .raw or !std.mem.eql(u8, items[prologue_len - 1].raw, &.{ 0xfc, 0x0a, 0x00, 0x00 })) return false;

    const has_trailing_return = items[items.len - 1] == .return_;
    const pre_ret_end = if (has_trailing_return) items.len - 1 else items.len;
    const has_epilogue = pre_ret_end >= prologue_len + 4 and
        items[pre_ret_end - 4] == .local_get and items[pre_ret_end - 4].local_get == tmp_local and
        (matchPtrConst(items[pre_ret_end - 3], is_64) orelse -1) == stack_size and
        items[pre_ret_end - 2] == .numeric_op and items[pre_ret_end - 2].numeric_op == add_op and
        items[pre_ret_end - 1] == .raw and std.mem.eql(u8, items[pre_ret_end - 1].raw, &.{ 0x24, 0x00 });

    if (has_global_set_in_prologue and !has_epilogue) return false;

    const body_end = if (has_epilogue) pre_ret_end - 4 else items.len;
    if (body_end < prologue_len) return false;

    if (!canEliminateLeafStackCopyInSlice(
        items[prologue_len..body_end],
        tmp_local,
        src_param,
        @intCast(copy_size),
        !has_epilogue,
        is_64,
    )) return false;

    rewriteLocalGetInSlice(root_list.items[prologue_len..body_end], tmp_local, src_param);

    const body_len = body_end - prologue_len;
    std.mem.copyForwards(Instr, root_list.items[0..body_len], root_list.items[prologue_len..body_end]);
    var new_len = body_len;
    if (has_epilogue and has_trailing_return) {
        root_list.items[new_len] = .return_;
        new_len += 1;
    }
    root_list.shrinkRetainingCapacity(new_len);
    return true;
}

const StackCopyCand = struct {
    start_idx: usize,
    end_idx: usize,
    dst_offset: u64,
    src_local: u32,
    src_offset: u64,
    copy_len: u64,
};

fn matchStackFrameCopyAt(slice: []const Instr, idx: usize, fp: u32, is_64: bool) ?StackCopyCand {
    if (idx >= slice.len or slice[idx] != .local_get or slice[idx].local_get != fp) return null;

    const add_op = ptrAddOp(is_64);

    // 1. `memory.copy` form: `local.get fp; [ptr_const dst_off; ptr_add;] local.get src; [ptr_const src_off; ptr_add;] ptr_const len; memory.copy 0, 0`
    blk: {
        var pos = idx + 1;
        var dst_offset: u64 = 0;
        if (pos + 1 < slice.len and
            slice[pos + 1] == .numeric_op and slice[pos + 1].numeric_op == add_op)
        {
            if (matchPtrConst(slice[pos], is_64)) |off_c| {
                if (off_c >= 0) {
                    dst_offset = @intCast(off_c);
                    pos += 2;
                }
            }
        }
        if (pos >= slice.len or slice[pos] != .local_get) break :blk;
        const src_local = slice[pos].local_get;
        pos += 1;
        var src_offset: u64 = 0;
        if (pos + 1 < slice.len and
            slice[pos + 1] == .numeric_op and slice[pos + 1].numeric_op == add_op)
        {
            if (matchPtrConst(slice[pos], is_64)) |off_c| {
                if (off_c >= 0) {
                    src_offset = @intCast(off_c);
                    pos += 2;
                }
            }
        }
        if (pos + 1 >= slice.len) break :blk;
        const len_c = matchPtrConst(slice[pos], is_64) orelse break :blk;
        if (len_c <= 0) break :blk;
        const copy_len: u64 = @intCast(len_c);
        if (slice[pos + 1] != .raw or !std.mem.eql(u8, slice[pos + 1].raw, &.{ 0xfc, 0x0a, 0x00, 0x00 })) break :blk;
        return .{
            .start_idx = idx,
            .end_idx = pos + 2,
            .dst_offset = dst_offset,
            .src_local = src_local,
            .src_offset = src_offset,
            .copy_len = copy_len,
        };
    }

    // 2. Unrolled `CodeGen.memcpy` chunk copy (`1 <= K <= 12` chunks):
    // `K` triples of `(local.get fp; local.get src_local; <load src_offset + off_c>)`
    // followed by `K` reverse-order stores `<store dst_offset + off_{K - 1 - s}>`.
    if (idx + 4 <= slice.len and slice[idx + 1] == .local_get) {
        const u_src_local = slice[idx + 1].local_get;
        // Pattern 2a: sequential chunk copy (`local.get fp; local.get src; <load>; <store>` repeated)
        {
            var seq_chunks: usize = 0;
            var seq_base_src: u64 = 0;
            var seq_base_dst: u64 = 0;
            var seq_len: u64 = 0;
            var prev_size: u32 = 16;
            while (seq_chunks < 12 and idx + 4 * (seq_chunks + 1) <= slice.len) {
                const base_i = idx + 4 * seq_chunks;
                if (slice[base_i] != .local_get or slice[base_i].local_get != fp) break;
                if (slice[base_i + 1] != .local_get or slice[base_i + 1].local_get != u_src_local) break;
                const load_acc = decodeLoadAccess(slice[base_i + 2]) orelse break;
                const st_acc = decodeStoreAccess(slice[base_i + 3]) orelse break;
                if (load_acc.mem_idx != 0 or st_acc.mem_idx != 0) break;
                if (load_acc.size > prev_size) break;
                const match_op = switch (load_acc.opcode) {
                    0x28 => st_acc.opcode == 0x36,
                    0x29 => st_acc.opcode == 0x37,
                    0x2d => st_acc.opcode == 0x3a,
                    0x2f => st_acc.opcode == 0x3b,
                    0xfd => load_acc.simd_sub == 0x00 and st_acc.opcode == 0xfd and st_acc.simd_sub == 0x0b,
                    else => false,
                };
                if (!match_op) break;
                if (seq_chunks == 0) {
                    seq_base_src = load_acc.offset;
                    seq_base_dst = st_acc.offset;
                } else {
                    const exp_src = std.math.add(u64, seq_base_src, seq_len) catch break;
                    const exp_dst = std.math.add(u64, seq_base_dst, seq_len) catch break;
                    if (load_acc.offset != exp_src or st_acc.offset != exp_dst) break;
                }
                seq_len += load_acc.size;
                prev_size = load_acc.size;
                seq_chunks += 1;
            }
            if (seq_chunks >= 2 or seq_len >= 16) {
                return .{
                    .start_idx = idx,
                    .end_idx = idx + 4 * seq_chunks,
                    .dst_offset = seq_base_dst,
                    .src_local = u_src_local,
                    .src_offset = seq_base_src,
                    .copy_len = seq_len,
                };
            }
        }
        // Pattern 2b: stacked chunk copy (all loads then all stores in reverse order)
        const ChunkInfo = struct {
            opcode: u8,
            simd_sub: u32,
            rel_off: u64,
            size: u32,
        };
        var chunks: [12]ChunkInfo = undefined;
        var max_chunks: usize = 0;
        var base_src_off: u64 = 0;
        var running_len: u64 = 0;
        while (max_chunks < chunks.len and idx + 3 * max_chunks + 2 < slice.len) {
            const base_i = idx + 3 * max_chunks;
            if (slice[base_i] != .local_get or slice[base_i].local_get != fp) break;
            if (slice[base_i + 1] != .local_get or slice[base_i + 1].local_get != u_src_local) break;
            const load_acc = decodeLoadAccess(slice[base_i + 2]) orelse break;
            if (load_acc.mem_idx != 0) break;
            const valid_load = switch (load_acc.opcode) {
                0x28, 0x29, 0x2d, 0x2f => true,
                0xfd => load_acc.simd_sub == 0x00,
                else => false,
            };
            if (!valid_load) break;
            if (max_chunks == 0) {
                base_src_off = load_acc.offset;
            } else {
                const exp_src = std.math.add(u64, base_src_off, running_len) catch break;
                if (load_acc.offset != exp_src) break;
            }
            chunks[max_chunks] = .{
                .opcode = load_acc.opcode,
                .simd_sub = load_acc.simd_sub,
                .rel_off = running_len,
                .size = load_acc.size,
            };
            running_len += load_acc.size;
            max_chunks += 1;
        }
        var chunk_count = max_chunks;
        while (chunk_count >= 1) : (chunk_count -= 1) {
            const total_len = chunks[chunk_count - 1].rel_off + chunks[chunk_count - 1].size;
            if (chunk_count < 2 and total_len < 16) continue;
            if (idx + 4 * chunk_count > slice.len) continue;
            const store_start = idx + 3 * chunk_count;
            const last_store = decodeStoreAccess(slice[store_start + chunk_count - 1]) orelse continue;
            const base_dst_off = last_store.offset;
            var stores_ok = true;
            for (0..chunk_count) |s| {
                const chunk = chunks[chunk_count - 1 - s];
                const st_acc = decodeStoreAccess(slice[store_start + s]) orelse {
                    stores_ok = false;
                    break;
                };
                const exp_dst = std.math.add(u64, base_dst_off, chunk.rel_off) catch {
                    stores_ok = false;
                    break;
                };
                if (st_acc.mem_idx != 0 or st_acc.offset != exp_dst) {
                    stores_ok = false;
                    break;
                }
                const match_op = switch (chunk.opcode) {
                    0x28 => st_acc.opcode == 0x36,
                    0x29 => st_acc.opcode == 0x37,
                    0x2d => st_acc.opcode == 0x3a,
                    0x2f => st_acc.opcode == 0x3b,
                    0xfd => st_acc.opcode == 0xfd and st_acc.simd_sub == 0x0b,
                    else => false,
                };
                if (!match_op) {
                    stores_ok = false;
                    break;
                }
            }
            if (stores_ok) {
                return .{
                    .start_idx = idx,
                    .end_idx = idx + 4 * chunk_count,
                    .dst_offset = base_dst_off,
                    .src_local = u_src_local,
                    .src_offset = base_src_off,
                    .copy_len = total_len,
                };
            }
        }
    }

    return null;
}

fn matchFpSrcCopyAt(slice: []const Instr, idx: usize, fp: u32, is_64: bool) ?struct { end_idx: usize, src_offset: u64, copy_len: u64 } {
    var pos = idx;
    if (pos >= slice.len or slice[pos] != .local_get or slice[pos].local_get != fp) return null;
    pos += 1;
    const add_op = ptrAddOp(is_64);
    var src_offset: u64 = 0;
    if (pos + 1 < slice.len and
        slice[pos + 1] == .numeric_op and slice[pos + 1].numeric_op == add_op)
    {
        if (matchPtrConst(slice[pos], is_64)) |off_c| {
            if (off_c >= 0) {
                src_offset = @intCast(off_c);
                pos += 2;
            }
        }
    }
    if (pos + 1 >= slice.len) return null;
    const len_c = matchPtrConst(slice[pos], is_64) orelse return null;
    if (len_c <= 0) return null;
    const copy_len: u64 = @intCast(len_c);
    if (slice[pos + 1] != .raw or !std.mem.eql(u8, slice[pos + 1].raw, &.{ 0xfc, 0x0a, 0x00, 0x00 })) return null;
    return .{
        .end_idx = pos + 2,
        .src_offset = src_offset,
        .copy_len = copy_len,
    };
}

fn matchFpFillAt(slice: []const Instr, idx: usize, fp: u32, is_64: bool) ?struct { end_idx: usize, dst_offset: u64, fill_len: u64 } {
    var pos = idx;
    if (pos >= slice.len or slice[pos] != .local_get or slice[pos].local_get != fp) return null;
    pos += 1;
    const add_op = ptrAddOp(is_64);
    var dst_offset: u64 = 0;
    if (pos + 1 < slice.len and
        slice[pos + 1] == .numeric_op and slice[pos + 1].numeric_op == add_op)
    {
        if (matchPtrConst(slice[pos], is_64)) |off_c| {
            if (off_c >= 0) {
                dst_offset = @intCast(off_c);
                pos += 2;
            }
        }
    }
    if (pos >= slice.len or !isPureZeroPopInstr(slice[pos])) return null;
    if (slice[pos] == .local_get and slice[pos].local_get == fp) return null;
    pos += 1;
    if (pos + 1 >= slice.len) return null;
    const len_c = matchPtrConst(slice[pos], is_64) orelse return null;
    if (len_c <= 0) return null;
    const fill_len: u64 = @intCast(len_c);
    if (slice[pos + 1] != .raw or !std.mem.eql(u8, slice[pos + 1].raw, &.{ 0xfc, 0x0b, 0x00 })) return null;
    return .{
        .end_idx = pos + 2,
        .dst_offset = dst_offset,
        .fill_len = fill_len,
    };
}

fn rangesOverlap(a_start: u64, a_len: u64, b_start: u64, b_len: u64) bool {
    return a_start < b_start + b_len and b_start < a_start + a_len;
}

fn verifyDisjointFpUsesInSlice(
    slice: []const Instr,
    fp: u32,
    sp_save: ?u32,
    slot_start: u64,
    slot_len: u64,
    target_slice_ptr: ?[*]const Instr,
    skip_start: ?usize,
    skip_end: ?usize,
    window_start: ?usize,
    window_end: ?usize,
    is_64: bool,
) bool {
    const is_target = target_slice_ptr != null and slice.ptr == target_slice_ptr.?;
    const add_op = ptrAddOp(is_64);
    const sub_op = ptrSubOp(is_64);
    var i: usize = 0;
    while (i < slice.len) {
        if (is_target and skip_start != null and i >= skip_start.? and i < skip_end.?) {
            i = skip_end.?;
            continue;
        }
        const in_window = is_target and window_start != null and i >= window_start.? and i < window_end.?;
        const inst = slice[i];
        switch (inst) {
            .block => |b| {
                if (!verifyDisjointFpUsesInSlice(b.body.items, fp, sp_save, slot_start, slot_len, target_slice_ptr, skip_start, skip_end, window_start, window_end, is_64)) return false;
            },
            .loop => |l| {
                if (!verifyDisjointFpUsesInSlice(l.body.items, fp, sp_save, slot_start, slot_len, target_slice_ptr, skip_start, skip_end, window_start, window_end, is_64)) return false;
            },
            .if_ => |if_inst| {
                if (!verifyDisjointFpUsesInSlice(if_inst.then_body.items, fp, sp_save, slot_start, slot_len, target_slice_ptr, skip_start, skip_end, window_start, window_end, is_64)) return false;
                if (if_inst.has_else and !verifyDisjointFpUsesInSlice(if_inst.else_body.items, fp, sp_save, slot_start, slot_len, target_slice_ptr, skip_start, skip_end, window_start, window_end, is_64)) return false;
            },
            .local_set, .local_tee => |lidx| {
                if (lidx == fp) return false;
                if (sp_save != null and lidx == sp_save.?) return false;
            },
            .local_get => |lidx| {
                if (sp_save != null and lidx == sp_save.?) {
                    if (i + 1 < slice.len and slice[i + 1] == .raw and std.mem.eql(u8, slice[i + 1].raw, &.{ 0x24, 0x00 })) {
                        i += 2;
                        continue;
                    }
                    return false;
                }
                if (lidx == fp) {
                    // 1. Direct load: `local.get fp; <load>`
                    if (i + 1 < slice.len) {
                        if (decodeLoadAccess(slice[i + 1])) |access| {
                            if (access.mem_idx != 0) return false;
                            if (in_window and access.offset >= slot_start and access.offset + access.size <= slot_start + slot_len) {
                                i += 2;
                                continue;
                            }
                            if (!rangesOverlap(access.offset, access.size, slot_start, slot_len)) {
                                i += 2;
                                continue;
                            }
                            return false;
                        }
                    }
                    // 2. Offset load: `local.get fp; ptr_const C; ptr_add; <load>`
                    if (i + 3 < slice.len and
                        slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                    {
                        if (matchPtrConst(slice[i + 1], is_64)) |off_c| {
                            if (off_c >= 0) {
                                if (decodeLoadAccess(slice[i + 3])) |access| {
                                    if (access.mem_idx != 0) return false;
                                    const total_off = @as(u64, @intCast(off_c)) + access.offset;
                                    if (in_window and total_off >= slot_start and total_off + access.size <= slot_start + slot_len) {
                                        i += 4;
                                        continue;
                                    }
                                    if (!rangesOverlap(total_off, access.size, slot_start, slot_len)) {
                                        i += 4;
                                        continue;
                                    }
                                    return false;
                                }
                            }
                        }
                    }
                    // 2b. Indexed load in window: `local.get fp; [ptr_const C; ptr_add;] <index_expr>; ptr_add; <load>`
                    if (in_window) {
                        const base_off_opt: ?u64 = if (i + 3 < slice.len and
                            slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                        blk_bo: {
                            const oc = matchPtrConst(slice[i + 1], is_64) orelse break :blk_bo null;
                            break :blk_bo if (oc >= 0) @as(u64, @intCast(oc)) else null;
                        } else null;
                        const base_off: u64 = base_off_opt orelse 0;
                        const expr_start: usize = if (base_off_opt != null) i + 3 else i + 1;
                        if (findSingleValueIndexLoadIdx(slice, expr_start, fp, is_64)) |add_idx| {
                            if (add_idx + 1 < window_end.? and
                                (sp_save == null or !sliceUsesLocalOrEarlyExit(slice[expr_start..add_idx], sp_save.?, null, false)))
                            {
                                const access = decodeLoadAccess(slice[add_idx + 1]).?;
                                const total_base_off = base_off + access.offset;
                                if (total_base_off >= slot_start and
                                    total_base_off + access.size <= slot_start + slot_len and
                                    base_off >= slot_start)
                                {
                                    i = add_idx + 2;
                                    continue;
                                }
                            }
                        }
                    }
                    // 3. Direct store: `local.get fp; <val_expr>; <store>`
                    if (findSingleValueStoreIdx(slice, i + 1, fp)) |store_idx| {
                        const access = decodeStoreAccess(slice[store_idx]).?;
                        if (access.mem_idx == 0 and
                            !rangesOverlap(access.offset, access.size, slot_start, slot_len) and
                            verifyDisjointFpUsesInSlice(slice[i + 1 .. store_idx], fp, sp_save, slot_start, slot_len, null, null, null, null, null, is_64))
                        {
                            i = store_idx + 1;
                            continue;
                        }
                    }
                    // 4. Offset store: `local.get fp; ptr_const C; ptr_add; <val_expr>; <store>`
                    if (i + 3 < slice.len and
                        slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                    {
                        if (matchPtrConst(slice[i + 1], is_64)) |off_c| {
                            if (off_c >= 0) {
                                if (findSingleValueStoreIdx(slice, i + 3, fp)) |store_idx| {
                                    const access = decodeStoreAccess(slice[store_idx]).?;
                                    const total_off = @as(u64, @intCast(off_c)) + access.offset;
                                    if (access.mem_idx == 0 and
                                        !rangesOverlap(total_off, access.size, slot_start, slot_len) and
                                        verifyDisjointFpUsesInSlice(slice[i + 3 .. store_idx], fp, sp_save, slot_start, slot_len, null, null, null, null, null, is_64))
                                    {
                                        i = store_idx + 1;
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                    // 5. Disjoint `memory.copy` / unrolled copy into `fp + D2`
                    if (matchStackFrameCopyAt(slice, i, fp, is_64)) |other_copy| {
                        if (!rangesOverlap(other_copy.dst_offset, other_copy.copy_len, slot_start, slot_len) and
                            (other_copy.src_local != fp or !rangesOverlap(other_copy.src_offset, other_copy.copy_len, slot_start, slot_len)) and
                            (sp_save == null or other_copy.src_local != sp_save.?))
                        {
                            i = other_copy.end_idx;
                            continue;
                        }
                    }
                    if (matchFpSrcCopyAt(slice, i, fp, is_64)) |src_copy| {
                        if (!rangesOverlap(src_copy.src_offset, src_copy.copy_len, slot_start, slot_len)) {
                            i = src_copy.end_idx;
                            continue;
                        }
                    }
                    if (matchFpFillAt(slice, i, fp, is_64)) |fill_cand| {
                        if (!rangesOverlap(fill_cand.dst_offset, fill_cand.fill_len, slot_start, slot_len)) {
                            i = fill_cand.end_idx;
                            continue;
                        }
                    }
                    // 6. Disjoint address computation `local.get fp; ptr_const C; ptr_add` where `C >= slot_start + slot_len`
                    if (i + 2 < slice.len and
                        slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                    {
                        if (matchPtrConst(slice[i + 1], is_64)) |off_c| {
                            if (off_c >= 0 and @as(u64, @intCast(off_c)) >= slot_start + slot_len) {
                                const has_backward_arith = (i + 3 < slice.len and slice[i + 3] == .numeric_op and slice[i + 3].numeric_op == sub_op) or
                                    (i + 4 < slice.len and (matchPtrConst(slice[i + 3], is_64) orelse 0) < 0 and
                                        slice[i + 4] == .numeric_op and slice[i + 4].numeric_op == add_op);
                                if (!has_backward_arith) {
                                    i += 3;
                                    continue;
                                }
                            }
                        }
                    }
                    return false;
                }
            },
            else => {},
        }
        i += 1;
    }
    return true;
}

fn sliceUsesLocalOrEarlyExit(slice: []const Instr, fp: u32, sp_save: ?u32, forbid_return_or_trap: bool) bool {
    for (slice) |inst| {
        switch (inst) {
            .local_get, .local_set, .local_tee => |lidx| {
                if (lidx == fp) return true;
                if (sp_save != null and lidx == sp_save.?) return true;
            },
            .return_, .unreachable_ => if (forbid_return_or_trap) return true,
            .block => |b| if (sliceUsesLocalOrEarlyExit(b.body.items, fp, sp_save, forbid_return_or_trap)) return true,
            .loop => |l| if (sliceUsesLocalOrEarlyExit(l.body.items, fp, sp_save, forbid_return_or_trap)) return true,
            .if_ => |if_inst| {
                if (sliceUsesLocalOrEarlyExit(if_inst.then_body.items, fp, sp_save, forbid_return_or_trap)) return true;
                if (if_inst.has_else and sliceUsesLocalOrEarlyExit(if_inst.else_body.items, fp, sp_save, forbid_return_or_trap)) return true;
            },
            else => {},
        }
    }
    return false;
}

const ShadowStackFrame = struct {
    fp: u32,
    sp_save: ?u32,
    frame_size: u64,
    body_start: usize,
    body_end: usize,
    epilogue_end: usize,
    has_epilogue: bool,
    has_trailing_return: bool,
};

fn isPureReturnValuePush(inst: Instr, fp: u32, sp_save: ?u32) bool {
    return switch (inst) {
        .local_get => |lidx| lidx != fp and (sp_save == null or lidx != sp_save.?),
        .i32_const, .i64_const, .ref_func => true,
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x43, 0x44, 0xd0 => true,
            0xfd => blk: {
                var p: usize = 1;
                const sub = readU32(r, &p) catch break :blk false;
                break :blk sub == 0x0c;
            },
            else => false,
        },
        else => false,
    };
}

fn detectShadowStackFrame(items: []const Instr, is_64: bool) ?ShadowStackFrame {
    if (items.len < 6) return null;

    const add_op = ptrAddOp(is_64);
    const sub_op = ptrSubOp(is_64);
    const has_trailing_return = items[items.len - 1] == .return_;
    const pre_ret_end = if (has_trailing_return) items.len - 1 else items.len;

    if (items[0] != .raw or !std.mem.eql(u8, items[0].raw, &.{ 0x23, 0x00 })) return null;

    var fp: u32 = 0;
    var sp_save: ?u32 = null;
    var frame_size: u64 = 0;
    var body_start: usize = 0;
    var body_end: usize = 0;
    var epilogue_end: usize = pre_ret_end;
    var has_epilogue = false;

    if (pre_ret_end >= 9 and
        items[2] == .numeric_op and items[2].numeric_op == sub_op and
        (items[3] == .local_tee or items[3] == .local_set) and
        items[4] == .raw and std.mem.eql(u8, items[4].raw, &.{ 0x24, 0x00 }))
    {
        if (matchPtrConst(items[1], is_64)) |cand_sz| {
            if (cand_sz > 0) {
                const cand_fp = if (items[3] == .local_tee) items[3].local_tee else items[3].local_set;
                var epi_end = pre_ret_end;
                while (epi_end > 9 and isPureReturnValuePush(items[epi_end - 1], cand_fp, null)) {
                    epi_end -= 1;
                }
                if (epi_end >= 9 and
                    items[epi_end - 4] == .local_get and items[epi_end - 4].local_get == cand_fp and
                    (matchPtrConst(items[epi_end - 3], is_64) orelse -1) == cand_sz and
                    items[epi_end - 2] == .numeric_op and items[epi_end - 2].numeric_op == add_op and
                    items[epi_end - 1] == .raw and std.mem.eql(u8, items[epi_end - 1].raw, &.{ 0x24, 0x00 }))
                {
                    fp = cand_fp;
                    frame_size = @intCast(cand_sz);
                    body_start = 5;
                    body_end = epi_end - 4;
                    epilogue_end = epi_end;
                    has_epilogue = true;
                }
            }
        }
    }

    if (body_start == 0 and pre_ret_end >= 8 and
        items[1] == .local_tee and
        items[3] == .numeric_op and items[3].numeric_op == sub_op and
        (items[4] == .local_tee or items[4] == .local_set) and
        items[5] == .raw and std.mem.eql(u8, items[5].raw, &.{ 0x24, 0x00 }))
    {
        if (matchPtrConst(items[2], is_64)) |cand_sz| {
            if (cand_sz > 0) {
                const cand_sp = items[1].local_tee;
                const cand_fp = if (items[4] == .local_tee) items[4].local_tee else items[4].local_set;
                if (cand_sp != cand_fp) {
                    var epi_end = pre_ret_end;
                    while (epi_end > 8 and isPureReturnValuePush(items[epi_end - 1], cand_fp, cand_sp)) {
                        epi_end -= 1;
                    }
                    if (epi_end >= 8 and
                        items[epi_end - 2] == .local_get and items[epi_end - 2].local_get == cand_sp and
                        items[epi_end - 1] == .raw and std.mem.eql(u8, items[epi_end - 1].raw, &.{ 0x24, 0x00 }))
                    {
                        fp = cand_fp;
                        sp_save = cand_sp;
                        frame_size = @intCast(cand_sz);
                        body_start = 6;
                        body_end = epi_end - 2;
                        epilogue_end = epi_end;
                        has_epilogue = true;
                    }
                }
            }
        }
    }

    if (body_start == 0 and pre_ret_end >= 5 and
        items[2] == .numeric_op and items[2].numeric_op == sub_op and
        items[3] == .local_set)
    {
        if (matchPtrConst(items[1], is_64)) |cand_sz| {
            if (cand_sz > 0) {
                fp = items[3].local_set;
                frame_size = @intCast(cand_sz);
                body_start = 4;
                body_end = pre_ret_end;
                epilogue_end = pre_ret_end;
                has_epilogue = false;
            }
        }
    }

    if (body_start == 0 or body_end < body_start) return null;
    return .{
        .fp = fp,
        .sp_save = sp_save,
        .frame_size = frame_size,
        .body_start = body_start,
        .body_end = body_end,
        .epilogue_end = epilogue_end,
        .has_epilogue = has_epilogue,
        .has_trailing_return = has_trailing_return,
    };
}

fn matchEarlyReturnSpRestoreAt(
    slice: []const Instr,
    idx: usize,
    frame: ShadowStackFrame,
    is_64: bool,
) ?struct { restore_len: usize, end_idx: usize } {
    if (!frame.has_epilogue) return null;
    var restore_len: usize = 0;
    if (frame.sp_save) |sp_save| {
        if (idx + 2 <= slice.len and
            slice[idx] == .local_get and slice[idx].local_get == sp_save and
            slice[idx + 1] == .raw and std.mem.eql(u8, slice[idx + 1].raw, &.{ 0x24, 0x00 }))
        {
            restore_len = 2;
        }
    } else {
        const add_op = ptrAddOp(is_64);
        if (idx + 4 <= slice.len and
            slice[idx] == .local_get and slice[idx].local_get == frame.fp and
            (matchPtrConst(slice[idx + 1], is_64) orelse -1) == @as(i64, @intCast(frame.frame_size)) and
            slice[idx + 2] == .numeric_op and slice[idx + 2].numeric_op == add_op and
            slice[idx + 3] == .raw and std.mem.eql(u8, slice[idx + 3].raw, &.{ 0x24, 0x00 }))
        {
            restore_len = 4;
        }
    }
    if (restore_len == 0) return null;
    var k = idx + restore_len;
    while (k < slice.len and isPureReturnValuePush(slice[k], frame.fp, frame.sp_save)) : (k += 1) {}
    if (k < slice.len and slice[k] == .return_) {
        return .{ .restore_len = restore_len, .end_idx = k + 1 };
    }
    return null;
}

fn canStripDeadFrameWithEarlyExitsSlice(slice: []const Instr, frame: ShadowStackFrame, is_64: bool) bool {
    var i: usize = 0;
    while (i < slice.len) {
        switch (slice[i]) {
            .local_get => |lidx| {
                if (lidx == frame.fp or (frame.sp_save != null and lidx == frame.sp_save.?)) {
                    if (matchEarlyReturnSpRestoreAt(slice, i, frame, is_64)) |m| {
                        i = m.end_idx;
                        continue;
                    }
                    return false;
                }
            },
            .local_set, .local_tee => |lidx| {
                if (lidx == frame.fp) return false;
                if (frame.sp_save != null and lidx == frame.sp_save.?) return false;
            },
            .return_, .unreachable_ => if (frame.has_epilogue) return false,
            .block => |b| if (!canStripDeadFrameWithEarlyExitsSlice(b.body.items, frame, is_64)) return false,
            .loop => |l| if (!canStripDeadFrameWithEarlyExitsSlice(l.body.items, frame, is_64)) return false,
            .if_ => |if_inst| {
                if (!canStripDeadFrameWithEarlyExitsSlice(if_inst.then_body.items, frame, is_64)) return false;
                if (if_inst.has_else and !canStripDeadFrameWithEarlyExitsSlice(if_inst.else_body.items, frame, is_64)) return false;
            },
            else => {},
        }
        i += 1;
    }
    return true;
}

fn canStripDeadFrameWithEarlyExits(slice: []const Instr, frame: ShadowStackFrame, is_64: bool) bool {
    if (!frame.has_epilogue) return !sliceUsesLocalOrEarlyExit(slice, frame.fp, frame.sp_save, false);
    if (!canStripDeadFrameWithEarlyExitsSlice(slice, frame, is_64)) return false;
    return !hasBranchToDepth(slice, 0);
}

fn stripEarlyExitSpRestoresInSlice(
    arena: std.mem.Allocator,
    slice: []const Instr,
    frame: ShadowStackFrame,
    is_64: bool,
    out: *InstrList,
) Error!void {
    var i: usize = 0;
    while (i < slice.len) {
        switch (slice[i]) {
            .local_get => |lidx| {
                if (lidx == frame.fp or (frame.sp_save != null and lidx == frame.sp_save.?)) {
                    if (matchEarlyReturnSpRestoreAt(slice, i, frame, is_64)) |m| {
                        out.appendSlice(arena, slice[i + m.restore_len .. m.end_idx]) catch return error.OutOfMemory;
                        i = m.end_idx;
                        continue;
                    }
                }
                out.append(arena, slice[i]) catch return error.OutOfMemory;
            },
            .block => |b_in| {
                var b = b_in.*;
                var new_body: InstrList = .empty;
                try stripEarlyExitSpRestoresInSlice(arena, b.body.items, frame, is_64, &new_body);
                b.body = new_body;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var new_body: InstrList = .empty;
                try stripEarlyExitSpRestoresInSlice(arena, l.body.items, frame, is_64, &new_body);
                l.body = new_body;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                var new_then: InstrList = .empty;
                try stripEarlyExitSpRestoresInSlice(arena, if_inst.then_body.items, frame, is_64, &new_then);
                if_inst.then_body = new_then;
                if (if_inst.has_else) {
                    var new_else: InstrList = .empty;
                    try stripEarlyExitSpRestoresInSlice(arena, if_inst.else_body.items, frame, is_64, &new_else);
                    if_inst.else_body = new_else;
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
            },
            else => |inst| out.append(arena, inst) catch return error.OutOfMemory,
        }
        i += 1;
    }
}

fn tryForwardDeadStackCopyInSlice(
    arena: std.mem.Allocator,
    root_body: []const Instr,
    cur_list: *InstrList,
    fp: u32,
    sp_save: ?u32,
    frame_size: u64,
    is_64: bool,
) Error!bool {
    const body_slice = cur_list.items;
    const add_op = ptrAddOp(is_64);
    var matched_cand: ?StackCopyCand = null;
    var matched_window_end: usize = 0;

    var scan_idx: usize = 0;
    while (scan_idx < body_slice.len) : (scan_idx += 1) {
        const cand = matchStackFrameCopyAt(body_slice, scan_idx, fp, is_64) orelse continue;
        if (cand.dst_offset + cand.copy_len > frame_size) continue;
        if (sp_save != null and cand.src_local == sp_save.?) continue;
        if (cand.src_local == fp and rangesOverlap(cand.src_offset, cand.copy_len, cand.dst_offset, cand.copy_len)) continue;

        // Find the straight-line window after `cand.end_idx` before any memory write, call, branch, or modification of `src_local`/`fp`.
        var win_end = cand.end_idx;
        while (win_end < body_slice.len) {
            if (matchStackFrameCopyAt(body_slice, win_end, fp, is_64)) |other_copy| {
                if (!rangesOverlap(other_copy.dst_offset, other_copy.copy_len, cand.dst_offset, cand.copy_len) and
                    (cand.src_local == fp and !rangesOverlap(other_copy.dst_offset, other_copy.copy_len, cand.src_offset, cand.copy_len)) and
                    other_copy.src_local != cand.src_local)
                {
                    win_end = other_copy.end_idx;
                    continue;
                }
                break;
            }
            const winst = body_slice[win_end];
            const stop = switch (winst) {
                .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_, .call, .return_call, .return_call_indirect => true,
                .local_set, .local_tee => |lidx| lidx == cand.src_local or lidx == fp or (sp_save != null and lidx == sp_save.?),
                .raw => |r| blk: {
                    if (r.len == 0) break :blk true;
                    break :blk switch (r[0]) {
                        0x10...0x15, 0x24, 0x26, 0x36...0x3e, 0x40, 0xfb, 0xfe => true,
                        0xfc => sub_blk: {
                            var p: usize = 1;
                            const sub = readU32(r, &p) catch break :sub_blk true;
                            break :sub_blk sub > 0x07 and !(sub >= 0x13 and sub <= 0x16);
                        },
                        0xfd => sub_blk: {
                            var p: usize = 1;
                            const sub = readU32(r, &p) catch break :sub_blk true;
                            break :sub_blk sub == 0x0b or (sub >= 0x58 and sub <= 0x5b);
                        },
                        else => false,
                    };
                },
                else => false,
            };
            if (stop) break;
            win_end += 1;
        }

        var has_load_in_win = false;
        {
            var wi = cand.end_idx;
            while (wi < win_end) : (wi += 1) {
                if (body_slice[wi] == .local_get and body_slice[wi].local_get == fp) {
                    if (wi + 1 < win_end) {
                        if (decodeLoadAccess(body_slice[wi + 1])) |access| {
                            if (access.mem_idx == 0 and access.offset >= cand.dst_offset and access.offset + access.size <= cand.dst_offset + cand.copy_len) {
                                has_load_in_win = true;
                                break;
                            }
                        }
                    }
                    const base_off_opt: ?u64 = if (wi + 3 < win_end and
                        body_slice[wi + 2] == .numeric_op and body_slice[wi + 2].numeric_op == add_op)
                    blk_bo: {
                        const oc = matchPtrConst(body_slice[wi + 1], is_64) orelse break :blk_bo null;
                        break :blk_bo if (oc >= 0) @as(u64, @intCast(oc)) else null;
                    } else null;
                    if (base_off_opt) |off_c| {
                        if (decodeLoadAccess(body_slice[wi + 3])) |access| {
                            const total_off = off_c + access.offset;
                            if (access.mem_idx == 0 and total_off >= cand.dst_offset and total_off + access.size <= cand.dst_offset + cand.copy_len) {
                                has_load_in_win = true;
                                break;
                            }
                        }
                    }
                    const base_off: u64 = base_off_opt orelse 0;
                    const expr_start: usize = if (base_off_opt != null) wi + 3 else wi + 1;
                    if (findSingleValueIndexLoadIdx(body_slice, expr_start, fp, is_64)) |add_idx| {
                        if (add_idx + 1 < win_end) {
                            const access = decodeLoadAccess(body_slice[add_idx + 1]).?;
                            const total_base_off = base_off + access.offset;
                            if (total_base_off >= cand.dst_offset and
                                total_base_off + access.size <= cand.dst_offset + cand.copy_len and
                                base_off >= cand.dst_offset)
                            {
                                has_load_in_win = true;
                                break;
                            }
                        }
                    }
                }
            }
        }
        if (!has_load_in_win) continue;

        if (verifyDisjointFpUsesInSlice(
            root_body,
            fp,
            sp_save,
            cand.dst_offset,
            cand.copy_len,
            body_slice.ptr,
            cand.start_idx,
            cand.end_idx,
            cand.end_idx,
            win_end,
            is_64,
        )) {
            matched_cand = cand;
            matched_window_end = win_end;
            break;
        }
    }

    if (matched_cand) |cand| {
        var new_list: InstrList = .empty;
        new_list.ensureTotalCapacity(arena, body_slice.len) catch return error.OutOfMemory;

        var bi: usize = 0;
        while (bi < body_slice.len) {
            if (bi == cand.start_idx) {
                bi = cand.end_idx;
                continue;
            }
            if (bi >= cand.end_idx and bi < matched_window_end and
                body_slice[bi] == .local_get and body_slice[bi].local_get == fp)
            {
                if (bi + 1 < matched_window_end) {
                    if (decodeLoadAccess(body_slice[bi + 1])) |access| {
                        if (access.mem_idx == 0 and access.offset >= cand.dst_offset and access.offset + access.size <= cand.dst_offset + cand.copy_len) {
                            const rel_off = access.offset - cand.dst_offset;
                            const new_off = cand.src_offset + rel_off;
                            const shift_align: u32 = if (access.align_val == 0) 0 else @min(access.align_val, @ctz(cand.dst_offset | cand.src_offset | (@as(u64, 1) << @intCast(access.align_val))));
                            const new_load = try encodeLoadInstr(arena, access, shift_align, new_off);
                            new_list.append(arena, .{ .local_get = cand.src_local }) catch return error.OutOfMemory;
                            new_list.append(arena, new_load) catch return error.OutOfMemory;
                            bi += 2;
                            continue;
                        }
                    }
                }
                const base_off_opt: ?u64 = if (bi + 3 < matched_window_end and
                    body_slice[bi + 2] == .numeric_op and body_slice[bi + 2].numeric_op == add_op)
                blk_bo: {
                    const oc = matchPtrConst(body_slice[bi + 1], is_64) orelse break :blk_bo null;
                    break :blk_bo if (oc >= 0) @as(u64, @intCast(oc)) else null;
                } else null;
                if (base_off_opt) |off_c| {
                    if (decodeLoadAccess(body_slice[bi + 3])) |access| {
                        const total_off = off_c + access.offset;
                        if (access.mem_idx == 0 and total_off >= cand.dst_offset and total_off + access.size <= cand.dst_offset + cand.copy_len) {
                            const rel_off = total_off - cand.dst_offset;
                            const new_off = cand.src_offset + rel_off;
                            const shift_align: u32 = if (access.align_val == 0) 0 else @min(access.align_val, @ctz(cand.dst_offset | cand.src_offset | (@as(u64, 1) << @intCast(access.align_val))));
                            const new_load = try encodeLoadInstr(arena, access, shift_align, new_off);
                            new_list.append(arena, .{ .local_get = cand.src_local }) catch return error.OutOfMemory;
                            new_list.append(arena, new_load) catch return error.OutOfMemory;
                            bi += 4;
                            continue;
                        }
                    }
                }
                const base_off: u64 = base_off_opt orelse 0;
                const expr_start: usize = if (base_off_opt != null) bi + 3 else bi + 1;
                if (findSingleValueIndexLoadIdx(body_slice, expr_start, fp, is_64)) |add_idx| {
                    if (add_idx + 1 < matched_window_end) {
                        const access = decodeLoadAccess(body_slice[add_idx + 1]).?;
                        const total_base_off = base_off + access.offset;
                        if (total_base_off >= cand.dst_offset and
                            total_base_off + access.size <= cand.dst_offset + cand.copy_len and
                            base_off >= cand.dst_offset)
                        {
                            const new_ptr_off = cand.src_offset + (base_off - cand.dst_offset);
                            const max_ptr_imm: u64 = if (is_64) std.math.maxInt(i64) else std.math.maxInt(i32);
                            if (new_ptr_off <= max_ptr_imm) {
                                const shift_align: u32 = if (access.align_val == 0) 0 else @min(access.align_val, @ctz(cand.dst_offset | cand.src_offset | (@as(u64, 1) << @intCast(access.align_val))));
                                const new_load = try encodeLoadInstr(arena, access, shift_align, access.offset);
                                new_list.append(arena, .{ .local_get = cand.src_local }) catch return error.OutOfMemory;
                                if (new_ptr_off > 0) {
                                    new_list.append(arena, makePtrConst(@intCast(new_ptr_off), is_64)) catch return error.OutOfMemory;
                                    new_list.append(arena, .{ .numeric_op = add_op }) catch return error.OutOfMemory;
                                }
                                new_list.appendSlice(arena, body_slice[expr_start .. add_idx + 1]) catch return error.OutOfMemory;
                                new_list.append(arena, new_load) catch return error.OutOfMemory;
                                bi = add_idx + 2;
                                continue;
                            }
                        }
                    }
                }
            }
            new_list.append(arena, body_slice[bi]) catch return error.OutOfMemory;
            bi += 1;
        }
        cur_list.* = new_list;
        return true;
    }

    for (cur_list.items) |*inst| {
        switch (inst.*) {
            .block => |b| {
                if (try tryForwardDeadStackCopyInSlice(arena, root_body, &b.body, fp, sp_save, frame_size, is_64)) return true;
            },
            .loop => |l| {
                if (try tryForwardDeadStackCopyInSlice(arena, root_body, &l.body, fp, sp_save, frame_size, is_64)) return true;
            },
            .if_ => |if_inst| {
                if (try tryForwardDeadStackCopyInSlice(arena, root_body, &if_inst.then_body, fp, sp_save, frame_size, is_64)) return true;
                if (if_inst.has_else and try tryForwardDeadStackCopyInSlice(arena, root_body, &if_inst.else_body, fp, sp_save, frame_size, is_64)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn forwardDeadStackCopyLoads(arena: std.mem.Allocator, root_list: *InstrList, is_64: bool) Error!bool {
    const items = root_list.items;
    const frame = detectShadowStackFrame(items, is_64) orelse return false;
    const fp = frame.fp;
    const sp_save = frame.sp_save;
    const frame_size = frame.frame_size;
    const body_start = frame.body_start;
    const body_end = frame.body_end;
    const has_epilogue = frame.has_epilogue;

    var body_list: InstrList = .empty;
    body_list.appendSlice(arena, items[body_start..body_end]) catch return error.OutOfMemory;

    var any_changed = false;
    while (try tryForwardDeadStackCopyInSlice(arena, body_list.items, &body_list, fp, sp_save, frame_size, is_64)) {
        any_changed = true;
    }
    if (!any_changed) return false;

    // Bonus: if `fp` (and `sp_save`) now has no remaining uses in the body (except matched early-return
    // SP restores), strip the prologue, epilogue, and early-return SP restores too.
    if (canStripDeadFrameWithEarlyExits(body_list.items, frame, is_64)) {
        const suffix = items[frame.epilogue_end..];
        var stripped: InstrList = .empty;
        stripped.ensureTotalCapacity(arena, body_list.items.len + suffix.len) catch return error.OutOfMemory;
        if (has_epilogue) {
            try stripEarlyExitSpRestoresInSlice(arena, body_list.items, frame, is_64, &stripped);
        } else {
            stripped.appendSliceAssumeCapacity(body_list.items);
        }
        stripped.appendSlice(arena, suffix) catch return error.OutOfMemory;
        root_list.* = stripped;
        return true;
    }

    var new_list: InstrList = .empty;
    const cap = body_start + body_list.items.len + (items.len - body_end);
    new_list.ensureTotalCapacity(arena, cap) catch return error.OutOfMemory;
    new_list.appendSliceAssumeCapacity(items[0..body_start]);
    new_list.appendSliceAssumeCapacity(body_list.items);
    new_list.appendSliceAssumeCapacity(items[body_end..]);

    root_list.* = new_list;
    return true;
}

fn isCleanValSubtree(slice: []const Instr, forbidden_local: ?u32) bool {
    for (slice) |inst| {
        switch (inst) {
            .nop, .local_get, .i32_const, .i64_const, .ref_func, .numeric_op => {},
            .local_set, .local_tee => |lidx| {
                if (forbidden_local != null and lidx == forbidden_local.?) return false;
            },
            .block => |b| if (!isCleanValSubtree(b.body.items, forbidden_local)) return false,
            .if_ => |if_inst| {
                if (!isCleanValSubtree(if_inst.then_body.items, forbidden_local)) return false;
                if (if_inst.has_else and !isCleanValSubtree(if_inst.else_body.items, forbidden_local)) return false;
            },
            .raw => |r| {
                if (r.len == 0) return false;
                switch (r[0]) {
                    0x1a, 0x1b, 0x1c, 0x23, 0x28...0x35, 0x3f, 0x43, 0x44, 0xd0, 0xd1 => {},
                    0xfc => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return false;
                        if (sub > 0x07 and !(sub >= 0x13 and sub <= 0x16)) return false;
                    },
                    0xfd => {
                        if (decodeStoreAccess(inst) != null) return false;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }
    return true;
}

fn valExprStackEffect(inst: Instr, forbidden_local: ?u32) ?struct { pops: isize, pushes: isize } {
    return switch (inst) {
        .nop => .{ .pops = 0, .pushes = 0 },
        .local_get, .i32_const, .i64_const, .ref_func => .{ .pops = 0, .pushes = 1 },
        .local_tee => |lidx| blk: {
            if (forbidden_local != null and lidx == forbidden_local.?) break :blk null;
            break :blk .{ .pops = 1, .pushes = 1 };
        },
        .numeric_op => |op| switch (op) {
            0x45, 0x50, 0x67...0x69, 0x79...0x7b, 0x8b...0x91, 0x99...0x9f, 0xa7...0xc4 => .{ .pops = 1, .pushes = 1 },
            0x46...0x4f, 0x51...0x66, 0x6a...0x78, 0x7c...0x8a, 0x92...0x98, 0xa0...0xa6 => .{ .pops = 2, .pushes = 1 },
            else => null,
        },
        .block => |b| blk: {
            if (b.block_type.len == 1 and
                isAllowedValTypeByte(b.block_type.bytes[0]) and
                !hasBranchToDepth(b.body.items, 0) and
                isCleanValSubtree(b.body.items, forbidden_local))
            {
                break :blk .{ .pops = 0, .pushes = 1 };
            }
            break :blk null;
        },
        .if_ => |if_inst| blk: {
            if (if_inst.has_else and
                if_inst.block_type.len == 1 and
                isAllowedValTypeByte(if_inst.block_type.bytes[0]) and
                !hasBranchToDepth(if_inst.then_body.items, 0) and
                !hasBranchToDepth(if_inst.else_body.items, 0) and
                isCleanValSubtree(if_inst.then_body.items, forbidden_local) and
                isCleanValSubtree(if_inst.else_body.items, forbidden_local))
            {
                break :blk .{ .pops = 1, .pushes = 1 };
            }
            break :blk null;
        },
        .raw => |r| blk: {
            if (r.len == 0) break :blk null;
            break :blk switch (r[0]) {
                0x1b, 0x1c => .{ .pops = 3, .pushes = 1 },
                0x23, 0x3f, 0x43, 0x44, 0xd0 => .{ .pops = 0, .pushes = 1 },
                0x28...0x35, 0xd1 => .{ .pops = 1, .pushes = 1 },
                0xfc => {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch break :blk null;
                    if (sub <= 0x07) break :blk .{ .pops = 1, .pushes = 1 };
                    break :blk null;
                },
                0xfd => {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch break :blk null;
                    break :blk switch (sub) {
                        0x00...0x0a => .{ .pops = 1, .pushes = 1 },
                        0x0c => .{ .pops = 0, .pushes = 1 },
                        0x0d => .{ .pops = 2, .pushes = 1 },
                        0x0f...0x16, 0x18, 0x19, 0x1b, 0x1d, 0x1f, 0x21 => .{ .pops = 1, .pushes = 1 },
                        0x17, 0x1a, 0x1c, 0x1e, 0x20, 0x22 => .{ .pops = 2, .pushes = 1 },
                        0x52 => .{ .pops = 3, .pushes = 1 },
                        else => null,
                    };
                },
                else => null,
            };
        },
        else => null,
    };
}

fn findSingleValueStoreIdx(
    slice: []const Instr,
    val_start: usize,
    forbidden_local: ?u32,
) ?usize {
    var height: isize = 0;
    var idx = val_start;
    while (idx < slice.len) : (idx += 1) {
        if (height == 1) {
            if (decodeStoreAccess(slice[idx])) |access| {
                if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub == 0x0b)) {
                    return idx;
                }
            }
        }
        const eff = valExprStackEffect(slice[idx], forbidden_local) orelse return null;
        if (height < eff.pops) return null;
        height = height - eff.pops + eff.pushes;
        if (slice[idx] != .nop and height <= 0) return null;
    }
    return null;
}

fn findSingleValueIndexLoadIdx(
    slice: []const Instr,
    val_start: usize,
    forbidden_local: ?u32,
    is_64: bool,
) ?usize {
    const add_op = ptrAddOp(is_64);
    var height: isize = 0;
    var idx = val_start;
    while (idx < slice.len) : (idx += 1) {
        if (height == 1 and idx + 1 < slice.len and
            slice[idx] == .numeric_op and slice[idx].numeric_op == add_op)
        {
            if (decodeLoadAccess(slice[idx + 1])) |access| {
                if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub <= 0x0a)) {
                    return idx;
                }
            }
        }
        const eff = valExprStackEffect(slice[idx], forbidden_local) orelse return null;
        if (height < eff.pops) return null;
        height = height - eff.pops + eff.pushes;
        if (slice[idx] != .nop and height <= 0) return null;
    }
    return null;
}

const DerivedPtr = struct {
    base: u32,
    offset: u32,
    from_set: bool = false,
    in_current_slice: bool = true,
};

fn countLocalWritesInSlice(slice: []const Instr, write_counts: []u32) void {
    for (slice) |inst| {
        switch (inst) {
            .local_set, .local_tee => |x| {
                if (x < write_counts.len) write_counts[x] += 1;
            },
            .block => |b| countLocalWritesInSlice(b.body.items, write_counts),
            .loop => |l| countLocalWritesInSlice(l.body.items, write_counts),
            .if_ => |if_inst| {
                countLocalWritesInSlice(if_inst.then_body.items, write_counts);
                if (if_inst.has_else) countLocalWritesInSlice(if_inst.else_body.items, write_counts);
            },
            else => {},
        }
    }
}

fn countLocalReadsInSlice(slice: []const Instr, read_counts: []u32) void {
    for (slice) |inst| {
        switch (inst) {
            .local_get => |x| {
                if (x < read_counts.len) read_counts[x] += 1;
            },
            .block => |b| countLocalReadsInSlice(b.body.items, read_counts),
            .loop => |l| countLocalReadsInSlice(l.body.items, read_counts),
            .if_ => |if_inst| {
                countLocalReadsInSlice(if_inst.then_body.items, read_counts);
                if (if_inst.has_else) countLocalReadsInSlice(if_inst.else_body.items, read_counts);
            },
            else => {},
        }
    }
}

const DerivedUndo = struct {
    local: u32,
    prev: ?DerivedPtr,
};

fn setDerivedBinding(
    gpa: std.mem.Allocator,
    bindings: []?DerivedPtr,
    active_bindings: *usize,
    undo_log: ?*std.ArrayListUnmanaged(DerivedUndo),
    local: u32,
    new_val: ?DerivedPtr,
) Error!void {
    if (local >= bindings.len) return;
    const old = bindings[local];
    if (old == null and new_val == null) return;
    if (undo_log) |ul| {
        ul.append(gpa, .{ .local = local, .prev = old }) catch return error.OutOfMemory;
    }
    if (old == null and new_val != null) {
        active_bindings.* += 1;
    } else if (old != null and new_val == null) {
        active_bindings.* -= 1;
    }
    bindings[local] = new_val;
}

fn unwindDerivedUndo(
    bindings: []?DerivedPtr,
    active_bindings: *usize,
    undo_log: *std.ArrayListUnmanaged(DerivedUndo),
    mark: usize,
) void {
    while (undo_log.items.len > mark) {
        const entry = undo_log.pop().?;
        const cur = bindings[entry.local];
        if (cur == null and entry.prev != null) {
            active_bindings.* += 1;
        } else if (cur != null and entry.prev == null) {
            active_bindings.* -= 1;
        }
        bindings[entry.local] = entry.prev;
    }
}

fn invalidateModifiedDerivedInSlice(
    gpa: std.mem.Allocator,
    slice: []const Instr,
    bindings: []?DerivedPtr,
    active_bindings: *usize,
    undo_log: ?*std.ArrayListUnmanaged(DerivedUndo),
) Error!void {
    if (active_bindings.* == 0) return;
    for (slice) |inst| {
        if (active_bindings.* == 0) return;
        switch (inst) {
            .local_set, .local_tee => |x| {
                if (x < bindings.len and bindings[x] != null) {
                    try setDerivedBinding(gpa, bindings, active_bindings, undo_log, x, null);
                }
            },
            .block => |b| try invalidateModifiedDerivedInSlice(gpa, b.body.items, bindings, active_bindings, undo_log),
            .loop => |l| try invalidateModifiedDerivedInSlice(gpa, l.body.items, bindings, active_bindings, undo_log),
            .if_ => |if_inst| {
                try invalidateModifiedDerivedInSlice(gpa, if_inst.then_body.items, bindings, active_bindings, undo_log);
                if (if_inst.has_else) try invalidateModifiedDerivedInSlice(gpa, if_inst.else_body.items, bindings, active_bindings, undo_log);
            },
            else => {},
        }
    }
}

fn collectDerivedBasesInSlice(
    slice: []const Instr,
    param_count: u32,
    write_counts: []const u32,
    derived_bases: []bool,
    is_64: bool,
) void {
    const add_op = ptrAddOp(is_64);
    for (slice, 0..) |inst, i| {
        switch (inst) {
            .local_set, .local_tee => |ptr| {
                if (ptr >= param_count and i >= 3 and
                    slice[i - 3] == .local_get and
                    slice[i - 1] == .numeric_op and
                    slice[i - 1].numeric_op == add_op)
                {
                    if (matchPtrConst(slice[i - 2], is_64)) |off_c| {
                        if (off_c > 0 and off_c <= 65536) {
                            const raw_base = slice[i - 3].local_get;
                            if (raw_base != ptr and raw_base < write_counts.len and write_counts[raw_base] == 0) {
                                derived_bases[raw_base] = true;
                            }
                        }
                    }
                }
            },
            .block => |b| collectDerivedBasesInSlice(b.body.items, param_count, write_counts, derived_bases, is_64),
            .loop => |l| collectDerivedBasesInSlice(l.body.items, param_count, write_counts, derived_bases, is_64),
            .if_ => |if_inst| {
                collectDerivedBasesInSlice(if_inst.then_body.items, param_count, write_counts, derived_bases, is_64);
                if (if_inst.has_else) collectDerivedBasesInSlice(if_inst.else_body.items, param_count, write_counts, derived_bases, is_64);
            },
            else => {},
        }
    }
}

fn bindDerivedPtrFromOut(
    gpa: std.mem.Allocator,
    out_items: []const Instr,
    ptr: u32,
    from_set: bool,
    param_count: u32,
    fp: ?u32,
    sp_save: ?u32,
    write_counts: []const u32,
    bindings: []?DerivedPtr,
    active_bindings: *usize,
    undo_log: ?*std.ArrayListUnmanaged(DerivedUndo),
    derived_bases: []bool,
    is_64: bool,
) Error!void {
    if (ptr >= bindings.len) return;
    try setDerivedBinding(gpa, bindings, active_bindings, undo_log, ptr, null);
    if (ptr < param_count) return;
    if (fp != null and ptr == fp.?) return;
    if (sp_save != null and ptr == sp_save.?) return;

    const add_op = ptrAddOp(is_64);
    if (out_items.len >= 3 and
        out_items[out_items.len - 3] == .local_get and
        out_items[out_items.len - 1] == .numeric_op and
        out_items[out_items.len - 1].numeric_op == add_op)
    {
        if (matchPtrConst(out_items[out_items.len - 2], is_64)) |off_c| {
            if (off_c > 0 and off_c <= 65536) {
                const raw_base = out_items[out_items.len - 3].local_get;
                const k: u32 = @intCast(off_c);
                if (raw_base != ptr) {
                    if (raw_base < write_counts.len and write_counts[raw_base] == 0) {
                        try setDerivedBinding(gpa, bindings, active_bindings, undo_log, ptr, .{ .base = raw_base, .offset = k, .from_set = from_set, .in_current_slice = true });
                        derived_bases[raw_base] = true;
                    } else if (raw_base < bindings.len) {
                        if (bindings[raw_base]) |parent_dp| {
                            if (parent_dp.base != ptr and parent_dp.offset + k <= 65536) {
                                try setDerivedBinding(gpa, bindings, active_bindings, undo_log, ptr, .{ .base = parent_dp.base, .offset = parent_dp.offset + k, .from_set = from_set, .in_current_slice = true });
                                derived_bases[parent_dp.base] = true;
                            }
                        }
                    }
                }
            }
        }
    } else if (out_items.len >= 1 and out_items[out_items.len - 1] == .local_get) {
        const raw_base = out_items[out_items.len - 1].local_get;
        if (raw_base != ptr and raw_base < bindings.len) {
            if (bindings[raw_base]) |parent_dp| {
                if (parent_dp.base != ptr) {
                    try setDerivedBinding(gpa, bindings, active_bindings, undo_log, ptr, .{ .base = parent_dp.base, .offset = parent_dp.offset, .from_set = from_set, .in_current_slice = true });
                }
            }
        }
    }
}

fn rewriteDerivedPtrsInSlice(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    slice: []const Instr,
    param_count: u32,
    bindings: []?DerivedPtr,
    active_bindings: *usize,
    undo_log: *std.ArrayListUnmanaged(DerivedUndo),
    mod_log: *std.ArrayListUnmanaged(u32),
    in_nested_block: bool,
    derived_bases: []bool,
    write_counts: []const u32,
    read_counts: []const u32,
    fp: ?u32,
    sp_save: ?u32,
    is_post_inline: bool,
    is_64: bool,
    had_offset_fold: *bool,
    out: *InstrList,
) Error!bool {
    const add_op = ptrAddOp(is_64);
    const max_off = maxMemArgOffset(is_64);
    const max_ptr_imm: u64 = if (is_64) std.math.maxInt(i64) else std.math.maxInt(i32);
    const cur_undo: ?*std.ArrayListUnmanaged(DerivedUndo) = if (in_nested_block) undo_log else null;
    var changed = false;
    var i: usize = 0;
    while (i < slice.len) {
        switch (slice[i]) {
            .block => |b_in| {
                var b = b_in.*;
                const undo_mark = undo_log.items.len;
                const mod_start = mod_log.items.len;
                var new_body: InstrList = .empty;
                if (try rewriteDerivedPtrsInSlice(gpa, arena, b.body.items, param_count, bindings, active_bindings, undo_log, mod_log, true, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, &new_body)) {
                    changed = true;
                }
                b.body = new_body;
                unwindDerivedUndo(bindings, active_bindings, undo_log, undo_mark);
                if (active_bindings.* > 0) {
                    for (mod_log.items[mod_start..]) |ml| {
                        if (ml < bindings.len and bindings[ml] != null) {
                            try setDerivedBinding(gpa, bindings, active_bindings, cur_undo, ml, null);
                            if (active_bindings.* == 0) break;
                        }
                    }
                }
                if (!in_nested_block) mod_log.clearRetainingCapacity();
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .loop => |l_in| {
                var l = l_in.*;
                try invalidateModifiedDerivedInSlice(gpa, l.body.items, bindings, active_bindings, cur_undo);
                const undo_mark = undo_log.items.len;
                const mod_start = mod_log.items.len;
                if (active_bindings.* > 0) {
                    for (bindings, 0..) |b_opt, b_idx| {
                        if (b_opt) |dp| {
                            if (dp.in_current_slice) {
                                var dp2 = dp;
                                dp2.in_current_slice = false;
                                try setDerivedBinding(gpa, bindings, active_bindings, undo_log, @intCast(b_idx), dp2);
                            }
                        }
                    }
                }
                var new_body: InstrList = .empty;
                if (try rewriteDerivedPtrsInSlice(gpa, arena, l.body.items, param_count, bindings, active_bindings, undo_log, mod_log, true, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, &new_body)) {
                    changed = true;
                }
                l.body = new_body;
                unwindDerivedUndo(bindings, active_bindings, undo_log, undo_mark);
                if (active_bindings.* > 0) {
                    for (mod_log.items[mod_start..]) |ml| {
                        if (ml < bindings.len and bindings[ml] != null) {
                            try setDerivedBinding(gpa, bindings, active_bindings, cur_undo, ml, null);
                            if (active_bindings.* == 0) break;
                        }
                    }
                }
                if (!in_nested_block) mod_log.clearRetainingCapacity();
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                const mod_start = mod_log.items.len;
                const undo_mark = undo_log.items.len;
                var new_then: InstrList = .empty;
                if (try rewriteDerivedPtrsInSlice(gpa, arena, if_inst.then_body.items, param_count, bindings, active_bindings, undo_log, mod_log, true, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, &new_then)) {
                    changed = true;
                }
                if_inst.then_body = new_then;
                unwindDerivedUndo(bindings, active_bindings, undo_log, undo_mark);
                if (if_inst.has_else) {
                    var new_else: InstrList = .empty;
                    if (try rewriteDerivedPtrsInSlice(gpa, arena, if_inst.else_body.items, param_count, bindings, active_bindings, undo_log, mod_log, true, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, &new_else)) {
                        changed = true;
                    }
                    if_inst.else_body = new_else;
                    unwindDerivedUndo(bindings, active_bindings, undo_log, undo_mark);
                }
                if (active_bindings.* > 0) {
                    for (mod_log.items[mod_start..]) |ml| {
                        if (ml < bindings.len and bindings[ml] != null) {
                            try setDerivedBinding(gpa, bindings, active_bindings, cur_undo, ml, null);
                            if (active_bindings.* == 0) break;
                        }
                    }
                }
                if (!in_nested_block) mod_log.clearRetainingCapacity();
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .local_set, .local_tee => |ptr| {
                if (in_nested_block) mod_log.append(gpa, ptr) catch return error.OutOfMemory;
                try bindDerivedPtrFromOut(gpa, out.items, ptr, slice[i] == .local_set, param_count, fp, sp_save, write_counts, bindings, active_bindings, cur_undo, derived_bases, is_64);
                out.append(arena, slice[i]) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .local_get => |lidx| {
                // Case 1: derived pointer local `ptr = base + K`
                if (lidx < bindings.len) {
                    if (bindings[lidx]) |dp| {
                        // Subcase 1a: `local.get ptr; ptr_const C (C >= 0); ptr_add`
                        if (i + 2 < slice.len and
                            slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                        {
                            if (matchPtrConst(slice[i + 1], is_64)) |c_val| {
                                if (c_val >= 0) {
                                    const c: u64 = @intCast(c_val);
                                    const total_off: u64 = @as(u64, dp.offset) + c;
                                    if (i + 3 < slice.len) {
                                        if (decodeLoadAccess(slice[i + 3])) |access| {
                                            if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub <= 0x0a) and
                                                access.offset <= max_off - total_off)
                                            {
                                                out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                                                out.append(arena, try encodeLoadInstr(arena, access, access.align_val, access.offset + total_off)) catch return error.OutOfMemory;
                                                changed = true;
                                                had_offset_fold.* = true;
                                                i += 4;
                                                continue;
                                            }
                                        }
                                    }
                                    if (findSingleValueStoreIdx(slice, i + 3, dp.base)) |store_idx| {
                                        const access = decodeStoreAccess(slice[store_idx]).?;
                                        if (access.offset <= max_off - total_off) {
                                            out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                                            _ = try rewriteDerivedPtrsInSlice(gpa, arena, slice[i + 3 .. store_idx], param_count, bindings, active_bindings, undo_log, mod_log, in_nested_block, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, out);
                                            out.append(arena, try encodeStoreInstr(arena, access, access.align_val, access.offset + total_off)) catch return error.OutOfMemory;
                                            changed = true;
                                            had_offset_fold.* = true;
                                            i = store_idx + 1;
                                            continue;
                                        }
                                    }
                                    if (total_off <= max_ptr_imm) {
                                        out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                                        out.append(arena, makePtrConst(@intCast(total_off), is_64)) catch return error.OutOfMemory;
                                        out.append(arena, .{ .numeric_op = add_op }) catch return error.OutOfMemory;
                                        changed = true;
                                        had_offset_fold.* = true;
                                        i += 3;
                                        continue;
                                    }
                                }
                            }
                        }

                        // Subcase 1b: `local.get ptr; <load offset=O>`
                        if (i + 1 < slice.len) {
                            if (decodeLoadAccess(slice[i + 1])) |access| {
                                if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub <= 0x0a) and
                                    access.offset <= max_off - dp.offset)
                                {
                                    out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                                    out.append(arena, try encodeLoadInstr(arena, access, access.align_val, access.offset + dp.offset)) catch return error.OutOfMemory;
                                    changed = true;
                                    had_offset_fold.* = true;
                                    i += 2;
                                    continue;
                                }
                            }
                        }

                        // Subcase 1c: `local.get ptr; <val_expr>; <store offset=O>`
                        if (findSingleValueStoreIdx(slice, i + 1, dp.base)) |store_idx| {
                            const access = decodeStoreAccess(slice[store_idx]).?;
                            if (access.offset <= max_off - dp.offset) {
                                out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                                _ = try rewriteDerivedPtrsInSlice(gpa, arena, slice[i + 1 .. store_idx], param_count, bindings, active_bindings, undo_log, mod_log, in_nested_block, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, out);
                                out.append(arena, try encodeStoreInstr(arena, access, access.align_val, access.offset + dp.offset)) catch return error.OutOfMemory;
                                changed = true;
                                had_offset_fold.* = true;
                                i = store_idx + 1;
                                continue;
                            }
                        }

                        // Subcase 1d: single-write, single-read `ptr = base + K` -> inline `local.get base; ptr_const K; ptr_add`
                        if (dp.from_set and dp.in_current_slice and
                            lidx < write_counts.len and write_counts[lidx] == 1 and
                            lidx < read_counts.len and read_counts[lidx] == 1 and
                            dp.offset <= max_ptr_imm)
                        {
                            out.append(arena, .{ .local_get = dp.base }) catch return error.OutOfMemory;
                            if (dp.offset > 0) {
                                out.append(arena, makePtrConst(@intCast(dp.offset), is_64)) catch return error.OutOfMemory;
                                out.append(arena, .{ .numeric_op = add_op }) catch return error.OutOfMemory;
                            }
                            changed = true;
                            had_offset_fold.* = true;
                            i += 1;
                            continue;
                        }
                    }
                }

                // Case 2: direct `local.get base; ptr_const K (0 <= K <= 65536); ptr_add`
                if (lidx < write_counts.len and write_counts[lidx] == 0 and
                    i + 2 < slice.len and
                    slice[i + 2] == .numeric_op and
                    slice[i + 2].numeric_op == add_op)
                {
                    if (matchPtrConst(slice[i + 1], is_64)) |k_val| {
                        if (k_val >= 0 and k_val <= 65536) {
                            const k: u64 = @intCast(k_val);

                            // Subcase 2a: `local.get base; ptr_const K; ptr_add; local.tee ptr` followed by load/store
                            if (i + 3 < slice.len and slice[i + 3] == .local_tee) {
                                const ptr = slice[i + 3].local_tee;
                                if (ptr >= param_count and ptr < bindings.len and ptr != lidx and
                                    (fp == null or ptr != fp.?) and (sp_save == null or ptr != sp_save.?))
                                {
                                    if (i + 4 < slice.len) {
                                        if (decodeLoadAccess(slice[i + 4])) |access| {
                                            if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub <= 0x0a) and
                                                access.offset <= max_off - k)
                                            {
                                                out.append(arena, slice[i]) catch return error.OutOfMemory;
                                                out.append(arena, slice[i + 1]) catch return error.OutOfMemory;
                                                out.append(arena, slice[i + 2]) catch return error.OutOfMemory;
                                                if (in_nested_block) mod_log.append(gpa, ptr) catch return error.OutOfMemory;
                                                try bindDerivedPtrFromOut(gpa, out.items, ptr, true, param_count, fp, sp_save, write_counts, bindings, active_bindings, cur_undo, derived_bases, is_64);
                                                out.append(arena, .{ .local_set = ptr }) catch return error.OutOfMemory;
                                                out.append(arena, .{ .local_get = lidx }) catch return error.OutOfMemory;
                                                out.append(arena, try encodeLoadInstr(arena, access, access.align_val, access.offset + k)) catch return error.OutOfMemory;
                                                changed = true;
                                                had_offset_fold.* = true;
                                                i += 5;
                                                continue;
                                            }
                                        }
                                    }
                                    if (findSingleValueStoreIdx(slice, i + 4, lidx)) |store_idx| {
                                        const access = decodeStoreAccess(slice[store_idx]).?;
                                        if (access.offset <= max_off - k) {
                                            out.append(arena, slice[i]) catch return error.OutOfMemory;
                                            out.append(arena, slice[i + 1]) catch return error.OutOfMemory;
                                            out.append(arena, slice[i + 2]) catch return error.OutOfMemory;
                                            if (in_nested_block) mod_log.append(gpa, ptr) catch return error.OutOfMemory;
                                            try bindDerivedPtrFromOut(gpa, out.items, ptr, true, param_count, fp, sp_save, write_counts, bindings, active_bindings, cur_undo, derived_bases, is_64);
                                            out.append(arena, .{ .local_set = ptr }) catch return error.OutOfMemory;
                                            out.append(arena, .{ .local_get = lidx }) catch return error.OutOfMemory;
                                            _ = try rewriteDerivedPtrsInSlice(gpa, arena, slice[i + 4 .. store_idx], param_count, bindings, active_bindings, undo_log, mod_log, in_nested_block, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, out);
                                            out.append(arena, try encodeStoreInstr(arena, access, access.align_val, access.offset + k)) catch return error.OutOfMemory;
                                            changed = true;
                                            had_offset_fold.* = true;
                                            i = store_idx + 1;
                                            continue;
                                        }
                                    }
                                }
                            }

                            // Subcase 2b: `local.get base; ptr_const K; ptr_add; <load offset=O>`
                            const allow_load_fold = (fp != null and lidx == fp.?) or
                                is_post_inline or
                                (lidx < derived_bases.len and derived_bases[lidx]);
                            if (allow_load_fold and i + 3 < slice.len) {
                                if (decodeLoadAccess(slice[i + 3])) |access| {
                                    if (access.mem_idx == 0 and (access.opcode != 0xfd or access.simd_sub <= 0x0a) and
                                        access.offset <= max_off - k)
                                    {
                                        out.append(arena, .{ .local_get = lidx }) catch return error.OutOfMemory;
                                        out.append(arena, try encodeLoadInstr(arena, access, access.align_val, access.offset + k)) catch return error.OutOfMemory;
                                        changed = true;
                                        had_offset_fold.* = true;
                                        i += 4;
                                        continue;
                                    }
                                }
                            }

                            // Subcase 2c: `local.get base; ptr_const K; ptr_add; <val_expr>; <store offset=O>`
                            if (allow_load_fold) {
                                if (findSingleValueStoreIdx(slice, i + 3, lidx)) |store_idx| {
                                    const access = decodeStoreAccess(slice[store_idx]).?;
                                    if (access.offset <= max_off - k) {
                                        out.append(arena, .{ .local_get = lidx }) catch return error.OutOfMemory;
                                        _ = try rewriteDerivedPtrsInSlice(gpa, arena, slice[i + 3 .. store_idx], param_count, bindings, active_bindings, undo_log, mod_log, in_nested_block, derived_bases, write_counts, read_counts, fp, sp_save, is_post_inline, is_64, had_offset_fold, out);
                                        out.append(arena, try encodeStoreInstr(arena, access, access.align_val, access.offset + k)) catch return error.OutOfMemory;
                                        changed = true;
                                        had_offset_fold.* = true;
                                        i = store_idx + 1;
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                }
            },
            else => {},
        }
        out.append(arena, slice[i]) catch return error.OutOfMemory;
        if (slice[i].isUnconditionalTransfer() and active_bindings.* > 0) {
            for (bindings, 0..) |b_opt, b_idx| {
                if (b_opt != null) {
                    try setDerivedBinding(gpa, bindings, active_bindings, cur_undo, @intCast(b_idx), null);
                    if (active_bindings.* == 0) break;
                }
            }
        }
        i += 1;
    }
    return changed;
}

fn foldDerivedPtrOffsets(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *const Mod.Func,
    root_list: *InstrList,
    is_post_inline: bool,
    is_64: bool,
    had_offset_fold: *bool,
) Error!bool {
    const sig = getFuncSignature(module, func) orelse return false;
    const param_count: u32 = @intCast(sig.params.len);
    const total_locals: usize = param_count + func.local_types.items.len;
    if (total_locals == 0) return false;

    const frame = detectShadowStackFrame(root_list.items, is_64);
    const body_slice = if (frame) |f| root_list.items[f.body_start..f.body_end] else root_list.items;
    if (body_slice.len == 0) return false;

    const write_counts = gpa.alloc(u32, total_locals) catch return error.OutOfMemory;
    defer gpa.free(write_counts);
    @memset(write_counts, 0);
    countLocalWritesInSlice(body_slice, write_counts);

    const init_read_counts = gpa.alloc(u32, total_locals) catch return error.OutOfMemory;
    defer gpa.free(init_read_counts);
    @memset(init_read_counts, 0);
    countLocalReadsInSlice(body_slice, init_read_counts);
    if (frame) |f| {
        countLocalReadsInSlice(root_list.items[f.epilogue_end..], init_read_counts);
    }

    const bindings = gpa.alloc(?DerivedPtr, total_locals) catch return error.OutOfMemory;
    defer gpa.free(bindings);
    @memset(bindings, null);
    const derived_bases = gpa.alloc(bool, total_locals) catch return error.OutOfMemory;
    defer gpa.free(derived_bases);
    @memset(derived_bases, false);
    collectDerivedBasesInSlice(body_slice, param_count, write_counts, derived_bases, is_64);

    var active_bindings: usize = 0;
    var undo_log: std.ArrayListUnmanaged(DerivedUndo) = .empty;
    defer undo_log.deinit(gpa);
    var mod_log: std.ArrayListUnmanaged(u32) = .empty;
    defer mod_log.deinit(gpa);

    var rewritten_body: InstrList = .empty;
    rewritten_body.ensureTotalCapacity(arena, body_slice.len) catch return error.OutOfMemory;
    const fp_opt: ?u32 = if (frame) |f| f.fp else null;
    const sp_opt: ?u32 = if (frame) |f| f.sp_save else null;
    if (!(try rewriteDerivedPtrsInSlice(gpa, arena, body_slice, param_count, bindings, &active_bindings, &undo_log, &mod_log, false, derived_bases, write_counts, init_read_counts, fp_opt, sp_opt, is_post_inline, is_64, had_offset_fold, &rewritten_body))) {
        return false;
    }

    while (true) {
        @memset(init_read_counts, 0);
        countLocalReadsInSlice(rewritten_body.items, init_read_counts);
        if (frame) |f| {
            countLocalReadsInSlice(root_list.items[f.epilogue_end..], init_read_counts);
            if (f.fp < init_read_counts.len) init_read_counts[f.fp] += 1;
            if (f.sp_save) |sp| {
                if (sp < init_read_counts.len) init_read_counts[sp] += 1;
            }
        }
        if (!(try eliminateDeadLocalStores(arena, &rewritten_body, init_read_counts))) break;
    }

    if (frame) |f| {
        var new_root: InstrList = .empty;
        const cap = f.body_start + rewritten_body.items.len + (root_list.items.len - f.body_end);
        new_root.ensureTotalCapacity(arena, cap) catch return error.OutOfMemory;
        new_root.appendSliceAssumeCapacity(root_list.items[0..f.body_start]);
        new_root.appendSliceAssumeCapacity(rewritten_body.items);
        new_root.appendSliceAssumeCapacity(root_list.items[f.body_end..]);
        root_list.* = new_root;
    } else {
        root_list.* = rewritten_body;
    }
    return true;
}

const ScalarSlotCand = struct {
    offset: u64,
    size: u32,
    val_type: ?types.ValType,
    promotable: bool = true,
    store_count: u32 = 0,
    load_count: u32 = 0,
    used_in_loop: bool = false,
    new_local: u32 = types.invalid_index,
    /// When a wide write-only store (e.g. `i64.store` from an error-union rodata copy)
    /// starts at the same offset as a promoted narrower `.i32` slot and no other accesses
    /// touch the upper dead bytes, rewrite that wide store into the narrow slot's local.
    alias_narrow_local: u32 = types.invalid_index,
    alias_narrow_size: u32 = 0,
};

fn fullWidthLoadValType(access: MemAccessInfo) ?types.ValType {
    return switch (access.opcode) {
        0x28 => .i32,
        0x29 => .i64,
        0x2a => .f32,
        0x2b => .f64,
        0x2d, 0x2f => .i32, // i32.load8_u, i32.load16_u
        0xfd => if (access.simd_sub == 0x00) .v128 else null,
        else => null,
    };
}

fn fullWidthStoreValType(access: MemAccessInfo) ?types.ValType {
    return switch (access.opcode) {
        0x36 => .i32,
        0x37 => .i64,
        0x38 => .f32,
        0x39 => .f64,
        0x3a, 0x3b => .i32, // i32.store8, i32.store16
        0xfd => if (access.simd_sub == 0x0b) .v128 else null,
        else => null,
    };
}

fn recordShadowSlotAccess(
    arena: std.mem.Allocator,
    slots: *std.ArrayListUnmanaged(ScalarSlotCand),
    offset: u64,
    size: u32,
    val_type: ?types.ValType,
    is_store: bool,
    in_loop: bool,
) Error!void {
    for (slots.items) |*slot| {
        if (slot.offset == offset and slot.size == size) {
            if (val_type == null or slot.val_type == null or slot.val_type.? != val_type.?) {
                slot.promotable = false;
                slot.val_type = null;
            }
            if (is_store) slot.store_count += 1 else slot.load_count += 1;
            if (in_loop) slot.used_in_loop = true;
            return;
        }
    }
    slots.append(arena, .{
        .offset = offset,
        .size = size,
        .val_type = val_type,
        .promotable = val_type != null,
        .store_count = if (is_store) 1 else 0,
        .load_count = if (is_store) 0 else 1,
        .used_in_loop = in_loop,
    }) catch return error.OutOfMemory;
}

fn analyzeFpUsesInSlice(
    arena: std.mem.Allocator,
    slice: []const Instr,
    fp: u32,
    sp_save: ?u32,
    frame_size: u64,
    in_loop: bool,
    is_64: bool,
    slots: *std.ArrayListUnmanaged(ScalarSlotCand),
) Error!bool {
    const add_op = ptrAddOp(is_64);
    var i: usize = 0;
    while (i < slice.len) {
        switch (slice[i]) {
            .local_set, .local_tee => |lidx| {
                if (lidx == fp) return false;
                if (sp_save != null and lidx == sp_save.?) return false;
            },
            .local_get => |lidx| {
                if (sp_save != null and lidx == sp_save.?) {
                    if (i + 1 < slice.len and slice[i + 1] == .raw and std.mem.eql(u8, slice[i + 1].raw, &.{ 0x24, 0x00 })) {
                        i += 2;
                        continue;
                    }
                    return false;
                }
                if (lidx == fp) {
                    if (sp_save == null and i + 3 < slice.len and
                        (matchPtrConst(slice[i + 1], is_64) orelse -1) == @as(i64, @intCast(frame_size)) and
                        slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op and
                        slice[i + 3] == .raw and std.mem.eql(u8, slice[i + 3].raw, &.{ 0x24, 0x00 }))
                    {
                        i += 4;
                        continue;
                    }
                    if (i + 1 < slice.len) {
                        if (decodeLoadAccess(slice[i + 1])) |access| {
                            if (access.mem_idx != 0 or (access.opcode == 0xfd and access.simd_sub > 0x0a)) return false;
                            if (access.offset + access.size > frame_size) return false;
                            try recordShadowSlotAccess(arena, slots, access.offset, access.size, fullWidthLoadValType(access), false, in_loop);
                            i += 2;
                            continue;
                        }
                    }
                    if (findSingleValueStoreIdx(slice, i + 1, fp)) |store_idx| {
                        const access = decodeStoreAccess(slice[store_idx]).?;
                        if (access.mem_idx != 0 or access.offset + access.size > frame_size) return false;
                        if (!(try analyzeFpUsesInSlice(arena, slice[i + 1 .. store_idx], fp, sp_save, frame_size, in_loop, is_64, slots))) {
                            return false;
                        }
                        try recordShadowSlotAccess(arena, slots, access.offset, access.size, fullWidthStoreValType(access), true, in_loop);
                        i = store_idx + 1;
                        continue;
                    }
                    if (matchStackFrameCopyAt(slice, i, fp, is_64)) |copy_cand| {
                        if (copy_cand.dst_offset + copy_cand.copy_len > frame_size) return false;
                        if (copy_cand.copy_len > std.math.maxInt(u32)) return false;
                        if (sp_save != null and copy_cand.src_local == sp_save.?) return false;
                        try recordShadowSlotAccess(arena, slots, copy_cand.dst_offset, @intCast(copy_cand.copy_len), null, true, in_loop);
                        if (copy_cand.src_local == fp) {
                            if (copy_cand.src_offset + copy_cand.copy_len > frame_size) return false;
                            try recordShadowSlotAccess(arena, slots, copy_cand.src_offset, @intCast(copy_cand.copy_len), null, false, in_loop);
                        }
                        i = copy_cand.end_idx;
                        continue;
                    }
                    // `memory.copy` where `src` is `fp` or `fp + src_off`:
                    if (matchFpSrcCopyAt(slice, i, fp, is_64)) |src_copy| {
                        if (src_copy.src_offset + src_copy.copy_len > frame_size) return false;
                        if (src_copy.copy_len > std.math.maxInt(u32)) return false;
                        try recordShadowSlotAccess(arena, slots, src_copy.src_offset, @intCast(src_copy.copy_len), null, false, in_loop);
                        i = src_copy.end_idx;
                        continue;
                    }
                    // `memory.fill` where `dst` is `fp` or `fp + dst_off`:
                    if (matchFpFillAt(slice, i, fp, is_64)) |fill_cand| {
                        if (fill_cand.dst_offset + fill_cand.fill_len > frame_size) return false;
                        if (fill_cand.fill_len > std.math.maxInt(u32)) return false;
                        try recordShadowSlotAccess(arena, slots, fill_cand.dst_offset, @intCast(fill_cand.fill_len), null, true, in_loop);
                        i = fill_cand.end_idx;
                        continue;
                    }
                    // In-function non-escaping address `local.get fp; ptr_const c; ptr_add` (`c >= 0`)
                    // consumed directly by a load or store (never passed to a call or stored as a pointer,
                    // preserving `@fieldParentPtr` safety):
                    if (i + 3 < slice.len and
                        slice[i + 2] == .numeric_op and slice[i + 2].numeric_op == add_op)
                    {
                        if (matchPtrConst(slice[i + 1], is_64)) |off_c| {
                            if (off_c >= 0) {
                                const add_off: u64 = @intCast(off_c);
                                if (decodeLoadAccess(slice[i + 3])) |access| {
                                    if (access.mem_idx != 0 or (access.opcode == 0xfd and access.simd_sub > 0x0a)) return false;
                                    if (add_off + access.offset + access.size > frame_size) return false;
                                    try recordShadowSlotAccess(arena, slots, add_off + access.offset, access.size, null, false, in_loop);
                                    i += 4;
                                    continue;
                                }
                                if (findSingleValueStoreIdx(slice, i + 3, fp)) |store_idx| {
                                    const access = decodeStoreAccess(slice[store_idx]).?;
                                    if (access.mem_idx != 0 or add_off + access.offset + access.size > frame_size) return false;
                                    if (!(try analyzeFpUsesInSlice(arena, slice[i + 3 .. store_idx], fp, sp_save, frame_size, in_loop, is_64, slots))) {
                                        return false;
                                    }
                                    try recordShadowSlotAccess(arena, slots, add_off + access.offset, access.size, null, true, in_loop);
                                    i = store_idx + 1;
                                    continue;
                                }
                            }
                        }
                    }
                    return false;
                }
            },
            .block => |b| {
                if (!(try analyzeFpUsesInSlice(arena, b.body.items, fp, sp_save, frame_size, in_loop, is_64, slots))) return false;
            },
            .loop => |l| {
                if (!(try analyzeFpUsesInSlice(arena, l.body.items, fp, sp_save, frame_size, true, is_64, slots))) return false;
            },
            .if_ => |if_inst| {
                if (!(try analyzeFpUsesInSlice(arena, if_inst.then_body.items, fp, sp_save, frame_size, in_loop, is_64, slots))) return false;
                if (if_inst.has_else and !(try analyzeFpUsesInSlice(arena, if_inst.else_body.items, fp, sp_save, frame_size, in_loop, is_64, slots))) return false;
            },
            else => {},
        }
        i += 1;
    }
    return true;
}

fn findPromotedSlot(slots: []const ScalarSlotCand, offset: u64, size: u32) ?ScalarSlotCand {
    for (slots) |slot| {
        if (slot.offset == offset and slot.size == size) {
            if (slot.promotable and slot.new_local != types.invalid_index) return slot;
            if (slot.alias_narrow_local != types.invalid_index) return slot;
        }
    }
    return null;
}

fn emitNarrowMaskForStore(arena: std.mem.Allocator, out: *InstrList, target_size: u32) Error!void {
    if (target_size == 1) {
        out.append(arena, .{ .i32_const = 0xff }) catch return error.OutOfMemory;
        out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory; // i32.and
    } else if (target_size == 2) {
        out.append(arena, .{ .i32_const = 0xffff }) catch return error.OutOfMemory;
        out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory; // i32.and
    }
}

fn rewriteScalarizedSlotsInSlice(
    arena: std.mem.Allocator,
    slice: []const Instr,
    fp: u32,
    slots: []const ScalarSlotCand,
    out: *InstrList,
) Error!void {
    var i: usize = 0;
    while (i < slice.len) {
        switch (slice[i]) {
            .block => |b_in| {
                var b = b_in.*;
                var new_body: InstrList = .empty;
                try rewriteScalarizedSlotsInSlice(arena, b.body.items, fp, slots, &new_body);
                b.body = new_body;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var new_body: InstrList = .empty;
                try rewriteScalarizedSlotsInSlice(arena, l.body.items, fp, slots, &new_body);
                l.body = new_body;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                var new_then: InstrList = .empty;
                try rewriteScalarizedSlotsInSlice(arena, if_inst.then_body.items, fp, slots, &new_then);
                if_inst.then_body = new_then;
                if (if_inst.has_else) {
                    var new_else: InstrList = .empty;
                    try rewriteScalarizedSlotsInSlice(arena, if_inst.else_body.items, fp, slots, &new_else);
                    if_inst.else_body = new_else;
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .local_get => |lidx| {
                if (lidx == fp) {
                    if (i + 1 < slice.len) {
                        if (decodeLoadAccess(slice[i + 1])) |access| {
                            if (findPromotedSlot(slots, access.offset, access.size)) |slot| {
                                if (slot.promotable and slot.new_local != types.invalid_index) {
                                    out.append(arena, .{ .local_get = slot.new_local }) catch return error.OutOfMemory;
                                    i += 2;
                                    continue;
                                }
                            }
                        }
                    }
                    if (findSingleValueStoreIdx(slice, i + 1, fp)) |store_idx| {
                        const access = decodeStoreAccess(slice[store_idx]).?;
                        if (findPromotedSlot(slots, access.offset, access.size)) |slot| {
                            if (slot.promotable and slot.new_local != types.invalid_index) {
                                try rewriteScalarizedSlotsInSlice(arena, slice[i + 1 .. store_idx], fp, slots, out);
                                try emitNarrowMaskForStore(arena, out, slot.size);
                                out.append(arena, .{ .local_set = slot.new_local }) catch return error.OutOfMemory;
                                i = store_idx + 1;
                                continue;
                            } else if (slot.alias_narrow_local != types.invalid_index) {
                                try rewriteScalarizedSlotsInSlice(arena, slice[i + 1 .. store_idx], fp, slots, out);
                                if (slot.val_type == .i64) {
                                    out.append(arena, .{ .numeric_op = 0xa7 }) catch return error.OutOfMemory; // i32.wrap_i64
                                }
                                try emitNarrowMaskForStore(arena, out, slot.alias_narrow_size);
                                out.append(arena, .{ .local_set = slot.alias_narrow_local }) catch return error.OutOfMemory;
                                i = store_idx + 1;
                                continue;
                            }
                        }
                    }
                }
            },
            else => {},
        }
        out.append(arena, slice[i]) catch return error.OutOfMemory;
        i += 1;
    }
}

fn scalarizeShadowStackSlots(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    root_list: *InstrList,
    is_post_inline: bool,
    is_64: bool,
    had_offset_fold: bool,
) Error!bool {
    const frame = detectShadowStackFrame(root_list.items, is_64) orelse return false;
    const body_slice = root_list.items[frame.body_start..frame.body_end];

    if (canStripDeadFrameWithEarlyExits(body_slice, frame, is_64)) {
        var stripped: InstrList = .empty;
        stripped.ensureTotalCapacity(arena, body_slice.len + (root_list.items.len - frame.epilogue_end)) catch return error.OutOfMemory;
        if (frame.has_epilogue) {
            try stripEarlyExitSpRestoresInSlice(arena, body_slice, frame, is_64, &stripped);
        } else {
            stripped.appendSliceAssumeCapacity(body_slice);
        }
        stripped.appendSlice(arena, root_list.items[frame.epilogue_end..]) catch return error.OutOfMemory;
        root_list.* = stripped;
        return true;
    }

    var slots: std.ArrayListUnmanaged(ScalarSlotCand) = .empty;
    if (!(try analyzeFpUsesInSlice(arena, body_slice, frame.fp, frame.sp_save, frame.frame_size, false, is_64, &slots))) {
        return false;
    }
    if (slots.items.len == 0) return false;

    const wide_alias_target = arena.alloc(?usize, slots.items.len) catch return error.OutOfMemory;
    @memset(wide_alias_target, null);

    for (0..slots.items.len) |i| {
        for (i + 1..slots.items.len) |j| {
            if (rangesOverlap(slots.items[i].offset, slots.items[i].size, slots.items[j].offset, slots.items[j].size)) {
                // Check for a write-only wider integer store (`i64.store` / `i32.store`) aligned at
                // the same offset as a narrower `.i32` slot with no other accesses touching the wide range.
                var paired = false;
                if (slots.items[i].offset == slots.items[j].offset and slots.items[i].size != slots.items[j].size) {
                    const wide_idx = if (slots.items[i].size > slots.items[j].size) i else j;
                    const narrow_idx = if (slots.items[i].size > slots.items[j].size) j else i;
                    const wide = slots.items[wide_idx];
                    const narrow = slots.items[narrow_idx];
                    if (wide.promotable and narrow.promotable and
                        wide.load_count == 0 and wide.store_count >= 1 and
                        (wide.val_type == .i64 or wide.val_type == .i32) and
                        narrow.val_type == .i32 and
                        (narrow.size == 1 or narrow.size == 2 or narrow.size == 4) and
                        wide_alias_target[wide_idx] == null)
                    {
                        var other_overlap = false;
                        for (0..slots.items.len) |k| {
                            if (k == wide_idx or k == narrow_idx) continue;
                            if (rangesOverlap(wide.offset, wide.size, slots.items[k].offset, slots.items[k].size)) {
                                other_overlap = true;
                                break;
                            }
                        }
                        if (!other_overlap) {
                            wide_alias_target[wide_idx] = narrow_idx;
                            slots.items[wide_idx].promotable = false;
                            slots.items[narrow_idx].store_count += wide.store_count;
                            if (wide.used_in_loop) slots.items[narrow_idx].used_in_loop = true;
                            paired = true;
                        }
                    }
                }
                if (!paired) {
                    slots.items[i].promotable = false;
                    slots.items[j].promotable = false;
                }
            }
        }
    }

    const sig = getFuncSignature(module, func) orelse return false;
    const param_count: u32 = @intCast(sig.params.len);

    // Promote in deterministic (offset, size) order while preserving `wide_alias_target` indices.
    const order = arena.alloc(usize, slots.items.len) catch return error.OutOfMemory;
    for (order, 0..) |*o, idx| o.* = idx;
    const slot_items: []const ScalarSlotCand = slots.items;
    std.mem.sort(usize, order, slot_items, struct {
        fn lessThan(items: []const ScalarSlotCand, a: usize, b: usize) bool {
            if (items[a].offset != items[b].offset) return items[a].offset < items[b].offset;
            return items[a].size < items[b].size;
        }
    }.lessThan);

    var any_promoted = false;
    for (order) |idx| {
        const slot = &slots.items[idx];
        const worth = is_post_inline or
            had_offset_fold or
            slots.items.len >= 2 or
            slot.used_in_loop or
            (slot.store_count + slot.load_count >= 3);
        if (slot.promotable and slot.val_type != null and slot.store_count >= 1 and worth) {
            const new_idx: u32 = param_count + @as(u32, @intCast(func.local_types.items.len));
            if (func.local_type_idxs.items.len == func.local_types.items.len and func.local_type_idxs.items.len > 0) {
                func.local_type_idxs.append(module.allocator, types.invalid_index) catch return error.OutOfMemory;
            } else {
                func.local_type_idxs.clearRetainingCapacity();
            }
            func.local_types.append(module.allocator, slot.val_type.?) catch return error.OutOfMemory;
            slot.new_local = new_idx;
            any_promoted = true;
        } else {
            slot.promotable = false;
        }
    }
    if (!any_promoted) return false;

    for (wide_alias_target, 0..) |maybe_narrow, wide_idx| {
        if (maybe_narrow) |narrow_idx| {
            const narrow = slots.items[narrow_idx];
            if (narrow.promotable and narrow.new_local != types.invalid_index) {
                slots.items[wide_idx].alias_narrow_local = narrow.new_local;
                slots.items[wide_idx].alias_narrow_size = narrow.size;
            }
        }
    }

    var rewritten_body: InstrList = .empty;
    rewritten_body.ensureTotalCapacity(arena, body_slice.len) catch return error.OutOfMemory;
    try rewriteScalarizedSlotsInSlice(arena, body_slice, frame.fp, slots.items, &rewritten_body);

    if (canStripDeadFrameWithEarlyExits(rewritten_body.items, frame, is_64)) {
        var stripped: InstrList = .empty;
        stripped.ensureTotalCapacity(arena, rewritten_body.items.len + (root_list.items.len - frame.epilogue_end)) catch return error.OutOfMemory;
        if (frame.has_epilogue) {
            try stripEarlyExitSpRestoresInSlice(arena, rewritten_body.items, frame, is_64, &stripped);
        } else {
            stripped.appendSliceAssumeCapacity(rewritten_body.items);
        }
        stripped.appendSlice(arena, root_list.items[frame.epilogue_end..]) catch return error.OutOfMemory;
        root_list.* = stripped;
    } else {
        var new_root: InstrList = .empty;
        const cap = frame.body_start + rewritten_body.items.len + (root_list.items.len - frame.body_end);
        new_root.ensureTotalCapacity(arena, cap) catch return error.OutOfMemory;
        new_root.appendSliceAssumeCapacity(root_list.items[0..frame.body_start]);
        new_root.appendSliceAssumeCapacity(rewritten_body.items);
        new_root.appendSliceAssumeCapacity(root_list.items[frame.body_end..]);
        root_list.* = new_root;
    }
    return true;
}

const TrackedMemEntry = struct {
    base_local: u32,
    offset: u64,
    size: u32,
    opcode: u8,
    simd_sub: u32 = 0,
    val_instr: Instr,
    is_from_store: bool,
};

const PendingDeadStore = struct {
    base_local: u32,
    offset: u64,
    size: u32,
    out_idx: usize,
    active: bool = true,
};

fn memRangesOverlap(off_a: u64, size_a: u32, off_b: u64, size_b: u32) bool {
    return off_a < off_b + size_b and off_b < off_a + size_a;
}

fn isForwardableMemVal(inst: Instr, base_local: u32) bool {
    return switch (inst) {
        .i32_const, .i64_const => true,
        .local_get => |l| l != base_local,
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x43, 0x44 => true,
            0xfd => blk: {
                var p: usize = 1;
                const sub = readU32(r, &p) catch break :blk false;
                break :blk sub == 0x0c; // v128.const
            },
            else => false,
        },
        else => false,
    };
}

fn checkFpNeverEscapesToCallOrMem(slice: []const Instr, fp: u32, sp_updated_in_prologue: bool) bool {
    var i: usize = 0;
    while (i < slice.len) : (i += 1) {
        switch (slice[i]) {
            .local_set => |l| if (l == fp) return false,
            .local_tee => |l| if (l == fp) return false,
            .call, .return_call, .return_call_indirect => if (!sp_updated_in_prologue) return false,
            .raw => |r| if (!sp_updated_in_prologue and r.len > 0) switch (r[0]) {
                0x10, 0x11, 0x12, 0x13, 0x14, 0x15 => return false,
                else => {},
            },
            .local_get => |l| if (l == fp) {
                if (i + 1 < slice.len) {
                    if (decodeLoadAccess(slice[i + 1]) != null) {
                        i += 1;
                        continue;
                    }
                    if (i + 2 < slice.len and isPureZeroPopInstr(slice[i + 1]) and decodeStoreAccess(slice[i + 2]) != null) {
                        if (slice[i + 1] == .local_get and slice[i + 1].local_get == fp) return false;
                        i += 2;
                        continue;
                    }
                    if (findSingleValueStoreIdx(slice, i + 1, fp)) |store_idx| {
                        if (!checkFpNeverEscapesToCallOrMem(slice[i + 1 .. store_idx], fp, sp_updated_in_prologue)) return false;
                        i = store_idx;
                        continue;
                    }
                }
                return false;
            },
            .block => |b| if (!checkFpNeverEscapesToCallOrMem(b.body.items, fp, sp_updated_in_prologue)) return false,
            .loop => |lp| if (!checkFpNeverEscapesToCallOrMem(lp.body.items, fp, sp_updated_in_prologue)) return false,
            .if_ => |if_inst| {
                if (!checkFpNeverEscapesToCallOrMem(if_inst.then_body.items, fp, sp_updated_in_prologue)) return false;
                if (if_inst.has_else and !checkFpNeverEscapesToCallOrMem(if_inst.else_body.items, fp, sp_updated_in_prologue)) return false;
            },
            else => {},
        }
    }
    return true;
}

fn invalidateMemEntriesForLocal(active: *std.ArrayListUnmanaged(TrackedMemEntry), local_idx: u32) void {
    var i: usize = 0;
    while (i < active.items.len) {
        const e = active.items[i];
        if (e.base_local == local_idx or (e.val_instr == .local_get and e.val_instr.local_get == local_idx)) {
            _ = active.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

fn invalidateMemEntriesForStore(
    active: *std.ArrayListUnmanaged(TrackedMemEntry),
    store_base: ?u32,
    offset: u64,
    size: u32,
    non_escaping_fp: ?u32,
) void {
    var i: usize = 0;
    while (i < active.items.len) {
        const e = active.items[i];
        const remove = if (store_base) |sb| blk: {
            if (e.base_local == sb) {
                break :blk memRangesOverlap(e.offset, e.size, offset, size);
            }
            if (non_escaping_fp != null and (e.base_local == non_escaping_fp.? or sb == non_escaping_fp.?)) {
                break :blk false;
            }
            break :blk true;
        } else blk: {
            if (non_escaping_fp != null and e.base_local == non_escaping_fp.?) {
                break :blk false;
            }
            break :blk true;
        };
        if (remove) {
            _ = active.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

fn invalidateMemEntriesForCall(active: *std.ArrayListUnmanaged(TrackedMemEntry), non_escaping_fp: ?u32) void {
    var i: usize = 0;
    while (i < active.items.len) {
        if (non_escaping_fp != null and active.items[i].base_local == non_escaping_fp.?) {
            i += 1;
        } else {
            _ = active.swapRemove(i);
        }
    }
}

fn invalidateClobberedMemEntries(
    list: *const InstrList,
    gpa: std.mem.Allocator,
    active: *std.ArrayListUnmanaged(TrackedMemEntry),
    non_escaping_fp: ?u32,
) Error!void {
    if (active.items.len == 0) return;
    var mod_locals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer mod_locals.deinit(gpa);
    try collectModifiedLocals(list, gpa, &mod_locals);
    var it = mod_locals.keyIterator();
    while (it.next()) |k| {
        invalidateMemEntriesForLocal(active, k.*);
    }
    invalidateClobberedMemEntriesInSlice(list.items, active, &mod_locals, non_escaping_fp);
}

fn invalidateClobberedMemEntriesInSlice(
    slice: []const Instr,
    active: *std.ArrayListUnmanaged(TrackedMemEntry),
    mod_locals: *const std.AutoHashMapUnmanaged(u32, void),
    non_escaping_fp: ?u32,
) void {
    for (slice, 0..) |inst, idx| {
        if (active.items.len == 0) return;
        if (decodeStoreAccess(inst)) |store_acc| {
            if (store_acc.mem_idx != 0) {
                active.clearRetainingCapacity();
                return;
            }
            var known_base: ?u32 = null;
            if (findPrevSingleValueExprStart(slice, idx)) |val_start| {
                if (val_start >= 1 and slice[val_start - 1] == .local_get) {
                    const b = slice[val_start - 1].local_get;
                    if (!mod_locals.contains(b)) known_base = b;
                }
            }
            invalidateMemEntriesForStore(active, known_base, store_acc.offset, store_acc.size, non_escaping_fp);
            continue;
        }
        switch (inst) {
            .call, .return_call, .return_call_indirect => invalidateMemEntriesForCall(active, non_escaping_fp),
            .block => |b| invalidateClobberedMemEntriesInSlice(b.body.items, active, mod_locals, non_escaping_fp),
            .loop => |lp| invalidateClobberedMemEntriesInSlice(lp.body.items, active, mod_locals, non_escaping_fp),
            .if_ => |if_inst| {
                invalidateClobberedMemEntriesInSlice(if_inst.then_body.items, active, mod_locals, non_escaping_fp);
                if (if_inst.has_else) invalidateClobberedMemEntriesInSlice(if_inst.else_body.items, active, mod_locals, non_escaping_fp);
            },
            .raw => |r| if (r.len > 0) switch (r[0]) {
                0x10, 0x11, 0x12, 0x13, 0x14, 0x15 => invalidateMemEntriesForCall(active, non_escaping_fp),
                0x40, 0xfb, 0xfe => active.clearRetainingCapacity(),
                0xfc => {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch {
                        active.clearRetainingCapacity();
                        return;
                    };
                    if (sub >= 0x08 and sub <= 0x0b) {
                        active.clearRetainingCapacity();
                        return;
                    }
                },
                0xfd => {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch {
                        active.clearRetainingCapacity();
                        return;
                    };
                    if (sub >= 0x58 and sub <= 0x5b) {
                        active.clearRetainingCapacity();
                        return;
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

fn emitForwardedLoadValue(
    arena: std.mem.Allocator,
    out: *InstrList,
    entry: TrackedMemEntry,
    load_acc: MemAccessInfo,
) Error!bool {
    if (load_acc.offset < entry.offset or load_acc.offset + load_acc.size > entry.offset + entry.size) return false;

    if (load_acc.offset == entry.offset and load_acc.size == entry.size) {
        if (!entry.is_from_store and load_acc.opcode == entry.opcode and load_acc.simd_sub == entry.simd_sub) {
            out.items[out.items.len - 1] = entry.val_instr;
            return true;
        }
        switch (load_acc.opcode) {
            0x28 => if (entry.opcode == 0x36 or entry.opcode == 0x28) {
                out.items[out.items.len - 1] = entry.val_instr;
                return true;
            },
            0x29 => if (entry.opcode == 0x37 or entry.opcode == 0x29) {
                out.items[out.items.len - 1] = entry.val_instr;
                return true;
            },
            0x2a => if (entry.opcode == 0x38 or entry.opcode == 0x2a) {
                out.items[out.items.len - 1] = entry.val_instr;
                return true;
            },
            0x2b => if (entry.opcode == 0x39 or entry.opcode == 0x2b) {
                out.items[out.items.len - 1] = entry.val_instr;
                return true;
            },
            0xfd => if (load_acc.simd_sub == 0x00 and entry.opcode == 0xfd and (entry.simd_sub == 0x0b or entry.simd_sub == 0x00)) {
                out.items[out.items.len - 1] = entry.val_instr;
                return true;
            },
            0x2d => if (entry.opcode == 0x3a) {
                if (entry.val_instr == .i32_const) {
                    out.items[out.items.len - 1] = .{ .i32_const = entry.val_instr.i32_const & 0xff };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .i32_const = 0xff }) catch return error.OutOfMemory;
                    out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x2c => if (entry.opcode == 0x3a) {
                if (entry.val_instr == .i32_const) {
                    out.items[out.items.len - 1] = .{ .i32_const = @as(i32, @as(i8, @truncate(entry.val_instr.i32_const))) };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .numeric_op = 0xc0 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x2f => if (entry.opcode == 0x3b) {
                if (entry.val_instr == .i32_const) {
                    out.items[out.items.len - 1] = .{ .i32_const = entry.val_instr.i32_const & 0xffff };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .i32_const = 0xffff }) catch return error.OutOfMemory;
                    out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x2e => if (entry.opcode == 0x3b) {
                if (entry.val_instr == .i32_const) {
                    out.items[out.items.len - 1] = .{ .i32_const = @as(i32, @as(i16, @truncate(entry.val_instr.i32_const))) };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .numeric_op = 0xc1 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x31 => if (entry.opcode == 0x3c) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = entry.val_instr.i64_const & 0xff };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .i64_const = 0xff }) catch return error.OutOfMemory;
                    out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x30 => if (entry.opcode == 0x3c) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i8, @truncate(entry.val_instr.i64_const))) };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .numeric_op = 0xc2 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x33 => if (entry.opcode == 0x3d) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = entry.val_instr.i64_const & 0xffff };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .i64_const = 0xffff }) catch return error.OutOfMemory;
                    out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x32 => if (entry.opcode == 0x3d) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i16, @truncate(entry.val_instr.i64_const))) };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .numeric_op = 0xc3 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x35 => if (entry.opcode == 0x3e) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = entry.val_instr.i64_const & 0xffff_ffff };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .i64_const = 0xffff_ffff }) catch return error.OutOfMemory;
                    out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                }
                return true;
            },
            0x34 => if (entry.opcode == 0x3e) {
                if (entry.val_instr == .i64_const) {
                    out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i32, @truncate(entry.val_instr.i64_const))) };
                } else {
                    out.items[out.items.len - 1] = entry.val_instr;
                    out.append(arena, .{ .numeric_op = 0xc4 }) catch return error.OutOfMemory;
                }
                return true;
            },
            else => return false,
        }
        return false;
    }

    // Narrow load bit-slice extraction (`load_acc.size < entry.size`)
    if (load_acc.size < entry.size) {
        const bit_shift: u32 = @intCast((load_acc.offset - entry.offset) * 8);
        if (entry.size == 4 and (entry.opcode == 0x36 or entry.opcode == 0x28)) {
            if (entry.val_instr == .i32_const) {
                const shifted: u32 = @as(u32, @bitCast(entry.val_instr.i32_const)) >> @as(u5, @intCast(bit_shift));
                const folded: i32 = switch (load_acc.opcode) {
                    0x2d => @intCast(shifted & 0xff),
                    0x2c => @as(i32, @as(i8, @bitCast(@as(u8, @truncate(shifted))))),
                    0x2f => @intCast(shifted & 0xffff),
                    0x2e => @as(i32, @as(i16, @bitCast(@as(u16, @truncate(shifted))))),
                    else => return false,
                };
                out.items[out.items.len - 1] = .{ .i32_const = folded };
                return true;
            }
            switch (load_acc.opcode) {
                0x2d, 0x2c, 0x2f, 0x2e => {
                    out.items[out.items.len - 1] = entry.val_instr;
                    if (bit_shift > 0) {
                        out.append(arena, .{ .i32_const = @intCast(bit_shift) }) catch return error.OutOfMemory;
                        out.append(arena, .{ .numeric_op = 0x76 }) catch return error.OutOfMemory; // i32.shr_u
                    }
                    switch (load_acc.opcode) {
                        0x2d => if (bit_shift < 24) {
                            out.append(arena, .{ .i32_const = 0xff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                        },
                        0x2c => out.append(arena, .{ .numeric_op = 0xc0 }) catch return error.OutOfMemory,
                        0x2f => if (bit_shift < 16) {
                            out.append(arena, .{ .i32_const = 0xffff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                        },
                        0x2e => out.append(arena, .{ .numeric_op = 0xc1 }) catch return error.OutOfMemory,
                        else => unreachable,
                    }
                    return true;
                },
                else => return false,
            }
        } else if (entry.size == 8 and (entry.opcode == 0x37 or entry.opcode == 0x29)) {
            if (entry.val_instr == .i64_const) {
                const shifted: u64 = @as(u64, @bitCast(entry.val_instr.i64_const)) >> @as(u6, @intCast(bit_shift));
                switch (load_acc.opcode) {
                    0x28 => out.items[out.items.len - 1] = .{ .i32_const = @bitCast(@as(u32, @truncate(shifted))) },
                    0x2d => out.items[out.items.len - 1] = .{ .i32_const = @intCast(shifted & 0xff) },
                    0x2c => out.items[out.items.len - 1] = .{ .i32_const = @as(i32, @as(i8, @bitCast(@as(u8, @truncate(shifted))))) },
                    0x2f => out.items[out.items.len - 1] = .{ .i32_const = @intCast(shifted & 0xffff) },
                    0x2e => out.items[out.items.len - 1] = .{ .i32_const = @as(i32, @as(i16, @bitCast(@as(u16, @truncate(shifted))))) },
                    0x31 => out.items[out.items.len - 1] = .{ .i64_const = @intCast(shifted & 0xff) },
                    0x30 => out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i8, @bitCast(@as(u8, @truncate(shifted))))) },
                    0x33 => out.items[out.items.len - 1] = .{ .i64_const = @intCast(shifted & 0xffff) },
                    0x32 => out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i16, @bitCast(@as(u16, @truncate(shifted))))) },
                    0x35 => out.items[out.items.len - 1] = .{ .i64_const = @intCast(shifted & 0xffff_ffff) },
                    0x34 => out.items[out.items.len - 1] = .{ .i64_const = @as(i64, @as(i32, @bitCast(@as(u32, @truncate(shifted))))) },
                    else => return false,
                }
                return true;
            }
            switch (load_acc.opcode) {
                0x28, 0x2d, 0x2c, 0x2f, 0x2e => {
                    out.items[out.items.len - 1] = entry.val_instr;
                    if (bit_shift > 0) {
                        out.append(arena, .{ .i64_const = @intCast(bit_shift) }) catch return error.OutOfMemory;
                        out.append(arena, .{ .numeric_op = 0x88 }) catch return error.OutOfMemory; // i64.shr_u
                    }
                    out.append(arena, .{ .numeric_op = 0xa7 }) catch return error.OutOfMemory; // i32.wrap_i64
                    switch (load_acc.opcode) {
                        0x28 => {},
                        0x2d => {
                            out.append(arena, .{ .i32_const = 0xff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                        },
                        0x2c => out.append(arena, .{ .numeric_op = 0xc0 }) catch return error.OutOfMemory,
                        0x2f => {
                            out.append(arena, .{ .i32_const = 0xffff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                        },
                        0x2e => out.append(arena, .{ .numeric_op = 0xc1 }) catch return error.OutOfMemory,
                        else => unreachable,
                    }
                    return true;
                },
                0x31, 0x30, 0x33, 0x32, 0x35, 0x34 => {
                    out.items[out.items.len - 1] = entry.val_instr;
                    if (bit_shift > 0) {
                        out.append(arena, .{ .i64_const = @intCast(bit_shift) }) catch return error.OutOfMemory;
                        out.append(arena, .{ .numeric_op = 0x88 }) catch return error.OutOfMemory; // i64.shr_u
                    }
                    switch (load_acc.opcode) {
                        0x31 => if (bit_shift < 56) {
                            out.append(arena, .{ .i64_const = 0xff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                        },
                        0x30 => out.append(arena, .{ .numeric_op = 0xc2 }) catch return error.OutOfMemory,
                        0x33 => if (bit_shift < 48) {
                            out.append(arena, .{ .i64_const = 0xffff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                        },
                        0x32 => out.append(arena, .{ .numeric_op = 0xc3 }) catch return error.OutOfMemory,
                        0x35 => if (bit_shift < 32) {
                            out.append(arena, .{ .i64_const = 0xffff_ffff }) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                        },
                        0x34 => out.append(arena, .{ .numeric_op = 0xc4 }) catch return error.OutOfMemory,
                        else => unreachable,
                    }
                    return true;
                },
                else => return false,
            }
        }
    }

    return false;
}

const MemClobberEvent = union(enum) {
    local_write: u32,
    store: struct { known_base: ?u32, offset: u64, size: u32 },
    call,
    barrier,
};

fn applyMemClobberEvents(
    active: *std.ArrayListUnmanaged(TrackedMemEntry),
    events: []const MemClobberEvent,
    non_escaping_fp: ?u32,
) void {
    if (active.items.len == 0 or events.len == 0) return;
    for (events) |ev| {
        if (ev == .local_write) {
            invalidateMemEntriesForLocal(active, ev.local_write);
            if (active.items.len == 0) return;
        }
    }
    for (events) |ev| {
        switch (ev) {
            .local_write => {},
            .store => |s| invalidateMemEntriesForStore(active, s.known_base, s.offset, s.size, non_escaping_fp),
            .call => invalidateMemEntriesForCall(active, non_escaping_fp),
            .barrier => {
                active.clearRetainingCapacity();
                return;
            },
        }
        if (active.items.len == 0) return;
    }
}

fn loadResultValType(access: MemAccessInfo) ?types.ValType {
    return switch (access.opcode) {
        0x28, 0x2c, 0x2d, 0x2e, 0x2f => .i32,
        0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => .i64,
        0x2a => .f32,
        0x2b => .f64,
        0xfd => if (access.simd_sub == 0x00) .v128 else null,
        else => null,
    };
}

fn forwardAndEliminateMemBlock(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    list: *InstrList,
    active: *std.ArrayListUnmanaged(TrackedMemEntry),
    mem_events: ?*std.ArrayListUnmanaged(MemClobberEvent),
    non_escaping_fp: ?u32,
    skip_exact_fp_store_forward: bool,
    is_epilogue_block: bool,
) Error!bool {
    var changed = false;
    var out = try newInstrList(arena, list.items.len + 8);

    var pending_stores: std.ArrayListUnmanaged(PendingDeadStore) = .empty;
    defer pending_stores.deinit(gpa);
    var any_nop_store = false;
    var just_loaded: ?struct { base_local: u32, access: MemAccessInfo } = null;
    var last_unteed_load: ?struct { load_out_idx: usize, base_local: u32, access: MemAccessInfo } = null;

    const param_count: usize = if (getFuncSignature(module, func)) |sig| sig.params.len else 0;

    var i: usize = 0;
    while (i < list.items.len) : (i += 1) {
        const prev_loaded = just_loaded;
        just_loaded = null;

        const inst = list.items[i];

        if (out.items.len >= 1 and out.items[out.items.len - 1] == .local_get) {
            if (decodeLoadAccess(inst)) |load_acc| {
                const base_local = out.items[out.items.len - 1].local_get;
                if (load_acc.mem_idx == 0) {
                    // Mark any potentially aliasing pending store as read (not dead)
                    for (pending_stores.items) |*ps| {
                        if (!ps.active) continue;
                        if (ps.base_local == base_local) {
                            if (memRangesOverlap(ps.offset, ps.size, load_acc.offset, load_acc.size)) {
                                ps.active = false;
                            }
                        } else if (!(non_escaping_fp != null and (ps.base_local == non_escaping_fp.? or base_local == non_escaping_fp.?))) {
                            ps.active = false;
                        }
                    }

                    // Search `active` for an entry covering `[load_acc.offset, load_acc.offset + load_acc.size)`
                    var forwarded = false;
                    var j = active.items.len;
                    while (j > 0) {
                        j -= 1;
                        const e = active.items[j];
                        if (e.base_local == base_local and
                            load_acc.offset >= e.offset and
                            load_acc.offset + load_acc.size <= e.offset + e.size)
                        {
                            if (skip_exact_fp_store_forward and non_escaping_fp != null and base_local == non_escaping_fp.? and
                                e.is_from_store and load_acc.size == e.size and e.size >= 4)
                            {
                                break;
                            }
                            if (try emitForwardedLoadValue(arena, &out, e, load_acc)) {
                                forwarded = true;
                                changed = true;
                            }
                            break;
                        }
                    }
                    if (forwarded) continue;

                    // Straight-line duplicate untee'd load forwarding:
                    // e.g. `local.get 0; i32.load 4748; i32.eqz; br_if @err; local.get 0; i32.load 4748`
                    // becomes `local.get 0; i32.load 4748; local.tee $tmp; i32.eqz; br_if @err; local.get $tmp`.
                    if (last_unteed_load) |ul| {
                        if (ul.base_local == base_local and
                            ul.access.opcode == load_acc.opcode and
                            ul.access.simd_sub == load_acc.simd_sub and
                            ul.access.offset == load_acc.offset and
                            ul.access.size == load_acc.size and
                            param_count + func.local_types.items.len < 512)
                        {
                            if (loadResultValType(load_acc)) |vt| {
                                const tmp_local = try allocateScratchLocal(module, func, vt);
                                const insert_pos = ul.load_out_idx + 1;
                                out.insert(arena, insert_pos, .{ .local_tee = tmp_local }) catch return error.OutOfMemory;
                                for (pending_stores.items) |*ps| {
                                    if (ps.out_idx >= insert_pos) ps.out_idx += 1;
                                }
                                out.items[out.items.len - 1] = .{ .local_get = tmp_local };
                                active.append(gpa, .{
                                    .base_local = base_local,
                                    .offset = load_acc.offset,
                                    .size = load_acc.size,
                                    .opcode = load_acc.opcode,
                                    .simd_sub = load_acc.simd_sub,
                                    .val_instr = .{ .local_get = tmp_local },
                                    .is_from_store = false,
                                }) catch return error.OutOfMemory;
                                last_unteed_load = null;
                                changed = true;
                                continue;
                            }
                        }
                    }

                    out.append(arena, inst) catch return error.OutOfMemory;
                    just_loaded = .{ .base_local = base_local, .access = load_acc };
                    const next_is_drop = i + 1 < list.items.len and
                        list.items[i + 1] == .raw and
                        list.items[i + 1].raw.len == 1 and
                        list.items[i + 1].raw[0] == 0x1a;
                    if (!next_is_drop and loadResultValType(load_acc) != null) {
                        last_unteed_load = .{ .load_out_idx = out.items.len - 1, .base_local = base_local, .access = load_acc };
                    }
                    continue;
                }
            }
        }

        if (decodeStoreAccess(inst)) |store_acc| {
            last_unteed_load = null;
            if (store_acc.mem_idx == 0 and out.items.len >= 2 and
                out.items[out.items.len - 2] == .local_get and
                isForwardableMemVal(out.items[out.items.len - 1], out.items[out.items.len - 2].local_get))
            {
                const base_local = out.items[out.items.len - 2].local_get;
                const val_instr = out.items[out.items.len - 1];

                if (mem_events) |ev| {
                    ev.append(gpa, .{ .store = .{ .known_base = base_local, .offset = store_acc.offset, .size = store_acc.size } }) catch return error.OutOfMemory;
                }

                // Overwrite DSE: check if an active pending store on `base_local` is completely covered
                for (pending_stores.items) |*ps| {
                    if (!ps.active) continue;
                    if (ps.base_local == base_local) {
                        if (store_acc.offset <= ps.offset and store_acc.offset + store_acc.size >= ps.offset + ps.size) {
                            ps.active = false;
                            out.items[ps.out_idx] = .nop;
                            out.items[ps.out_idx + 1] = .nop;
                            out.items[ps.out_idx + 2] = .nop;
                            any_nop_store = true;
                            changed = true;
                        } else if (memRangesOverlap(ps.offset, ps.size, store_acc.offset, store_acc.size)) {
                            ps.active = false;
                        }
                    } else if (!(non_escaping_fp != null and (ps.base_local == non_escaping_fp.? or base_local == non_escaping_fp.?))) {
                        ps.active = false;
                    }
                }

                invalidateMemEntriesForStore(active, base_local, store_acc.offset, store_acc.size, non_escaping_fp);
                active.append(gpa, .{
                    .base_local = base_local,
                    .offset = store_acc.offset,
                    .size = store_acc.size,
                    .opcode = store_acc.opcode,
                    .simd_sub = store_acc.simd_sub,
                    .val_instr = val_instr,
                    .is_from_store = true,
                }) catch return error.OutOfMemory;
                pending_stores.append(gpa, .{
                    .base_local = base_local,
                    .offset = store_acc.offset,
                    .size = store_acc.size,
                    .out_idx = out.items.len - 2,
                    .active = true,
                }) catch return error.OutOfMemory;
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            } else {
                var known_base: ?u32 = null;
                if (store_acc.mem_idx == 0) {
                    if (findPrevSingleValueExprStart(out.items, out.items.len)) |val_start| {
                        if (val_start >= 1 and out.items[val_start - 1] == .local_get) {
                            known_base = out.items[val_start - 1].local_get;
                        }
                    }
                }
                if (mem_events) |ev| {
                    if (store_acc.mem_idx != 0) {
                        ev.append(gpa, .barrier) catch return error.OutOfMemory;
                    } else {
                        ev.append(gpa, .{ .store = .{ .known_base = known_base, .offset = store_acc.offset, .size = store_acc.size } }) catch return error.OutOfMemory;
                    }
                }
                for (pending_stores.items) |*ps| {
                    if (!ps.active) continue;
                    if (known_base) |kb| {
                        if (ps.base_local == kb) {
                            if (memRangesOverlap(ps.offset, ps.size, store_acc.offset, store_acc.size)) ps.active = false;
                        } else if (!(non_escaping_fp != null and (ps.base_local == non_escaping_fp.? or kb == non_escaping_fp.?))) {
                            ps.active = false;
                        }
                    } else if (!(non_escaping_fp != null and ps.base_local == non_escaping_fp.?)) {
                        ps.active = false;
                    }
                }
                invalidateMemEntriesForStore(active, known_base, store_acc.offset, store_acc.size, non_escaping_fp);
                if (known_base) |kb| {
                    if (out.items.len >= 1 and out.items[out.items.len - 1] == .local_tee) {
                        const tee_local = out.items[out.items.len - 1].local_tee;
                        if (tee_local != kb) {
                            active.append(gpa, .{
                                .base_local = kb,
                                .offset = store_acc.offset,
                                .size = store_acc.size,
                                .opcode = store_acc.opcode,
                                .simd_sub = store_acc.simd_sub,
                                .val_instr = .{ .local_get = tee_local },
                                .is_from_store = true,
                            }) catch return error.OutOfMemory;
                        }
                    }
                }
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            }
        }

        if (decodeLoadAccess(inst)) |load_acc| {
            // Non-`local.get` base load: mark potentially aliasing pending stores as read
            for (pending_stores.items) |*ps| {
                if (!ps.active) continue;
                if (!(non_escaping_fp != null and ps.base_local == non_escaping_fp.?)) {
                    ps.active = false;
                }
            }
            _ = load_acc;
        }

        switch (inst) {
            .local_set => |x| {
                if (prev_loaded != null or (last_unteed_load != null and last_unteed_load.?.base_local == x)) {
                    last_unteed_load = null;
                }
                if (mem_events) |ev| ev.append(gpa, .{ .local_write = x }) catch return error.OutOfMemory;
                invalidateMemEntriesForLocal(active, x);
                for (pending_stores.items) |*ps| {
                    if (ps.base_local == x) ps.active = false;
                }
                if (prev_loaded) |jl| {
                    if (x != jl.base_local) {
                        invalidateMemEntriesForStore(active, jl.base_local, jl.access.offset, jl.access.size, non_escaping_fp);
                        active.append(gpa, .{
                            .base_local = jl.base_local,
                            .offset = jl.access.offset,
                            .size = jl.access.size,
                            .opcode = jl.access.opcode,
                            .simd_sub = jl.access.simd_sub,
                            .val_instr = .{ .local_get = x },
                            .is_from_store = false,
                        }) catch return error.OutOfMemory;
                    }
                }
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .local_tee => |x| {
                if (prev_loaded != null or (last_unteed_load != null and last_unteed_load.?.base_local == x)) {
                    last_unteed_load = null;
                }
                if (mem_events) |ev| ev.append(gpa, .{ .local_write = x }) catch return error.OutOfMemory;
                invalidateMemEntriesForLocal(active, x);
                for (pending_stores.items) |*ps| {
                    if (ps.base_local == x) ps.active = false;
                }
                if (prev_loaded) |jl| {
                    if (x != jl.base_local) {
                        invalidateMemEntriesForStore(active, jl.base_local, jl.access.offset, jl.access.size, non_escaping_fp);
                        active.append(gpa, .{
                            .base_local = jl.base_local,
                            .offset = jl.access.offset,
                            .size = jl.access.size,
                            .opcode = jl.access.opcode,
                            .simd_sub = jl.access.simd_sub,
                            .val_instr = .{ .local_get = x },
                            .is_from_store = false,
                        }) catch return error.OutOfMemory;
                    }
                }
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .block => |b_in| {
                last_unteed_load = null;
                for (pending_stores.items) |*ps| ps.active = false;
                var b = b_in.*;
                var blk_active: std.ArrayListUnmanaged(TrackedMemEntry) = if (active.items.len > 0)
                    active.clone(gpa) catch return error.OutOfMemory
                else
                    .empty;
                defer blk_active.deinit(gpa);
                var local_ev: std.ArrayListUnmanaged(MemClobberEvent) = .empty;
                defer local_ev.deinit(gpa);
                const child_ev: ?*std.ArrayListUnmanaged(MemClobberEvent) = if (mem_events) |ev|
                    ev
                else if (active.items.len > 0)
                    &local_ev
                else
                    null;
                const ev_start = if (child_ev) |ev| ev.items.len else 0;
                if (try forwardAndEliminateMemBlock(gpa, arena, module, func, &b.body, &blk_active, child_ev, non_escaping_fp, skip_exact_fp_store_forward, false)) {
                    changed = true;
                }
                if (child_ev) |ev| {
                    applyMemClobberEvents(active, ev.items[ev_start..], non_escaping_fp);
                }
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .if_ => |if_in| {
                last_unteed_load = null;
                for (pending_stores.items) |*ps| ps.active = false;
                var if_inst = if_in.*;
                var local_ev: std.ArrayListUnmanaged(MemClobberEvent) = .empty;
                defer local_ev.deinit(gpa);
                const child_ev: ?*std.ArrayListUnmanaged(MemClobberEvent) = if (mem_events) |ev|
                    ev
                else if (active.items.len > 0)
                    &local_ev
                else
                    null;
                const ev_start = if (child_ev) |ev| ev.items.len else 0;
                {
                    var then_active: std.ArrayListUnmanaged(TrackedMemEntry) = if (active.items.len > 0)
                        active.clone(gpa) catch return error.OutOfMemory
                    else
                        .empty;
                    defer then_active.deinit(gpa);
                    if (try forwardAndEliminateMemBlock(gpa, arena, module, func, &if_inst.then_body, &then_active, child_ev, non_escaping_fp, skip_exact_fp_store_forward, false)) {
                        changed = true;
                    }
                }
                if (if_inst.has_else) {
                    var else_active: std.ArrayListUnmanaged(TrackedMemEntry) = if (active.items.len > 0)
                        active.clone(gpa) catch return error.OutOfMemory
                    else
                        .empty;
                    defer else_active.deinit(gpa);
                    if (try forwardAndEliminateMemBlock(gpa, arena, module, func, &if_inst.else_body, &else_active, child_ev, non_escaping_fp, skip_exact_fp_store_forward, false)) {
                        changed = true;
                    }
                }
                if (child_ev) |ev| {
                    applyMemClobberEvents(active, ev.items[ev_start..], non_escaping_fp);
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
            },
            .loop => |lp_in| {
                last_unteed_load = null;
                for (pending_stores.items) |*ps| ps.active = false;
                var lp = lp_in.*;
                if (active.items.len > 0) {
                    try invalidateClobberedMemEntries(&lp.body, gpa, active, non_escaping_fp);
                }
                var lp_active: std.ArrayListUnmanaged(TrackedMemEntry) = if (active.items.len > 0)
                    active.clone(gpa) catch return error.OutOfMemory
                else
                    .empty;
                defer lp_active.deinit(gpa);
                if (try forwardAndEliminateMemBlock(gpa, arena, module, func, &lp.body, &lp_active, mem_events, non_escaping_fp, skip_exact_fp_store_forward, false)) {
                    changed = true;
                }
                out.append(arena, .{ .loop = try create(arena, lp) }) catch return error.OutOfMemory;
            },
            .br_if => {
                for (pending_stores.items) |*ps| ps.active = false;
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .br, .br_table, .return_, .unreachable_ => {
                last_unteed_load = null;
                for (pending_stores.items) |*ps| ps.active = false;
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .call, .return_call, .return_call_indirect => {
                last_unteed_load = null;
                if (mem_events) |ev| ev.append(gpa, .call) catch return error.OutOfMemory;
                for (pending_stores.items) |*ps| {
                    if (!(non_escaping_fp != null and ps.base_local == non_escaping_fp.?)) {
                        ps.active = false;
                    }
                }
                invalidateMemEntriesForCall(active, non_escaping_fp);
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .raw => |r| {
                if (r.len > 0) switch (r[0]) {
                    0x10, 0x11, 0x12, 0x13, 0x14, 0x15 => {
                        last_unteed_load = null;
                        if (mem_events) |ev| ev.append(gpa, .call) catch return error.OutOfMemory;
                        for (pending_stores.items) |*ps| {
                            if (!(non_escaping_fp != null and ps.base_local == non_escaping_fp.?)) {
                                ps.active = false;
                            }
                        }
                        invalidateMemEntriesForCall(active, non_escaping_fp);
                    },
                    0x40, 0xfb, 0xfe => {
                        last_unteed_load = null;
                        if (mem_events) |ev| ev.append(gpa, .barrier) catch return error.OutOfMemory;
                        for (pending_stores.items) |*ps| ps.active = false;
                        active.clearRetainingCapacity();
                    },
                    0xfc => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch 0xff;
                        if (sub >= 0x08 and sub <= 0x0b) {
                            last_unteed_load = null;
                            if (mem_events) |ev| ev.append(gpa, .barrier) catch return error.OutOfMemory;
                            for (pending_stores.items) |*ps| ps.active = false;
                            active.clearRetainingCapacity();
                        }
                    },
                    0xfd => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch 0xffff;
                        if (sub >= 0x54 and sub <= 0x5b) {
                            for (pending_stores.items) |*ps| ps.active = false;
                            if (sub >= 0x58) {
                                last_unteed_load = null;
                                if (mem_events) |ev| ev.append(gpa, .barrier) catch return error.OutOfMemory;
                                active.clearRetainingCapacity();
                            }
                        }
                    },
                    else => {},
                };
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            else => {
                out.append(arena, inst) catch return error.OutOfMemory;
            },
        }
    }

    // Dead Frame Epilogue DSE: any pending store on `non_escaping_fp` reaching the end of the function body
    // without being read is dead because the stack frame is popped immediately after `body_end`.
    if (is_epilogue_block) {
        if (non_escaping_fp) |fp| {
            for (pending_stores.items) |*ps| {
                if (ps.active and ps.base_local == fp) {
                    ps.active = false;
                    out.items[ps.out_idx] = .nop;
                    out.items[ps.out_idx + 1] = .nop;
                    out.items[ps.out_idx + 2] = .nop;
                    any_nop_store = true;
                    changed = true;
                }
            }
        }
    }

    if (any_nop_store) {
        var write_idx: usize = 0;
        for (out.items) |item| {
            if (item != .nop) {
                out.items[write_idx] = item;
                write_idx += 1;
            }
        }
        out.items.len = write_idx;
    }

    list.* = out;
    return changed;
}

fn forwardAndEliminateMemoryOps(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    root_list: *InstrList,
    is_64: bool,
) Error!bool {
    var active: std.ArrayListUnmanaged(TrackedMemEntry) = .empty;
    defer active.deinit(gpa);
    if (detectShadowStackFrame(root_list.items, is_64)) |frame| {
        const body_slice = root_list.items[frame.body_start..frame.body_end];
        const fp_never_escapes = checkFpNeverEscapesToCallOrMem(body_slice, frame.fp, frame.has_epilogue);
        const non_escaping_fp: ?u32 = if (fp_never_escapes) frame.fp else null;

        // If `scalarizeShadowStackSlots` intentionally preserved a single-store + single-load full-width slot
        // on `fp` (as in `disjointFrame`), do not forward that exact full-width `fp` store to its load.
        var fp_stores: usize = 0;
        var fp_loads: usize = 0;
        if (fp_never_escapes) {
            for (body_slice, 0..) |inst, idx| {
                if (idx >= 1 and body_slice[idx - 1] == .local_get and body_slice[idx - 1].local_get == frame.fp) {
                    if (decodeLoadAccess(inst) != null) fp_loads += 1;
                }
                if (idx >= 2 and body_slice[idx - 2] == .local_get and body_slice[idx - 2].local_get == frame.fp) {
                    if (decodeStoreAccess(inst) != null) fp_stores += 1;
                }
            }
        }
        const skip_exact_fp_store_forward = fp_never_escapes and fp_stores == 1 and fp_loads == 1;

        var body_list: InstrList = .empty;
        body_list.appendSlice(arena, body_slice) catch return error.OutOfMemory;
        const self_off_changed = try foldSelfOffsetStores(arena, &body_list, frame.fp, frame.sp_save, is_64);
        const mem_changed = try forwardAndEliminateMemBlock(
            gpa,
            arena,
            module,
            func,
            &body_list,
            &active,
            null,
            non_escaping_fp,
            skip_exact_fp_store_forward,
            true,
        );
        if (!self_off_changed and !mem_changed) return false;

        if (canStripDeadFrameWithEarlyExits(body_list.items, frame, is_64)) {
            var stripped: InstrList = .empty;
            stripped.ensureTotalCapacity(arena, body_list.items.len + (root_list.items.len - frame.epilogue_end)) catch return error.OutOfMemory;
            if (frame.has_epilogue) {
                try stripEarlyExitSpRestoresInSlice(arena, body_list.items, frame, is_64, &stripped);
            } else {
                stripped.appendSliceAssumeCapacity(body_list.items);
            }
            stripped.appendSlice(arena, root_list.items[frame.epilogue_end..]) catch return error.OutOfMemory;
            root_list.* = stripped;
        } else {
            var new_root: InstrList = .empty;
            const cap = frame.body_start + body_list.items.len + (root_list.items.len - frame.body_end);
            new_root.ensureTotalCapacity(arena, cap) catch return error.OutOfMemory;
            new_root.appendSliceAssumeCapacity(root_list.items[0..frame.body_start]);
            new_root.appendSliceAssumeCapacity(body_list.items);
            new_root.appendSliceAssumeCapacity(root_list.items[frame.body_end..]);
            root_list.* = new_root;
        }
        return true;
    }

    const self_off_changed = try foldSelfOffsetStores(arena, root_list, null, null, is_64);
    const mem_changed = try forwardAndEliminateMemBlock(gpa, arena, module, func, root_list, &active, null, null, false, false);
    return self_off_changed or mem_changed;
}

// ── Read-Only Stack-Copy Call Elision ────────────────────────────────────

const ParamAccessRange = struct {
    has_read: bool = false,
    read_min: u64 = std.math.maxInt(u64),
    read_max_end: u64 = 0,
    has_write: bool = false,
    write_min: u64 = std.math.maxInt(u64),
    write_max_end: u64 = 0,
    /// True if the callee inspects pointer identity (e.g. `param == K` or `eqz(param)`).
    /// Safe for disjoint-callee range bounds, but forbids substituting `fp` -> `src`.
    has_ptr_cmp: bool = false,
    /// True if the callee performs any memory load not provably rooted in `param_idx`
    /// (e.g. via `global.get 0`, another parameter, or a constant address).
    has_other_mem_load: bool = false,

    fn addRead(self: *ParamAccessRange, off: u64, size: u64) void {
        if (size == 0) return;
        self.has_read = true;
        if (off < self.read_min) self.read_min = off;
        const end = off +| size;
        if (end > self.read_max_end) self.read_max_end = end;
    }

    fn addWrite(self: *ParamAccessRange, off: u64, size: u64) void {
        if (size == 0) return;
        self.has_write = true;
        if (off < self.write_min) self.write_min = off;
        const end = off +| size;
        if (end > self.write_max_end) self.write_max_end = end;
    }

    fn mergeShifted(self: *ParamAccessRange, other: ParamAccessRange, shift: u64) void {
        if (other.has_read) {
            self.has_read = true;
            const lo = other.read_min +| shift;
            const hi = other.read_max_end +| shift;
            if (lo < self.read_min) self.read_min = lo;
            if (hi > self.read_max_end) self.read_max_end = hi;
        }
        if (other.has_write) {
            self.has_write = true;
            const lo = other.write_min +| shift;
            const hi = other.write_max_end +| shift;
            if (lo < self.write_min) self.write_min = lo;
            if (hi > self.write_max_end) self.write_max_end = hi;
        }
        if (other.has_ptr_cmp) self.has_ptr_cmp = true;
        if (other.has_other_mem_load) self.has_other_mem_load = true;
    }
};

const ParamRangeCache = std.AutoHashMapUnmanaged(u64, ?ParamAccessRange);

/// Allowlist-based check proving a direct internal function performs zero memory stores,
/// bulk writes, atomics, global/table writes, or nested calls.
fn isFuncReadOnly(module: *const Mod.Module, fidx: u32, cache: []u8) bool {
    if (fidx >= module.funcs.items.len) return false;
    const func = &module.funcs.items[fidx];
    if (func.is_import or func.code_bytes.len == 0) return false;
    if (fidx < cache.len and cache[fidx] != 0) return cache[fidx] == 1;

    var ro = true;
    var pos: usize = 0;
    const bytes = func.code_bytes;
    while (pos < bytes.len) {
        const b = bytes[pos];
        switch (b) {
            0x00, 0x01, 0x05, 0x0b, 0x0f, 0x1a, 0x1b, 0x45...0xc4, 0xd1 => {
                pos += 1;
            },
            0x02, 0x03, 0x04 => {
                pos += 1;
                _ = readBlockTypeBytes(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0x0c, 0x0d, 0x20...0x23, 0x3f, 0xd2 => {
                pos += 1;
                _ = readU32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0x0e => {
                pos += 1;
                const count = readU32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
                for (0..@as(usize, count) + 1) |_| {
                    _ = readU32(bytes, &pos) catch {
                        ro = false;
                        break;
                    };
                }
                if (!ro) break;
            },
            0x1c => {
                pos += 1;
                const count = readU32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
                pos += count;
                if (pos > bytes.len) {
                    ro = false;
                    break;
                }
            },
            0x28...0x35 => {
                pos += 1;
                const align_flags = readU32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
                if ((align_flags & 0x40) != 0) {
                    _ = readU32(bytes, &pos) catch {
                        ro = false;
                        break;
                    };
                }
                _ = readU64(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0x41 => {
                pos += 1;
                _ = readS32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0x42 => {
                pos += 1;
                _ = readS64(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0x43 => {
                pos += 5;
                if (pos > bytes.len) {
                    ro = false;
                    break;
                }
            },
            0x44 => {
                pos += 9;
                if (pos > bytes.len) {
                    ro = false;
                    break;
                }
            },
            0xd0 => {
                pos += 1;
                _ = readS33(bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            0xfc => {
                pos += 1;
                const sub = readU32(bytes, &pos) catch {
                    ro = false;
                    break;
                };
                switch (sub) {
                    0x00...0x07, 0x13...0x16 => {},
                    else => {
                        ro = false;
                        break;
                    },
                }
            },
            0xfd => {
                const decoded = instr.decode(bytes, &pos) catch {
                    ro = false;
                    break;
                };
                if (decoded.code == 0x0b or (decoded.code >= 0x58 and decoded.code <= 0x5b)) {
                    ro = false;
                    break;
                }
                instr.skipImmediates(decoded.shape, bytes, &pos) catch {
                    ro = false;
                    break;
                };
            },
            else => {
                ro = false;
                break;
            },
        }
    }

    if (fidx < cache.len) cache[fidx] = if (ro) 1 else 2;
    return ro;
}

fn matchBasePtrExprEnd(slice: []const Instr, end_idx: usize, base_local: u32, is_64: bool) ?struct { start_idx: usize, offset: u64 } {
    if (end_idx == 0) return null;
    if (slice[end_idx - 1] == .local_get and slice[end_idx - 1].local_get == base_local) {
        return .{ .start_idx = end_idx - 1, .offset = 0 };
    }
    const add_op = ptrAddOp(is_64);
    if (end_idx >= 3 and
        slice[end_idx - 1] == .numeric_op and slice[end_idx - 1].numeric_op == add_op and
        slice[end_idx - 3] == .local_get and slice[end_idx - 3].local_get == base_local)
    {
        if (matchPtrConst(slice[end_idx - 2], is_64)) |off_c| {
            if (off_c >= 0) {
                return .{ .start_idx = end_idx - 3, .offset = @intCast(off_c) };
            }
        }
    }
    return null;
}

fn matchBasePtrExprExact(slice: []const Instr, base_local: u32, is_64: bool) ?u64 {
    const m = matchBasePtrExprEnd(slice, slice.len, base_local, is_64) orelse return null;
    if (m.start_idx != 0) return null;
    return m.offset;
}

fn findParamValExprStart(module: *const Mod.Module, slice: []const Instr, end_pos: usize) ?usize {
    if (end_pos == 0) return null;
    var needed: isize = 1;
    var pos: usize = end_pos;
    while (pos > 0) {
        pos -= 1;
        if (pos < end_pos - 1 and slice[pos] == .nop) continue;
        const eff: struct { pops: isize, pushes: isize } = switch (slice[pos]) {
            .block => |b| blk: {
                const ar = blockTypeArity(module, b.block_type) orelse return null;
                if (ar.params != 0 or ar.results != 1) return null;
                break :blk .{ .pops = 0, .pushes = 1 };
            },
            .if_ => |if_inst| blk: {
                const ar = blockTypeArity(module, if_inst.block_type) orelse return null;
                if (ar.params != 0 or ar.results != 1) return null;
                break :blk .{ .pops = 1, .pushes = 1 };
            },
            else => blk: {
                const e = valExprStackEffect(slice[pos], null) orelse return null;
                break :blk .{ .pops = e.pops, .pushes = e.pushes };
            },
        };
        if (eff.pushes == 0) return null;
        needed = needed - eff.pushes + eff.pops;
        if (needed == 0) return pos;
    }
    return null;
}

fn scanParamAccessInSlice(
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    module: *const Mod.Module,
    slice: []const Instr,
    param_idx: u32,
    depth: u32,
    is_64: bool,
    visiting: *[4]u64,
    visiting_len: usize,
    cache: *ParamRangeCache,
    range: *ParamAccessRange,
) Error!bool {
    const accounted = scratch.alloc(bool, slice.len) catch return error.OutOfMemory;
    @memset(accounted, false);

    for (slice, 0..) |inst, i| {
        switch (inst) {
            .local_set => |x| if (x == param_idx) return false,
            .local_tee => |x| if (x == param_idx) return false,
            .block => |b| {
                if (!try scanParamAccessInSlice(gpa, scratch, module, b.body.items, param_idx, depth, is_64, visiting, visiting_len, cache, range)) return false;
            },
            .loop => |l| {
                if (!try scanParamAccessInSlice(gpa, scratch, module, l.body.items, param_idx, depth, is_64, visiting, visiting_len, cache, range)) return false;
            },
            .if_ => |if_inst| {
                if (!try scanParamAccessInSlice(gpa, scratch, module, if_inst.then_body.items, param_idx, depth, is_64, visiting, visiting_len, cache, range)) return false;
                if (if_inst.has_else and !try scanParamAccessInSlice(gpa, scratch, module, if_inst.else_body.items, param_idx, depth, is_64, visiting, visiting_len, cache, range)) return false;
            },
            .numeric_op => |op| {
                // Pointer null/constant comparison does not read/write memory or escape the pointer,
                // but does depend on pointer identity (tracked via `has_ptr_cmp`).
                if (op == 0x45 or op == 0x50) { // i32.eqz / i64.eqz
                    if (i >= 1 and slice[i - 1] == .local_get and slice[i - 1].local_get == param_idx) {
                        accounted[i - 1] = true;
                        range.has_ptr_cmp = true;
                    }
                } else if (op == 0x46 or op == 0x47 or op == 0x51 or op == 0x52) { // eq / ne
                    if (i >= 2 and slice[i - 2] == .local_get and slice[i - 2].local_get == param_idx and matchPtrConst(slice[i - 1], is_64) != null) {
                        accounted[i - 2] = true;
                        range.has_ptr_cmp = true;
                    }
                }
            },
            .call => |sub_fidx| {
                var matched_param_arg = false;
                if (sub_fidx < module.funcs.items.len) {
                    if (getFuncSignature(module, &module.funcs.items[sub_fidx])) |sig| {
                        var arg_end = i;
                        var k = sig.params.len;
                        while (k > 0) {
                            k -= 1;
                            const arg_start = findParamValExprStart(module, slice, arg_end) orelse break;
                            const arg_slice = slice[arg_start..arg_end];
                            if (matchBasePtrExprExact(arg_slice, param_idx, is_64)) |off| {
                                const sub_range = (try analyzeCalleeParamRange(gpa, module, sub_fidx, @intCast(k), depth + 1, is_64, visiting, visiting_len, cache)) orelse return false;
                                range.mergeShifted(sub_range, off);
                                accounted[arg_start] = true;
                                matched_param_arg = true;
                            }
                            arg_end = arg_start;
                        }
                    }
                }
                if (!matched_param_arg) range.has_other_mem_load = true;
            },
            .return_call, .return_call_indirect => {
                range.has_other_mem_load = true;
            },
            else => {
                if (decodeLoadAccess(inst)) |load_acc| {
                    var matched_param = false;
                    if (load_acc.mem_idx == 0) {
                        if (matchBasePtrExprEnd(slice, i, param_idx, is_64)) |m| {
                            range.addRead(m.offset +| load_acc.offset, load_acc.size);
                            accounted[m.start_idx] = true;
                            matched_param = true;
                        }
                    }
                    if (!matched_param) range.has_other_mem_load = true;
                } else if (decodeStoreAccess(inst)) |store_acc| {
                    if (store_acc.mem_idx == 0) {
                        if (findParamValExprStart(module, slice, i)) |val_start| {
                            var val_escapes = false;
                            for (val_start..i) |vk| {
                                if (slice[vk] == .local_get and slice[vk].local_get == param_idx and !accounted[vk]) {
                                    val_escapes = true;
                                    break;
                                }
                            }
                            if (!val_escapes) {
                                if (matchBasePtrExprEnd(slice, val_start, param_idx, is_64)) |m| {
                                    range.addWrite(m.offset +| store_acc.offset, store_acc.size);
                                    accounted[m.start_idx] = true;
                                }
                            }
                        }
                    }
                } else if (inst == .raw and std.mem.eql(u8, inst.raw, &.{ 0xfc, 0x0a, 0x00, 0x00 })) {
                    // memory.copy 0 0: dst, src, len
                    var matched_src = false;
                    if (i >= 3) {
                        if (matchPtrConst(slice[i - 1], is_64)) |len_c| {
                            if (len_c > 0) {
                                const copy_len: u64 = @intCast(len_c);
                                if (findPrevSingleValueExprStart(slice, i - 1)) |src_start| {
                                    if (findPrevSingleValueExprStart(slice, src_start)) |dst_start| {
                                        if (matchBasePtrExprExact(slice[dst_start..src_start], param_idx, is_64)) |dst_off| {
                                            range.addWrite(dst_off, copy_len);
                                            accounted[dst_start] = true;
                                        }
                                        if (matchBasePtrExprExact(slice[src_start .. i - 1], param_idx, is_64)) |src_off| {
                                            range.addRead(src_off, copy_len);
                                            accounted[src_start] = true;
                                            matched_src = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (!matched_src) range.has_other_mem_load = true;
                } else if (inst == .raw and inst.raw.len > 0) {
                    switch (inst.raw[0]) {
                        0x11, 0xfc, 0xfe => range.has_other_mem_load = true,
                        0xfd => {
                            var p: usize = 1;
                            const sub = readU32(inst.raw, &p) catch {
                                range.has_other_mem_load = true;
                                continue;
                            };
                            if (sub <= 0x0a or (sub >= 0x54 and sub <= 0x57) or sub == 0x5c or sub == 0x5d) {
                                range.has_other_mem_load = true;
                            }
                        },
                        else => {},
                    }
                }
            },
        }
    }

    for (slice, 0..) |inst, i| {
        if (inst == .local_get and inst.local_get == param_idx and !accounted[i]) {
            return false;
        }
    }
    return true;
}

fn analyzeCalleeParamRange(
    gpa: std.mem.Allocator,
    module: *const Mod.Module,
    fidx: u32,
    param_idx: u32,
    depth: u32,
    is_64: bool,
    visiting: *[4]u64,
    visiting_len: usize,
    cache: *ParamRangeCache,
) Error!?ParamAccessRange {
    if (depth > 3 or fidx >= module.funcs.items.len) return null;
    const func = &module.funcs.items[fidx];
    if (func.is_import or func.code_bytes.len == 0) return null;

    const key: u64 = (@as(u64, fidx) << 32) | param_idx;
    if (cache.get(key)) |cached| return cached;
    for (visiting[0..visiting_len]) |v| {
        if (v == key) return null;
    }
    if (visiting_len >= visiting.len) return null;
    visiting[visiting_len] = key;

    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var pos: usize = 0;
    var body: InstrList = .empty;
    const end_kind = parseInstrBlock(scratch, func.code_bytes, &pos, false, &body) catch return null;
    if (end_kind != .end or pos != func.code_bytes.len) return null;

    var range: ParamAccessRange = .{};
    const ok = try scanParamAccessInSlice(
        gpa,
        scratch,
        module,
        body.items,
        param_idx,
        depth,
        is_64,
        visiting,
        visiting_len + 1,
        cache,
        &range,
    );
    const result: ?ParamAccessRange = if (ok) range else null;
    cache.put(gpa, key, result) catch return error.OutOfMemory;
    return result;
}

const FpWordBits = [4]u64;
const max_fp_liveness_bytes: u64 = 1024; // 256 x 4-byte words

fn fpBitsZero() FpWordBits {
    return .{ 0, 0, 0, 0 };
}

fn fpBitsAll() FpWordBits {
    return .{ std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64) };
}

fn fpBitsOr(a: FpWordBits, b: FpWordBits) FpWordBits {
    return .{ a[0] | b[0], a[1] | b[1], a[2] | b[2], a[3] | b[3] };
}

fn fpBitsEql(a: FpWordBits, b: FpWordBits) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn fpMarkRead(live: *FpWordBits, off: u64, len: u64) void {
    if (len == 0) return;
    if (off >= max_fp_liveness_bytes or len > max_fp_liveness_bytes - off) {
        live.* = fpBitsAll();
        return;
    }
    const end = off + len;
    const w_start: usize = @intCast(off / 4);
    const w_end: usize = @intCast((end + 3) / 4);
    for (w_start..w_end) |w| {
        live[w / 64] |= (@as(u64, 1) << @intCast(w % 64));
    }
}

fn fpMarkWrite(live: *FpWordBits, off: u64, len: u64) void {
    if (len < 4 or off >= max_fp_liveness_bytes) return;
    const capped_end = if (len > max_fp_liveness_bytes - off) max_fp_liveness_bytes else off + len;
    const w_start: usize = @intCast((off + 3) / 4);
    const w_end: usize = @intCast(capped_end / 4);
    if (w_start >= w_end) return;
    for (w_start..w_end) |w| {
        live[w / 64] &= ~(@as(u64, 1) << @intCast(w % 64));
    }
}

fn fpIsRangeDead(live: FpWordBits, off: u64, len: u64) bool {
    if (len == 0) return true;
    if (off >= max_fp_liveness_bytes or len > max_fp_liveness_bytes - off) return false;
    const end = off + len;
    const w_start: usize = @intCast(off / 4);
    const w_end: usize = @intCast((end + 3) / 4);
    for (w_start..w_end) |w| {
        if ((live[w / 64] & (@as(u64, 1) << @intCast(w % 64))) != 0) return false;
    }
    return true;
}

const RoCopyCallPair = struct {
    copy_start: usize,
    copy_end: usize,
    dst_offset: u64,
    src_local: u32,
    src_offset: u64,
    src_alias_off: ?u64 = null,
    copy_len: u64,
    arg_start: usize,
    arg_end: usize,
    call_idx: usize,
    eliminated: bool = false,
};

fn sliceHasRoCopyCallCandidate(
    gpa: std.mem.Allocator,
    slice: []const Instr,
    fp: u32,
    is_64: bool,
    module: *const Mod.Module,
    callees: *const Callees,
) Error!bool {
    for (slice, 0..) |inst, i| {
        switch (inst) {
            .block => |b| if (try sliceHasRoCopyCallCandidate(gpa, b.body.items, fp, is_64, module, callees)) return true,
            .loop => |l| if (try sliceHasRoCopyCallCandidate(gpa, l.body.items, fp, is_64, module, callees)) return true,
            .if_ => |if_inst| {
                if (try sliceHasRoCopyCallCandidate(gpa, if_inst.then_body.items, fp, is_64, module, callees)) return true;
                if (if_inst.has_else and try sliceHasRoCopyCallCandidate(gpa, if_inst.else_body.items, fp, is_64, module, callees)) return true;
            },
            .local_get => |x| if (x == fp) {
                if (matchStackFrameCopyAt(slice, i, fp, is_64)) |cand| {
                    if (slice[cand.end_idx - 1] == .raw and
                        std.mem.eql(u8, slice[cand.end_idx - 1].raw, &.{ 0xfc, 0x0a, 0x00, 0x00 }))
                    {
                        const limit = @min(slice.len, cand.end_idx + 16);
                        for (slice[cand.end_idx..limit]) |later| {
                            if (later == .call) {
                                if (try callees.isReadOnly(gpa, module, later.call)) return true;
                                break;
                            }
                            if (later == .block or later == .loop or later == .if_ or later.isUnconditionalTransfer()) break;
                        }
                    }
                }
            },
            else => {},
        }
    }
    return false;
}

const FpLivenessState = struct {
    words: FpWordBits = .{ 0, 0, 0, 0 },
    alias_escaped: u64 = 0,
};

fn fpStateZero() FpLivenessState {
    return .{};
}

fn fpStateOr(a: FpLivenessState, b: FpLivenessState) FpLivenessState {
    return .{
        .words = fpBitsOr(a.words, b.words),
        .alias_escaped = a.alias_escaped | b.alias_escaped,
    };
}

fn fpStateEql(a: FpLivenessState, b: FpLivenessState) bool {
    return fpBitsEql(a.words, b.words) and a.alias_escaped == b.alias_escaped;
}

const FpAliasBinding = struct {
    offset: u64,
    maybe_non_fp: bool,
};

const FpAliasTable = struct {
    /// Maps local index -> alias bit index (0..63) if the local is ever assigned `fp + C`.
    local_to_bit: []u8,
    /// Currently active lexical `fp + C` binding for each alias bit (0..63).
    active: [64]?FpAliasBinding = @splat(null),
    num_aliases: u8 = 0,
    overflowed: bool = false,

    fn getOrAssignBit(self: *FpAliasTable, local_idx: u32) ?u6 {
        if (local_idx >= self.local_to_bit.len) return null;
        if (self.local_to_bit[local_idx] != 0xff) return @intCast(self.local_to_bit[local_idx]);
        if (self.num_aliases >= 64) {
            self.overflowed = true;
            return null;
        }
        const bit = self.num_aliases;
        self.num_aliases += 1;
        self.local_to_bit[local_idx] = bit;
        return @intCast(bit);
    }

    fn bitOf(self: *const FpAliasTable, local_idx: u32) ?u6 {
        if (local_idx >= self.local_to_bit.len) return null;
        const b = self.local_to_bit[local_idx];
        return if (b == 0xff) null else @intCast(b);
    }

    fn activeOf(self: *const FpAliasTable, local_idx: u32) ?FpAliasBinding {
        const bit = self.bitOf(local_idx) orelse return null;
        return self.active[bit];
    }

    fn setActive(self: *FpAliasTable, local_idx: u32, bind: ?FpAliasBinding) void {
        if (self.bitOf(local_idx)) |bit| {
            self.active[bit] = bind;
        }
    }
};

fn matchBlockFpPtrOffsetInner(
    slice: []const Instr,
    depth: u32,
    fp: u32,
    is_64: bool,
    found_off: *?u64,
    saw_const: *bool,
) bool {
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b| if (!matchBlockFpPtrOffsetInner(b.body.items, depth + 1, fp, is_64, found_off, saw_const)) return false,
            .loop => |l| if (!matchBlockFpPtrOffsetInner(l.body.items, depth + 1, fp, is_64, found_off, saw_const)) return false,
            .if_ => |i| {
                if (!matchBlockFpPtrOffsetInner(i.then_body.items, depth + 1, fp, is_64, found_off, saw_const)) return false;
                if (i.has_else and !matchBlockFpPtrOffsetInner(i.else_body.items, depth + 1, fp, is_64, found_off, saw_const)) return false;
            },
            .br_if => |l| if (l == depth) return false,
            .br_table => |targets| {
                for (targets) |t| {
                    if (t == depth) return false;
                }
            },
            .br => |l| if (l == depth) {
                if (matchBasePtrExprEnd(slice, idx, fp, is_64)) |m| {
                    if (found_off.*) |prev| {
                        if (prev != m.offset) return false;
                    } else {
                        found_off.* = m.offset;
                    }
                } else if (idx > 0 and matchPtrConst(slice[idx - 1], is_64) != null) {
                    saw_const.* = true;
                } else {
                    return false;
                }
            },
            else => {},
        }
    }
    if (depth == 0 and slice.len > 0 and !slice[slice.len - 1].isUnconditionalTransfer()) {
        if (matchBasePtrExprEnd(slice, slice.len, fp, is_64)) |m| {
            if (found_off.*) |prev| {
                if (prev != m.offset) return false;
            } else {
                found_off.* = m.offset;
            }
        } else if (matchPtrConst(slice[slice.len - 1], is_64) != null) {
            saw_const.* = true;
        } else {
            return false;
        }
    }
    return true;
}

fn matchBlockFpPtrOffset(b: *const BlockInstr, fp: u32, is_64: bool) ?FpAliasBinding {
    const ptr_bt: u8 = if (is_64) 0x7e else 0x7f;
    if (b.block_type.len != 1 or b.block_type.bytes[0] != ptr_bt) return null;
    var found_off: ?u64 = null;
    var saw_const = false;
    if (!matchBlockFpPtrOffsetInner(b.body.items, 0, fp, is_64, &found_off, &saw_const)) return null;
    const off = found_off orelse return null;
    return .{ .offset = off, .maybe_non_fp = saw_const };
}

fn isActiveAliasPtrExprEnd(slice: []const Instr, end_idx: usize, aliases: *const FpAliasTable, active_mask: u64, is_64: bool) bool {
    if (end_idx >= 1 and slice[end_idx - 1] == .local_get) {
        if (aliases.bitOf(slice[end_idx - 1].local_get)) |bit| {
            if ((active_mask & (@as(u64, 1) << bit)) != 0) return true;
        }
    }
    const add_op = ptrAddOp(is_64);
    if (end_idx >= 3 and
        slice[end_idx - 1] == .numeric_op and slice[end_idx - 1].numeric_op == add_op and
        slice[end_idx - 3] == .local_get)
    {
        if (aliases.bitOf(slice[end_idx - 3].local_get)) |bit| {
            if ((active_mask & (@as(u64, 1) << bit)) != 0) {
                if (matchPtrConst(slice[end_idx - 2], is_64)) |off_c| {
                    if (off_c >= 0) return true;
                }
            }
        }
    }
    return false;
}

fn invalidateAliasMaskWrittenInSlice(slice: []const Instr, aliases: *const FpAliasTable, active_mask: *u64) void {
    for (slice) |inst| {
        switch (inst) {
            .local_set => |x| if (aliases.bitOf(x)) |bit| {
                active_mask.* &= ~(@as(u64, 1) << bit);
            },
            .local_tee => |x| if (aliases.bitOf(x)) |bit| {
                active_mask.* &= ~(@as(u64, 1) << bit);
            },
            .block => |b| invalidateAliasMaskWrittenInSlice(b.body.items, aliases, active_mask),
            .loop => |l| invalidateAliasMaskWrittenInSlice(l.body.items, aliases, active_mask),
            .if_ => |if_inst| {
                invalidateAliasMaskWrittenInSlice(if_inst.then_body.items, aliases, active_mask);
                if (if_inst.has_else) invalidateAliasMaskWrittenInSlice(if_inst.else_body.items, aliases, active_mask);
            },
            else => {},
        }
    }
}

fn collectFpAliasCandidates(slice: []const Instr, fp: u32, is_64: bool, aliases: *FpAliasTable, active_mask_in: u64) void {
    var active_mask = active_mask_in;
    var skip_next = false;
    for (slice, 0..) |inst, i| {
        if (aliases.overflowed) return;
        if (skip_next) {
            skip_next = false;
            continue;
        }
        switch (inst) {
            .block => |b| {
                collectFpAliasCandidates(b.body.items, fp, is_64, aliases, active_mask);
                if (aliases.overflowed) return;
                invalidateAliasMaskWrittenInSlice(b.body.items, aliases, &active_mask);
                if (i + 1 < slice.len) {
                    const next_local: ?u32 = switch (slice[i + 1]) {
                        .local_set => |x| x,
                        .local_tee => |x| x,
                        else => null,
                    };
                    if (next_local) |x| {
                        if (x != fp and matchBlockFpPtrOffset(b, fp, is_64) != null) {
                            if (aliases.getOrAssignBit(x)) |bit| {
                                active_mask |= (@as(u64, 1) << bit);
                            }
                            skip_next = true;
                        }
                    }
                }
            },
            .loop => |l| {
                invalidateAliasMaskWrittenInSlice(l.body.items, aliases, &active_mask);
                collectFpAliasCandidates(l.body.items, fp, is_64, aliases, active_mask);
            },
            .if_ => |if_inst| {
                collectFpAliasCandidates(if_inst.then_body.items, fp, is_64, aliases, active_mask);
                if (aliases.overflowed) return;
                if (if_inst.has_else) {
                    collectFpAliasCandidates(if_inst.else_body.items, fp, is_64, aliases, active_mask);
                    if (aliases.overflowed) return;
                }
                invalidateAliasMaskWrittenInSlice(if_inst.then_body.items, aliases, &active_mask);
                if (if_inst.has_else) invalidateAliasMaskWrittenInSlice(if_inst.else_body.items, aliases, &active_mask);
            },
            .local_set => |x| {
                if (x != fp) {
                    if (matchBasePtrExprEnd(slice, i, fp, is_64) != null or isActiveAliasPtrExprEnd(slice, i, aliases, active_mask, is_64)) {
                        if (aliases.getOrAssignBit(x)) |bit| {
                            active_mask |= (@as(u64, 1) << bit);
                        }
                    } else if (aliases.bitOf(x)) |bit| {
                        active_mask &= ~(@as(u64, 1) << bit);
                    }
                }
            },
            .local_tee => |x| {
                if (x != fp) {
                    if (matchBasePtrExprEnd(slice, i, fp, is_64) != null or isActiveAliasPtrExprEnd(slice, i, aliases, active_mask, is_64)) {
                        if (aliases.getOrAssignBit(x)) |bit| {
                            active_mask |= (@as(u64, 1) << bit);
                        }
                    } else if (aliases.bitOf(x)) |bit| {
                        active_mask &= ~(@as(u64, 1) << bit);
                    }
                }
            },
            else => {},
        }
    }
}

fn matchFpOrAliasPtrExprEnd(
    slice: []const Instr,
    end_idx: usize,
    fp: u32,
    aliases: *const FpAliasTable,
    is_64: bool,
) ?struct { start_idx: usize, offset: u64, maybe_non_fp: bool } {
    if (matchBasePtrExprEnd(slice, end_idx, fp, is_64)) |m| {
        return .{ .start_idx = m.start_idx, .offset = m.offset, .maybe_non_fp = false };
    }
    if (end_idx == 0) return null;
    if (slice[end_idx - 1] == .local_get) {
        if (aliases.activeOf(slice[end_idx - 1].local_get)) |bind| {
            return .{ .start_idx = end_idx - 1, .offset = bind.offset, .maybe_non_fp = bind.maybe_non_fp };
        }
    }
    const add_op = ptrAddOp(is_64);
    if (end_idx >= 3 and
        slice[end_idx - 1] == .numeric_op and slice[end_idx - 1].numeric_op == add_op and
        slice[end_idx - 3] == .local_get)
    {
        if (aliases.activeOf(slice[end_idx - 3].local_get)) |bind| {
            if (matchPtrConst(slice[end_idx - 2], is_64)) |off_c| {
                if (off_c >= 0) {
                    return .{
                        .start_idx = end_idx - 3,
                        .offset = bind.offset +| @as(u64, @intCast(off_c)),
                        .maybe_non_fp = bind.maybe_non_fp,
                    };
                }
            }
        }
    }
    return null;
}

fn matchFpOrAliasPtrExprExact(
    slice: []const Instr,
    fp: u32,
    aliases: *const FpAliasTable,
    is_64: bool,
) ?struct { offset: u64, maybe_non_fp: bool } {
    const m = matchFpOrAliasPtrExprEnd(slice, slice.len, fp, aliases, is_64) orelse return null;
    if (m.start_idx != 0) return null;
    return .{ .offset = m.offset, .maybe_non_fp = m.maybe_non_fp };
}

fn sliceReferencesFpOrAlias(slice: []const Instr, fp: u32, aliases: *const FpAliasTable) bool {
    for (slice) |inst| {
        switch (inst) {
            .local_get => |l| if (l == fp or aliases.bitOf(l) != null) return true,
            .local_set => |l| if (l == fp or aliases.bitOf(l) != null) return true,
            .local_tee => |l| if (l == fp or aliases.bitOf(l) != null) return true,
            .block => |b| if (sliceReferencesFpOrAlias(b.body.items, fp, aliases)) return true,
            .loop => |l| if (sliceReferencesFpOrAlias(l.body.items, fp, aliases)) return true,
            .if_ => |if_inst| {
                if (sliceReferencesFpOrAlias(if_inst.then_body.items, fp, aliases)) return true;
                if (if_inst.has_else and sliceReferencesFpOrAlias(if_inst.else_body.items, fp, aliases)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn invalidateAliasesWrittenInSlice(slice: []const Instr, aliases: *FpAliasTable) void {
    for (slice) |inst| {
        switch (inst) {
            .local_set => |x| aliases.setActive(x, null),
            .local_tee => |x| aliases.setActive(x, null),
            .block => |b| invalidateAliasesWrittenInSlice(b.body.items, aliases),
            .loop => |l| invalidateAliasesWrittenInSlice(l.body.items, aliases),
            .if_ => |i| {
                invalidateAliasesWrittenInSlice(i.then_body.items, aliases);
                if (i.has_else) invalidateAliasesWrittenInSlice(i.else_body.items, aliases);
            },
            else => {},
        }
    }
}

const FpInstEffect = struct {
    kind: enum { none, rw, escape, ro_pair_call, ro_pair_copy, alias_def, alias_kill, alias_escape } = .none,
    read_off: u64 = 0,
    read_len: u64 = 0,
    write_off: u64 = 0,
    write_len: u64 = 0,
    pair_idx: usize = 0,
    alias_bit: u6 = 0,
    /// When `items[i]` is `local.tee $a` directly consuming a value-block/fp+C alias,
    /// `next_alias_use_rw` isn't needed because `accounted` handles the direct use.
    block_is_fp_alias_source: bool = false,
};

fn isGlobalGetZero(inst: Instr) bool {
    if (inst != .raw) return false;
    const r = inst.raw;
    if (r.len < 2 or r[0] != 0x23) return false;
    for (r[1..]) |b| {
        if ((b & 0x7f) != 0) return false;
        if ((b & 0x80) == 0) return true;
    }
    return false;
}

fn runFpLivenessAndElideRoCopies(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    list: *InstrList,
    fp: u32,
    frame_size: u64,
    is_64: bool,
    callees: *const Callees,
    aliases: *FpAliasTable,
    branch_targets: *std.ArrayListUnmanaged(FpLivenessState),
    state: *FpLivenessState,
    apply: bool,
    fp_exit_depth: ?u32,
    fp_escaped: *bool,
) Error!bool {
    const items = list.items;
    if (items.len == 0) return false;

    // Snapshot parent lexical alias bindings so child mutations don't leak back out.
    const saved_aliases = aliases.active;
    defer aliases.active = saved_aliases;

    const effects = gpa.alloc(FpInstEffect, items.len) catch return error.OutOfMemory;
    defer gpa.free(effects);
    @memset(effects, .{});

    const accounted = gpa.alloc(bool, items.len) catch return error.OutOfMemory;
    defer gpa.free(accounted);
    @memset(accounted, false);

    // For `block (result ptr) { ... fp + C ... }; local.set/tee $a`, account for the `fp + C`
    // exit value(s) of this block directly.
    if (fp_exit_depth) |ed| {
        for (items, 0..) |inst, idx| {
            if (inst == .br and inst.br == ed) {
                if (matchBasePtrExprEnd(items, idx, fp, is_64)) |m| {
                    accounted[m.start_idx] = true;
                }
            }
        }
        if (ed == 0 and !items[items.len - 1].isUnconditionalTransfer()) {
            if (matchBasePtrExprEnd(items, items.len, fp, is_64)) |m| {
                accounted[m.start_idx] = true;
            }
        }
    }

    var pairs: std.ArrayListUnmanaged(RoCopyCallPair) = .empty;
    defer pairs.deinit(gpa);

    // Pre-scan flat `items` forward to match RO copy-call pairs, `fp + C` aliases, and bounded `fp` uses.
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const inst = items[i];
        // Any `global.get 0` inside the frame body aliases `fp` directly via `__stack_pointer`.
        if (isGlobalGetZero(inst)) {
            fp_escaped.* = true;
            return false;
        }
        // 0. Check for `fp + C` alias definitions and kills.
        switch (inst) {
            .block => |b| {
                if (i + 1 < items.len) {
                    const next_local: ?u32 = switch (items[i + 1]) {
                        .local_set => |x| x,
                        .local_tee => |x| x,
                        else => null,
                    };
                    if (next_local) |x| {
                        if (x != fp) {
                            if (aliases.bitOf(x)) |bit| {
                                if (matchBlockFpPtrOffset(b, fp, is_64)) |bind| {
                                    effects[i].block_is_fp_alias_source = true;
                                    // Record alias def on `i + 1` once we step to it, and activate `aliases.active[bit]` after child scan.
                                    invalidateAliasesWrittenInSlice(b.body.items, aliases);
                                    aliases.active[bit] = bind;
                                    effects[i + 1] = .{ .kind = .alias_def, .alias_bit = bit };
                                    accounted[i + 1] = true;
                                    continue;
                                }
                            }
                        }
                    }
                }
                invalidateAliasesWrittenInSlice(b.body.items, aliases);
                continue;
            },
            .loop => |l| {
                invalidateAliasesWrittenInSlice(l.body.items, aliases);
                continue;
            },
            .if_ => |if_inst| {
                invalidateAliasesWrittenInSlice(if_inst.then_body.items, aliases);
                if (if_inst.has_else) invalidateAliasesWrittenInSlice(if_inst.else_body.items, aliases);
                continue;
            },
            .local_set => |x| {
                if (accounted[i]) continue; // Already matched as block-alias def above.
                if (x != fp) {
                    if (aliases.bitOf(x)) |bit| {
                        if (matchFpOrAliasPtrExprEnd(items, i, fp, aliases, is_64)) |m| {
                            if (!accounted[m.start_idx]) {
                                accounted[m.start_idx] = true;
                                aliases.active[bit] = .{ .offset = m.offset, .maybe_non_fp = m.maybe_non_fp };
                                effects[i] = .{ .kind = .alias_def, .alias_bit = bit };
                                continue;
                            }
                        }
                        aliases.active[bit] = null;
                        effects[i] = .{ .kind = .alias_kill, .alias_bit = bit };
                        continue;
                    } else if (matchFpOrAliasPtrExprEnd(items, i, fp, aliases, is_64) != null) {
                        // Fail closed if an untracked local is assigned an fp/alias pointer.
                        fp_escaped.* = true;
                        return false;
                    }
                }
                continue;
            },
            .local_tee => |x| {
                if (accounted[i]) continue;
                if (x != fp) {
                    if (aliases.bitOf(x)) |bit| {
                        if (matchFpOrAliasPtrExprEnd(items, i, fp, aliases, is_64)) |m| {
                            if (!accounted[m.start_idx]) {
                                accounted[m.start_idx] = true;
                                aliases.active[bit] = .{ .offset = m.offset, .maybe_non_fp = m.maybe_non_fp };
                                effects[i] = .{ .kind = .alias_def, .alias_bit = bit };
                                continue;
                            }
                        }
                        aliases.active[bit] = null;
                        effects[i] = .{ .kind = .alias_kill, .alias_bit = bit };
                        continue;
                    } else if (matchFpOrAliasPtrExprEnd(items, i, fp, aliases, is_64) != null) {
                        fp_escaped.* = true;
                        return false;
                    }
                }
                continue;
            },
            else => {},
        }

        // 1. Try matching `memory.copy(fp + off, src [+ src_off], len); <pure args>; call $ro_callee(..., fp + off, ...)`
        if (inst == .local_get and inst.local_get == fp and !accounted[i]) {
            if (matchStackFrameCopyAt(items, i, fp, is_64)) |cand| {
                if (items[cand.end_idx - 1] == .raw and
                    std.mem.eql(u8, items[cand.end_idx - 1].raw, &.{ 0xfc, 0x0a, 0x00, 0x00 }) and
                    cand.dst_offset <= frame_size and cand.copy_len <= frame_size - cand.dst_offset and
                    cand.dst_offset <= max_fp_liveness_bytes and cand.copy_len <= max_fp_liveness_bytes - cand.dst_offset)
                {
                    var call_pos: ?usize = null;
                    const limit = @min(items.len, cand.end_idx + 16);
                    var scan = cand.end_idx;
                    while (scan < limit) : (scan += 1) {
                        const s_inst = items[scan];
                        if (s_inst == .call) {
                            if (try callees.isReadOnly(gpa, module, s_inst.call)) {
                                call_pos = scan;
                            }
                            break;
                        }
                        if (decodeLoadAccess(s_inst) != null or decodeStoreAccess(s_inst) != null) break;
                        switch (s_inst) {
                            .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_, .return_call, .return_call_indirect => break,
                            .local_set, .local_tee => break,
                            .raw => |r| if (r.len == 0 or (r[0] != 0x43 and r[0] != 0x44 and r[0] != 0xd0)) break,
                            else => {},
                        }
                    }

                    if (call_pos) |cidx| blk_pair: {
                        const callee_fidx = items[cidx].call;
                        const sig = getFuncSignature(module, &module.funcs.items[callee_fidx]) orelse break :blk_pair;
                        var arg_end = cidx;
                        var matched_arg_start: ?usize = null;
                        var matched_arg_end: usize = 0;
                        var matched_param: u32 = 0;
                        var extra_fp_ref = false;
                        var k = sig.params.len;
                        while (k > 0) {
                            k -= 1;
                            const arg_start = findPrevSingleValueExprStart(items, arg_end) orelse break :blk_pair;
                            if (arg_start < cand.end_idx) break :blk_pair;
                            const arg_slice = items[arg_start..arg_end];
                            if (matchBasePtrExprExact(arg_slice, fp, is_64)) |off| {
                                if (off == cand.dst_offset and matched_arg_start == null) {
                                    matched_arg_start = arg_start;
                                    matched_arg_end = arg_end;
                                    matched_param = @intCast(k);
                                } else {
                                    extra_fp_ref = true;
                                }
                            } else if (sliceReferencesFpOrAlias(arg_slice, fp, aliases)) {
                                extra_fp_ref = true;
                            }
                            arg_end = arg_start;
                        }
                        if (extra_fp_ref or matched_arg_start == null) break :blk_pair;
                        if (sliceReferencesFpOrAlias(items[cand.end_idx..arg_end], fp, aliases)) break :blk_pair;

                        // Confirm callee only reads within `cand.copy_len` on `matched_param`,
                        // performs no pointer-identity comparison, and has no non-param memory loads.
                        // As with `eliminateLeafStackCopy` and `forwardDeadStackCopyLoads`, this follows
                        // Zig's by-value stack-copy ABI contract where `src` is a valid aligned memory
                        // slice of at least `cand.copy_len` bytes.
                        const pr = (try callees.paramRange(gpa, module, callee_fidx, matched_param, is_64)) orelse break :blk_pair;
                        if (!pr.has_read or pr.has_write or pr.has_ptr_cmp or pr.has_other_mem_load or pr.read_max_end > cand.copy_len) break :blk_pair;

                        const src_alias_off: ?u64 = if (cand.src_local != fp)
                            (if (aliases.activeOf(cand.src_local)) |bind| bind.offset else null)
                        else
                            null;
                        const pair_idx = pairs.items.len;
                        pairs.append(gpa, .{
                            .copy_start = cand.start_idx,
                            .copy_end = cand.end_idx,
                            .dst_offset = cand.dst_offset,
                            .src_local = cand.src_local,
                            .src_offset = cand.src_offset,
                            .src_alias_off = src_alias_off,
                            .copy_len = cand.copy_len,
                            .arg_start = matched_arg_start.?,
                            .arg_end = matched_arg_end,
                            .call_idx = cidx,
                        }) catch return error.OutOfMemory;

                        for (cand.start_idx..cand.end_idx) |idx_a| {
                            if (items[idx_a] == .local_get and (items[idx_a].local_get == fp or aliases.bitOf(items[idx_a].local_get) != null)) {
                                accounted[idx_a] = true;
                            }
                        }
                        accounted[matched_arg_start.?] = true;
                        effects[cand.end_idx - 1] = .{ .kind = .ro_pair_copy, .pair_idx = pair_idx };
                        effects[cidx] = .{ .kind = .ro_pair_call, .pair_idx = pair_idx };
                        i = cidx;
                        continue;
                    }
                }
            }
        }

        // 2. General bounded `fp` / `fp`-alias uses (loads, stores, memory.copy, memory.fill, direct calls).
        if (decodeLoadAccess(inst)) |load_acc| {
            if (load_acc.mem_idx == 0) {
                if (matchFpOrAliasPtrExprEnd(items, i, fp, aliases, is_64)) |m| {
                    if (!accounted[m.start_idx]) {
                        accounted[m.start_idx] = true;
                        effects[i] = .{ .kind = .rw, .read_off = m.offset +| load_acc.offset, .read_len = load_acc.size };
                    }
                } else if (i >= 1 and items[i - 1] == .local_tee) {
                    // `block (result ptr) { ... fp+C }; local.tee $a; <load offset=O>`
                    if (aliases.activeOf(items[i - 1].local_tee)) |bind| {
                        effects[i] = .{ .kind = .rw, .read_off = bind.offset +| load_acc.offset, .read_len = load_acc.size };
                    }
                }
            }
        } else if (decodeStoreAccess(inst)) |store_acc| {
            if (store_acc.mem_idx == 0) {
                if (findPrevSingleValueExprStart(items, i)) |val_start| {
                    // Allow already-accounted `fp` reads inside `<val>` (e.g. `local.get fp; local.get fp; i64.load; i64.store`),
                    // rejecting only unaccounted `fp` references that would store the pointer itself.
                    var val_escapes_fp = false;
                    for (val_start..i) |vk| {
                        if (items[vk] == .local_get and (items[vk].local_get == fp or aliases.activeOf(items[vk].local_get) != null) and !accounted[vk]) {
                            val_escapes_fp = true;
                            break;
                        }
                    }
                    if (!val_escapes_fp) {
                        if (matchFpOrAliasPtrExprEnd(items, val_start, fp, aliases, is_64)) |m| {
                            if (!accounted[m.start_idx]) {
                                accounted[m.start_idx] = true;
                                if (!m.maybe_non_fp) {
                                    effects[i] = .{ .kind = .rw, .write_off = m.offset +| store_acc.offset, .write_len = store_acc.size };
                                }
                            }
                        }
                    }
                }
            }
        } else if (inst == .raw and std.mem.eql(u8, inst.raw, &.{ 0xfc, 0x0a, 0x00, 0x00 })) {
            if (effects[i].kind == .none and i >= 3) {
                if (matchPtrConst(items[i - 1], is_64)) |len_c| {
                    if (len_c > 0) {
                        const copy_len: u64 = @intCast(len_c);
                        if (findPrevSingleValueExprStart(items, i - 1)) |src_start| {
                            if (findPrevSingleValueExprStart(items, src_start)) |dst_start| {
                                var eff: FpInstEffect = .{ .kind = .rw };
                                var any = false;
                                if (matchFpOrAliasPtrExprExact(items[dst_start..src_start], fp, aliases, is_64)) |m| {
                                    if (!accounted[dst_start]) {
                                        accounted[dst_start] = true;
                                        if (!m.maybe_non_fp) {
                                            eff.write_off = m.offset;
                                            eff.write_len = copy_len;
                                            any = true;
                                        }
                                    }
                                }
                                if (matchFpOrAliasPtrExprExact(items[src_start .. i - 1], fp, aliases, is_64)) |m| {
                                    if (!accounted[src_start]) {
                                        accounted[src_start] = true;
                                        eff.read_off = m.offset;
                                        eff.read_len = copy_len;
                                        any = true;
                                    }
                                }
                                if (any) effects[i] = eff;
                            }
                        }
                    }
                }
            }
        } else if (inst == .raw and std.mem.eql(u8, inst.raw, &.{ 0xfc, 0x0b, 0x00 })) {
            if (i >= 3) {
                if (matchPtrConst(items[i - 1], is_64)) |len_c| {
                    if (len_c > 0) {
                        if (findPrevSingleValueExprStart(items, i - 1)) |val_start| {
                            if (findPrevSingleValueExprStart(items, val_start)) |dst_start| {
                                if (matchFpOrAliasPtrExprExact(items[dst_start..val_start], fp, aliases, is_64)) |m| {
                                    if (!accounted[dst_start]) {
                                        accounted[dst_start] = true;
                                        if (!m.maybe_non_fp) {
                                            effects[i] = .{ .kind = .rw, .write_off = m.offset, .write_len = @intCast(len_c) };
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else if (inst == .call) {
            if (effects[i].kind == .none and inst.call < module.funcs.items.len) {
                if (getFuncSignature(module, &module.funcs.items[inst.call])) |sig| {
                    var arg_end = i;
                    var k = sig.params.len;
                    var comb: ParamAccessRange = .{};
                    var any_fp_arg = false;
                    var escaped = false;
                    while (k > 0) {
                        k -= 1;
                        const arg_start = findPrevSingleValueExprStart(items, arg_end) orelse break;
                        const arg_slice = items[arg_start..arg_end];
                        if (matchFpOrAliasPtrExprExact(arg_slice, fp, aliases, is_64)) |m| {
                            if (!accounted[arg_start]) {
                                any_fp_arg = true;
                                if (try callees.paramRange(gpa, module, inst.call, @intCast(k), is_64)) |pr| {
                                    var adj = pr;
                                    if (m.maybe_non_fp) adj.has_write = false;
                                    comb.mergeShifted(adj, m.offset);
                                    accounted[arg_start] = true;
                                } else {
                                    escaped = true;
                                    accounted[arg_start] = true;
                                }
                            }
                        }
                        arg_end = arg_start;
                    }
                    if (escaped) {
                        effects[i] = .{ .kind = .escape };
                    } else if (any_fp_arg) {
                        // Callee summaries are may-write (e.g. conditional stores), never must-write,
                        // so only record may-reads and never kill liveness from a callee summary.
                        effects[i] = .{
                            .kind = .rw,
                            .read_off = if (comb.has_read) comb.read_min else 0,
                            .read_len = if (comb.has_read) comb.read_max_end -| comb.read_min else 0,
                            .write_off = 0,
                            .write_len = 0,
                        };
                    }
                }
            }
        }
    }

    // Any unaccounted `local.get fp` escapes immediately; any unaccounted `local.get $alias`
    // marks that alias bit in `alias_escaped` so its `alias_def` conservatively escapes if reachable!
    for (items, 0..) |inst, idx| {
        if (inst == .local_get and !accounted[idx]) {
            if (inst.local_get == fp) {
                effects[idx] = .{ .kind = .escape };
            } else if (aliases.bitOf(inst.local_get)) |bit| {
                effects[idx] = .{ .kind = .alias_escape, .alias_bit = bit };
            }
        }
        // Guard `local.tee $alias` whose pushed stack value wasn't immediately consumed by a
        // bounded load above: mark `fp_escaped` without clobbering `alias_def`.
        if (inst == .local_tee and effects[idx].kind == .alias_def) {
            const consumed_by_load = idx + 1 < items.len and effects[idx + 1].kind == .rw and decodeLoadAccess(items[idx + 1]) != null;
            if (!consumed_by_load) {
                fp_escaped.* = true;
            }
        }
    }

    // Record compact `[64]?FpAliasBinding` snapshots before each child block so the backward
    // walk restores the exact lexical aliases valid at each child's entry.
    const ChildAliasSnap = struct {
        idx: usize,
        snap: [64]?FpAliasBinding,
    };
    var child_snaps: std.ArrayListUnmanaged(ChildAliasSnap) = .empty;
    defer child_snaps.deinit(gpa);
    if (aliases.num_aliases > 0) {
        aliases.active = saved_aliases;
        for (items, 0..) |inst, idx| {
            switch (inst) {
                .block => |b| {
                    var any_active = false;
                    for (aliases.active[0..aliases.num_aliases]) |a| {
                        if (a != null) {
                            any_active = true;
                            break;
                        }
                    }
                    if (any_active) {
                        child_snaps.append(gpa, .{ .idx = idx, .snap = aliases.active }) catch return error.OutOfMemory;
                    }
                    invalidateAliasesWrittenInSlice(b.body.items, aliases);
                    if (effects[idx].block_is_fp_alias_source and idx + 1 < items.len) {
                        const x: u32 = switch (items[idx + 1]) {
                            .local_set => |lx| lx,
                            .local_tee => |lx| lx,
                            else => fp,
                        };
                        aliases.setActive(x, matchBlockFpPtrOffset(b, fp, is_64));
                    }
                },
                .loop => |l| {
                    // Invalidate aliases modified inside the loop before entering the loop.
                    invalidateAliasesWrittenInSlice(l.body.items, aliases);
                    var any_active = false;
                    for (aliases.active[0..aliases.num_aliases]) |a| {
                        if (a != null) {
                            any_active = true;
                            break;
                        }
                    }
                    if (any_active) {
                        child_snaps.append(gpa, .{ .idx = idx, .snap = aliases.active }) catch return error.OutOfMemory;
                    }
                },
                .if_ => |if_inst| {
                    var any_active = false;
                    for (aliases.active[0..aliases.num_aliases]) |a| {
                        if (a != null) {
                            any_active = true;
                            break;
                        }
                    }
                    if (any_active) {
                        child_snaps.append(gpa, .{ .idx = idx, .snap = aliases.active }) catch return error.OutOfMemory;
                    }
                    invalidateAliasesWrittenInSlice(if_inst.then_body.items, aliases);
                    if (if_inst.has_else) invalidateAliasesWrittenInSlice(if_inst.else_body.items, aliases);
                },
                .local_set => |x| {
                    if (effects[idx].kind == .alias_def and !accounted[idx]) {
                        if (matchFpOrAliasPtrExprEnd(items, idx, fp, aliases, is_64)) |m| {
                            aliases.setActive(x, .{ .offset = m.offset, .maybe_non_fp = m.maybe_non_fp });
                        }
                    } else if (!accounted[idx]) {
                        aliases.setActive(x, null);
                    }
                },
                .local_tee => |x| {
                    if (effects[idx].kind == .alias_def and !accounted[idx]) {
                        if (matchFpOrAliasPtrExprEnd(items, idx, fp, aliases, is_64)) |m| {
                            aliases.setActive(x, .{ .offset = m.offset, .maybe_non_fp = m.maybe_non_fp });
                        }
                    } else if (!accounted[idx]) {
                        aliases.setActive(x, null);
                    }
                },
                else => {},
            }
        }
    }

    // Structured backward liveness pass.
    var changed = false;
    var any_elided_here = false;
    var snap_cursor = child_snaps.items.len;
    var bi = items.len;
    while (bi > 0) {
        bi -= 1;
        const inst = items[bi];
        switch (inst) {
            .return_, .return_call, .return_call_indirect, .unreachable_ => {
                state.* = fpStateZero();
            },
            .br => |l| {
                state.* = if (l < branch_targets.items.len)
                    branch_targets.items[branch_targets.items.len - 1 - l]
                else
                    fpStateZero();
            },
            .br_if => |l| {
                const target = if (l < branch_targets.items.len)
                    branch_targets.items[branch_targets.items.len - 1 - l]
                else
                    fpStateZero();
                state.* = fpStateOr(state.*, target);
            },
            .br_table => |targets| {
                var merged = fpStateZero();
                for (targets) |l| {
                    const target = if (l < branch_targets.items.len)
                        branch_targets.items[branch_targets.items.len - 1 - l]
                    else
                        fpStateZero();
                    merged = fpStateOr(merged, target);
                }
                state.* = merged;
            },
            .block => {
                while (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx > bi) snap_cursor -= 1;
                if (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx == bi) {
                    aliases.active = child_snaps.items[snap_cursor - 1].snap;
                } else {
                    aliases.active = @splat(null);
                }
                const child_exit_depth: ?u32 = if (effects[bi].block_is_fp_alias_source)
                    0
                else if (fp_exit_depth) |ed|
                    ed + 1
                else
                    null;
                branch_targets.append(gpa, state.*) catch return error.OutOfMemory;
                defer _ = branch_targets.pop();
                if (try runFpLivenessAndElideRoCopies(
                    gpa,
                    arena,
                    module,
                    &list.items[bi].block.body,
                    fp,
                    frame_size,
                    is_64,
                    callees,
                    aliases,
                    branch_targets,
                    state,
                    apply,
                    child_exit_depth,
                    fp_escaped,
                )) changed = true;
            },
            .if_ => {
                while (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx > bi) snap_cursor -= 1;
                const snap_val: [64]?FpAliasBinding = if (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx == bi)
                    child_snaps.items[snap_cursor - 1].snap
                else
                    @splat(null);
                const child_exit_depth: ?u32 = if (fp_exit_depth) |ed| ed + 1 else null;
                const after_state = state.*;
                branch_targets.append(gpa, after_state) catch return error.OutOfMemory;
                defer _ = branch_targets.pop();
                var then_state = after_state;
                aliases.active = snap_val;
                if (try runFpLivenessAndElideRoCopies(
                    gpa,
                    arena,
                    module,
                    &list.items[bi].if_.then_body,
                    fp,
                    frame_size,
                    is_64,
                    callees,
                    aliases,
                    branch_targets,
                    &then_state,
                    apply,
                    child_exit_depth,
                    fp_escaped,
                )) changed = true;
                var else_state = after_state;
                if (list.items[bi].if_.has_else) {
                    aliases.active = snap_val;
                    if (try runFpLivenessAndElideRoCopies(
                        gpa,
                        arena,
                        module,
                        &list.items[bi].if_.else_body,
                        fp,
                        frame_size,
                        is_64,
                        callees,
                        aliases,
                        branch_targets,
                        &else_state,
                        apply,
                        child_exit_depth,
                        fp_escaped,
                    )) changed = true;
                }
                state.* = fpStateOr(then_state, else_state);
            },
            .loop => {
                while (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx > bi) snap_cursor -= 1;
                const snap_val: [64]?FpAliasBinding = if (snap_cursor > 0 and child_snaps.items[snap_cursor - 1].idx == bi)
                    child_snaps.items[snap_cursor - 1].snap
                else
                    @splat(null);
                const child_exit_depth: ?u32 = if (fp_exit_depth) |ed| ed + 1 else null;
                const after_state = state.*;
                var head_state = after_state;
                while (true) {
                    aliases.active = snap_val;
                    branch_targets.append(gpa, head_state) catch return error.OutOfMemory;
                    var iter_state = after_state;
                    _ = try runFpLivenessAndElideRoCopies(
                        gpa,
                        arena,
                        module,
                        &list.items[bi].loop.body,
                        fp,
                        frame_size,
                        is_64,
                        callees,
                        aliases,
                        branch_targets,
                        &iter_state,
                        false,
                        child_exit_depth,
                        fp_escaped,
                    );
                    _ = branch_targets.pop();
                    if (fp_escaped.*) return false;
                    const next_head = fpStateOr(head_state, iter_state);
                    if (fpStateEql(next_head, head_state)) break;
                    head_state = next_head;
                }
                if (apply) {
                    aliases.active = snap_val;
                    branch_targets.append(gpa, head_state) catch return error.OutOfMemory;
                    var final_state = after_state;
                    if (try runFpLivenessAndElideRoCopies(
                        gpa,
                        arena,
                        module,
                        &list.items[bi].loop.body,
                        fp,
                        frame_size,
                        is_64,
                        callees,
                        aliases,
                        branch_targets,
                        &final_state,
                        true,
                        child_exit_depth,
                        fp_escaped,
                    )) changed = true;
                    _ = branch_targets.pop();
                    state.* = fpStateOr(head_state, final_state);
                } else {
                    state.* = head_state;
                }
            },
            else => {
                const eff = effects[bi];
                switch (eff.kind) {
                    .none => {},
                    .escape => {
                        state.words = fpBitsAll();
                        fp_escaped.* = true;
                    },
                    .alias_escape => state.alias_escaped |= (@as(u64, 1) << eff.alias_bit),
                    .alias_kill => state.alias_escaped &= ~(@as(u64, 1) << eff.alias_bit),
                    .alias_def => {
                        const bit_mask = @as(u64, 1) << eff.alias_bit;
                        if ((state.alias_escaped & bit_mask) != 0) {
                            state.words = fpBitsAll();
                            fp_escaped.* = true;
                        }
                        state.alias_escaped &= ~bit_mask;
                    },
                    .rw => {
                        if (eff.write_len > 0) fpMarkWrite(&state.words, eff.write_off, eff.write_len);
                        if (eff.read_len > 0) fpMarkRead(&state.words, eff.read_off, eff.read_len);
                    },
                    .ro_pair_call => {
                        const pair = &pairs.items[eff.pair_idx];
                        if (fpIsRangeDead(state.words, pair.dst_offset, pair.copy_len)) {
                            if (apply) {
                                pair.eliminated = true;
                                any_elided_here = true;
                                changed = true;
                            }
                            if (pair.src_local == fp) {
                                fpMarkRead(&state.words, pair.src_offset, pair.copy_len);
                            } else if (pair.src_alias_off) |aoff| {
                                fpMarkRead(&state.words, aoff +| pair.src_offset, pair.copy_len);
                            } else if (aliases.bitOf(pair.src_local)) |sbit| {
                                state.alias_escaped |= (@as(u64, 1) << sbit);
                            }
                        } else {
                            fpMarkRead(&state.words, pair.dst_offset, pair.copy_len);
                        }
                    },
                    .ro_pair_copy => {
                        const pair = &pairs.items[eff.pair_idx];
                        if (!pair.eliminated) {
                            fpMarkWrite(&state.words, pair.dst_offset, pair.copy_len);
                            if (pair.src_local == fp) {
                                fpMarkRead(&state.words, pair.src_offset, pair.copy_len);
                            } else if (pair.src_alias_off) |aoff| {
                                fpMarkRead(&state.words, aoff +| pair.src_offset, pair.copy_len);
                            } else if (aliases.bitOf(pair.src_local)) |sbit| {
                                state.alias_escaped |= (@as(u64, 1) << sbit);
                            }
                        }
                    },
                }
            },
        }
    }

    if (any_elided_here) {
        var out: InstrList = .empty;
        out.ensureTotalCapacity(arena, items.len) catch return error.OutOfMemory;
        var pair_cursor: usize = 0;
        var idx: usize = 0;
        while (idx < items.len) {
            while (pair_cursor < pairs.items.len and (!pairs.items[pair_cursor].eliminated or pairs.items[pair_cursor].arg_end <= idx)) {
                pair_cursor += 1;
            }
            if (pair_cursor < pairs.items.len) {
                const p = pairs.items[pair_cursor];
                if (idx == p.copy_start) {
                    idx = p.copy_end;
                    continue;
                }
                if (idx == p.arg_start) {
                    out.append(arena, .{ .local_get = p.src_local }) catch return error.OutOfMemory;
                    if (p.src_offset > 0) {
                        out.append(arena, if (is_64) .{ .i64_const = @intCast(p.src_offset) } else .{ .i32_const = @intCast(p.src_offset) }) catch return error.OutOfMemory;
                        out.append(arena, .{ .numeric_op = ptrAddOp(is_64) }) catch return error.OutOfMemory;
                    }
                    idx = p.arg_end;
                    pair_cursor += 1;
                    continue;
                }
            }
            out.append(arena, items[idx]) catch return error.OutOfMemory;
            idx += 1;
        }
        list.* = out;
    }

    return changed;
}

/// Eliminates dead `memory.copy(fp + dst, src, len)` copies feeding read-only callees
/// whose parameter reads stay strictly within `[0, len)` without pointer-identity comparisons
/// or non-parameter memory loads. Follows the standard Wasm shadow-stack ABI invariant
/// shared by `scalarizeShadowStackSlots` and `forwardDeadStackCopyLoads`: once Phase 1
/// verifies that `fp` and all its aliases never escape (and the body never reads `global 0`),
/// unescaped frame slots `[fp, fp + frame_size)` cannot be aliased by unrelated pointers or
/// callees via `__stack_pointer`.
fn eliminateReadOnlyStackCopyCalls(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *const Mod.Func,
    root_list: *InstrList,
    is_64: bool,
    callees: *const Callees,
) Error!bool {
    const frame = detectShadowStackFrame(root_list.items, is_64) orelse return false;
    if (frame.frame_size == 0 or frame.frame_size > max_fp_liveness_bytes) return false;

    const body_slice = root_list.items[frame.body_start..frame.body_end];
    if (sliceWritesLocal(body_slice, frame.fp)) return false;
    if (!try sliceHasRoCopyCallCandidate(gpa, body_slice, frame.fp, is_64, module, callees)) return false;

    const param_count: usize = if (getFuncSignature(module, func)) |sig| sig.params.len else 0;
    const total_locals: usize = param_count + func.local_types.items.len;
    const local_to_bit = gpa.alloc(u8, total_locals) catch return error.OutOfMemory;
    defer gpa.free(local_to_bit);
    @memset(local_to_bit, 0xff);
    var aliases: FpAliasTable = .{
        .local_to_bit = local_to_bit,
    };
    while (true) {
        const prev = aliases.num_aliases;
        collectFpAliasCandidates(body_slice, frame.fp, is_64, &aliases, 0);
        if (aliases.overflowed) return false;
        if (aliases.num_aliases == prev) break;
    }

    var body_list: InstrList = .empty;
    body_list.appendSlice(arena, body_slice) catch return error.OutOfMemory;

    var branch_targets: std.ArrayListUnmanaged(FpLivenessState) = .empty;
    defer branch_targets.deinit(gpa);

    // Phase 1: dry-run liveness + escape verification so any forward-sticky `fp` escape
    // anywhere in the frame body (direct escape, escaped alias, or `global.get 0`) fails closed.
    var dry_state = fpStateZero();
    var fp_escaped = false;
    _ = try runFpLivenessAndElideRoCopies(
        gpa,
        arena,
        module,
        &body_list,
        frame.fp,
        frame.frame_size,
        is_64,
        callees,
        &aliases,
        &branch_targets,
        &dry_state,
        false,
        null,
        &fp_escaped,
    );
    if (fp_escaped) return false;

    // Phase 2: apply dead read-only stack-copy elisions.
    branch_targets.clearRetainingCapacity();
    aliases.active = @splat(null);
    var state = fpStateZero();
    const changed = try runFpLivenessAndElideRoCopies(
        gpa,
        arena,
        module,
        &body_list,
        frame.fp,
        frame.frame_size,
        is_64,
        callees,
        &aliases,
        &branch_targets,
        &state,
        true,
        null,
        &fp_escaped,
    );
    if (!changed) return false;

    var new_root: InstrList = .empty;
    const cap = frame.body_start + body_list.items.len + (root_list.items.len - frame.body_end);
    new_root.ensureTotalCapacity(arena, cap) catch return error.OutOfMemory;
    new_root.appendSliceAssumeCapacity(root_list.items[0..frame.body_start]);
    new_root.appendSliceAssumeCapacity(body_list.items);
    new_root.appendSliceAssumeCapacity(root_list.items[frame.body_end..]);
    root_list.* = new_root;
    return true;
}

const SelfOffsetAncestor = struct {
    kind: enum { block, loop, if_ },
    after_slice: []const Instr,
    loop_slice: []const Instr = &.{},
    continuation_visited: bool = false,
    loop_visited: bool = false,
};

fn branchTargetReadsLocal(
    label: u32,
    local_idx: u32,
    ancestors: []SelfOffsetAncestor,
) bool {
    if (label >= ancestors.len) return false;
    const target_idx = ancestors.len - 1 - label;
    const target = &ancestors[target_idx];
    switch (target.kind) {
        .loop => {
            if (target.loop_visited) return false;
            target.loop_visited = true;
            return mayReadLocalBeforeWrite(target.loop_slice, local_idx, ancestors[0 .. target_idx + 1]);
        },
        .block, .if_ => {
            if (target.continuation_visited) return false;
            target.continuation_visited = true;
            return mayReadLocalBeforeWrite(target.after_slice, local_idx, ancestors[0..target_idx]);
        },
    }
}

fn mayReadLocalBeforeWrite(
    slice: []const Instr,
    local_idx: u32,
    ancestors: []SelfOffsetAncestor,
) bool {
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .local_get => |x| if (x == local_idx) return true,
            .local_set, .local_tee => |x| if (x == local_idx) return false,
            .return_, .unreachable_ => return false,
            .br => |label| return branchTargetReadsLocal(label, local_idx, ancestors),
            .br_if => |label| {
                if (branchTargetReadsLocal(label, local_idx, ancestors)) return true;
            },
            .br_table => |targets| {
                for (targets) |t| {
                    if (branchTargetReadsLocal(t, local_idx, ancestors)) return true;
                }
                return false;
            },
            .block => |b| {
                if (ancestors.len >= 64) return true;
                var next_ancestors: [64]SelfOffsetAncestor = undefined;
                @memcpy(next_ancestors[0..ancestors.len], ancestors);
                next_ancestors[ancestors.len] = .{
                    .kind = .block,
                    .after_slice = slice[idx + 1 ..],
                };
                if (mayReadLocalBeforeWrite(b.body.items, local_idx, next_ancestors[0 .. ancestors.len + 1])) return true;
                @memcpy(ancestors, next_ancestors[0..ancestors.len]);
                return false;
            },
            .loop => |lp| {
                if (ancestors.len >= 64) return true;
                var next_ancestors: [64]SelfOffsetAncestor = undefined;
                @memcpy(next_ancestors[0..ancestors.len], ancestors);
                next_ancestors[ancestors.len] = .{
                    .kind = .loop,
                    .after_slice = slice[idx + 1 ..],
                    .loop_slice = lp.body.items,
                    .loop_visited = true,
                };
                if (mayReadLocalBeforeWrite(lp.body.items, local_idx, next_ancestors[0 .. ancestors.len + 1])) return true;
                @memcpy(ancestors, next_ancestors[0..ancestors.len]);
                return false;
            },
            .if_ => |if_inst| {
                if (ancestors.len >= 64) return true;
                var next_ancestors: [64]SelfOffsetAncestor = undefined;
                @memcpy(next_ancestors[0..ancestors.len], ancestors);
                next_ancestors[ancestors.len] = .{
                    .kind = .if_,
                    .after_slice = slice[idx + 1 ..],
                };
                if (mayReadLocalBeforeWrite(if_inst.then_body.items, local_idx, next_ancestors[0 .. ancestors.len + 1])) {
                    return true;
                }
                const else_slice: []const Instr = if (if_inst.has_else) if_inst.else_body.items else &.{};
                if (mayReadLocalBeforeWrite(else_slice, local_idx, next_ancestors[0 .. ancestors.len + 1])) {
                    return true;
                }
                @memcpy(ancestors, next_ancestors[0..ancestors.len]);
                return false;
            },
            else => {},
        }
    }
    if (ancestors.len == 0) return false;
    const top_idx = ancestors.len - 1;
    if (ancestors[top_idx].continuation_visited) return false;
    ancestors[top_idx].continuation_visited = true;
    return mayReadLocalBeforeWrite(ancestors[top_idx].after_slice, local_idx, ancestors[0..top_idx]);
}

fn instrTouchesLocal(inst: Instr, local_idx: u32) bool {
    return switch (inst) {
        .local_get, .local_set, .local_tee => |x| x == local_idx,
        .block => |b| sliceTouchesLocal(b.body.items, local_idx),
        .loop => |lp| sliceTouchesLocal(lp.body.items, local_idx),
        .if_ => |if_inst| sliceTouchesLocal(if_inst.then_body.items, local_idx) or
            (if_inst.has_else and sliceTouchesLocal(if_inst.else_body.items, local_idx)),
        else => false,
    };
}

fn sliceTouchesLocal(slice: []const Instr, local_idx: u32) bool {
    for (slice) |inst| {
        if (instrTouchesLocal(inst, local_idx)) return true;
    }
    return false;
}

fn matchSelfOffsetUpdate(items: []const Instr, idx: usize, is_64: bool) ?struct { base_local: u32, offset: u64 } {
    if (idx + 3 >= items.len) return null;
    if (items[idx + 3] != .local_set) return null;
    const b = items[idx + 3].local_set;
    if (items[idx + 2] != .numeric_op) return null;
    const op = items[idx + 2].numeric_op;
    if (op == ptrAddOp(is_64)) {
        if (items[idx] == .local_get and items[idx].local_get == b) {
            if (matchPtrConst(items[idx + 1], is_64)) |c| {
                if (c >= 0 and c <= 65536) return .{ .base_local = b, .offset = @intCast(c) };
            }
        }
        if (items[idx + 1] == .local_get and items[idx + 1].local_get == b) {
            if (matchPtrConst(items[idx], is_64)) |c| {
                if (c >= 0 and c <= 65536) return .{ .base_local = b, .offset = @intCast(c) };
            }
        }
    } else if (op == ptrSubOp(is_64)) {
        if (items[idx] == .local_get and items[idx].local_get == b) {
            if (matchPtrConst(items[idx + 1], is_64)) |c| {
                if (c <= 0 and c >= -65536) return .{ .base_local = b, .offset = @intCast(-c) };
            }
        }
    }
    return null;
}

fn foldSelfOffsetStoresInBlock(
    arena: std.mem.Allocator,
    list: *InstrList,
    ancestors: []const SelfOffsetAncestor,
    protected_fp: ?u32,
    protected_sp: ?u32,
    is_64: bool,
) Error!bool {
    var changed = false;
    var any_nop = false;
    const items = list.items;
    var i: usize = 0;
    while (i + 3 < items.len) {
        if (matchSelfOffsetUpdate(items, i, is_64)) |upd| {
            const b = upd.base_local;
            const k_off = upd.offset;
            if ((protected_fp == null or b != protected_fp.?) and (protected_sp == null or b != protected_sp.?)) {
                var total_b_gets: usize = 0;
                var mem_b_gets: usize = 0;
                var last_addr_get_idx: usize = i + 3;
                var mem_indices_buf: [64]usize = undefined;
                var mem_count: usize = 0;
                var killed_in_block = false;
                var abort = false;

                var cur: usize = i + 4;
                while (cur < items.len) : (cur += 1) {
                    if (items[cur] == .local_get and items[cur].local_get == b) {
                        total_b_gets += 1;
                        continue;
                    }
                    if (decodeLoadAccess(items[cur])) |ld| {
                        if (ld.mem_idx == 0 and (ld.opcode != 0xfd or ld.simd_sub <= 0x0a) and
                            ld.offset + k_off <= std.math.maxInt(u32) and
                            cur > i + 4 and cur - 1 > last_addr_get_idx and
                            items[cur - 1] == .local_get and items[cur - 1].local_get == b)
                        {
                            if (mem_count >= mem_indices_buf.len) {
                                abort = true;
                                break;
                            }
                            mem_indices_buf[mem_count] = cur;
                            mem_count += 1;
                            mem_b_gets += 1;
                            last_addr_get_idx = cur - 1;
                        }
                        continue;
                    }
                    if (decodeStoreAccess(items[cur])) |st| {
                        if (st.mem_idx == 0 and (st.opcode != 0xfd or st.simd_sub == 0x0b) and
                            st.offset + k_off <= std.math.maxInt(u32))
                        {
                            if (findPrevSingleValueExprStart(items[i + 4 .. cur + 1], cur - (i + 4))) |rel_vs| {
                                const val_start = (i + 4) + rel_vs;
                                if (val_start > i + 4 and val_start - 1 > last_addr_get_idx and
                                    items[val_start - 1] == .local_get and items[val_start - 1].local_get == b and
                                    !sliceTouchesLocal(items[val_start..cur], b))
                                {
                                    if (mem_count >= mem_indices_buf.len) {
                                        abort = true;
                                        break;
                                    }
                                    mem_indices_buf[mem_count] = cur;
                                    mem_count += 1;
                                    mem_b_gets += 1;
                                    last_addr_get_idx = val_start - 1;
                                }
                            }
                        }
                        continue;
                    }
                    switch (items[cur]) {
                        .local_set, .local_tee => |x| {
                            if (x == b) {
                                if (total_b_gets == mem_b_gets) {
                                    killed_in_block = true;
                                } else {
                                    abort = true;
                                }
                                break;
                            }
                        },
                        .return_, .unreachable_ => {
                            if (total_b_gets == mem_b_gets) {
                                killed_in_block = true;
                            } else {
                                abort = true;
                            }
                            break;
                        },
                        .block, .loop, .if_, .br, .br_if, .br_table => break,
                        else => {},
                    }
                }

                if (!abort and mem_count > 0 and total_b_gets == mem_b_gets) {
                    var is_dead = killed_in_block;
                    if (!is_dead and ancestors.len <= 64) {
                        var anc_copy: [64]SelfOffsetAncestor = undefined;
                        @memcpy(anc_copy[0..ancestors.len], ancestors);
                        is_dead = !mayReadLocalBeforeWrite(items[cur..], b, anc_copy[0..ancestors.len]);
                    }
                    if (is_dead) {
                        for (mem_indices_buf[0..mem_count]) |mem_idx| {
                            if (decodeLoadAccess(items[mem_idx])) |ld| {
                                items[mem_idx] = try encodeLoadInstr(arena, ld, ld.align_val, ld.offset + k_off);
                            } else if (decodeStoreAccess(items[mem_idx])) |st| {
                                items[mem_idx] = try encodeStoreInstr(arena, st, st.align_val, st.offset + k_off);
                            }
                        }
                        items[i] = .nop;
                        items[i + 1] = .nop;
                        items[i + 2] = .nop;
                        items[i + 3] = .nop;
                        any_nop = true;
                        changed = true;
                        i += 4;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }

    if (any_nop) {
        var write_idx: usize = 0;
        for (list.items) |item| {
            if (item != .nop) {
                list.items[write_idx] = item;
                write_idx += 1;
            }
        }
        list.items.len = write_idx;
    }

    if (ancestors.len < 64) {
        for (list.items, 0..) |*inst, idx| {
            switch (inst.*) {
                .block => |b| {
                    var next_anc: [64]SelfOffsetAncestor = undefined;
                    @memcpy(next_anc[0..ancestors.len], ancestors);
                    next_anc[ancestors.len] = .{
                        .kind = .block,
                        .after_slice = list.items[idx + 1 ..],
                    };
                    if (try foldSelfOffsetStoresInBlock(arena, &b.body, next_anc[0 .. ancestors.len + 1], protected_fp, protected_sp, is_64)) {
                        changed = true;
                    }
                },
                .loop => |lp| {
                    var next_anc: [64]SelfOffsetAncestor = undefined;
                    @memcpy(next_anc[0..ancestors.len], ancestors);
                    next_anc[ancestors.len] = .{
                        .kind = .loop,
                        .after_slice = list.items[idx + 1 ..],
                        .loop_slice = lp.body.items,
                    };
                    if (try foldSelfOffsetStoresInBlock(arena, &lp.body, next_anc[0 .. ancestors.len + 1], protected_fp, protected_sp, is_64)) {
                        changed = true;
                    }
                },
                .if_ => |if_inst| {
                    var next_anc: [64]SelfOffsetAncestor = undefined;
                    @memcpy(next_anc[0..ancestors.len], ancestors);
                    next_anc[ancestors.len] = .{
                        .kind = .if_,
                        .after_slice = list.items[idx + 1 ..],
                    };
                    if (try foldSelfOffsetStoresInBlock(arena, &if_inst.then_body, next_anc[0 .. ancestors.len + 1], protected_fp, protected_sp, is_64)) {
                        changed = true;
                    }
                    if (if_inst.has_else) {
                        if (try foldSelfOffsetStoresInBlock(arena, &if_inst.else_body, next_anc[0 .. ancestors.len + 1], protected_fp, protected_sp, is_64)) {
                            changed = true;
                        }
                    }
                },
                else => {},
            }
        }
    }

    return changed;
}

fn foldSelfOffsetStores(
    arena: std.mem.Allocator,
    list: *InstrList,
    protected_fp: ?u32,
    protected_sp: ?u32,
    is_64: bool,
) Error!bool {
    return foldSelfOffsetStoresInBlock(arena, list, &.{}, protected_fp, protected_sp, is_64);
}

fn moduleUsesSimd(module: *const Mod.Module) bool {
    for (module.module_types.items) |mt| {
        if (mt == .func_type) {
            for (mt.func_type.params) |vt| if (vt == .v128) return true;
            for (mt.func_type.results) |vt| if (vt == .v128) return true;
        }
    }
    for (module.globals.items) |g| {
        if (g.type.val_type == .v128) return true;
    }
    for (module.funcs.items) |*f| {
        for (f.local_types.items) |vt| if (vt == .v128) return true;
    }
    for (module.funcs.items) |*f| {
        if (f.is_import or f.code_bytes.len == 0) continue;
        if (std.mem.indexOfScalar(u8, f.code_bytes, 0xfd) == null) continue;
        var pos: usize = 0;
        while (pos < f.code_bytes.len) {
            const b = f.code_bytes[pos];
            if (b == 0x0b and pos + 1 == f.code_bytes.len) break;
            const decoded = instr.decode(f.code_bytes, &pos) catch break;
            if (decoded.prefix == 0xfd) return true;
            instr.skipImmediates(decoded.shape, f.code_bytes, &pos) catch break;
        }
    }
    return false;
}

const ConstScalarStore = struct {
    base_local: u32,
    offset: u64,
    size: u32,
    align_val: u32,
    is_const: bool,
    bytes: [8]u8 = @splat(0),
    inst_idx: usize,
};

fn decodeConstOrLocalScalarStore(items: []const Instr, idx: usize) ?ConstScalarStore {
    if (idx + 2 >= items.len) return null;
    if (items[idx] != .local_get) return null;
    const base_local = items[idx].local_get;
    const st = decodeStoreAccess(items[idx + 2]) orelse return null;
    if (st.mem_idx != 0 or st.offset > std.math.maxInt(u32) or st.size > 8 or st.opcode == 0xfd) return null;

    var res: ConstScalarStore = .{
        .base_local = base_local,
        .offset = st.offset,
        .size = st.size,
        .align_val = st.align_val,
        .is_const = true,
        .inst_idx = idx,
    };

    switch (items[idx + 1]) {
        .i32_const => |v| {
            const u: u32 = @bitCast(v);
            switch (st.opcode) {
                0x3a => res.bytes[0] = @truncate(u),
                0x3b => std.mem.writeInt(u16, res.bytes[0..2], @truncate(u), .little),
                0x36 => std.mem.writeInt(u32, res.bytes[0..4], u, .little),
                else => return null,
            }
        },
        .i64_const => |v| {
            const u: u64 = @bitCast(v);
            switch (st.opcode) {
                0x3c => res.bytes[0] = @truncate(u),
                0x3d => std.mem.writeInt(u16, res.bytes[0..2], @truncate(u), .little),
                0x3e => std.mem.writeInt(u32, res.bytes[0..4], @truncate(u), .little),
                0x37 => std.mem.writeInt(u64, res.bytes[0..8], u, .little),
                else => return null,
            }
        },
        .raw => |r| {
            if (r.len == 5 and r[0] == 0x43 and st.opcode == 0x38) {
                @memcpy(res.bytes[0..4], r[1..5]);
            } else if (r.len == 9 and r[0] == 0x44 and st.opcode == 0x39) {
                @memcpy(res.bytes[0..8], r[1..9]);
            } else {
                return null;
            }
        },
        .local_get => |val_local| {
            if (val_local == base_local) return null;
            switch (st.opcode) {
                0x36...0x3e => res.is_const = false,
                else => return null,
            }
        },
        else => return null,
    }
    return res;
}

fn sliceHasDirectCall(slice: []const Instr) bool {
    for (slice) |inst| {
        switch (inst) {
            .call, .return_call => return true,
            .block => |b| if (sliceHasDirectCall(b.body.items)) return true,
            .loop => |lp| if (sliceHasDirectCall(lp.body.items)) return true,
            .if_ => |if_inst| {
                if (sliceHasDirectCall(if_inst.then_body.items)) return true;
                if (if_inst.has_else and sliceHasDirectCall(if_inst.else_body.items)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn coalesceConstantStoresInBlock(
    arena: std.mem.Allocator,
    list: *InstrList,
    module: *const Mod.Module,
    has_simd_cache: *?bool,
    skip_local: ?u32,
) Error!bool {
    var changed = false;
    for (list.items) |*inst| {
        switch (inst.*) {
            .block => |b| {
                if (try coalesceConstantStoresInBlock(arena, &b.body, module, has_simd_cache, skip_local)) changed = true;
            },
            .loop => |lp| {
                if (try coalesceConstantStoresInBlock(arena, &lp.body, module, has_simd_cache, skip_local)) changed = true;
            },
            .if_ => |if_inst| {
                if (try coalesceConstantStoresInBlock(arena, &if_inst.then_body, module, has_simd_cache, skip_local)) changed = true;
                if (if_inst.has_else) {
                    if (try coalesceConstantStoresInBlock(arena, &if_inst.else_body, module, has_simd_cache, skip_local)) changed = true;
                }
            },
            else => {},
        }
    }

    const items = list.items;
    if (items.len < 6) return changed;

    var out: InstrList = .empty;
    out.ensureTotalCapacity(arena, items.len) catch return error.OutOfMemory;
    var block_changed = false;

    var i: usize = 0;
    while (i < items.len) {
        const first = decodeConstOrLocalScalarStore(items, i) orelse {
            out.append(arena, items[i]) catch return error.OutOfMemory;
            i += 1;
            continue;
        };
        if (!first.is_const or (skip_local != null and first.base_local == skip_local.?)) {
            out.appendSlice(arena, items[i .. i + 3]) catch return error.OutOfMemory;
            i += 3;
            continue;
        }

        var stores: std.ArrayListUnmanaged(ConstScalarStore) = .empty;
        stores.append(arena, first) catch return error.OutOfMemory;

        var pos = i + 3;
        while (pos < items.len) : (pos += 3) {
            const next = decodeConstOrLocalScalarStore(items, pos) orelse break;
            if (next.base_local != first.base_local) break;
            var overlaps = false;
            for (stores.items) |prev| {
                if (memRangesOverlap(prev.offset, prev.size, next.offset, next.size)) {
                    overlaps = true;
                    break;
                }
            }
            if (overlaps) break;
            stores.append(arena, next) catch return error.OutOfMemory;
        }

        while (stores.items.len > 0 and !stores.items[stores.items.len - 1].is_const) {
            _ = stores.pop();
        }

        var const_indices: std.ArrayListUnmanaged(usize) = .empty;
        for (stores.items, 0..) |st, s_idx| {
            if (st.is_const) {
                const_indices.append(arena, s_idx) catch return error.OutOfMemory;
            }
        }

        if (const_indices.items.len < 2) {
            out.appendSlice(arena, items[i .. i + 3]) catch return error.OutOfMemory;
            i += 3;
            continue;
        }

        // Sort `const_indices` by ascending offset.
        const c_idxs = const_indices.items;
        for (1..c_idxs.len) |m| {
            const key = c_idxs[m];
            const key_off = stores.items[key].offset;
            var n = m;
            while (n > 0 and stores.items[c_idxs[n - 1]].offset > key_off) : (n -= 1) {
                c_idxs[n] = c_idxs[n - 1];
            }
            c_idxs[n] = key;
        }

        const consumed = arena.alloc(bool, stores.items.len) catch return error.OutOfMemory;
        @memset(consumed, false);
        const leader_group_start = arena.alloc(?usize, stores.items.len) catch return error.OutOfMemory;
        @memset(leader_group_start, null);
        const leader_group_end = arena.alloc(usize, stores.items.len) catch return error.OutOfMemory;
        @memset(leader_group_end, 0);

        var any_group_coalesced = false;
        var g_start: usize = 0;
        while (g_start < c_idxs.len) {
            var g_end = g_start + 1;
            var total_len: usize = stores.items[c_idxs[g_start]].size;
            while (g_end < c_idxs.len) {
                const prev_st = stores.items[c_idxs[g_end - 1]];
                const cur_st = stores.items[c_idxs[g_end]];
                if (cur_st.offset != prev_st.offset + prev_st.size) break;
                total_len += cur_st.size;
                g_end += 1;
            }

            const grp = c_idxs[g_start..g_end];
            if (grp.len >= 2) {
                const has_simd = if (total_len >= 16) blk: {
                    if (has_simd_cache.*) |cached| break :blk cached;
                    const computed = moduleUsesSimd(module);
                    has_simd_cache.* = computed;
                    break :blk computed;
                } else false;

                var new_store_count: usize = 0;
                var rel: usize = 0;
                while (rel < total_len) {
                    const rem = total_len - rel;
                    const chunk_size: usize = if (rem >= 16 and has_simd)
                        16
                    else if (rem >= 8)
                        8
                    else if (rem >= 4)
                        4
                    else if (rem >= 2)
                        2
                    else
                        1;
                    new_store_count += 1;
                    rel += chunk_size;
                }

                if (new_store_count < grp.len) {
                    var min_s_idx = grp[0];
                    for (grp[1..]) |s_idx| {
                        if (s_idx < min_s_idx) min_s_idx = s_idx;
                    }
                    for (grp) |s_idx| {
                        consumed[s_idx] = true;
                    }
                    leader_group_start[min_s_idx] = g_start;
                    leader_group_end[min_s_idx] = g_end;
                    any_group_coalesced = true;
                }
            }
            g_start = g_end;
        }

        if (!any_group_coalesced) {
            const run_inst_len = stores.items.len * 3;
            out.appendSlice(arena, items[i .. i + run_inst_len]) catch return error.OutOfMemory;
            i += run_inst_len;
            continue;
        }

        block_changed = true;
        const has_simd = has_simd_cache.* orelse false;
        for (stores.items, 0..) |st, s_idx| {
            if (leader_group_start[s_idx]) |gs| {
                const ge = leader_group_end[s_idx];
                const grp = c_idxs[gs..ge];
                const first_grp_st = stores.items[grp[0]];
                const start_off = first_grp_st.offset;
                const a0 = first_grp_st.align_val;

                var total_len: usize = 0;
                for (grp) |g_idx| total_len += stores.items[g_idx].size;
                const byte_buf = arena.alloc(u8, total_len) catch return error.OutOfMemory;
                var write_pos: usize = 0;
                for (grp) |g_idx| {
                    const gst = stores.items[g_idx];
                    @memcpy(byte_buf[write_pos .. write_pos + gst.size], gst.bytes[0..gst.size]);
                    write_pos += gst.size;
                }

                var rel: usize = 0;
                while (rel < total_len) {
                    const rem = total_len - rel;
                    const chunk_size: usize = if (rem >= 16 and has_simd)
                        16
                    else if (rem >= 8)
                        8
                    else if (rem >= 4)
                        4
                    else if (rem >= 2)
                        2
                    else
                        1;
                    const cur_off = start_off + rel;

                    // If `[cur_off, cur_off + chunk_size)` is a single original store, keep it unchanged.
                    var single_orig_inst_idx: ?usize = null;
                    var exact_align: ?u32 = null;
                    for (grp) |g_idx| {
                        const gst = stores.items[g_idx];
                        if (gst.offset == cur_off) {
                            exact_align = gst.align_val;
                            if (gst.size == chunk_size) {
                                single_orig_inst_idx = gst.inst_idx;
                            }
                            break;
                        }
                    }

                    if (single_orig_inst_idx) |orig_idx| {
                        out.appendSlice(arena, items[orig_idx .. orig_idx + 3]) catch return error.OutOfMemory;
                        rel += chunk_size;
                        continue;
                    }

                    const from_a0: u32 = if (rel == 0) a0 else @min(a0, @as(u32, @ctz(rel)));
                    const base_align: u32 = if (exact_align) |ea| @max(from_a0, ea) else from_a0;

                    out.append(arena, .{ .local_get = first.base_local }) catch return error.OutOfMemory;
                    switch (chunk_size) {
                        16 => {
                            const eff_align = @min(@as(u32, 4), base_align);
                            const v128_raw = arena.alloc(u8, 18) catch return error.OutOfMemory;
                            v128_raw[0] = 0xfd;
                            v128_raw[1] = 0x0c;
                            @memcpy(v128_raw[2..18], byte_buf[rel .. rel + 16]);
                            out.append(arena, .{ .raw = v128_raw }) catch return error.OutOfMemory;
                            const store_inst = try encodeStoreInstr(
                                arena,
                                .{ .opcode = 0xfd, .simd_sub = 0x0b, .align_val = eff_align, .mem_idx = 0, .offset = cur_off, .size = 16 },
                                eff_align,
                                cur_off,
                            );
                            out.append(arena, store_inst) catch return error.OutOfMemory;
                        },
                        8 => {
                            const eff_align = @min(@as(u32, 3), base_align);
                            const v64: i64 = std.mem.readInt(i64, byte_buf[rel..][0..8], .little);
                            out.append(arena, .{ .i64_const = v64 }) catch return error.OutOfMemory;
                            const store_inst = try encodeStoreInstr(
                                arena,
                                .{ .opcode = 0x37, .align_val = eff_align, .mem_idx = 0, .offset = cur_off, .size = 8 },
                                eff_align,
                                cur_off,
                            );
                            out.append(arena, store_inst) catch return error.OutOfMemory;
                        },
                        4 => {
                            const eff_align = @min(@as(u32, 2), base_align);
                            const v32: i32 = std.mem.readInt(i32, byte_buf[rel..][0..4], .little);
                            out.append(arena, .{ .i32_const = v32 }) catch return error.OutOfMemory;
                            const store_inst = try encodeStoreInstr(
                                arena,
                                .{ .opcode = 0x36, .align_val = eff_align, .mem_idx = 0, .offset = cur_off, .size = 4 },
                                eff_align,
                                cur_off,
                            );
                            out.append(arena, store_inst) catch return error.OutOfMemory;
                        },
                        2 => {
                            const eff_align = @min(@as(u32, 1), base_align);
                            const v16: i16 = std.mem.readInt(i16, byte_buf[rel..][0..2], .little);
                            out.append(arena, .{ .i32_const = v16 }) catch return error.OutOfMemory;
                            const store_inst = try encodeStoreInstr(
                                arena,
                                .{ .opcode = 0x3b, .align_val = eff_align, .mem_idx = 0, .offset = cur_off, .size = 2 },
                                eff_align,
                                cur_off,
                            );
                            out.append(arena, store_inst) catch return error.OutOfMemory;
                        },
                        1 => {
                            const v8: i8 = @bitCast(byte_buf[rel]);
                            out.append(arena, .{ .i32_const = v8 }) catch return error.OutOfMemory;
                            const store_inst = try encodeStoreInstr(
                                arena,
                                .{ .opcode = 0x3a, .align_val = 0, .mem_idx = 0, .offset = cur_off, .size = 1 },
                                0,
                                cur_off,
                            );
                            out.append(arena, store_inst) catch return error.OutOfMemory;
                        },
                        else => unreachable,
                    }
                    rel += chunk_size;
                }
            } else if (!consumed[s_idx]) {
                out.appendSlice(arena, items[st.inst_idx .. st.inst_idx + 3]) catch return error.OutOfMemory;
            }
        }

        i += stores.items.len * 3;
    }

    if (block_changed) {
        list.* = out;
        changed = true;
    }
    return changed;
}

fn coalesceConstantStores(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    root_list: *InstrList,
    is_post_inline: bool,
    is_64: bool,
    has_simd_cache: *?bool,
) Error!bool {
    var skip_local: ?u32 = null;
    if (!is_post_inline) {
        if (detectShadowStackFrame(root_list.items, is_64)) |frame| {
            if (sliceHasDirectCall(root_list.items[frame.body_start..frame.body_end])) {
                skip_local = frame.fp;
            }
        }
    }
    return coalesceConstantStoresInBlock(arena, root_list, module, has_simd_cache, skip_local);
}

const LoopStoreInfo = struct {
    base_local: u32,
    offset: u64,
    size: u32,
};

const LoopSideEffects = struct {
    modified_locals: std.AutoHashMapUnmanaged(u32, void) = .empty,
    local_write_counts: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    modified_globals: std.AutoHashMapUnmanaged(u32, void) = .empty,
    stores: std.ArrayListUnmanaged(LoopStoreInfo) = .empty,
    has_call_or_barrier: bool = false,
    has_unknown_store: bool = false,
};

fn collectLoopLocalAndGlobalWrites(
    slice: []const Instr,
    arena: std.mem.Allocator,
    effects: *LoopSideEffects,
) Error!void {
    for (slice) |inst| {
        switch (inst) {
            .local_set, .local_tee => |x| {
                effects.modified_locals.put(arena, x, {}) catch return error.OutOfMemory;
                const gop = effects.local_write_counts.getOrPut(arena, x) catch return error.OutOfMemory;
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            },
            .raw => |r| if (r.len > 0 and r[0] == 0x24) {
                var p: usize = 1;
                if (readU32(r, &p)) |g| {
                    effects.modified_globals.put(arena, g, {}) catch return error.OutOfMemory;
                } else |_| {
                    effects.has_call_or_barrier = true;
                }
            },
            .block => |b| try collectLoopLocalAndGlobalWrites(b.body.items, arena, effects),
            .loop => |lp| try collectLoopLocalAndGlobalWrites(lp.body.items, arena, effects),
            .if_ => |if_inst| {
                try collectLoopLocalAndGlobalWrites(if_inst.then_body.items, arena, effects);
                if (if_inst.has_else) try collectLoopLocalAndGlobalWrites(if_inst.else_body.items, arena, effects);
            },
            else => {},
        }
    }
}

fn collectLoopMemoryEffects(
    slice: []const Instr,
    arena: std.mem.Allocator,
    effects: *LoopSideEffects,
) Error!void {
    for (slice, 0..) |inst, idx| {
        if (decodeStoreAccess(inst)) |store_acc| {
            if (store_acc.mem_idx != 0) {
                effects.has_unknown_store = true;
                continue;
            }
            if (findPrevSingleValueExprStart(slice, idx)) |val_start| {
                if (val_start >= 1 and slice[val_start - 1] == .local_get) {
                    const b = slice[val_start - 1].local_get;
                    if (!effects.modified_locals.contains(b)) {
                        effects.stores.append(arena, .{
                            .base_local = b,
                            .offset = store_acc.offset,
                            .size = store_acc.size,
                        }) catch return error.OutOfMemory;
                        continue;
                    }
                } else if (val_start >= 3 and
                    slice[val_start - 3] == .local_get and
                    slice[val_start - 2] == .i32_const and
                    slice[val_start - 2].i32_const >= 0 and
                    slice[val_start - 1] == .numeric_op and
                    slice[val_start - 1].numeric_op == 0x6a)
                {
                    const b = slice[val_start - 3].local_get;
                    if (!effects.modified_locals.contains(b)) {
                        effects.stores.append(arena, .{
                            .base_local = b,
                            .offset = store_acc.offset + @as(u64, @intCast(slice[val_start - 2].i32_const)),
                            .size = store_acc.size,
                        }) catch return error.OutOfMemory;
                        continue;
                    }
                }
            }
            effects.has_unknown_store = true;
            continue;
        }
        switch (inst) {
            .call, .return_call, .return_call_indirect => effects.has_call_or_barrier = true,
            .block => |b| try collectLoopMemoryEffects(b.body.items, arena, effects),
            .loop => |lp| try collectLoopMemoryEffects(lp.body.items, arena, effects),
            .if_ => |if_inst| {
                try collectLoopMemoryEffects(if_inst.then_body.items, arena, effects);
                if (if_inst.has_else) try collectLoopMemoryEffects(if_inst.else_body.items, arena, effects);
            },
            .raw => |r| if (r.len > 0) switch (r[0]) {
                0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x40, 0xfb, 0xfe => effects.has_call_or_barrier = true,
                0xfc => {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch {
                        effects.has_call_or_barrier = true;
                        continue;
                    };
                    if (sub >= 0x08 and sub <= 0x0b) effects.has_call_or_barrier = true;
                },
                else => {},
            },
            else => {},
        }
    }
}

fn getLocalValType(module: *const Mod.Module, func: *const Mod.Func, local_idx: u32) ?types.ValType {
    if (func.decl.type_var.index >= module.module_types.items.len) return null;
    const params = module.module_types.items[func.decl.type_var.index].func_type.params;
    if (local_idx < params.len) return params[local_idx];
    const rel = local_idx - @as(u32, @intCast(params.len));
    if (rel < func.local_types.items.len) return func.local_types.items[rel];
    return null;
}

fn inferExprValType(cand: []const Instr, module: *const Mod.Module, func: *const Mod.Func) ?types.ValType {
    var end = cand.len;
    while (end > 0 and cand[end - 1] == .nop) end -= 1;
    if (end == 0) return null;
    return switch (cand[end - 1]) {
        .i32_const => .i32,
        .i64_const => .i64,
        .local_get => |l| getLocalValType(module, func, l),
        .numeric_op => |op| switch (op) {
            0x45...0x78, 0xa7...0xab, 0xbc, 0xc0, 0xc1 => .i32,
            0x79...0x8a, 0xac...0xb1, 0xbd, 0xc2...0xc4 => .i64,
            0x8b...0x98, 0xb2...0xb6, 0xbe => .f32,
            0x99...0xa6, 0xb7...0xbb, 0xbf => .f64,
            else => null,
        },
        .raw => |r| if (r.len > 0) switch (r[0]) {
            0x43 => .f32,
            0x44 => .f64,
            0x28, 0x2c...0x2f => .i32,
            0x29, 0x30...0x35 => .i64,
            0x2a => .f32,
            0x2b => .f64,
            0x23 => blk: {
                var p: usize = 1;
                const g = readU32(r, &p) catch break :blk null;
                if (g < module.globals.items.len) break :blk module.globals.items[g].type.val_type;
                break :blk null;
            },
            0x1b => blk: {
                const c = findPrevSingleValueExprStart(cand, end - 1) orelse break :blk null;
                const v2 = findPrevSingleValueExprStart(cand, c) orelse break :blk null;
                break :blk inferExprValType(cand[0..v2], module, func) orelse inferExprValType(cand[0..c], module, func);
            },
            0xfc => blk: {
                var p: usize = 1;
                const sub = readU32(r, &p) catch break :blk null;
                break :blk switch (sub) {
                    0x00...0x03 => .i32,
                    0x04...0x07 => .i64,
                    else => null,
                };
            },
            0xfd => blk: {
                var p: usize = 1;
                const sub = readU32(r, &p) catch break :blk null;
                break :blk switch (sub) {
                    0x15, 0x16, 0x18, 0x19, 0x1b, 0x53, 0x63, 0x64, 0x83, 0x84, 0xa3, 0xa4, 0xc3, 0xc4 => .i32,
                    0x1d => .i64,
                    0x1f => .f32,
                    0x21 => .f64,
                    else => .v128,
                };
            },
            else => null,
        } else null,
        else => null,
    };
}

fn isLoopInvariantExpr(
    cand: []const Instr,
    effects: *const LoopSideEffects,
    allow_loads_and_globals: bool,
    non_escaping_fp: ?u32,
) bool {
    for (cand, 0..) |inst, idx| {
        if (decodeLoadAccess(inst)) |load_acc| {
            if (!allow_loads_and_globals) return false;
            if (effects.has_call_or_barrier or effects.has_unknown_store) return false;
            if (load_acc.mem_idx != 0) return false;

            var base_local: ?u32 = null;
            var eff_offset: u64 = load_acc.offset;
            if (idx >= 1 and cand[idx - 1] == .local_get) {
                base_local = cand[idx - 1].local_get;
            } else if (idx >= 3 and
                cand[idx - 3] == .local_get and
                cand[idx - 2] == .i32_const and
                cand[idx - 2].i32_const >= 0 and
                cand[idx - 1] == .numeric_op and
                cand[idx - 1].numeric_op == 0x6a)
            {
                base_local = cand[idx - 3].local_get;
                eff_offset += @as(u64, @intCast(cand[idx - 2].i32_const));
            }
            const b = base_local orelse return false;
            if (effects.modified_locals.contains(b)) return false;

            for (effects.stores.items) |s| {
                if (s.base_local == b) {
                    if (memRangesOverlap(eff_offset, load_acc.size, s.offset, s.size)) return false;
                } else if (!(non_escaping_fp != null and (b == non_escaping_fp.? or s.base_local == non_escaping_fp.?))) {
                    return false;
                }
            }
            continue;
        }

        switch (inst) {
            .nop, .i32_const, .i64_const => {},
            .local_get => |l| if (effects.modified_locals.contains(l)) return false,
            .local_set, .local_tee => return false,
            .numeric_op => |op| switch (op) {
                // Trapping integer div/rem and float-to-int truncations cannot be hoisted speculatively
                0x6d...0x70, 0x7f...0x82, 0xa8...0xab, 0xae...0xb1 => return false,
                0x45...0x6c, 0x71...0x7e, 0x83...0xa7, 0xac, 0xad, 0xb2...0xc4 => {},
                else => return false,
            },
            .raw => |r| {
                if (r.len == 0) return false;
                switch (r[0]) {
                    0x1b, 0x43, 0x44 => {},
                    0x23 => {
                        if (!allow_loads_and_globals or effects.has_call_or_barrier) return false;
                        var p: usize = 1;
                        const g = readU32(r, &p) catch return false;
                        if (effects.modified_globals.contains(g)) return false;
                    },
                    0xfc => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return false;
                        if (sub > 0x07) return false;
                    },
                    0xfd => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return false;
                        if (sub < 0x0c or (sub >= 0x54 and sub <= 0x5b)) return false;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }
    return true;
}

fn isLoopPrefixTerminator(inst: Instr) bool {
    if (decodeStoreAccess(inst) != null) return true;
    return switch (inst) {
        .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_, .call, .return_call, .return_call_indirect => true,
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x24, 0x40, 0xfb, 0xfc, 0xfe => true,
            else => false,
        },
        else => false,
    };
}

fn allocateScratchLocal(module: *const Mod.Module, func: *Mod.Func, val_type: types.ValType) Error!u32 {
    const param_count: u32 = if (func.decl.type_var.index < module.module_types.items.len)
        @intCast(module.module_types.items[func.decl.type_var.index].func_type.params.len)
    else
        0;
    const new_idx: u32 = param_count + @as(u32, @intCast(func.local_types.items.len));
    if (func.local_type_idxs.items.len == func.local_types.items.len and func.local_type_idxs.items.len > 0) {
        func.local_type_idxs.append(module.allocator, types.invalid_index) catch return error.OutOfMemory;
    } else {
        func.local_type_idxs.clearRetainingCapacity();
    }
    func.local_types.append(module.allocator, val_type) catch return error.OutOfMemory;
    return new_idx;
}

fn hoistLoopInvariantInBlock(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    list: *InstrList,
    non_escaping_fp: ?u32,
) Error!bool {
    var changed = false;
    var out = try newInstrList(arena, list.items.len + 8);

    for (list.items) |inst| {
        switch (inst) {
            .block => |b_in| {
                var b = b_in.*;
                if (try hoistLoopInvariantInBlock(arena, module, func, &b.body, non_escaping_fp)) changed = true;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                if (try hoistLoopInvariantInBlock(arena, module, func, &if_inst.then_body, non_escaping_fp)) changed = true;
                if (if_inst.has_else) {
                    if (try hoistLoopInvariantInBlock(arena, module, func, &if_inst.else_body, non_escaping_fp)) changed = true;
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
            },
            .loop => |lp_in| {
                var lp = lp_in.*;
                if (try hoistLoopInvariantInBlock(arena, module, func, &lp.body, non_escaping_fp)) changed = true;

                var effects: LoopSideEffects = .{};
                try collectLoopLocalAndGlobalWrites(lp.body.items, arena, &effects);
                try collectLoopMemoryEffects(lp.body.items, arena, &effects);
                // Another thread can store to any address.
                if (moduleHasSharedMemory(module)) effects.has_unknown_store = true;

                // First: hoist top-level `<invariant_expr>; local.set X` in the unconditional loop entry prefix
                // when `X` is assigned only once in the loop and not read earlier in the prefix.
                var scan_idx: usize = 0;
                while (scan_idx < lp.body.items.len) {
                    const item = lp.body.items[scan_idx];
                    if (isLoopPrefixTerminator(item)) break;
                    if (item == .local_set) {
                        const target_local = item.local_set;
                        if ((effects.local_write_counts.get(target_local) orelse 0) == 1) {
                            if (findPrevSingleValueExprStart(lp.body.items, scan_idx)) |expr_start| {
                                const expr_slice = lp.body.items[expr_start..scan_idx];
                                if (expr_slice.len >= 1 and
                                    !sliceReferencesLocal(lp.body.items[0..expr_start], target_local) and
                                    isLoopInvariantExpr(expr_slice, &effects, true, non_escaping_fp))
                                {
                                    out.appendSlice(arena, expr_slice) catch return error.OutOfMemory;
                                    out.append(arena, .{ .local_set = target_local }) catch return error.OutOfMemory;

                                    const remove_count = (scan_idx + 1) - expr_start;
                                    std.mem.copyForwards(
                                        Instr,
                                        lp.body.items[expr_start .. lp.body.items.len - remove_count],
                                        lp.body.items[scan_idx + 1 ..],
                                    );
                                    lp.body.items.len -= remove_count;
                                    _ = effects.modified_locals.remove(target_local);
                                    changed = true;
                                    scan_idx = expr_start;
                                    continue;
                                }
                            }
                        }
                    }
                    scan_idx += 1;
                }

                // Compute `prefix_end` (before first branch, conditional, call, or store)
                var prefix_end: usize = 0;
                while (prefix_end < lp.body.items.len and !isLoopPrefixTerminator(lp.body.items[prefix_end])) {
                    prefix_end += 1;
                }

                // Second: scan maximal single-value expressions in `lp.body.items` (in the unconditional prefix,
                // both pure expressions and proven-safe invariant loads are eligible; after `prefix_end`,
                // multi-op pure arithmetic expressions `>= 2` ops with no loads/globals are also eligible).
                const HoistedChunk = struct {
                    start: usize,
                    end: usize,
                    scratch_local: u32,
                };
                var chunks: std.ArrayListUnmanaged(HoistedChunk) = .empty;
                var end_idx: usize = lp.body.items.len;
                while (end_idx >= 2) {
                    const allow_loads = end_idx <= prefix_end;
                    if (findPrevSingleValueExprStart(lp.body.items, end_idx)) |start_idx| {
                        const cand = lp.body.items[start_idx..end_idx];
                        if (cand.len >= 2 and isLoopInvariantExpr(cand, &effects, allow_loads, non_escaping_fp)) {
                            if (inferExprValType(cand, module, func)) |val_type| {
                                const scratch_local = try allocateScratchLocal(module, func, val_type);
                                chunks.append(arena, .{
                                    .start = start_idx,
                                    .end = end_idx,
                                    .scratch_local = scratch_local,
                                }) catch return error.OutOfMemory;
                                end_idx = start_idx;
                                continue;
                            }
                        }
                    }
                    end_idx -= 1;
                }

                if (chunks.items.len > 0) {
                    // Emit preheader computations in forward order (`chunks` was collected from high `end_idx` to low)
                    var ci = chunks.items.len;
                    while (ci > 0) {
                        ci -= 1;
                        const ch = chunks.items[ci];
                        out.appendSlice(arena, lp.body.items[ch.start..ch.end]) catch return error.OutOfMemory;
                        out.append(arena, .{ .local_set = ch.scratch_local }) catch return error.OutOfMemory;
                    }

                    // Rewrite `lp.body` replacing each `[ch.start..ch.end)` with `.local_get = ch.scratch_local`
                    var new_lp_body: InstrList = .empty;
                    new_lp_body.ensureTotalCapacity(arena, lp.body.items.len) catch return error.OutOfMemory;
                    var cursor: usize = 0;
                    var ri = chunks.items.len;
                    while (ri > 0) {
                        ri -= 1;
                        const ch = chunks.items[ri];
                        new_lp_body.appendSliceAssumeCapacity(lp.body.items[cursor..ch.start]);
                        new_lp_body.appendAssumeCapacity(.{ .local_get = ch.scratch_local });
                        cursor = ch.end;
                    }
                    new_lp_body.appendSliceAssumeCapacity(lp.body.items[cursor..]);
                    lp.body = new_lp_body;
                    changed = true;
                }

                out.append(arena, .{ .loop = try create(arena, lp) }) catch return error.OutOfMemory;
            },
            else => {
                out.append(arena, inst) catch return error.OutOfMemory;
            },
        }
    }

    list.* = out;
    return changed;
}

fn hoistLoopInvariantCode(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    root_list: *InstrList,
    optimize_mode: OptimizeMode,
    is_64: bool,
) Error!bool {
    _ = optimize_mode;
    var non_escaping_fp: ?u32 = null;
    if (detectShadowStackFrame(root_list.items, is_64)) |frame| {
        const body_slice = root_list.items[frame.body_start..frame.body_end];
        if (checkFpNeverEscapesToCallOrMem(body_slice, frame.fp, frame.has_epilogue)) {
            non_escaping_fp = frame.fp;
        }
    }
    return hoistLoopInvariantInBlock(arena, module, func, root_list, non_escaping_fp);
}

fn isPropagatableInstr(inst: Instr) bool {
    return switch (inst) {
        .i32_const, .i64_const, .ref_func, .local_get => true,
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x43, 0x44, 0xd0 => true,
            else => false,
        },
        else => false,
    };
}

fn isLargeConstantInstr(inst: Instr) bool {
    return switch (inst) {
        .i32_const => |v| v < -64 or v > 63,
        .i64_const => |v| v < -64 or v > 63,
        .raw => |r| r.len > 0 and (r[0] == 0x43 or r[0] == 0x44),
        else => false,
    };
}

fn invalidateLocal(bindings: *std.AutoHashMapUnmanaged(u32, Instr), local_idx: u32) void {
    _ = bindings.remove(local_idx);
    while (true) {
        var victim: ?u32 = null;
        var it = bindings.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .local_get and entry.value_ptr.local_get == local_idx) {
                victim = entry.key_ptr.*;
                break;
            }
        }
        if (victim) |k| {
            _ = bindings.remove(k);
        } else {
            break;
        }
    }
}

fn collectModifiedLocals(
    list: *const InstrList,
    arena: std.mem.Allocator,
    modified: *std.AutoHashMapUnmanaged(u32, void),
) Error!void {
    for (list.items) |inst| {
        switch (inst) {
            .local_set => |x| modified.put(arena, x, {}) catch return error.OutOfMemory,
            .local_tee => |x| modified.put(arena, x, {}) catch return error.OutOfMemory,
            .block => |b| try collectModifiedLocals(&b.body, arena, modified),
            .loop => |l| try collectModifiedLocals(&l.body, arena, modified),
            .if_ => |i| {
                try collectModifiedLocals(&i.then_body, arena, modified);
                if (i.has_else) try collectModifiedLocals(&i.else_body, arena, modified);
            },
            else => {},
        }
    }
}

fn simplifyLocalsBlock(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    list: *InstrList,
    bindings: *std.AutoHashMapUnmanaged(u32, Instr),
    local_last_mod: []u32,
    mod_seq: *u32,
    optimize_mode: OptimizeMode,
    initial_reads: []const u32,
) Error!bool {
    var changed = false;
    var out = try newInstrList(arena, list.items.len);

    for (list.items) |inst| {
        switch (inst) {
            .local_get => |idx| {
                if (out.items.len > 0 and out.items[out.items.len - 1] == .local_set and out.items[out.items.len - 1].local_set == idx) {
                    if (bindings.get(idx)) |repl| {
                        out.append(arena, repl) catch return error.OutOfMemory;
                        changed = true;
                        continue;
                    } else {
                        out.items[out.items.len - 1] = .{ .local_tee = idx };
                        changed = true;
                        continue;
                    }
                }
                if (bindings.get(idx)) |repl| {
                    out.append(arena, repl) catch return error.OutOfMemory;
                    changed = true;
                    continue;
                }
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            },
            .local_set => |x| {
                mod_seq.* += 1;
                if (x < local_last_mod.len) local_last_mod[x] = mod_seq.*;
                if (out.items.len > 0 and out.items[out.items.len - 1] == .local_get and out.items[out.items.len - 1].local_get == x) {
                    _ = out.pop();
                    changed = true;
                    continue;
                }
                var k: usize = 0;
                while (k < out.items.len and out.items[out.items.len - 1 - k] == .local_set) : (k += 1) {}
                var producer: ?Instr = null;
                if (out.items.len >= 2 * k + 1) {
                    var all_prop = true;
                    for (out.items[out.items.len - 2 * k - 1 .. out.items.len - k]) |item| {
                        if (!isPropagatableInstr(item)) {
                            all_prop = false;
                            break;
                        }
                    }
                    if (all_prop) {
                        const cand = out.items[out.items.len - 2 * k - 1];
                        var valid = true;
                        if (cand == .local_get) {
                            const src = cand.local_get;
                            if (src == x) {
                                valid = false;
                            } else {
                                for (out.items[out.items.len - k ..]) |set_item| {
                                    if (set_item.local_set == src) {
                                        valid = false;
                                        break;
                                    }
                                }
                            }
                        }
                        if (valid) producer = cand;
                    }
                }
                invalidateLocal(bindings, x);
                if (producer) |prod| {
                    const reads = if (x < initial_reads.len) initial_reads[x] else 0;
                    const allow_bind = !(optimize_mode == .small and
                        isLargeConstantInstr(prod) and
                        reads > 1);
                    if (allow_bind) {
                        bindings.put(gpa, x, prod) catch return error.OutOfMemory;
                    }
                }
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            },
            .local_tee => |x| {
                mod_seq.* += 1;
                if (x < local_last_mod.len) local_last_mod[x] = mod_seq.*;
                if (out.items.len > 0 and out.items[out.items.len - 1] == .local_get and out.items[out.items.len - 1].local_get == x) {
                    changed = true;
                    continue;
                }
                invalidateLocal(bindings, x);
                if (out.items.len > 0 and isPropagatableInstr(out.items[out.items.len - 1])) {
                    const prev = out.items[out.items.len - 1];
                    const reads = if (x < initial_reads.len) initial_reads[x] else 0;
                    const ok = switch (prev) {
                        .local_get => |src| src != x,
                        else => !(optimize_mode == .small and
                            isLargeConstantInstr(prev) and
                            reads > 1),
                    };
                    if (ok) {
                        bindings.put(gpa, x, prev) catch return error.OutOfMemory;
                    }
                }
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            },
            .block => |b_in| {
                var b = b_in.*;
                var blk_bindings: std.AutoHashMapUnmanaged(u32, Instr) = if (bindings.count() > 0)
                    bindings.clone(gpa) catch return error.OutOfMemory
                else
                    .empty;
                defer blk_bindings.deinit(gpa);
                const entry_seq = mod_seq.*;
                if (try simplifyLocalsBlock(gpa, arena, &b.body, &blk_bindings, local_last_mod, mod_seq, optimize_mode, initial_reads)) changed = true;
                if (bindings.count() > 0 and mod_seq.* > entry_seq) {
                    invalidateBindingsModifiedSince(bindings, local_last_mod, entry_seq);
                }
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
                continue;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                const entry_seq = mod_seq.*;
                {
                    var then_bindings: std.AutoHashMapUnmanaged(u32, Instr) = if (bindings.count() > 0)
                        bindings.clone(gpa) catch return error.OutOfMemory
                    else
                        .empty;
                    defer then_bindings.deinit(gpa);
                    if (try simplifyLocalsBlock(gpa, arena, &if_inst.then_body, &then_bindings, local_last_mod, mod_seq, optimize_mode, initial_reads)) changed = true;
                }
                if (if_inst.has_else) {
                    var else_bindings: std.AutoHashMapUnmanaged(u32, Instr) = if (bindings.count() > 0)
                        bindings.clone(gpa) catch return error.OutOfMemory
                    else
                        .empty;
                    defer else_bindings.deinit(gpa);
                    if (try simplifyLocalsBlock(gpa, arena, &if_inst.else_body, &else_bindings, local_last_mod, mod_seq, optimize_mode, initial_reads)) changed = true;
                }
                if (bindings.count() > 0 and mod_seq.* > entry_seq) {
                    invalidateBindingsModifiedSince(bindings, local_last_mod, entry_seq);
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
                continue;
            },
            .loop => |lp_in| {
                var lp = lp_in.*;
                if (bindings.count() > 0) {
                    var modified: std.AutoHashMapUnmanaged(u32, void) = .empty;
                    defer modified.deinit(gpa);
                    try collectModifiedLocals(&lp.body, gpa, &modified);
                    var mod_it = modified.keyIterator();
                    while (mod_it.next()) |k| {
                        invalidateLocal(bindings, k.*);
                        if (bindings.count() == 0) break;
                    }
                }
                var lp_bindings: std.AutoHashMapUnmanaged(u32, Instr) = if (bindings.count() > 0)
                    bindings.clone(gpa) catch return error.OutOfMemory
                else
                    .empty;
                defer lp_bindings.deinit(gpa);
                if (try simplifyLocalsBlock(gpa, arena, &lp.body, &lp_bindings, local_last_mod, mod_seq, optimize_mode, initial_reads)) changed = true;
                out.append(arena, .{ .loop = try create(arena, lp) }) catch return error.OutOfMemory;
                continue;
            },
            .raw => |r| {
                if (r.len == 1 and r[0] == 0x1a and out.items.len > 0 and out.items[out.items.len - 1] == .local_tee) {
                    const x = out.items[out.items.len - 1].local_tee;
                    out.items[out.items.len - 1] = .{ .local_set = x };
                    changed = true;
                    continue;
                }
                out.append(arena, inst) catch return error.OutOfMemory;
                continue;
            },
            else => {
                out.append(arena, inst) catch return error.OutOfMemory;
                if (inst.isUnconditionalTransfer()) {
                    bindings.clearRetainingCapacity();
                }
                continue;
            },
        }
    }

    list.* = out;
    return changed;
}

fn invalidateBindingsModifiedSince(
    bindings: *std.AutoHashMapUnmanaged(u32, Instr),
    local_last_mod: []const u32,
    entry_seq: u32,
) void {
    var rm_buf: [64]u32 = undefined;
    while (true) {
        var rm_len: usize = 0;
        var it = bindings.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            const k_mod = k >= local_last_mod.len or local_last_mod[k] > entry_seq;
            const v_mod = v == .local_get and (v.local_get >= local_last_mod.len or local_last_mod[v.local_get] > entry_seq);
            if (k_mod or v_mod) {
                rm_buf[rm_len] = k;
                rm_len += 1;
                if (rm_len == rm_buf.len) break;
            }
        }
        for (rm_buf[0..rm_len]) |k| {
            _ = bindings.remove(k);
        }
        if (rm_len < rm_buf.len) break;
    }
}

fn isPureUnaryNumericOp(op: u8) bool {
    return switch (op) {
        0x45, 0x50, 0x67, 0x68, 0x69, 0x79, 0x7a, 0x7b => true,
        0x8b...0x91, 0x99...0x9f => true,
        0xa7, 0xac, 0xad, 0xb2...0xbb, 0xbc...0xc4 => true,
        else => false,
    };
}

fn isPureBinaryNumericOp(op: u8) bool {
    return switch (op) {
        0x46...0x4f, 0x51...0x66 => true,
        0x6a...0x6c, 0x71...0x78, 0x7c...0x7e, 0x83...0x8a => true,
        0x92...0x98, 0xa0...0xa6 => true,
        else => false,
    };
}

fn isPureNonTrappingInstr(inst: Instr) bool {
    return switch (inst) {
        .local_get, .i32_const, .i64_const, .ref_func => true,
        .numeric_op => |op| isPureUnaryNumericOp(op) or isPureBinaryNumericOp(op),
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x1b, 0x23, 0x43, 0x44, 0xd0 => true,
            else => false,
        },
        else => false,
    };
}

fn tryPopPureSingleValueExpr(out: *InstrList) bool {
    const start = findPrevSingleValueExprStart(out.items, out.items.len) orelse return false;
    for (out.items[start..]) |item| {
        if (!isPureNonTrappingInstr(item)) return false;
    }
    out.items.len = start;
    return true;
}

const LiveBits = [32]u64;
const max_structured_liveness_locals: usize = 2048;

fn liveWordCount(total_locals: usize) usize {
    return (total_locals + 63) >> 6;
}

fn liveBitTest(bits: LiveBits, idx: u32) bool {
    return (bits[idx >> 6] & (@as(u64, 1) << @as(u6, @intCast(idx & 63)))) != 0;
}

fn liveBitSet(bits: *LiveBits, idx: u32) void {
    bits[idx >> 6] |= (@as(u64, 1) << @as(u6, @intCast(idx & 63)));
}

fn liveBitClear(bits: *LiveBits, idx: u32) void {
    bits[idx >> 6] &= ~(@as(u64, 1) << @as(u6, @intCast(idx & 63)));
}

fn liveBitsZero(bits: *LiveBits, words: usize) void {
    @memset(bits[0..words], 0);
}

fn liveBitsCopy(dst: *LiveBits, src: *const LiveBits, words: usize) void {
    @memcpy(dst[0..words], src[0..words]);
}

fn liveBitsOrInPlace(dst: *LiveBits, src: *const LiveBits, words: usize) void {
    for (0..words) |k| dst[k] |= src[k];
}

fn liveBitsSetAll(out: *LiveBits, total_locals: usize, words: usize) void {
    const full_words = total_locals >> 6;
    for (0..full_words) |k| out[k] = std.math.maxInt(u64);
    const rem = total_locals & 63;
    if (rem > 0) {
        out[full_words] = (@as(u64, 1) << @as(u6, @intCast(rem))) - 1;
        if (full_words + 1 < words) @memset(out[full_words + 1 .. words], 0);
    } else if (full_words < words) {
        @memset(out[full_words..words], 0);
    }
}

fn eliminateDeadLocalsStructured(
    arena: std.mem.Allocator,
    targets: *std.ArrayListUnmanaged(LiveBits),
    list: *InstrList,
    live: *LiveBits,
    total_locals: usize,
    dry_run: bool,
    loop_depth: u32,
) Error!bool {
    const words = liveWordCount(total_locals);
    var changed = false;
    var i: usize = list.items.len;
    while (i > 0) {
        i -= 1;
        switch (list.items[i]) {
            .unreachable_, .return_, .return_call, .return_call_indirect => {
                liveBitsZero(live, words);
            },
            .br => |d| {
                if (d >= targets.items.len) {
                    liveBitsZero(live, words);
                } else {
                    liveBitsCopy(live, &targets.items[targets.items.len - 1 - d], words);
                }
            },
            .br_if => |d| {
                if (d < targets.items.len) {
                    liveBitsOrInPlace(live, &targets.items[targets.items.len - 1 - d], words);
                }
            },
            .br_table => |tgts| {
                liveBitsZero(live, words);
                for (tgts) |d| {
                    if (d < targets.items.len) {
                        liveBitsOrInPlace(live, &targets.items[targets.items.len - 1 - d], words);
                    }
                }
            },
            .local_get => |x| {
                if (x < total_locals) liveBitSet(live, x);
            },
            .local_set => |x| {
                if (x < total_locals) {
                    if (!dry_run and !liveBitTest(live.*, x)) {
                        list.items[i] = .{ .local_set = types.invalid_index };
                        changed = true;
                    }
                    liveBitClear(live, x);
                }
            },
            .local_tee => |x| {
                if (x < total_locals) {
                    if (!dry_run and !liveBitTest(live.*, x)) {
                        list.items[i] = .nop;
                        changed = true;
                    }
                    liveBitClear(live, x);
                }
            },
            .block => |b| {
                const slot = targets.addOne(arena) catch return error.OutOfMemory;
                liveBitsCopy(slot, live, words);
                if (try eliminateDeadLocalsStructured(arena, targets, &b.body, live, total_locals, dry_run, loop_depth)) {
                    changed = true;
                }
                _ = targets.pop();
            },
            .if_ => |if_inst| {
                var after_if: LiveBits = undefined;
                liveBitsCopy(&after_if, live, words);
                const slot = targets.addOne(arena) catch return error.OutOfMemory;
                liveBitsCopy(slot, &after_if, words);
                var then_live: LiveBits = undefined;
                liveBitsCopy(&then_live, &after_if, words);
                if (try eliminateDeadLocalsStructured(arena, targets, &if_inst.then_body, &then_live, total_locals, dry_run, loop_depth)) {
                    changed = true;
                }
                var else_live: LiveBits = undefined;
                liveBitsCopy(&else_live, &after_if, words);
                if (if_inst.has_else) {
                    if (try eliminateDeadLocalsStructured(arena, targets, &if_inst.else_body, &else_live, total_locals, dry_run, loop_depth)) {
                        changed = true;
                    }
                }
                _ = targets.pop();
                liveBitsCopy(live, &then_live, words);
                liveBitsOrInPlace(live, &else_live, words);
            },
            .loop => |l| {
                var after_loop: LiveBits = undefined;
                liveBitsCopy(&after_loop, live, words);
                var loop_in: LiveBits = undefined;
                liveBitsZero(&loop_in, words);
                if (loop_depth >= 4) {
                    liveBitsSetAll(&loop_in, total_locals, words);
                } else {
                    var converged = false;
                    for (0..6) |_| {
                        const slot = targets.addOne(arena) catch return error.OutOfMemory;
                        liveBitsCopy(slot, &loop_in, words);
                        var cur: LiveBits = undefined;
                        liveBitsCopy(&cur, &after_loop, words);
                        _ = try eliminateDeadLocalsStructured(arena, targets, &l.body, &cur, total_locals, true, loop_depth + 1);
                        _ = targets.pop();
                        var grew = false;
                        for (0..words) |k| {
                            const next_w = loop_in[k] | cur[k];
                            if (next_w != loop_in[k]) {
                                loop_in[k] = next_w;
                                grew = true;
                            }
                        }
                        if (!grew) {
                            converged = true;
                            break;
                        }
                    }
                    if (!converged) liveBitsSetAll(&loop_in, total_locals, words);
                }
                const slot = targets.addOne(arena) catch return error.OutOfMemory;
                liveBitsCopy(slot, &loop_in, words);
                var cur: LiveBits = undefined;
                liveBitsCopy(&cur, &after_loop, words);
                if (try eliminateDeadLocalsStructured(arena, targets, &l.body, &cur, total_locals, dry_run, loop_depth + 1)) {
                    changed = true;
                }
                _ = targets.pop();
                liveBitsCopy(live, &cur, words);
            },
            else => {},
        }
    }
    return changed;
}

fn eliminateOverwrittenLocalStores(
    state_buf: []u8,
    list: *InstrList,
    is_root: bool,
) bool {
    var changed = false;
    var exit_below = is_root;
    // Use generation stamps in `state_buf`? No, a single `[]u8` bitmask (`1` = live, `2` = overwritten)
    // cleared only on control-flow resets is tiny and avoids hash maps entirely; reset via `@memset`.
    @memset(state_buf, 0);

    var i: usize = list.items.len;
    while (i > 0) {
        i -= 1;
        switch (list.items[i]) {
            .unreachable_, .return_, .return_call, .return_call_indirect => {
                exit_below = true;
                @memset(state_buf, 0);
            },
            .br, .br_if, .br_table => {
                exit_below = false;
                @memset(state_buf, 0);
            },
            .block => |b| {
                if (eliminateOverwrittenLocalStores(state_buf, &b.body, false)) changed = true;
                exit_below = false;
                @memset(state_buf, 0);
            },
            .loop => |l| {
                if (eliminateOverwrittenLocalStores(state_buf, &l.body, false)) changed = true;
                exit_below = false;
                @memset(state_buf, 0);
            },
            .if_ => |if_inst| {
                if (eliminateOverwrittenLocalStores(state_buf, &if_inst.then_body, false)) changed = true;
                if (if_inst.has_else and eliminateOverwrittenLocalStores(state_buf, &if_inst.else_body, false)) changed = true;
                exit_below = false;
                @memset(state_buf, 0);
            },
            .local_get => |x| {
                if (x < state_buf.len) {
                    if (exit_below) {
                        state_buf[x] = 1;
                    } else {
                        state_buf[x] = 0;
                    }
                }
            },
            .local_set => |x| {
                if (x < state_buf.len) {
                    const is_dead = if (exit_below) state_buf[x] == 0 else state_buf[x] == 2;
                    if (is_dead) {
                        list.items[i] = .{ .local_set = types.invalid_index };
                        changed = true;
                    }
                    state_buf[x] = if (exit_below) 0 else 2;
                }
            },
            .local_tee => |x| {
                if (x < state_buf.len) {
                    const is_dead = if (exit_below) state_buf[x] == 0 else state_buf[x] == 2;
                    if (is_dead) {
                        list.items[i] = .nop;
                        changed = true;
                    }
                    state_buf[x] = if (exit_below) 0 else 2;
                }
            },
            else => {},
        }
    }

    return changed;
}

fn eliminateDeadLocalStores(
    arena: std.mem.Allocator,
    list: *InstrList,
    read_counts: []const u32,
) Error!bool {
    var changed = false;
    var out = try newInstrList(arena, list.items.len);

    for (list.items) |inst| {
        switch (inst) {
            .nop => {
                changed = true;
                continue;
            },
            .local_tee => |x| {
                const reads = if (x < read_counts.len) read_counts[x] else 0;
                if (reads == 0) {
                    changed = true;
                    continue;
                }
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .local_set => |x| {
                const reads = if (x < read_counts.len) read_counts[x] else 0;
                if (x == types.invalid_index or reads == 0) {
                    if (!tryPopPureSingleValueExpr(&out)) {
                        out.append(arena, .{ .raw = &[_]u8{0x1a} }) catch return error.OutOfMemory;
                    }
                    changed = true;
                    continue;
                }
                out.append(arena, inst) catch return error.OutOfMemory;
            },
            .block => |b_in| {
                var b = b_in.*;
                if (try eliminateDeadLocalStores(arena, &b.body, read_counts)) changed = true;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                if (try eliminateDeadLocalStores(arena, &l.body, read_counts)) changed = true;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                if (try eliminateDeadLocalStores(arena, &if_inst.then_body, read_counts)) changed = true;
                if (if_inst.has_else and try eliminateDeadLocalStores(arena, &if_inst.else_body, read_counts)) changed = true;
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
            },
            else => {
                out.append(arena, inst) catch return error.OutOfMemory;
            },
        }
    }

    list.* = out;
    return changed;
}

fn findPrevSingleValueExprStart(slice: []const Instr, end_pos: usize) ?usize {
    if (end_pos == 0) return null;
    var needed: isize = 1;
    var pos: usize = end_pos;
    while (pos > 0) {
        pos -= 1;
        if (pos < end_pos - 1 and slice[pos] == .nop) continue;
        const eff = valExprStackEffect(slice[pos], null) orelse return null;
        if (eff.pushes == 0) return null;
        needed = needed - eff.pushes + eff.pops;
        if (needed == 0) return pos;
    }
    return null;
}

fn sliceReferencesLocal(slice: []const Instr, local_idx: u32) bool {
    for (slice) |inst| {
        switch (inst) {
            .local_get, .local_set, .local_tee => |idx| if (idx == local_idx) return true,
            .block => |b| if (sliceReferencesLocal(b.body.items, local_idx)) return true,
            .loop => |l| if (sliceReferencesLocal(l.body.items, local_idx)) return true,
            .if_ => |i| {
                if (sliceReferencesLocal(i.then_body.items, local_idx)) return true;
                if (i.has_else and sliceReferencesLocal(i.else_body.items, local_idx)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn unstackMultiParamLocalSets(arena: std.mem.Allocator, list: *InstrList) Error!bool {
    var changed = false;
    var out = try newInstrList(arena, list.items.len);

    var i: usize = 0;
    while (i < list.items.len) {
        switch (list.items[i]) {
            .block => |b_in| {
                var b = b_in.*;
                if (try unstackMultiParamLocalSets(arena, &b.body)) changed = true;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .loop => |l_in| {
                var l = l_in.*;
                if (try unstackMultiParamLocalSets(arena, &l.body)) changed = true;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                if (try unstackMultiParamLocalSets(arena, &if_inst.then_body)) changed = true;
                if (if_inst.has_else and try unstackMultiParamLocalSets(arena, &if_inst.else_body)) changed = true;
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
                i += 1;
                continue;
            },
            .local_set => {
                var k: usize = 1;
                while (k < 8 and i + k < list.items.len and list.items[i + k] == .local_set) : (k += 1) {}
                if (k >= 2) {
                    const sets = list.items[i .. i + k];
                    var distinct = true;
                    for (sets, 0..) |s1, idx1| {
                        for (sets[idx1 + 1 ..]) |s2| {
                            if (s1.local_set == s2.local_set) {
                                distinct = false;
                                break;
                            }
                        }
                        if (!distinct) break;
                    }
                    if (distinct) {
                        var expr_starts: [8]usize = undefined;
                        var expr_ends: [8]usize = undefined;
                        var matched_all = true;
                        for (0..k) |s| {
                            const e = k - 1 - s;
                            const end_pos = if (s == 0) out.items.len else expr_starts[e + 1];
                            const start_pos = findPrevSingleValueExprStart(out.items, end_pos) orelse {
                                matched_all = false;
                                break;
                            };
                            expr_starts[e] = start_pos;
                            expr_ends[e] = end_pos;
                        }
                        if (matched_all) {
                            var safe = true;
                            for (0..k - 1) |e| {
                                const target_local = sets[k - 1 - e].local_set;
                                if (sliceReferencesLocal(out.items[expr_starts[e + 1]..expr_ends[k - 1]], target_local)) {
                                    safe = false;
                                    break;
                                }
                            }
                            if (safe) {
                                const base_start = expr_starts[0];
                                const saved = try arena.dupe(Instr, out.items[base_start..expr_ends[k - 1]]);
                                out.items.len = base_start;
                                for (0..k) |e| {
                                    const rel_start = expr_starts[e] - base_start;
                                    const rel_end = expr_ends[e] - base_start;
                                    out.appendSlice(arena, saved[rel_start..rel_end]) catch return error.OutOfMemory;
                                    out.append(arena, sets[k - 1 - e]) catch return error.OutOfMemory;
                                }
                                changed = true;
                                i += k;
                                continue;
                            }
                        }
                    }
                }
            },
            else => {},
        }
        out.append(arena, list.items[i]) catch return error.OutOfMemory;
        i += 1;
    }

    list.* = out;
    return changed;
}

fn replaceNeverWrittenLocalsInSlice(
    slice: []Instr,
    param_count: u32,
    write_counts: []const u32,
    local_types: []const types.ValType,
) bool {
    var changed = false;
    for (slice) |*inst| {
        switch (inst.*) {
            .local_get => |lidx| {
                if (lidx >= param_count) {
                    const slot = lidx - param_count;
                    if (slot < local_types.len and lidx < write_counts.len and write_counts[lidx] == 0) {
                        switch (local_types[slot]) {
                            .i32 => {
                                inst.* = .{ .i32_const = 0 };
                                changed = true;
                            },
                            .i64 => {
                                inst.* = .{ .i64_const = 0 };
                                changed = true;
                            },
                            else => {},
                        }
                    }
                }
            },
            .block => |b| {
                if (replaceNeverWrittenLocalsInSlice(b.body.items, param_count, write_counts, local_types)) changed = true;
            },
            .loop => |l| {
                if (replaceNeverWrittenLocalsInSlice(l.body.items, param_count, write_counts, local_types)) changed = true;
            },
            .if_ => |i| {
                if (replaceNeverWrittenLocalsInSlice(i.then_body.items, param_count, write_counts, local_types)) changed = true;
                if (i.has_else and replaceNeverWrittenLocalsInSlice(i.else_body.items, param_count, write_counts, local_types)) changed = true;
            },
            else => {},
        }
    }
    return changed;
}

fn simplifyLocals(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *const Mod.Func,
    root_list: *InstrList,
    optimize_mode: OptimizeMode,
) Error!bool {
    var changed = try unstackMultiParamLocalSets(arena, root_list);
    const param_count: usize = if (getFuncSignature(module, func)) |sig| sig.params.len else 0;
    const total_locals: usize = param_count + func.local_types.items.len;

    if (func.local_types.items.len > 0) {
        const write_counts = gpa.alloc(u32, total_locals) catch return error.OutOfMemory;
        defer gpa.free(write_counts);
        @memset(write_counts, 0);
        countLocalWritesInSlice(root_list.items, write_counts);
        if (replaceNeverWrittenLocalsInSlice(root_list.items, @intCast(param_count), write_counts, func.local_types.items)) {
            changed = true;
        }
    }

    const read_counts: []u32 = if (total_locals > 0) gpa.alloc(u32, total_locals) catch return error.OutOfMemory else &.{};
    defer if (total_locals > 0) gpa.free(read_counts);
    if (optimize_mode == .small and total_locals > 0) {
        @memset(read_counts, 0);
        countLocalReadsInSlice(root_list.items, read_counts);
    }

    const local_last_mod: []u32 = if (total_locals > 0) gpa.alloc(u32, total_locals) catch return error.OutOfMemory else &.{};
    defer if (total_locals > 0) gpa.free(local_last_mod);
    if (total_locals > 0) @memset(local_last_mod, 0);

    var mod_seq: u32 = 0;
    var bindings: std.AutoHashMapUnmanaged(u32, Instr) = .empty;
    defer bindings.deinit(gpa);
    if (try simplifyLocalsBlock(gpa, arena, root_list, &bindings, local_last_mod, &mod_seq, optimize_mode, read_counts)) changed = true;

    const state_buf: []u8 = if (total_locals > max_structured_liveness_locals) gpa.alloc(u8, total_locals) catch return error.OutOfMemory else &.{};
    defer if (total_locals > max_structured_liveness_locals) gpa.free(state_buf);
    var liveness_targets: std.ArrayListUnmanaged(LiveBits) = .empty;
    defer liveness_targets.deinit(gpa);

    while (true) {
        var step_changed = false;
        if (total_locals > 0) {
            if (total_locals <= max_structured_liveness_locals) {
                liveness_targets.clearRetainingCapacity();
                var live_out: LiveBits = @splat(0);
                if (try eliminateDeadLocalsStructured(gpa, &liveness_targets, root_list, &live_out, total_locals, false, 0)) {
                    step_changed = true;
                }
            } else if (eliminateOverwrittenLocalStores(state_buf, root_list, true)) {
                step_changed = true;
            }
            @memset(read_counts, 0);
            countLocalReadsInSlice(root_list.items, read_counts);
        }
        if (try eliminateDeadLocalStores(arena, root_list, read_counts)) step_changed = true;
        if (step_changed) {
            changed = true;
        } else {
            break;
        }
    }

    return changed;
}

fn markUsedLocals(list: *const InstrList, param_count: u32, used: []bool) void {
    for (list.items) |inst| {
        switch (inst) {
            .local_get, .local_set, .local_tee => |idx| {
                if (idx >= param_count and idx - param_count < used.len) {
                    used[idx - param_count] = true;
                }
            },
            .block => |b| markUsedLocals(&b.body, param_count, used),
            .loop => |l| markUsedLocals(&l.body, param_count, used),
            .if_ => |i| {
                markUsedLocals(&i.then_body, param_count, used);
                if (i.has_else) markUsedLocals(&i.else_body, param_count, used);
            },
            else => {},
        }
    }
}

fn rewriteLocalIndices(list: *InstrList, param_count: u32, remap: []const u32) void {
    for (list.items) |*inst| {
        switch (inst.*) {
            .local_get => |*idx| if (idx.* >= param_count and idx.* - param_count < remap.len) {
                idx.* = remap[idx.* - param_count];
            },
            .local_set => |*idx| if (idx.* >= param_count and idx.* - param_count < remap.len) {
                idx.* = remap[idx.* - param_count];
            },
            .local_tee => |*idx| if (idx.* >= param_count and idx.* - param_count < remap.len) {
                idx.* = remap[idx.* - param_count];
            },
            .block => |b| rewriteLocalIndices(&b.body, param_count, remap),
            .loop => |l| rewriteLocalIndices(&l.body, param_count, remap),
            .if_ => |i| {
                rewriteLocalIndices(&i.then_body, param_count, remap);
                if (i.has_else) rewriteLocalIndices(&i.else_body, param_count, remap);
            },
            else => {},
        }
    }
}

const LocalLiveInfo = struct {
    uses: u32 = 0,
    min_pos: u32 = std.math.maxInt(u32),
    max_pos: u32 = 0,
    first_write_pos: u32 = std.math.maxInt(u32),
    first_write_scope: u32 = std.math.maxInt(u32),
    all_reads_dominated: bool = true,
};

const LoopSpan = struct {
    start: u32,
    end: u32,
};

fn collectLocalLiveInfo(
    arena: std.mem.Allocator,
    list: *const InstrList,
    param_count: u32,
    info: []LocalLiveInfo,
    loops: *std.ArrayListUnmanaged(LoopSpan),
    scope_active: *std.ArrayListUnmanaged(bool),
    pos: *u32,
    cur_scope: u32,
) std.mem.Allocator.Error!void {
    for (list.items) |inst| {
        const cur_pos = pos.*;
        pos.* += 1;
        switch (inst) {
            .local_set, .local_tee => |idx| {
                if (idx >= param_count and idx - param_count < info.len) {
                    const l = &info[idx - param_count];
                    l.uses +|= 1;
                    if (cur_pos < l.min_pos) l.min_pos = cur_pos;
                    if (cur_pos > l.max_pos) l.max_pos = cur_pos;
                    if (l.first_write_pos == std.math.maxInt(u32)) {
                        l.first_write_pos = cur_pos;
                        l.first_write_scope = cur_scope;
                    }
                }
            },
            .local_get => |idx| {
                if (idx >= param_count and idx - param_count < info.len) {
                    const l = &info[idx - param_count];
                    l.uses +|= 1;
                    if (cur_pos < l.min_pos) l.min_pos = cur_pos;
                    if (cur_pos > l.max_pos) l.max_pos = cur_pos;
                    if (l.first_write_pos == std.math.maxInt(u32) or
                        cur_pos <= l.first_write_pos or
                        !scope_active.items[l.first_write_scope])
                    {
                        l.all_reads_dominated = false;
                    }
                }
            },
            .block => |b| {
                const sub_scope: u32 = @intCast(scope_active.items.len);
                try scope_active.append(arena, true);
                try collectLocalLiveInfo(arena, &b.body, param_count, info, loops, scope_active, pos, sub_scope);
                scope_active.items[sub_scope] = false;
                pos.* += 1; // end
            },
            .loop => |l| {
                const loop_start = cur_pos;
                const loop_idx = loops.items.len;
                try loops.append(arena, .{ .start = loop_start, .end = loop_start });
                const sub_scope: u32 = @intCast(scope_active.items.len);
                try scope_active.append(arena, true);
                try collectLocalLiveInfo(arena, &l.body, param_count, info, loops, scope_active, pos, sub_scope);
                scope_active.items[sub_scope] = false;
                loops.items[loop_idx].end = pos.*;
                pos.* += 1; // end
            },
            .if_ => |i| {
                const then_scope: u32 = @intCast(scope_active.items.len);
                try scope_active.append(arena, true);
                try collectLocalLiveInfo(arena, &i.then_body, param_count, info, loops, scope_active, pos, then_scope);
                scope_active.items[then_scope] = false;
                pos.* += 1; // else/end
                if (i.has_else) {
                    const else_scope: u32 = @intCast(scope_active.items.len);
                    try scope_active.append(arena, true);
                    try collectLocalLiveInfo(arena, &i.else_body, param_count, info, loops, scope_active, pos, else_scope);
                    scope_active.items[else_scope] = false;
                    pos.* += 1; // end
                }
            },
            else => {},
        }
    }
}

fn colorableValTypeBucket(vt: types.ValType) ?usize {
    return switch (vt) {
        .i32 => 0,
        .i64 => 1,
        .f32 => 2,
        .f64 => 3,
        .v128 => 4,
        else => null,
    };
}

fn valTypeSortOrder(vt: types.ValType) u8 {
    return switch (vt) {
        .i32 => 0,
        .i64 => 1,
        .f32 => 2,
        .f64 => 3,
        .v128 => 4,
        .funcref => 5,
        .externref => 6,
        else => 7,
    };
}

fn compactLocals(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    func: *Mod.Func,
    root_list: *InstrList,
    is_64: bool,
) std.mem.Allocator.Error!bool {
    const num_locals = func.local_types.items.len;
    if (num_locals == 0) return false;

    const sig = getFuncSignature(module, func) orelse return false;
    const param_count: u32 = @intCast(sig.params.len);
    const has_type_idxs = func.local_type_idxs.items.len == num_locals;

    // Preserve shadow-stack `fp` and `sp_save` as dedicated colors so live-interval
    // reuse in Round 0 cannot emit `local.set fp`, which would otherwise disable
    // post-inline SROA, derived-pointer folding, and memory forwarding.
    const frame_opt = detectShadowStackFrame(root_list.items, is_64);
    const reserved_fp: ?u32 = if (frame_opt) |f| f.fp else null;
    const reserved_sp: ?u32 = if (frame_opt) |f| f.sp_save else null;

    const info = try arena.alloc(LocalLiveInfo, num_locals);
    @memset(info, .{});
    var loops: std.ArrayListUnmanaged(LoopSpan) = .empty;
    var scope_active: std.ArrayListUnmanaged(bool) = .empty;
    try scope_active.append(arena, true);
    var pos: u32 = 0;
    try collectLocalLiveInfo(arena, root_list, param_count, info, &loops, &scope_active, &pos, 0);

    const ColorEntry = struct {
        vt: types.ValType,
        type_idx: u32,
        uses: u32,
        end_pos: u32,
        first_orig: u32,
    };
    var colors: std.ArrayListUnmanaged(ColorEntry) = .empty;
    const local_to_color = try arena.alloc(u32, num_locals);
    @memset(local_to_color, types.invalid_index);

    const ColorCand = struct {
        slot: u32,
        bucket: usize,
        start: u32,
        end: u32,
    };
    var cands: std.ArrayListUnmanaged(ColorCand) = .empty;

    for (0..num_locals) |i| {
        if (info[i].uses == 0) continue;
        const local_idx = param_count + @as(u32, @intCast(i));
        const is_reserved_frame_local = (reserved_fp != null and local_idx == reserved_fp.?) or
            (reserved_sp != null and local_idx == reserved_sp.?);
        const vt = func.local_types.items[i];
        const tidx = if (has_type_idxs) func.local_type_idxs.items[i] else types.invalid_index;
        if (!is_reserved_frame_local and info[i].all_reads_dominated and tidx == types.invalid_index) {
            if (colorableValTypeBucket(vt)) |bucket| {
                const iv_start = info[i].min_pos;
                var iv_end = info[i].max_pos;
                for (loops.items) |lp| {
                    if (iv_start < lp.start and iv_end > lp.start) {
                        if (lp.end > iv_end) iv_end = lp.end;
                    }
                }
                try cands.append(arena, .{
                    .slot = @intCast(i),
                    .bucket = bucket,
                    .start = iv_start,
                    .end = iv_end,
                });
                continue;
            }
        }
        // Non-colorable local (may rely on zero-init or concrete ref type): dedicated color.
        const cid: u32 = @intCast(colors.items.len);
        try colors.append(arena, .{
            .vt = vt,
            .type_idx = tidx,
            .uses = info[i].uses,
            .end_pos = std.math.maxInt(u32),
            .first_orig = @intCast(i),
        });
        local_to_color[i] = cid;
    }

    // Greedy linear-scan coloring per ValType bucket on strictly write-before-read locals.
    std.mem.sort(ColorCand, cands.items, {}, struct {
        fn lessThan(_: void, a: ColorCand, b: ColorCand) bool {
            if (a.bucket != b.bucket) return a.bucket < b.bucket;
            if (a.start != b.start) return a.start < b.start;
            if (a.end != b.end) return a.end < b.end;
            return a.slot < b.slot;
        }
    }.lessThan);

    var bucket_colors: [5]std.ArrayListUnmanaged(u32) = @splat(.empty);
    for (cands.items) |cand| {
        var chosen: ?u32 = null;
        for (bucket_colors[cand.bucket].items) |cid| {
            if (colors.items[cid].end_pos < cand.start) {
                chosen = cid;
                break;
            }
        }
        if (chosen) |cid| {
            colors.items[cid].end_pos = cand.end;
            colors.items[cid].uses +|= info[cand.slot].uses;
            local_to_color[cand.slot] = cid;
        } else {
            const cid: u32 = @intCast(colors.items.len);
            try colors.append(arena, .{
                .vt = func.local_types.items[cand.slot],
                .type_idx = types.invalid_index,
                .uses = info[cand.slot].uses,
                .end_pos = cand.end,
                .first_orig = cand.slot,
            });
            try bucket_colors[cand.bucket].append(arena, cid);
            local_to_color[cand.slot] = cid;
        }
    }

    // Sort final colors by ValType bucket (keeps local decl RLE compact) and descending
    // reference frequency so the hottest locals receive 1-byte ULEB128 indices (< 128).
    const order = try arena.alloc(u32, colors.items.len);
    for (order, 0..) |*dst, idx| dst.* = @intCast(idx);
    const OrderCtx = struct {
        entries: []const ColorEntry,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            const ea = ctx.entries[a];
            const eb = ctx.entries[b];
            const oa = valTypeSortOrder(ea.vt);
            const ob = valTypeSortOrder(eb.vt);
            if (oa != ob) return oa < ob;
            if (ea.uses != eb.uses) return ea.uses > eb.uses;
            return ea.first_orig < eb.first_orig;
        }
    };
    std.mem.sort(u32, order, OrderCtx{ .entries = colors.items }, OrderCtx.lessThan);

    const color_to_new = try arena.alloc(u32, colors.items.len);
    for (order, 0..) |cid, new_pos| {
        color_to_new[cid] = param_count + @as(u32, @intCast(new_pos));
    }

    const remap = try arena.alloc(u32, num_locals);
    var any_change = colors.items.len != num_locals;
    for (0..num_locals) |i| {
        if (local_to_color[i] != types.invalid_index) {
            const new_idx = color_to_new[local_to_color[i]];
            remap[i] = new_idx;
            if (new_idx != param_count + @as(u32, @intCast(i))) any_change = true;
        } else {
            remap[i] = types.invalid_index;
        }
    }
    if (!any_change) return false;

    for (order, 0..) |cid, new_pos| {
        func.local_types.items[new_pos] = colors.items[cid].vt;
        if (has_type_idxs) {
            func.local_type_idxs.items[new_pos] = colors.items[cid].type_idx;
        }
    }
    func.local_types.shrinkRetainingCapacity(colors.items.len);
    if (has_type_idxs) {
        func.local_type_idxs.shrinkRetainingCapacity(colors.items.len);
    } else {
        func.local_type_idxs.clearRetainingCapacity();
    }

    rewriteLocalIndices(root_list, param_count, remap);
    return true;
}

fn valTypeByteForBlock(vt: types.ValType) ?u8 {
    return switch (vt) {
        .i32 => 0x7f,
        .i64 => 0x7e,
        .f32 => 0x7d,
        .f64 => 0x7c,
        .v128 => 0x7b,
        .funcref => 0x70,
        .externref => 0x6f,
        else => null,
    };
}

fn findOrAddEmptyParamBlockType(module: *Mod.Module, results: []const types.ValType) Error!?BlockTypeBytes {
    var bt: BlockTypeBytes = .{};
    if (results.len == 0) {
        bt.bytes[0] = 0x40;
        bt.len = 1;
        return bt;
    }
    if (results.len == 1) {
        bt.bytes[0] = valTypeByteForBlock(results[0]) orelse return null;
        bt.len = 1;
        return bt;
    }
    for (results) |r| {
        if (valTypeByteForBlock(r) == null) return null;
    }
    return blockTypeBytes(try findOrAddResultType(module, results));
}

/// The number of the function type without parameters that has these results.
fn findOrAddResultType(module: *Mod.Module, results: []const types.ValType) Error!u32 {
    for (module.module_types.items, 0..) |entry, idx| {
        switch (entry) {
            .func_type => |ft| {
                if (ft.params.len == 0 and ft.result_type_idxs.len == 0 and
                    std.mem.eql(types.ValType, ft.results, results))
                {
                    return @intCast(idx);
                }
            },
            else => {},
        }
    }
    const old_len = module.module_types.items.len;
    const dup_results = module.allocator.dupe(types.ValType, results) catch return error.OutOfMemory;
    errdefer module.allocator.free(dup_results);
    module.module_types.ensureUnusedCapacity(module.allocator, 1) catch return error.OutOfMemory;
    if (module.type_meta.items.len == old_len) {
        module.type_meta.append(module.allocator, .{}) catch return error.OutOfMemory;
    }
    module.module_types.appendAssumeCapacity(.{
        .func_type = .{
            .params = &.{},
            .results = dup_results,
        },
    });
    return @intCast(old_len);
}

fn blockTypeBytes(type_idx: u32) BlockTypeBytes {
    // Encode non-negative type_idx as s33 signed LEB128.
    var bt: BlockTypeBytes = .{};
    var v: u64 = type_idx;
    var n: u8 = 0;
    while (true) {
        const byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v == 0 and (byte & 0x40) == 0) {
            bt.bytes[n] = byte;
            n += 1;
            break;
        }
        bt.bytes[n] = byte | 0x80;
        n += 1;
    }
    bt.len = n;
    return bt;
}

fn sliceWritesLocal(slice: []const Instr, target_local: u32) bool {
    for (slice) |inst| {
        switch (inst) {
            .local_set, .local_tee => |idx| if (idx == target_local) return true,
            .block => |b| if (sliceWritesLocal(b.body.items, target_local)) return true,
            .loop => |l| if (sliceWritesLocal(l.body.items, target_local)) return true,
            .if_ => |i| {
                if (sliceWritesLocal(i.then_body.items, target_local)) return true;
                if (i.has_else and sliceWritesLocal(i.else_body.items, target_local)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn countSpRestoreReturns(slice: []const Instr, sp_save: u32) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < slice.len) {
        if (i + 2 < slice.len and
            slice[i] == .local_get and slice[i].local_get == sp_save and
            slice[i + 1] == .raw and std.mem.eql(u8, slice[i + 1].raw, &.{ 0x24, 0x00 }) and
            slice[i + 2] == .return_)
        {
            count += 1;
            i += 3;
            continue;
        }
        switch (slice[i]) {
            .block => |b| count += countSpRestoreReturns(b.body.items, sp_save),
            .loop => |l| count += countSpRestoreReturns(l.body.items, sp_save),
            .if_ => |if_inst| {
                count += countSpRestoreReturns(if_inst.then_body.items, sp_save);
                if (if_inst.has_else) count += countSpRestoreReturns(if_inst.else_body.items, sp_save);
            },
            else => {},
        }
        i += 1;
    }
    return count;
}

fn rewriteSpRestoreReturns(
    arena: std.mem.Allocator,
    slice: []const Instr,
    sp_save: u32,
    depth: u32,
    out: *InstrList,
) Error!void {
    out.ensureTotalCapacity(arena, slice.len) catch return error.OutOfMemory;
    var i: usize = 0;
    while (i < slice.len) {
        if (i + 2 < slice.len and
            slice[i] == .local_get and slice[i].local_get == sp_save and
            slice[i + 1] == .raw and std.mem.eql(u8, slice[i + 1].raw, &.{ 0x24, 0x00 }) and
            slice[i + 2] == .return_)
        {
            if (!(depth == 0 and i + 3 == slice.len)) {
                out.append(arena, .{ .br = depth }) catch return error.OutOfMemory;
            }
            i += 3;
            continue;
        }
        switch (slice[i]) {
            .block => |b_in| {
                var b = b_in.*;
                var new_body: InstrList = .empty;
                try rewriteSpRestoreReturns(arena, b.body.items, sp_save, depth + 1, &new_body);
                b.body = new_body;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var new_body: InstrList = .empty;
                try rewriteSpRestoreReturns(arena, l.body.items, sp_save, depth + 1, &new_body);
                l.body = new_body;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |if_in| {
                var if_inst = if_in.*;
                var new_then: InstrList = .empty;
                try rewriteSpRestoreReturns(arena, if_inst.then_body.items, sp_save, depth + 1, &new_then);
                if_inst.then_body = new_then;
                if (if_inst.has_else) {
                    var new_else: InstrList = .empty;
                    try rewriteSpRestoreReturns(arena, if_inst.else_body.items, sp_save, depth + 1, &new_else);
                    if_inst.else_body = new_else;
                }
                out.append(arena, .{ .if_ = try create(arena, if_inst) }) catch return error.OutOfMemory;
            },
            else => out.append(arena, slice[i]) catch return error.OutOfMemory,
        }
        i += 1;
    }
}

fn outlineSharedShadowStackEpilogue(
    arena: std.mem.Allocator,
    module: *Mod.Module,
    func: *const Mod.Func,
    root_list: *InstrList,
    is_64: bool,
) Error!bool {
    const items = root_list.items;
    if (items.len < 8) return false;
    const sub_op = ptrSubOp(is_64);

    // Match non-leaf shadow-stack prologue:
    // global.get 0; local.tee $sp_save; ptr.const $sz; ptr.sub; local.tee/set $fp; global.set 0
    if (items[0] != .raw or !std.mem.eql(u8, items[0].raw, &.{ 0x23, 0x00 })) return false;
    if (items[1] != .local_tee) return false;
    const cand_sz = matchPtrConst(items[2], is_64) orelse return false;
    if (cand_sz <= 0) return false;
    if (items[3] != .numeric_op or items[3].numeric_op != sub_op) return false;
    if (items[4] != .local_tee and items[4] != .local_set) return false;
    if (items[5] != .raw or !std.mem.eql(u8, items[5].raw, &.{ 0x24, 0x00 })) return false;

    const sp_save = items[1].local_tee;
    const fp = if (items[4] == .local_tee) items[4].local_tee else items[4].local_set;
    if (sp_save == fp) return false;

    const body = items[6..];
    if (body.len == 0) return false;
    if (!body[body.len - 1].isUnconditionalTransfer()) return false;
    if (sliceWritesLocal(body, sp_save)) return false;
    if (hasBranchToDepth(body, 0)) return false;

    const ret_count = countSpRestoreReturns(body, sp_save);
    if (ret_count < 4) return false;

    const sig = getFuncSignature(module, func) orelse return false;
    const bt = (try findOrAddEmptyParamBlockType(module, sig.results)) orelse return false;

    var new_body: InstrList = .empty;
    try rewriteSpRestoreReturns(arena, body, sp_save, 0, &new_body);

    var new_root: InstrList = .empty;
    new_root.ensureTotalCapacity(arena, 9) catch return error.OutOfMemory;
    new_root.appendSlice(arena, items[0..6]) catch return error.OutOfMemory;
    new_root.append(arena, .{
        .block = try create(arena, BlockInstr{
            .block_type = bt,
            .body = new_body,
        }),
    }) catch return error.OutOfMemory;
    new_root.append(arena, .{ .local_get = sp_save }) catch return error.OutOfMemory;
    new_root.append(arena, .{ .raw = items[5].raw }) catch return error.OutOfMemory; // global.set 0
    root_list.* = new_root;
    return true;
}

fn isPureLocalOrConstPush(inst: Instr) bool {
    return switch (inst) {
        .local_get, .i32_const, .i64_const, .ref_func => true,
        .raw => |r| r.len > 0 and (r[0] == 0x43 or r[0] == 0x44 or r[0] == 0xd0),
        else => false,
    };
}

fn isPureConstPush(inst: Instr) bool {
    return switch (inst) {
        .i32_const, .i64_const, .ref_func => true,
        .raw => |r| r.len > 0 and (r[0] == 0x43 or r[0] == 0x44 or r[0] == 0xd0),
        else => false,
    };
}

fn estimateInstrBytes(inst: Instr) usize {
    return switch (inst) {
        .nop, .return_, .unreachable_, .numeric_op => 1,
        .local_get, .local_set, .local_tee, .br, .br_if, .ref_func, .call, .return_call => |v| 1 + leb128.u32Leb128Length(v),
        .i32_const => |v| blk: {
            var tmp: [5]u8 = undefined;
            break :blk 1 + leb128.writeS32Leb128(&tmp, v);
        },
        .i64_const => |v| blk: {
            var tmp: [10]u8 = undefined;
            break :blk 1 + leb128.writeS64Leb128(&tmp, v);
        },
        .raw => |r| r.len,
        else => 2,
    };
}

fn estimateInstrSliceBytes(slice: []const Instr) usize {
    var total: usize = 0;
    for (slice) |inst| total += estimateInstrBytes(inst);
    return total;
}

fn hashInstrSlice(slice: []const Instr) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (slice) |inst| {
        const tag_u: u64 = @backingInt(inst);
        h = (h ^ tag_u) *% 0x100000001b3;
        switch (inst) {
            .local_get => |v| h = (h ^ v) *% 0x100000001b3,
            .local_set => |v| h = (h ^ v) *% 0x100000001b3,
            .local_tee => |v| h = (h ^ v) *% 0x100000001b3,
            .i32_const => |v| h = (h ^ @as(u32, @bitCast(v))) *% 0x100000001b3,
            .i64_const => |v| h = (h ^ @as(u64, @bitCast(v))) *% 0x100000001b3,
            .ref_func => |v| h = (h ^ v) *% 0x100000001b3,
            .call => |v| h = (h ^ v) *% 0x100000001b3,
            .numeric_op => |op| h = (h ^ op) *% 0x100000001b3,
            .raw => |r| {
                for (r) |b| h = (h ^ b) *% 0x100000001b3;
            },
            else => {},
        }
    }
    return h;
}

fn instrSliceEql(a: []const Instr, b: []const Instr) bool {
    if (a.len != b.len) return false;
    for (a, b) |ia, ib| {
        if (!instrEql(ia, ib)) return false;
    }
    return true;
}

/// Finds the start index of the minimal complete net-0, branch-free, local-write-free
/// statement ending at `slice[end_idx - 1]` (e.g. a `defer` store `local.get 0; local.get 17; i32.store offset=4776`).
fn findTrailingZeroNetStmt(module: *const Mod.Module, slice: []const Instr, end_idx: usize) ?usize {
    if (end_idx == 0) return null;
    const last = slice[end_idx - 1];
    var needed: isize = blk: {
        if (decodeStoreAccess(last) != null) break :blk 2;
        switch (last) {
            .raw => |r| {
                if (r.len >= 2 and r[0] == 0x24) break :blk 1; // global.set
                if (r.len >= 2 and r[0] == 0xfc) {
                    var p: usize = 1;
                    const sub = readU32(r, &p) catch return null;
                    if (sub == 0x0a or sub == 0x0b) break :blk 3; // memory.copy / memory.fill
                }
                return null;
            },
            .call => |fidx| {
                if (fidx >= module.funcs.items.len) return null;
                const sig = getFuncSignature(module, &module.funcs.items[fidx]) orelse return null;
                if (sig.results.len != 0) return null;
                break :blk @intCast(sig.params.len);
            },
            else => return null,
        }
    };

    var idx = end_idx - 1;
    var steps: usize = 0;
    while (needed > 0) {
        if (idx == 0 or steps >= 12) return null;
        idx -= 1;
        steps += 1;
        const inst = slice[idx];
        switch (inst) {
            .local_set, .local_tee, .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_, .call, .return_call, .return_call_indirect => return null,
            else => {
                const eff = valExprStackEffect(inst, null) orelse return null;
                if (eff.pushes != 1) return null;
                needed = needed - 1 + eff.pops;
            },
        }
    }
    return idx;
}

const DeferStmtCand = struct {
    hash: u64,
    slice: []const Instr,
    count: usize,
};

fn collectDeferStmtCands(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    slice: []const Instr,
    depth: u32,
    result_arity: usize,
    cands: *std.ArrayListUnmanaged(DeferStmtCand),
    cand_map: *std.AutoHashMapUnmanaged(u64, usize),
) Error!void {
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b| try collectDeferStmtCands(arena, module, b.body.items, depth + 1, result_arity, cands, cand_map),
            .loop => |l| try collectDeferStmtCands(arena, module, l.body.items, depth + 1, result_arity, cands, cand_map),
            .if_ => |i| {
                try collectDeferStmtCands(arena, module, i.then_body.items, depth + 1, result_arity, cands, cand_map);
                if (i.has_else) try collectDeferStmtCands(arena, module, i.else_body.items, depth + 1, result_arity, cands, cand_map);
            },
            .br => |l| if (l == depth and idx >= result_arity) {
                var pushes_ok = true;
                for (slice[idx - result_arity .. idx]) |p_inst| {
                    if (!isPureLocalOrConstPush(p_inst)) {
                        pushes_ok = false;
                        break;
                    }
                }
                if (pushes_ok) {
                    if (findTrailingZeroNetStmt(module, slice, idx - result_arity)) |stmt_start| {
                        const stmt = slice[stmt_start .. idx - result_arity];
                        try recordDeferStmtCand(arena, stmt, cands, cand_map);
                    }
                }
            },
            else => {},
        }
    }
    if (depth == 0 and slice.len >= result_arity and slice.len > 0 and !slice[slice.len - 1].isUnconditionalTransfer()) {
        var pushes_ok = true;
        for (slice[slice.len - result_arity ..]) |p_inst| {
            if (!isPureLocalOrConstPush(p_inst)) {
                pushes_ok = false;
                break;
            }
        }
        if (pushes_ok) {
            if (findTrailingZeroNetStmt(module, slice, slice.len - result_arity)) |stmt_start| {
                const stmt = slice[stmt_start .. slice.len - result_arity];
                try recordDeferStmtCand(arena, stmt, cands, cand_map);
            }
        }
    }
}

fn recordDeferStmtCand(
    arena: std.mem.Allocator,
    stmt: []const Instr,
    cands: *std.ArrayListUnmanaged(DeferStmtCand),
    cand_map: *std.AutoHashMapUnmanaged(u64, usize),
) Error!void {
    const h = hashInstrSlice(stmt);
    if (cand_map.get(h)) |idx| {
        if (instrSliceEql(cands.items[idx].slice, stmt)) {
            cands.items[idx].count += 1;
            return;
        }
        for (cands.items) |*c| {
            if (c.hash == h and instrSliceEql(c.slice, stmt)) {
                c.count += 1;
                return;
            }
        }
    } else {
        cand_map.put(arena, h, cands.items.len) catch return error.OutOfMemory;
    }
    cands.append(arena, .{ .hash = h, .slice = stmt, .count = 1 }) catch return error.OutOfMemory;
}

fn rewriteDeferExits(
    arena: std.mem.Allocator,
    slice: []const Instr,
    depth: u32,
    result_arity: usize,
    target_stmt: []const Instr,
    out: *InstrList,
) Error!void {
    out.ensureTotalCapacity(arena, slice.len + 2) catch return error.OutOfMemory;
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b_in| {
                var b = b_in.*;
                var nb: InstrList = .empty;
                try rewriteDeferExits(arena, b.body.items, depth + 1, result_arity, target_stmt, &nb);
                b.body = nb;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var nb: InstrList = .empty;
                try rewriteDeferExits(arena, l.body.items, depth + 1, result_arity, target_stmt, &nb);
                l.body = nb;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |i_in| {
                var i = i_in.*;
                var nt: InstrList = .empty;
                try rewriteDeferExits(arena, i.then_body.items, depth + 1, result_arity, target_stmt, &nt);
                i.then_body = nt;
                if (i.has_else) {
                    var ne: InstrList = .empty;
                    try rewriteDeferExits(arena, i.else_body.items, depth + 1, result_arity, target_stmt, &ne);
                    i.else_body = ne;
                }
                out.append(arena, .{ .if_ = try create(arena, i) }) catch return error.OutOfMemory;
            },
            .br => |l| {
                if (l == depth) {
                    const need = result_arity + target_stmt.len;
                    var matched = idx >= need and out.items.len >= need;
                    if (matched) {
                        for (slice[idx - result_arity .. idx]) |p_inst| {
                            if (!isPureLocalOrConstPush(p_inst)) {
                                matched = false;
                                break;
                            }
                        }
                        if (matched) {
                            matched = instrSliceEql(slice[idx - need .. idx - result_arity], target_stmt);
                        }
                    }
                    if (matched) {
                        out.items.len -= need;
                        out.appendSlice(arena, slice[idx - result_arity .. idx]) catch return error.OutOfMemory;
                        out.append(arena, .{ .br = depth }) catch return error.OutOfMemory;
                    } else {
                        out.append(arena, .{ .br = depth + 1 }) catch return error.OutOfMemory;
                    }
                } else if (l > depth) {
                    out.append(arena, .{ .br = l + 1 }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            .br_if => |l| {
                if (l >= depth) {
                    out.append(arena, .{ .br_if = l + 1 }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            .br_table => |targets| {
                var needs_bump = false;
                for (targets) |t| {
                    if (t >= depth) {
                        needs_bump = true;
                        break;
                    }
                }
                if (needs_bump) {
                    const nt = arena.alloc(u32, targets.len) catch return error.OutOfMemory;
                    for (targets, 0..) |t, ti| {
                        nt[ti] = if (t >= depth) t + 1 else t;
                    }
                    out.append(arena, .{ .br_table = nt }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            else => out.append(arena, inst) catch return error.OutOfMemory,
        }
    }

    if (depth == 0 and slice.len > 0 and !slice[slice.len - 1].isUnconditionalTransfer()) {
        const need = result_arity + target_stmt.len;
        var matched = slice.len >= need and out.items.len >= need;
        if (matched) {
            for (slice[slice.len - result_arity ..]) |p_inst| {
                if (!isPureLocalOrConstPush(p_inst)) {
                    matched = false;
                    break;
                }
            }
            if (matched) {
                matched = instrSliceEql(slice[slice.len - need .. slice.len - result_arity], target_stmt);
            }
        }
        if (matched) {
            out.items.len -= need;
            out.appendSlice(arena, slice[slice.len - result_arity ..]) catch return error.OutOfMemory;
        } else {
            out.append(arena, .{ .br = 1 }) catch return error.OutOfMemory;
        }
    }
}

/// Hoists a repeated `defer` statement suffix (e.g. `env.label_top = label_base`) out of
/// matching exits targeting `exit_blk` into an inner `@defer` wrapper block, bypassing
/// non-matching (e.g. pre-`defer`) exits by bumping their branch depth by +1.
fn mergeSharedExitDefer(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    exit_blk: *BlockInstr,
) Error!bool {
    const ar = blockTypeArity(module, exit_blk.block_type) orelse return false;
    if (ar.params != 0 or ar.results > 4) return false;

    var cands: std.ArrayListUnmanaged(DeferStmtCand) = .empty;
    var cand_map: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    try collectDeferStmtCands(arena, module, exit_blk.body.items, 0, ar.results, &cands, &cand_map);

    var best_idx: ?usize = null;
    var best_savings: usize = 0;
    for (cands.items, 0..) |c, ci| {
        if (c.count < 4) continue;
        const stmt_bytes = estimateInstrSliceBytes(c.slice);
        if (stmt_bytes < 3) continue;
        const savings = (c.count - 1) * stmt_bytes;
        if (savings > 10 and savings > best_savings) {
            best_savings = savings;
            best_idx = ci;
        }
    }
    const chosen = cands.items[best_idx orelse return false];

    var inner_body: InstrList = .empty;
    try rewriteDeferExits(arena, exit_blk.body.items, 0, ar.results, chosen.slice, &inner_body);

    var new_outer: InstrList = .empty;
    new_outer.ensureTotalCapacity(arena, 1 + chosen.slice.len) catch return error.OutOfMemory;
    new_outer.append(arena, .{
        .block = try create(arena, BlockInstr{
            .block_type = exit_blk.block_type,
            .body = inner_body,
        }),
    }) catch return error.OutOfMemory;
    new_outer.appendSlice(arena, chosen.slice) catch return error.OutOfMemory;
    exit_blk.body = new_outer;
    return true;
}

const ConstExitCand = struct {
    hash: u64,
    tuple: []const Instr,
    count: usize,
    tuple_bytes: usize,
};

fn collectConstExitCands(
    arena: std.mem.Allocator,
    slice: []const Instr,
    depth: u32,
    result_arity: usize,
    cands: *std.ArrayListUnmanaged(ConstExitCand),
    cand_map: *std.AutoHashMapUnmanaged(u64, usize),
) Error!void {
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b| try collectConstExitCands(arena, b.body.items, depth + 1, result_arity, cands, cand_map),
            .loop => |l| try collectConstExitCands(arena, l.body.items, depth + 1, result_arity, cands, cand_map),
            .if_ => |i| {
                try collectConstExitCands(arena, i.then_body.items, depth + 1, result_arity, cands, cand_map);
                if (i.has_else) try collectConstExitCands(arena, i.else_body.items, depth + 1, result_arity, cands, cand_map);
            },
            .br => |l| if (l == depth and idx >= result_arity) {
                const tup = slice[idx - result_arity .. idx];
                var all_const = true;
                for (tup) |p_inst| {
                    if (!isPureConstPush(p_inst)) {
                        all_const = false;
                        break;
                    }
                }
                if (all_const) {
                    const h = hashInstrSlice(tup);
                    var found = false;
                    if (cand_map.get(h)) |ci| {
                        if (instrSliceEql(cands.items[ci].tuple, tup)) {
                            cands.items[ci].count += 1;
                            found = true;
                        } else {
                            for (cands.items) |*c| {
                                if (c.hash == h and instrSliceEql(c.tuple, tup)) {
                                    c.count += 1;
                                    found = true;
                                    break;
                                }
                            }
                        }
                    } else {
                        cand_map.put(arena, h, cands.items.len) catch return error.OutOfMemory;
                    }
                    if (!found) {
                        cands.append(arena, .{
                            .hash = h,
                            .tuple = tup,
                            .count = 1,
                            .tuple_bytes = estimateInstrSliceBytes(tup),
                        }) catch return error.OutOfMemory;
                    }
                }
            },
            else => {},
        }
    }
}

fn rewriteConstExits(
    arena: std.mem.Allocator,
    slice: []const Instr,
    depth: u32,
    result_arity: usize,
    selected: []const ConstExitCand,
    out: *InstrList,
) Error!void {
    const m: u32 = @intCast(selected.len);
    out.ensureTotalCapacity(arena, slice.len + 1) catch return error.OutOfMemory;
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b_in| {
                var b = b_in.*;
                var nb: InstrList = .empty;
                try rewriteConstExits(arena, b.body.items, depth + 1, result_arity, selected, &nb);
                b.body = nb;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var nb: InstrList = .empty;
                try rewriteConstExits(arena, l.body.items, depth + 1, result_arity, selected, &nb);
                l.body = nb;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |i_in| {
                var i = i_in.*;
                var nt: InstrList = .empty;
                try rewriteConstExits(arena, i.then_body.items, depth + 1, result_arity, selected, &nt);
                i.then_body = nt;
                if (i.has_else) {
                    var ne: InstrList = .empty;
                    try rewriteConstExits(arena, i.else_body.items, depth + 1, result_arity, selected, &ne);
                    i.else_body = ne;
                }
                out.append(arena, .{ .if_ = try create(arena, i) }) catch return error.OutOfMemory;
            },
            .br => |l| {
                if (l == depth) {
                    var match_idx: ?u32 = null;
                    if (idx >= result_arity and out.items.len >= result_arity) {
                        const tup = slice[idx - result_arity .. idx];
                        for (selected, 0..) |sel, si| {
                            if (instrSliceEql(tup, sel.tuple)) {
                                match_idx = @intCast(si);
                                break;
                            }
                        }
                    }
                    if (match_idx) |si| {
                        out.items.len -= result_arity;
                        out.append(arena, .{ .br = depth + si }) catch return error.OutOfMemory;
                    } else {
                        out.append(arena, .{ .br = depth + m }) catch return error.OutOfMemory;
                    }
                } else if (l > depth) {
                    out.append(arena, .{ .br = l + m }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            .br_if => |l| {
                if (l >= depth) {
                    out.append(arena, .{ .br_if = l + m }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            .br_table => |targets| {
                var needs_bump = false;
                for (targets) |t| {
                    if (t >= depth) {
                        needs_bump = true;
                        break;
                    }
                }
                if (needs_bump) {
                    const nt = arena.alloc(u32, targets.len) catch return error.OutOfMemory;
                    for (targets, 0..) |t, ti| {
                        nt[ti] = if (t >= depth) t + m else t;
                    }
                    out.append(arena, .{ .br_table = nt }) catch return error.OutOfMemory;
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            else => out.append(arena, inst) catch return error.OutOfMemory,
        }
    }

    if (depth == 0 and slice.len > 0 and !slice[slice.len - 1].isUnconditionalTransfer()) {
        out.append(arena, .{ .br = m }) catch return error.OutOfMemory;
    }
}

/// Outlines up to 6 most frequent constant result-tuple exits (e.g. `(0, 160)` StackUnderflow,
/// `(0, 159)` StackOverflow) into nested void wrapper blocks inside `exit_blk` so every site
/// collapses to a single `br @err_C` (enabling `cond_br` folding into `br_if @err_C`).
fn mergeSharedConstantExits(
    arena: std.mem.Allocator,
    module: *const Mod.Module,
    exit_blk: *BlockInstr,
) Error!bool {
    const ar = blockTypeArity(module, exit_blk.block_type) orelse return false;
    if (ar.params != 0 or ar.results == 0 or ar.results > 4) return false;

    var cands: std.ArrayListUnmanaged(ConstExitCand) = .empty;
    var cand_map: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    try collectConstExitCands(arena, exit_blk.body.items, 0, ar.results, &cands, &cand_map);
    if (cands.items.len == 0) return false;

    const SortCtx = struct {
        fn lessThan(_: void, a: ConstExitCand, b: ConstExitCand) bool {
            const sa = a.count * a.tuple_bytes;
            const sb = b.count * b.tuple_bytes;
            if (sa != sb) return sa > sb;
            return a.count > b.count;
        }
    };
    std.mem.sort(ConstExitCand, cands.items, {}, SortCtx.lessThan);

    var selected_buf: [6]ConstExitCand = undefined;
    var selected_len: usize = 0;
    for (cands.items) |c| {
        if (selected_len >= selected_buf.len) break;
        const min_count: usize = if (ar.results >= 2 and c.tuple_bytes >= 4) 4 else 6;
        if (c.count < min_count) continue;
        // Wrapper overhead: `block 0x40` (2 B) + `end` (1 B) + tuple_bytes + `br` (2 B).
        if (c.count * c.tuple_bytes <= c.tuple_bytes + 9) continue;
        selected_buf[selected_len] = c;
        selected_len += 1;
    }
    if (selected_len == 0) return false;
    const selected: []const ConstExitCand = selected_buf[0..selected_len];

    var cur_body: InstrList = .empty;
    try rewriteConstExits(arena, exit_blk.body.items, 0, ar.results, selected, &cur_body);

    const empty_bt: BlockTypeBytes = .{ .bytes = .{ 0x40, 0, 0, 0, 0 }, .len = 1 };
    for (selected, 0..) |sel, si| {
        var wrapped: InstrList = .empty;
        wrapped.ensureTotalCapacity(arena, 2 + sel.tuple.len) catch return error.OutOfMemory;
        wrapped.append(arena, .{
            .block = try create(arena, BlockInstr{
                .block_type = empty_bt,
                .body = cur_body,
            }),
        }) catch return error.OutOfMemory;
        wrapped.appendSlice(arena, sel.tuple) catch return error.OutOfMemory;
        if (si + 1 < selected.len) {
            wrapped.append(arena, .{ .br = @intCast(selected.len - 1 - si) }) catch return error.OutOfMemory;
        }
        cur_body = wrapped;
    }

    exit_blk.body = cur_body;
    return true;
}

fn countDirectReturns(slice: []const Instr) usize {
    var count: usize = 0;
    for (slice) |inst| {
        switch (inst) {
            .return_ => count += 1,
            .block => |b| count += countDirectReturns(b.body.items),
            .loop => |l| count += countDirectReturns(l.body.items),
            .if_ => |i| {
                count += countDirectReturns(i.then_body.items);
                if (i.has_else) count += countDirectReturns(i.else_body.items);
            },
            else => {},
        }
    }
    return count;
}

fn rewriteDirectReturns(
    arena: std.mem.Allocator,
    slice: []const Instr,
    depth: u32,
    out: *InstrList,
) Error!void {
    out.ensureTotalCapacity(arena, slice.len) catch return error.OutOfMemory;
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .return_ => {
                if (!(depth == 0 and idx + 1 == slice.len)) {
                    out.append(arena, .{ .br = depth }) catch return error.OutOfMemory;
                }
            },
            .block => |b_in| {
                var b = b_in.*;
                var nb: InstrList = .empty;
                try rewriteDirectReturns(arena, b.body.items, depth + 1, &nb);
                b.body = nb;
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                var nb: InstrList = .empty;
                try rewriteDirectReturns(arena, l.body.items, depth + 1, &nb);
                l.body = nb;
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |i_in| {
                var i = i_in.*;
                var nt: InstrList = .empty;
                try rewriteDirectReturns(arena, i.then_body.items, depth + 1, &nt);
                i.then_body = nt;
                if (i.has_else) {
                    var ne: InstrList = .empty;
                    try rewriteDirectReturns(arena, i.else_body.items, depth + 1, &ne);
                    i.else_body = ne;
                }
                out.append(arena, .{ .if_ = try create(arena, i) }) catch return error.OutOfMemory;
            },
            else => out.append(arena, inst) catch return error.OutOfMemory,
        }
    }
}

fn isOutlinedShadowStackEpilogue(items: []const Instr, is_64: bool) bool {
    if (items.len != 9) return false;
    const sub_op = ptrSubOp(is_64);
    if (items[0] != .raw or !std.mem.eql(u8, items[0].raw, &.{ 0x23, 0x00 })) return false;
    if (items[1] != .local_tee) return false;
    const cand_sz = matchPtrConst(items[2], is_64) orelse return false;
    if (cand_sz <= 0) return false;
    if (items[3] != .numeric_op or items[3].numeric_op != sub_op) return false;
    if (items[4] != .local_tee and items[4] != .local_set) return false;
    if (items[5] != .raw or !std.mem.eql(u8, items[5].raw, &.{ 0x24, 0x00 })) return false;
    if (items[6] != .block) return false;
    const sp_save = items[1].local_tee;
    if (items[7] != .local_get or items[7].local_get != sp_save) return false;
    if (items[8] != .raw or !std.mem.eql(u8, items[8].raw, &.{ 0x24, 0x00 })) return false;
    return true;
}

fn outlineAndMergeSharedExits(
    arena: std.mem.Allocator,
    module: *Mod.Module,
    func: *const Mod.Func,
    root_list: *InstrList,
    is_64: bool,
) Error!bool {
    var changed = try outlineSharedShadowStackEpilogue(arena, module, func, root_list, is_64);

    if (isOutlinedShadowStackEpilogue(root_list.items, is_64)) {
        var cur_blk = root_list.items[6].block;
        // Hoist up to 2 consecutive shared `defer` statements into inner `@defer` blocks.
        for (0..2) |_| {
            if (try mergeSharedExitDefer(arena, module, cur_blk)) {
                changed = true;
                cur_blk = cur_blk.body.items[0].block;
            } else {
                break;
            }
        }
        if (try mergeSharedConstantExits(arena, module, cur_blk)) {
            changed = true;
        }
        return changed;
    }

    // Non-shadow-stack multi-return functions: tentatively wrap returns into a shared exit
    // block and commit only if `defer` or constant-exit tail merging triggers.
    const items = root_list.items;
    if (items.len >= 4 and
        items[items.len - 1].isUnconditionalTransfer() and
        !hasBranchToDepth(items, 0) and
        countDirectReturns(items) >= 4)
    {
        const sig = getFuncSignature(module, func) orelse return changed;
        const bt = (try findOrAddEmptyParamBlockType(module, sig.results)) orelse return changed;
        var rewritten: InstrList = .empty;
        try rewriteDirectReturns(arena, items, 0, &rewritten);
        var cand_blk: BlockInstr = .{ .block_type = bt, .body = rewritten };
        var merged = false;
        var cur_blk: *BlockInstr = &cand_blk;
        for (0..2) |_| {
            if (try mergeSharedExitDefer(arena, module, cur_blk)) {
                merged = true;
                cur_blk = cur_blk.body.items[0].block;
            } else {
                break;
            }
        }
        if (try mergeSharedConstantExits(arena, module, cur_blk)) {
            merged = true;
        }
        if (merged) {
            var new_root: InstrList = .empty;
            new_root.append(arena, .{ .block = try create(arena, cand_blk) }) catch return error.OutOfMemory;
            root_list.* = new_root;
            changed = true;
        }
    }

    return changed;
}

// ── Pass A: Constant Folding (i32 and i64) ───────────────────────────────

fn foldI32Unary(a: i32, op: u8) ?Instr {
    const ua: u32 = @bitCast(a);
    return switch (op) {
        0x45 => .{ .i32_const = if (a == 0) 1 else 0 }, // i32.eqz
        0x67 => .{ .i32_const = @intCast(@clz(ua)) }, // i32.clz
        0x68 => .{ .i32_const = @intCast(@ctz(ua)) }, // i32.ctz
        0x69 => .{ .i32_const = @intCast(@popCount(ua)) }, // i32.popcnt
        0xac => .{ .i64_const = @as(i64, a) }, // i64.extend_i32_s
        0xad => .{ .i64_const = @intCast(ua) }, // i64.extend_i32_u
        0xc0 => .{ .i32_const = @as(i32, @as(i8, @truncate(a))) }, // i32.extend8_s
        0xc1 => .{ .i32_const = @as(i32, @as(i16, @truncate(a))) }, // i32.extend16_s
        else => null,
    };
}

fn foldI32Binary(a: i32, b: i32, op: u8) ?Instr {
    const ua: u32 = @bitCast(a);
    const ub: u32 = @bitCast(b);
    const shift: u5 = @truncate(ub);
    return switch (op) {
        0x6a => .{ .i32_const = a +% b }, // i32.add
        0x6b => .{ .i32_const = a -% b }, // i32.sub
        0x6c => .{ .i32_const = a *% b }, // i32.mul
        0x6d => if (b != 0 and !(a == std.math.minInt(i32) and b == -1))
            .{ .i32_const = @divTrunc(a, b) }
        else
            null, // i32.div_s
        0x6e => if (ub != 0) .{ .i32_const = @bitCast(ua / ub) } else null, // i32.div_u
        0x6f => if (b != 0 and !(a == std.math.minInt(i32) and b == -1))
            .{ .i32_const = @rem(a, b) }
        else
            null, // i32.rem_s
        0x70 => if (ub != 0) .{ .i32_const = @bitCast(ua % ub) } else null, // i32.rem_u
        0x71 => .{ .i32_const = a & b }, // i32.and
        0x72 => .{ .i32_const = a | b }, // i32.or
        0x73 => .{ .i32_const = a ^ b }, // i32.xor
        0x74 => .{ .i32_const = @bitCast(ua << shift) }, // i32.shl
        0x75 => .{ .i32_const = a >> shift }, // i32.shr_s
        0x76 => .{ .i32_const = @bitCast(ua >> shift) }, // i32.shr_u
        0x77 => .{ .i32_const = @bitCast(std.math.rotl(u32, ua, shift)) }, // i32.rotl
        0x78 => .{ .i32_const = @bitCast(std.math.rotr(u32, ua, shift)) }, // i32.rotr
        0x46 => .{ .i32_const = if (a == b) 1 else 0 }, // i32.eq
        0x47 => .{ .i32_const = if (a != b) 1 else 0 }, // i32.ne
        0x48 => .{ .i32_const = if (a < b) 1 else 0 }, // i32.lt_s
        0x49 => .{ .i32_const = if (ua < ub) 1 else 0 }, // i32.lt_u
        0x4a => .{ .i32_const = if (a > b) 1 else 0 }, // i32.gt_s
        0x4b => .{ .i32_const = if (ua > ub) 1 else 0 }, // i32.gt_u
        0x4c => .{ .i32_const = if (a <= b) 1 else 0 }, // i32.le_s
        0x4d => .{ .i32_const = if (ua <= ub) 1 else 0 }, // i32.le_u
        0x4e => .{ .i32_const = if (a >= b) 1 else 0 }, // i32.ge_s
        0x4f => .{ .i32_const = if (ua >= ub) 1 else 0 }, // i32.ge_u
        else => null,
    };
}

fn foldI64Unary(a: i64, op: u8) ?Instr {
    const ua: u64 = @bitCast(a);
    return switch (op) {
        0x50 => .{ .i32_const = if (a == 0) 1 else 0 }, // i64.eqz
        0x79 => .{ .i64_const = @intCast(@clz(ua)) }, // i64.clz
        0x7a => .{ .i64_const = @intCast(@ctz(ua)) }, // i64.ctz
        0x7b => .{ .i64_const = @intCast(@popCount(ua)) }, // i64.popcnt
        0xa7 => .{ .i32_const = @bitCast(@as(u32, @truncate(ua))) }, // i32.wrap_i64
        0xc2 => .{ .i64_const = @as(i64, @as(i8, @truncate(a))) }, // i64.extend8_s
        0xc3 => .{ .i64_const = @as(i64, @as(i16, @truncate(a))) }, // i64.extend16_s
        0xc4 => .{ .i64_const = @as(i64, @as(i32, @truncate(a))) }, // i64.extend32_s
        else => null,
    };
}

fn foldI64Binary(a: i64, b: i64, op: u8) ?Instr {
    const ua: u64 = @bitCast(a);
    const ub: u64 = @bitCast(b);
    const shift: u6 = @truncate(ub);
    return switch (op) {
        0x7c => .{ .i64_const = a +% b }, // i64.add
        0x7d => .{ .i64_const = a -% b }, // i64.sub
        0x7e => .{ .i64_const = a *% b }, // i64.mul
        0x7f => if (b != 0 and !(a == std.math.minInt(i64) and b == -1))
            .{ .i64_const = @divTrunc(a, b) }
        else
            null, // i64.div_s
        0x80 => if (ub != 0) .{ .i64_const = @bitCast(ua / ub) } else null, // i64.div_u
        0x81 => if (b != 0 and !(a == std.math.minInt(i64) and b == -1))
            .{ .i64_const = @rem(a, b) }
        else
            null, // i64.rem_s
        0x82 => if (ub != 0) .{ .i64_const = @bitCast(ua % ub) } else null, // i64.rem_u
        0x83 => .{ .i64_const = a & b }, // i64.and
        0x84 => .{ .i64_const = a | b }, // i64.or
        0x85 => .{ .i64_const = a ^ b }, // i64.xor
        0x86 => .{ .i64_const = @bitCast(ua << shift) }, // i64.shl
        0x87 => .{ .i64_const = a >> shift }, // i64.shr_s
        0x88 => .{ .i64_const = @bitCast(ua >> shift) }, // i64.shr_u
        0x89 => .{ .i64_const = @bitCast(std.math.rotl(u64, ua, shift)) }, // i64.rotl
        0x8a => .{ .i64_const = @bitCast(std.math.rotr(u64, ua, shift)) }, // i64.rotr
        0x51 => .{ .i32_const = if (a == b) 1 else 0 }, // i64.eq
        0x52 => .{ .i32_const = if (a != b) 1 else 0 }, // i64.ne
        0x53 => .{ .i32_const = if (a < b) 1 else 0 }, // i64.lt_s
        0x54 => .{ .i32_const = if (ua < ub) 1 else 0 }, // i64.lt_u
        0x55 => .{ .i32_const = if (a > b) 1 else 0 }, // i64.gt_s
        0x56 => .{ .i32_const = if (ua > ub) 1 else 0 }, // i64.gt_u
        0x57 => .{ .i32_const = if (a <= b) 1 else 0 }, // i64.le_s
        0x58 => .{ .i32_const = if (ua <= ub) 1 else 0 }, // i64.le_u
        0x59 => .{ .i32_const = if (a >= b) 1 else 0 }, // i64.ge_s
        0x5a => .{ .i32_const = if (ua >= ub) 1 else 0 }, // i64.ge_u
        else => null,
    };
}

fn isBoolProducer(inst: Instr) bool {
    return switch (inst) {
        .numeric_op => |op| op >= 0x45 and op <= 0x66,
        else => false,
    };
}

fn invertComparisonOp(op: u8) ?u8 {
    return switch (op) {
        0x46 => 0x47, // i32.eq -> i32.ne
        0x47 => 0x46, // i32.ne -> i32.eq
        0x48 => 0x4e, // i32.lt_s -> i32.ge_s
        0x4e => 0x48, // i32.ge_s -> i32.lt_s
        0x49 => 0x4f, // i32.lt_u -> i32.ge_u
        0x4f => 0x49, // i32.ge_u -> i32.lt_u
        0x4a => 0x4c, // i32.gt_s -> i32.le_s
        0x4c => 0x4a, // i32.le_s -> i32.gt_s
        0x4b => 0x4d, // i32.gt_u -> i32.le_u
        0x4d => 0x4b, // i32.le_u -> i32.gt_u
        0x51 => 0x52, // i64.eq -> i64.ne
        0x52 => 0x51, // i64.ne -> i64.eq
        0x53 => 0x59, // i64.lt_s -> i64.ge_s
        0x59 => 0x53, // i64.ge_s -> i64.lt_s
        0x54 => 0x5a, // i64.lt_u -> i64.ge_u
        0x5a => 0x54, // i64.ge_u -> i64.lt_u
        0x55 => 0x57, // i64.gt_s -> i64.le_s
        0x57 => 0x55, // i64.le_s -> i64.gt_s
        0x56 => 0x58, // i64.gt_u -> i64.le_u
        0x58 => 0x56, // i64.le_u -> i64.gt_u
        0x5b => 0x5c, // f32.eq -> f32.ne
        0x5c => 0x5b, // f32.ne -> f32.eq
        0x61 => 0x62, // f64.eq -> f64.ne
        0x62 => 0x61, // f64.ne -> f64.eq
        0x73 => 0x46, // i32.eqz(i32.xor(a, b)) -> i32.eq(a, b)
        else => null,
    };
}

fn isPureZeroPopInstr(inst: Instr) bool {
    return switch (inst) {
        .i32_const, .i64_const, .ref_func, .local_get => true,
        .raw => |r| r.len > 0 and switch (r[0]) {
            0x23, 0x43, 0x44, 0xd0 => true,
            else => false,
        },
        else => false,
    };
}

fn instrEql(a: Instr, b: Instr) bool {
    return switch (a) {
        .nop => b == .nop,
        .i32_const => |v| b == .i32_const and b.i32_const == v,
        .i64_const => |v| b == .i64_const and b.i64_const == v,
        .local_get => |v| b == .local_get and b.local_get == v,
        .local_set => |v| b == .local_set and b.local_set == v,
        .local_tee => |v| b == .local_tee and b.local_tee == v,
        .ref_func => |v| b == .ref_func and b.ref_func == v,
        .numeric_op => |v| b == .numeric_op and b.numeric_op == v,
        .raw => |r| b == .raw and std.mem.eql(u8, r, b.raw),
        else => false,
    };
}

const MagicU32 = struct {
    mul: u64,
    shift: u6,
    add: bool,
};

fn magicU32(d: u32) MagicU32 {
    const ad: u64 = d;
    const nc: u64 = @as(u64, 0xffff_ffff) - (@as(u64, 0 -% d) % ad);
    var p: u32 = 31;
    var q1: u64 = 0x8000_0000 / nc;
    var r1: u64 = 0x8000_0000 - q1 * nc;
    var q2: u64 = 0x7fff_ffff / ad;
    var r2: u64 = 0x7fff_ffff - q2 * ad;
    var add = false;
    while (true) {
        p += 1;
        if (r1 >= nc - r1) {
            q1 = q1 * 2 + 1;
            r1 = r1 * 2 - nc;
        } else {
            q1 = q1 * 2;
            r1 = r1 * 2;
        }
        if (r2 + 1 >= ad - r2) {
            if (q2 >= 0x7fff_ffff) add = true;
            q2 = q2 * 2 + 1;
            r2 = r2 * 2 + 1 - ad;
        } else {
            if (q2 >= 0x8000_0000) add = true;
            q2 = q2 * 2;
            r2 = r2 * 2 + 1;
        }
        const delta = ad - 1 - r2;
        if (p >= 64 or !(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    return .{
        .mul = (q2 + 1) & 0xffff_ffff,
        .shift = @intCast(p - 32),
        .add = add,
    };
}

const MagicS32 = struct {
    mul: i64,
    shift: u6,
};

fn magicS32(d: u32) MagicS32 {
    const ad: u64 = d;
    const t: u64 = 0x8000_0000;
    const anc: u64 = t - 1 - (t % ad);
    var p: u32 = 31;
    var q1: u64 = 0x8000_0000 / anc;
    var r1: u64 = 0x8000_0000 - q1 * anc;
    var q2: u64 = 0x8000_0000 / ad;
    var r2: u64 = 0x8000_0000 - q2 * ad;
    while (true) {
        p += 1;
        q1 *= 2;
        r1 *= 2;
        if (r1 >= anc) {
            q1 += 1;
            r1 -= anc;
        }
        q2 *= 2;
        r2 *= 2;
        if (r2 >= ad) {
            q2 += 1;
            r2 -= ad;
        }
        const delta = ad - r2;
        if (p >= 64 or !(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    return .{
        .mul = @intCast(q2 + 1),
        .shift = @intCast(p),
    };
}

fn emitMagicDivU32(arena: std.mem.Allocator, out: *InstrList, d: u32, lhs_local: ?u32) Error!bool {
    const mag = magicU32(d);
    if (!mag.add) {
        try out.appendSlice(arena, &.{
            .{ .numeric_op = 0xad }, // i64.extend_i32_u
            .{ .i64_const = @intCast(mag.mul) },
            .{ .numeric_op = 0x7e }, // i64.mul
            .{ .i64_const = 32 + @as(i64, mag.shift) },
            .{ .numeric_op = 0x88 }, // i64.shr_u
            .{ .numeric_op = 0xa7 }, // i32.wrap_i64
        });
        return true;
    }
    const l = lhs_local orelse return false;
    try out.appendSlice(arena, &.{
        .{ .numeric_op = 0xad }, // i64.extend_i32_u
        .{ .i64_const = @intCast(mag.mul) },
        .{ .numeric_op = 0x7e }, // i64.mul
        .{ .i64_const = 32 },
        .{ .numeric_op = 0x88 }, // i64.shr_u
        .{ .local_get = l },
        .{ .numeric_op = 0xad }, // i64.extend_i32_u
        .{ .numeric_op = 0x7c }, // i64.add
    });
    if (mag.shift > 0) {
        try out.appendSlice(arena, &.{
            .{ .i64_const = @as(i64, mag.shift) },
            .{ .numeric_op = 0x88 }, // i64.shr_u
        });
    }
    try out.append(arena, .{ .numeric_op = 0xa7 }); // i32.wrap_i64
    return true;
}

fn emitStrengthReducedDivS32(arena: std.mem.Allocator, out: *InstrList, d: u32, l: u32) Error!void {
    if (std.math.isPowerOfTwo(d)) {
        const k: i32 = @intCast(@ctz(d));
        if (k == 1) {
            try out.appendSlice(arena, &.{
                .{ .i32_const = 31 },
                .{ .numeric_op = 0x76 }, // i32.shr_u
                .{ .local_get = l },
                .{ .numeric_op = 0x6a }, // i32.add
                .{ .i32_const = 1 },
                .{ .numeric_op = 0x75 }, // i32.shr_s
            });
        } else {
            try out.appendSlice(arena, &.{
                .{ .i32_const = 31 },
                .{ .numeric_op = 0x75 }, // i32.shr_s
                .{ .i32_const = 32 - k },
                .{ .numeric_op = 0x76 }, // i32.shr_u
                .{ .local_get = l },
                .{ .numeric_op = 0x6a }, // i32.add
                .{ .i32_const = k },
                .{ .numeric_op = 0x75 }, // i32.shr_s
            });
        }
        return;
    }
    const mag = magicS32(d);
    try out.appendSlice(arena, &.{
        .{ .numeric_op = 0xac }, // i64.extend_i32_s
        .{ .i64_const = mag.mul },
        .{ .numeric_op = 0x7e }, // i64.mul
        .{ .i64_const = @as(i64, mag.shift) },
        .{ .numeric_op = 0x87 }, // i64.shr_s
        .{ .numeric_op = 0xa7 }, // i32.wrap_i64
        .{ .local_get = l },
        .{ .i32_const = 31 },
        .{ .numeric_op = 0x76 }, // i32.shr_u
        .{ .numeric_op = 0x6a }, // i32.add
    });
}

fn possibleOnesI32(slice: []const Instr) u32 {
    if (slice.len == 0) return 0xffff_ffff;
    const last = slice[slice.len - 1];
    switch (last) {
        .i32_const => |c| return @bitCast(c),
        .numeric_op => |op| switch (op) {
            0x45...0x66 => return 1,
            0x67, 0x68, 0x69 => return 0x3f, // clz, ctz, popcnt in 0..32
            0x71 => { // i32.and
                const r_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse return 0xffff_ffff;
                const l_start = findPrevSingleValueExprStart(slice, r_start) orelse return possibleOnesI32(slice[r_start .. slice.len - 1]);
                return possibleOnesI32(slice[l_start..r_start]) & possibleOnesI32(slice[r_start .. slice.len - 1]);
            },
            0x72, 0x73 => { // i32.or, i32.xor
                const r_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse return 0xffff_ffff;
                const l_start = findPrevSingleValueExprStart(slice, r_start) orelse return 0xffff_ffff;
                return possibleOnesI32(slice[l_start..r_start]) | possibleOnesI32(slice[r_start .. slice.len - 1]);
            },
            0x74 => { // i32.shl
                if (slice.len >= 2 and slice[slice.len - 2] == .i32_const) {
                    const sh: u5 = @truncate(@as(u32, @bitCast(slice[slice.len - 2].i32_const)));
                    const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return (@as(u32, 0xffff_ffff) << sh);
                    return possibleOnesI32(slice[l_start .. slice.len - 2]) << sh;
                }
                return 0xffff_ffff;
            },
            0x76 => { // i32.shr_u
                if (slice.len >= 2 and slice[slice.len - 2] == .i32_const) {
                    const sh: u5 = @truncate(@as(u32, @bitCast(slice[slice.len - 2].i32_const)));
                    const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return (@as(u32, 0xffff_ffff) >> sh);
                    return possibleOnesI32(slice[l_start .. slice.len - 2]) >> sh;
                }
                return 0xffff_ffff;
            },
            0x70 => { // i32.rem_u
                if (slice.len >= 2 and slice[slice.len - 2] == .i32_const) {
                    const d: u32 = @bitCast(slice[slice.len - 2].i32_const);
                    if (d == 1) return 0;
                    if (d > 1) {
                        const rem_mask: u32 = @as(u32, 0xffff_ffff) >> @intCast(@clz(d - 1));
                        const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return rem_mask;
                        return possibleOnesI32(slice[l_start .. slice.len - 2]) & rem_mask;
                    }
                }
                return 0xffff_ffff;
            },
            0xa7 => { // i32.wrap_i64
                return @truncate(possibleOnesI64(slice[0 .. slice.len - 1]));
            },
            else => return 0xffff_ffff,
        },
        .raw => |r| {
            if (r.len == 0) return 0xffff_ffff;
            return switch (r[0]) {
                0x2d => 0xff, // i32.load8_u
                0x2f => 0xffff, // i32.load16_u
                0x1b, 0x1c => blk: { // select
                    const c_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse break :blk 0xffff_ffff;
                    const f_start = findPrevSingleValueExprStart(slice, c_start) orelse break :blk 0xffff_ffff;
                    const t_start = findPrevSingleValueExprStart(slice, f_start) orelse break :blk 0xffff_ffff;
                    break :blk possibleOnesI32(slice[t_start..f_start]) | possibleOnesI32(slice[f_start..c_start]);
                },
                else => 0xffff_ffff,
            };
        },
        .if_ => |if_inst| {
            if (if_inst.has_else and if_inst.then_body.items.len > 0 and if_inst.else_body.items.len > 0) {
                return possibleOnesI32(if_inst.then_body.items) | possibleOnesI32(if_inst.else_body.items);
            }
            return 0xffff_ffff;
        },
        else => return 0xffff_ffff,
    }
}

fn possibleOnesI64(slice: []const Instr) u64 {
    if (slice.len == 0) return 0xffff_ffff_ffff_ffff;
    const last = slice[slice.len - 1];
    switch (last) {
        .i64_const => |c| return @bitCast(c),
        .numeric_op => |op| switch (op) {
            0x79, 0x7a, 0x7b => return 0x7f, // i64 clz, ctz, popcnt in 0..64
            0x83 => { // i64.and
                const r_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse return 0xffff_ffff_ffff_ffff;
                const l_start = findPrevSingleValueExprStart(slice, r_start) orelse return possibleOnesI64(slice[r_start .. slice.len - 1]);
                return possibleOnesI64(slice[l_start..r_start]) & possibleOnesI64(slice[r_start .. slice.len - 1]);
            },
            0x84, 0x85 => { // i64.or, i64.xor
                const r_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse return 0xffff_ffff_ffff_ffff;
                const l_start = findPrevSingleValueExprStart(slice, r_start) orelse return 0xffff_ffff_ffff_ffff;
                return possibleOnesI64(slice[l_start..r_start]) | possibleOnesI64(slice[r_start .. slice.len - 1]);
            },
            0x86 => { // i64.shl
                if (slice.len >= 2 and slice[slice.len - 2] == .i64_const) {
                    const sh: u6 = @truncate(@as(u64, @bitCast(slice[slice.len - 2].i64_const)));
                    const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return (@as(u64, 0xffff_ffff_ffff_ffff) << sh);
                    return possibleOnesI64(slice[l_start .. slice.len - 2]) << sh;
                }
                return 0xffff_ffff_ffff_ffff;
            },
            0x88 => { // i64.shr_u
                if (slice.len >= 2 and slice[slice.len - 2] == .i64_const) {
                    const sh: u6 = @truncate(@as(u64, @bitCast(slice[slice.len - 2].i64_const)));
                    const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return (@as(u64, 0xffff_ffff_ffff_ffff) >> sh);
                    return possibleOnesI64(slice[l_start .. slice.len - 2]) >> sh;
                }
                return 0xffff_ffff_ffff_ffff;
            },
            0x82 => { // i64.rem_u
                if (slice.len >= 2 and slice[slice.len - 2] == .i64_const) {
                    const d: u64 = @bitCast(slice[slice.len - 2].i64_const);
                    if (d == 1) return 0;
                    if (d > 1) {
                        const rem_mask: u64 = @as(u64, 0xffff_ffff_ffff_ffff) >> @intCast(@clz(d - 1));
                        const l_start = findPrevSingleValueExprStart(slice, slice.len - 2) orelse return rem_mask;
                        return possibleOnesI64(slice[l_start .. slice.len - 2]) & rem_mask;
                    }
                }
                return 0xffff_ffff_ffff_ffff;
            },
            0xad => { // i64.extend_i32_u
                return @as(u64, possibleOnesI32(slice[0 .. slice.len - 1]));
            },
            else => return 0xffff_ffff_ffff_ffff,
        },
        .raw => |r| {
            if (r.len == 0) return 0xffff_ffff_ffff_ffff;
            return switch (r[0]) {
                0x31 => 0xff, // i64.load8_u
                0x33 => 0xffff, // i64.load16_u
                0x35 => 0xffff_ffff, // i64.load32_u
                0x1b, 0x1c => blk: {
                    const c_start = findPrevSingleValueExprStart(slice, slice.len - 1) orelse break :blk 0xffff_ffff_ffff_ffff;
                    const f_start = findPrevSingleValueExprStart(slice, c_start) orelse break :blk 0xffff_ffff_ffff_ffff;
                    const t_start = findPrevSingleValueExprStart(slice, f_start) orelse break :blk 0xffff_ffff_ffff_ffff;
                    break :blk possibleOnesI64(slice[t_start..f_start]) | possibleOnesI64(slice[f_start..c_start]);
                },
                else => 0xffff_ffff_ffff_ffff,
            };
        },
        .if_ => |if_inst| {
            if (if_inst.has_else and if_inst.then_body.items.len > 0 and if_inst.else_body.items.len > 0) {
                return possibleOnesI64(if_inst.then_body.items) | possibleOnesI64(if_inst.else_body.items);
            }
            return 0xffff_ffff_ffff_ffff;
        },
        else => return 0xffff_ffff_ffff_ffff,
    }
}

fn extractLocalGetOrTee(inst: Instr) ?u32 {
    return switch (inst) {
        .local_get => |l| l,
        .local_tee => |l| l,
        else => null,
    };
}

fn emitOrFoldI32Eqz(arena: std.mem.Allocator, out: *InstrList) Error!bool {
    if (out.items.len >= 1) {
        switch (out.items[out.items.len - 1]) {
            .i32_const => |c| {
                out.items[out.items.len - 1] = .{ .i32_const = if (c == 0) 1 else 0 };
                return true;
            },
            .numeric_op => |prev_op| {
                if (invertComparisonOp(prev_op)) |inv| {
                    out.items[out.items.len - 1] = .{ .numeric_op = inv };
                    if (inv == 0x46 and out.items.len >= 2 and out.items[out.items.len - 2] == .i32_const and out.items[out.items.len - 2].i32_const == 0) {
                        out.items.len -= 2;
                        _ = try emitOrFoldI32Eqz(arena, out);
                    } else if (inv == 0x51 and out.items.len >= 2 and out.items[out.items.len - 2] == .i64_const and out.items[out.items.len - 2].i64_const == 0) {
                        out.items[out.items.len - 2] = .{ .numeric_op = 0x50 };
                        out.items.len -= 1;
                    }
                    return true;
                }
                if (prev_op == 0x45 and out.items.len >= 2) {
                    const before_eqz = out.items[0 .. out.items.len - 1];
                    if (isBoolProducer(before_eqz[before_eqz.len - 1]) or possibleOnesI32(before_eqz) <= 1) {
                        out.items.len -= 1;
                        return true;
                    }
                }
            },
            else => {},
        }
    }
    out.append(arena, .{ .numeric_op = 0x45 }) catch return error.OutOfMemory;
    return false;
}

fn foldConstants(arena: std.mem.Allocator, list: *InstrList, optimize_mode: OptimizeMode) Error!bool {
    var changed = false;

    for (list.items) |*inst| {
        switch (inst.*) {
            .block => |b| {
                if (try foldConstants(arena, &b.body, optimize_mode)) changed = true;
            },
            .loop => |l| {
                if (try foldConstants(arena, &l.body, optimize_mode)) changed = true;
            },
            .if_ => |i| {
                if (try foldConstants(arena, &i.then_body, optimize_mode)) changed = true;
                if (i.has_else and try foldConstants(arena, &i.else_body, optimize_mode)) changed = true;
            },
            else => {},
        }
    }

    var out = try newInstrList(arena, list.items.len);

    for (list.items) |inst| {
        switch (inst) {
            .numeric_op => |op| {
                if (op == 0x45) {
                    if (try emitOrFoldI32Eqz(arena, &out)) {
                        changed = true;
                    }
                    continue;
                }
                if (op == 0x50 and out.items.len >= 1 and out.items[out.items.len - 1] == .numeric_op and out.items[out.items.len - 1].numeric_op == 0x85) {
                    out.items[out.items.len - 1] = .{ .numeric_op = 0x51 };
                    if (out.items.len >= 2 and out.items[out.items.len - 2] == .i64_const and out.items[out.items.len - 2].i64_const == 0) {
                        out.items[out.items.len - 2] = .{ .numeric_op = 0x50 };
                        out.items.len -= 1;
                    }
                    changed = true;
                    continue;
                }
                // Elide redundant bitmasks on shift/rotate counts (Wasm shifts/rotates mask mod 32/64 in hardware)
                switch (op) {
                    0x74...0x78 => {
                        if (out.items.len >= 2 and
                            out.items[out.items.len - 2] == .i32_const and
                            (@as(u32, @bitCast(out.items[out.items.len - 2].i32_const)) & 31) == 31 and
                            out.items[out.items.len - 1] == .numeric_op and
                            out.items[out.items.len - 1].numeric_op == 0x71)
                        {
                            out.items.len -= 2;
                            changed = true;
                        }
                    },
                    0x86...0x8a => {
                        if (out.items.len >= 2 and
                            out.items[out.items.len - 2] == .i64_const and
                            (@as(u64, @bitCast(out.items[out.items.len - 2].i64_const)) & 63) == 63 and
                            out.items[out.items.len - 1] == .numeric_op and
                            out.items[out.items.len - 1].numeric_op == 0x83)
                        {
                            out.items.len -= 2;
                            changed = true;
                        } else if (out.items.len >= 3 and
                            out.items[out.items.len - 3] == .i32_const and
                            (@as(u32, @bitCast(out.items[out.items.len - 3].i32_const)) & 63) == 63 and
                            out.items[out.items.len - 2] == .numeric_op and
                            out.items[out.items.len - 2].numeric_op == 0x71 and
                            out.items[out.items.len - 1] == .numeric_op and
                            (out.items[out.items.len - 1].numeric_op == 0xac or out.items[out.items.len - 1].numeric_op == 0xad))
                        {
                            out.items[out.items.len - 3] = out.items[out.items.len - 1];
                            out.items.len -= 2;
                            changed = true;
                        }
                    },
                    else => {},
                }
                if (out.items.len >= 1) {
                    switch (out.items[out.items.len - 1]) {
                        .i32_const => |a| {
                            if (foldI32Unary(a, op)) |folded| {
                                out.items[out.items.len - 1] = folded;
                                changed = true;
                                continue;
                            }
                        },
                        .i64_const => |a| {
                            if (foldI64Unary(a, op)) |folded| {
                                out.items[out.items.len - 1] = folded;
                                changed = true;
                                continue;
                            }
                        },
                        .numeric_op => |prev_op| {
                            // `i32.wrap_i64` of `i64.extend_i32_s` or `i64.extend_i32_u` -> elide both
                            if (op == 0xa7 and (prev_op == 0xac or prev_op == 0xad)) {
                                _ = out.pop();
                                changed = true;
                                continue;
                            }
                            // Float unary idempotents: abs(abs(x)) -> abs(x), abs(neg(x)) -> abs(x), neg(neg(x)) -> x
                            if (op == 0x8b and (prev_op == 0x8b or prev_op == 0x8c)) {
                                out.items[out.items.len - 1] = .{ .numeric_op = 0x8b };
                                changed = true;
                                continue;
                            }
                            if (op == 0x8c and prev_op == 0x8c) {
                                _ = out.pop();
                                changed = true;
                                continue;
                            }
                            if (op == 0x99 and (prev_op == 0x99 or prev_op == 0x9a)) {
                                out.items[out.items.len - 1] = .{ .numeric_op = 0x99 };
                                changed = true;
                                continue;
                            }
                            if (op == 0x9a and prev_op == 0x9a) {
                                _ = out.pop();
                                changed = true;
                                continue;
                            }
                        },
                        .raw => {
                            // Fuse `extend*_s` of `load*_u` into `load*_s`
                            if (op >= 0xc0 and op <= 0xc4) {
                                if (decodeLoadAccess(out.items[out.items.len - 1])) |load_acc| {
                                    const fused_opc: ?u8 = switch (op) {
                                        0xc0 => if (load_acc.opcode == 0x2d) @as(u8, 0x2c) else null,
                                        0xc1 => if (load_acc.opcode == 0x2f) @as(u8, 0x2e) else null,
                                        0xc2 => if (load_acc.opcode == 0x31) @as(u8, 0x30) else null,
                                        0xc3 => if (load_acc.opcode == 0x33) @as(u8, 0x32) else null,
                                        0xc4 => if (load_acc.opcode == 0x35) @as(u8, 0x34) else null,
                                        else => null,
                                    };
                                    if (fused_opc) |new_opc| {
                                        const new_raw = arena.dupe(u8, out.items[out.items.len - 1].raw) catch return error.OutOfMemory;
                                        new_raw[0] = new_opc;
                                        out.items[out.items.len - 1] = .{ .raw = new_raw };
                                        changed = true;
                                        continue;
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
                if (out.items.len >= 2) {
                    if (out.items[out.items.len - 2] == .i32_const and out.items[out.items.len - 1] == .i32_const) {
                        const a = out.items[out.items.len - 2].i32_const;
                        const b = out.items[out.items.len - 1].i32_const;
                        if (foldI32Binary(a, b, op)) |folded| {
                            out.items[out.items.len - 2] = folded;
                            out.items.len -= 1;
                            changed = true;
                            continue;
                        }
                    } else if (out.items[out.items.len - 2] == .i64_const and out.items[out.items.len - 1] == .i64_const) {
                        const a = out.items[out.items.len - 2].i64_const;
                        const b = out.items[out.items.len - 1].i64_const;
                        if (foldI64Binary(a, b, op)) |folded| {
                            out.items[out.items.len - 2] = folded;
                            out.items.len -= 1;
                            changed = true;
                            continue;
                        }
                    } else if (out.items[out.items.len - 2] == .local_get and out.items[out.items.len - 1] == .local_get and
                        out.items[out.items.len - 2].local_get == out.items[out.items.len - 1].local_get)
                    {
                        // Same-local integer binary/comparison folds
                        switch (op) {
                            0x6b, 0x73, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x52, 0x53, 0x54, 0x55, 0x56 => {
                                out.items[out.items.len - 2] = .{ .i32_const = 0 };
                                out.items.len -= 1;
                                changed = true;
                                continue;
                            },
                            0x7d, 0x85 => {
                                out.items[out.items.len - 2] = .{ .i64_const = 0 };
                                out.items.len -= 1;
                                changed = true;
                                continue;
                            },
                            0x71, 0x72, 0x83, 0x84 => {
                                out.items.len -= 1;
                                changed = true;
                                continue;
                            },
                            0x46, 0x4c, 0x4d, 0x4e, 0x4f, 0x51, 0x57, 0x58, 0x59, 0x5a => {
                                out.items[out.items.len - 2] = .{ .i32_const = 1 };
                                out.items.len -= 1;
                                changed = true;
                                continue;
                            },
                            else => {},
                        }
                    }
                }

                // Constant reassociation: (x +- c1) +- c2 and associative bitwise
                if (out.items.len >= 3) {
                    if ((op == 0x6a or op == 0x6b) and
                        out.items[out.items.len - 1] == .i32_const and
                        out.items[out.items.len - 2] == .numeric_op and
                        (out.items[out.items.len - 2].numeric_op == 0x6a or out.items[out.items.len - 2].numeric_op == 0x6b) and
                        out.items[out.items.len - 3] == .i32_const)
                    {
                        const c1 = out.items[out.items.len - 3].i32_const;
                        const op1 = out.items[out.items.len - 2].numeric_op;
                        const c2 = out.items[out.items.len - 1].i32_const;
                        const d1: i32 = if (op1 == 0x6a) c1 else 0 -% c1;
                        const d2: i32 = if (op == 0x6a) c2 else 0 -% c2;
                        const total: i32 = d1 +% d2;
                        if (total == 0) {
                            out.items.len -= 3;
                        } else {
                            out.items[out.items.len - 3] = .{ .i32_const = total };
                            out.items[out.items.len - 2] = .{ .numeric_op = 0x6a };
                            out.items.len -= 1;
                        }
                        changed = true;
                        continue;
                    }
                    if ((op == 0x71 or op == 0x72 or op == 0x73) and
                        out.items[out.items.len - 1] == .i32_const and
                        out.items[out.items.len - 2] == .numeric_op and
                        out.items[out.items.len - 2].numeric_op == op and
                        out.items[out.items.len - 3] == .i32_const)
                    {
                        const c1 = out.items[out.items.len - 3].i32_const;
                        const c2 = out.items[out.items.len - 1].i32_const;
                        const combined: i32 = switch (op) {
                            0x71 => c1 & c2,
                            0x72 => c1 | c2,
                            0x73 => c1 ^ c2,
                            else => unreachable,
                        };
                        const is_identity = switch (op) {
                            0x71 => combined == -1,
                            0x72, 0x73 => combined == 0,
                            else => unreachable,
                        };
                        if (is_identity) {
                            out.items.len -= 3;
                        } else {
                            out.items[out.items.len - 3] = .{ .i32_const = combined };
                            out.items.len -= 1;
                        }
                        changed = true;
                        continue;
                    }
                    if ((op == 0x7c or op == 0x7d) and
                        out.items[out.items.len - 1] == .i64_const and
                        out.items[out.items.len - 2] == .numeric_op and
                        (out.items[out.items.len - 2].numeric_op == 0x7c or out.items[out.items.len - 2].numeric_op == 0x7d) and
                        out.items[out.items.len - 3] == .i64_const)
                    {
                        const c1 = out.items[out.items.len - 3].i64_const;
                        const op1 = out.items[out.items.len - 2].numeric_op;
                        const c2 = out.items[out.items.len - 1].i64_const;
                        const d1: i64 = if (op1 == 0x7c) c1 else 0 -% c1;
                        const d2: i64 = if (op == 0x7c) c2 else 0 -% c2;
                        const total: i64 = d1 +% d2;
                        if (total == 0) {
                            out.items.len -= 3;
                        } else {
                            out.items[out.items.len - 3] = .{ .i64_const = total };
                            out.items[out.items.len - 2] = .{ .numeric_op = 0x7c };
                            out.items.len -= 1;
                        }
                        changed = true;
                        continue;
                    }
                    if ((op == 0x83 or op == 0x84 or op == 0x85) and
                        out.items[out.items.len - 1] == .i64_const and
                        out.items[out.items.len - 2] == .numeric_op and
                        out.items[out.items.len - 2].numeric_op == op and
                        out.items[out.items.len - 3] == .i64_const)
                    {
                        const c1 = out.items[out.items.len - 3].i64_const;
                        const c2 = out.items[out.items.len - 1].i64_const;
                        const combined: i64 = switch (op) {
                            0x83 => c1 & c2,
                            0x84 => c1 | c2,
                            0x85 => c1 ^ c2,
                            else => unreachable,
                        };
                        const is_identity = switch (op) {
                            0x83 => combined == -1,
                            0x84, 0x85 => combined == 0,
                            else => unreachable,
                        };
                        if (is_identity) {
                            out.items.len -= 3;
                        } else {
                            out.items[out.items.len - 3] = .{ .i64_const = combined };
                            out.items.len -= 1;
                        }
                        changed = true;
                        continue;
                    }
                }

                // Single-constant right-operand peepholes
                if (out.items.len >= 1) {
                    switch (out.items[out.items.len - 1]) {
                        .i32_const => |rhs| {
                            const rhs_u: u32 = @bitCast(rhs);
                            const shift_amt: u5 = @truncate(rhs_u);
                            switch (op) {
                                0x6a, 0x6b, 0x72 => if (rhs == 0) {
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x73 => {
                                    if (rhs == 0) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs == 1 and out.items.len >= 2) {
                                        const lhs_slice = out.items[0 .. out.items.len - 1];
                                        if (isBoolProducer(lhs_slice[lhs_slice.len - 1]) or possibleOnesI32(lhs_slice) <= 1) {
                                            out.items.len -= 1;
                                            _ = try emitOrFoldI32Eqz(arena, &out);
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                0x71 => {
                                    if (rhs == -1 or (out.items.len >= 2 and isBoolProducer(out.items[out.items.len - 2]) and (rhs & 1) == 1)) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (out.items.len >= 2) {
                                        if (findPrevSingleValueExprStart(out.items, out.items.len - 1)) |lhs_start| {
                                            const lhs_slice = out.items[lhs_start .. out.items.len - 1];
                                            if ((possibleOnesI32(lhs_slice) & ~rhs_u) == 0) {
                                                out.items.len -= 1;
                                                changed = true;
                                                continue;
                                            }
                                        }
                                    }
                                },
                                0x74, 0x75, 0x76, 0x77, 0x78 => if (shift_amt == 0) {
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x46 => {
                                    if (rhs == 0) {
                                        out.items.len -= 1;
                                        _ = try emitOrFoldI32Eqz(arena, &out);
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs == 1 and out.items.len >= 2) {
                                        const lhs_slice = out.items[0 .. out.items.len - 1];
                                        if (isBoolProducer(lhs_slice[lhs_slice.len - 1]) or possibleOnesI32(lhs_slice) <= 1) {
                                            out.items.len -= 1;
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                0x47 => {
                                    if (rhs == 0 and out.items.len >= 2) {
                                        const lhs_slice = out.items[0 .. out.items.len - 1];
                                        if (lhs_slice[lhs_slice.len - 1] == .numeric_op and lhs_slice[lhs_slice.len - 1].numeric_op == 0x73) {
                                            out.items[out.items.len - 2] = .{ .numeric_op = 0x47 };
                                            out.items.len -= 1;
                                            changed = true;
                                            continue;
                                        }
                                        if (isBoolProducer(lhs_slice[lhs_slice.len - 1]) or possibleOnesI32(lhs_slice) <= 1) {
                                            out.items.len -= 1;
                                            changed = true;
                                            continue;
                                        }
                                    }
                                    if (rhs == 1 and out.items.len >= 2) {
                                        const lhs_slice = out.items[0 .. out.items.len - 1];
                                        if (isBoolProducer(lhs_slice[lhs_slice.len - 1]) or possibleOnesI32(lhs_slice) <= 1) {
                                            out.items.len -= 1;
                                            _ = try emitOrFoldI32Eqz(arena, &out);
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                0x6c => {
                                    if (rhs == 1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs_u > 1 and std.math.isPowerOfTwo(rhs_u)) {
                                        out.items[out.items.len - 1] = .{ .i32_const = @intCast(@ctz(rhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x74 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                    if (optimize_mode == .fast and out.items.len >= 2) {
                                        if (extractLocalGetOrTee(out.items[out.items.len - 2])) |l| {
                                            if (rhs_u > 2 and std.math.isPowerOfTwo(rhs_u - 1)) {
                                                const k: i32 = @intCast(@ctz(rhs_u - 1));
                                                out.items[out.items.len - 1] = .{ .i32_const = k };
                                                try out.appendSlice(arena, &.{
                                                    .{ .numeric_op = 0x74 }, // i32.shl
                                                    .{ .local_get = l },
                                                    .{ .numeric_op = 0x6a }, // i32.add
                                                });
                                                changed = true;
                                                continue;
                                            }
                                            if (rhs_u > 2 and rhs_u < 0x8000_0000 and std.math.isPowerOfTwo(rhs_u + 1)) {
                                                const k: i32 = @intCast(@ctz(rhs_u + 1));
                                                out.items[out.items.len - 1] = .{ .i32_const = k };
                                                try out.appendSlice(arena, &.{
                                                    .{ .numeric_op = 0x74 }, // i32.shl
                                                    .{ .local_get = l },
                                                    .{ .numeric_op = 0x6b }, // i32.sub
                                                });
                                                changed = true;
                                                continue;
                                            }
                                        }
                                    }
                                },
                                0x6d => {
                                    if (rhs == 1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (optimize_mode == .fast and rhs > 1 and out.items.len >= 2) {
                                        if (extractLocalGetOrTee(out.items[out.items.len - 2])) |l| {
                                            out.items.len -= 1;
                                            try emitStrengthReducedDivS32(arena, &out, rhs_u, l);
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                0x6e => {
                                    if (rhs_u == 1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs_u > 1 and std.math.isPowerOfTwo(rhs_u)) {
                                        out.items[out.items.len - 1] = .{ .i32_const = @intCast(@ctz(rhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x76 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                    if (optimize_mode == .fast and rhs_u > 1 and out.items.len >= 2) {
                                        const lhs_local = extractLocalGetOrTee(out.items[out.items.len - 2]);
                                        const saved_len = out.items.len - 1;
                                        out.items.len = saved_len;
                                        if (try emitMagicDivU32(arena, &out, rhs_u, lhs_local)) {
                                            changed = true;
                                            continue;
                                        }
                                        out.append(arena, .{ .i32_const = rhs }) catch return error.OutOfMemory;
                                    }
                                },
                                0x6f => {
                                    if (optimize_mode == .fast and rhs > 1 and out.items.len >= 2) {
                                        if (extractLocalGetOrTee(out.items[out.items.len - 2])) |l| {
                                            out.items[out.items.len - 1] = .{ .local_get = l };
                                            try emitStrengthReducedDivS32(arena, &out, rhs_u, l);
                                            try out.appendSlice(arena, &.{
                                                .{ .i32_const = rhs },
                                                .{ .numeric_op = 0x6c }, // i32.mul
                                                .{ .numeric_op = 0x6b }, // i32.sub
                                            });
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                0x70 => {
                                    if (rhs_u >= 1 and std.math.isPowerOfTwo(rhs_u)) {
                                        out.items[out.items.len - 1] = .{ .i32_const = @bitCast(rhs_u - 1) };
                                        out.append(arena, .{ .numeric_op = 0x71 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                    if (optimize_mode == .fast and rhs_u > 1 and out.items.len >= 2) {
                                        if (extractLocalGetOrTee(out.items[out.items.len - 2])) |l| {
                                            out.items[out.items.len - 1] = .{ .local_get = l };
                                            _ = try emitMagicDivU32(arena, &out, rhs_u, l);
                                            try out.appendSlice(arena, &.{
                                                .{ .i32_const = rhs },
                                                .{ .numeric_op = 0x6c }, // i32.mul
                                                .{ .numeric_op = 0x6b }, // i32.sub
                                            });
                                            changed = true;
                                            continue;
                                        }
                                    }
                                },
                                else => {},
                            }
                        },
                        .i64_const => |rhs| {
                            const rhs_u: u64 = @bitCast(rhs);
                            const shift_amt: u6 = @truncate(rhs_u);
                            switch (op) {
                                0x7c, 0x7d, 0x84, 0x85 => if (rhs == 0) {
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x83 => {
                                    if (rhs == -1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (out.items.len >= 2) {
                                        if (findPrevSingleValueExprStart(out.items, out.items.len - 1)) |lhs_start| {
                                            const lhs_slice = out.items[lhs_start .. out.items.len - 1];
                                            if ((possibleOnesI64(lhs_slice) & ~rhs_u) == 0) {
                                                out.items.len -= 1;
                                                changed = true;
                                                continue;
                                            }
                                        }
                                    }
                                },
                                0x86, 0x87, 0x88, 0x89, 0x8a => if (shift_amt == 0) {
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x51 => if (rhs == 0) {
                                    out.items[out.items.len - 1] = .{ .numeric_op = 0x50 };
                                    changed = true;
                                    continue;
                                },
                                0x7e => {
                                    if (rhs == 1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs_u > 1 and std.math.isPowerOfTwo(rhs_u)) {
                                        out.items[out.items.len - 1] = .{ .i64_const = @intCast(@ctz(rhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x86 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                    if (optimize_mode == .fast and out.items.len >= 2) {
                                        if (extractLocalGetOrTee(out.items[out.items.len - 2])) |l| {
                                            if (rhs_u > 2 and std.math.isPowerOfTwo(rhs_u - 1)) {
                                                const k: i64 = @intCast(@ctz(rhs_u - 1));
                                                out.items[out.items.len - 1] = .{ .i64_const = k };
                                                try out.appendSlice(arena, &.{
                                                    .{ .numeric_op = 0x86 }, // i64.shl
                                                    .{ .local_get = l },
                                                    .{ .numeric_op = 0x7c }, // i64.add
                                                });
                                                changed = true;
                                                continue;
                                            }
                                            if (rhs_u > 2 and rhs_u < 0x8000_0000_0000_0000 and std.math.isPowerOfTwo(rhs_u + 1)) {
                                                const k: i64 = @intCast(@ctz(rhs_u + 1));
                                                out.items[out.items.len - 1] = .{ .i64_const = k };
                                                try out.appendSlice(arena, &.{
                                                    .{ .numeric_op = 0x86 }, // i64.shl
                                                    .{ .local_get = l },
                                                    .{ .numeric_op = 0x7d }, // i64.sub
                                                });
                                                changed = true;
                                                continue;
                                            }
                                        }
                                    }
                                },
                                0x7f => if (rhs == 1) {
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x80 => {
                                    if (rhs_u == 1) {
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (rhs_u > 1 and std.math.isPowerOfTwo(rhs_u)) {
                                        out.items[out.items.len - 1] = .{ .i64_const = @intCast(@ctz(rhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x88 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                },
                                0x82 => if (rhs_u >= 1 and std.math.isPowerOfTwo(rhs_u)) {
                                    out.items[out.items.len - 1] = .{ .i64_const = @bitCast(rhs_u - 1) };
                                    out.append(arena, .{ .numeric_op = 0x83 }) catch return error.OutOfMemory;
                                    changed = true;
                                    continue;
                                },
                                else => {},
                            }
                        },
                        else => {},
                    }
                }

                // Commutative left-constant peepholes when RHS is a pure zero-pop instruction
                if (out.items.len >= 2 and isPureZeroPopInstr(out.items[out.items.len - 1])) {
                    const rhs_inst = out.items[out.items.len - 1];
                    switch (out.items[out.items.len - 2]) {
                        .i32_const => |lhs| {
                            const lhs_u: u32 = @bitCast(lhs);
                            switch (op) {
                                0x6a, 0x72, 0x73 => if (lhs == 0) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x71 => if (lhs == -1) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x46 => if (lhs == 0) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items[out.items.len - 1] = .{ .numeric_op = 0x45 };
                                    changed = true;
                                    continue;
                                },
                                0x6c => {
                                    if (lhs == 1) {
                                        out.items[out.items.len - 2] = rhs_inst;
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (lhs_u > 1 and std.math.isPowerOfTwo(lhs_u)) {
                                        out.items[out.items.len - 2] = rhs_inst;
                                        out.items[out.items.len - 1] = .{ .i32_const = @intCast(@ctz(lhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x74 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                },
                                else => {},
                            }
                        },
                        .i64_const => |lhs| {
                            const lhs_u: u64 = @bitCast(lhs);
                            switch (op) {
                                0x7c, 0x84, 0x85 => if (lhs == 0) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x83 => if (lhs == -1) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items.len -= 1;
                                    changed = true;
                                    continue;
                                },
                                0x51 => if (lhs == 0) {
                                    out.items[out.items.len - 2] = rhs_inst;
                                    out.items[out.items.len - 1] = .{ .numeric_op = 0x50 };
                                    changed = true;
                                    continue;
                                },
                                0x7e => {
                                    if (lhs == 1) {
                                        out.items[out.items.len - 2] = rhs_inst;
                                        out.items.len -= 1;
                                        changed = true;
                                        continue;
                                    }
                                    if (lhs_u > 1 and std.math.isPowerOfTwo(lhs_u)) {
                                        out.items[out.items.len - 2] = rhs_inst;
                                        out.items[out.items.len - 1] = .{ .i64_const = @intCast(@ctz(lhs_u)) };
                                        out.append(arena, .{ .numeric_op = 0x86 }) catch return error.OutOfMemory;
                                        changed = true;
                                        continue;
                                    }
                                },
                                else => {},
                            }
                        },
                        else => {},
                    }
                }
            },
            .raw => |r| {
                if (r.len > 0 and (r[0] == 0x1b or r[0] == 0x1c)) {
                    // `select` on `i32.eqz`: swap pure zero-pop arms and pop `i32.eqz`
                    if (out.items.len >= 1 and out.items[out.items.len - 1] == .numeric_op and out.items[out.items.len - 1].numeric_op == 0x45) {
                        if (findPrevSingleValueExprStart(out.items, out.items.len - 1)) |cond_start| {
                            if (cond_start >= 2 and isPureZeroPopInstr(out.items[cond_start - 2]) and isPureZeroPopInstr(out.items[cond_start - 1])) {
                                const tmp = out.items[cond_start - 2];
                                out.items[cond_start - 2] = out.items[cond_start - 1];
                                out.items[cond_start - 1] = tmp;
                                _ = out.pop();
                                changed = true;
                            }
                        }
                    }
                    // `select(a, a, cond) -> a` and constant-cond `select` when arms/cond are pure zero-pop
                    if (out.items.len >= 3 and
                        isPureZeroPopInstr(out.items[out.items.len - 3]) and
                        isPureZeroPopInstr(out.items[out.items.len - 2]) and
                        isPureZeroPopInstr(out.items[out.items.len - 1]))
                    {
                        const val1 = out.items[out.items.len - 3];
                        const val2 = out.items[out.items.len - 2];
                        const cond = out.items[out.items.len - 1];
                        if (instrEql(val1, val2)) {
                            out.items.len -= 2;
                            changed = true;
                            continue;
                        }
                        if (cond == .i32_const) {
                            out.items[out.items.len - 3] = if (cond.i32_const != 0) val1 else val2;
                            out.items.len -= 2;
                            changed = true;
                            continue;
                        }
                    }
                }
            },
            else => {},
        }
        out.append(arena, inst) catch return error.OutOfMemory;
    }
    list.* = out;
    return changed;
}

// ── Pass B: Control-Flow Simplification ──────────────────────────────────

fn hasBranchToDepth(instrs: []const Instr, target_depth: u32) bool {
    for (instrs) |inst| {
        switch (inst) {
            .br => |l| if (l == target_depth) return true,
            .br_if => |l| if (l == target_depth) return true,
            .br_table => |targets| {
                for (targets) |l| {
                    if (l == target_depth) return true;
                }
            },
            .block => |b| if (hasBranchToDepth(b.body.items, target_depth + 1)) return true,
            .loop => |l| if (hasBranchToDepth(l.body.items, target_depth + 1)) return true,
            .if_ => |i| {
                if (hasBranchToDepth(i.then_body.items, target_depth + 1)) return true;
                if (i.has_else and hasBranchToDepth(i.else_body.items, target_depth + 1)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn canInlineBlock(body: []const Instr) bool {
    for (body) |inst| {
        if (inst.isUnconditionalTransfer()) return false;
    }
    return !hasBranchToDepth(body, 0);
}

fn decrementOuterLabels(instrs: []Instr, min_depth: u32) void {
    for (instrs) |*inst| {
        switch (inst.*) {
            .br => |*l| if (l.* > min_depth) {
                l.* -= 1;
            },
            .br_if => |*l| if (l.* > min_depth) {
                l.* -= 1;
            },
            .br_table => |targets| {
                for (targets) |*l| {
                    if (l.* > min_depth) l.* -= 1;
                }
            },
            .block => |b| decrementOuterLabels(b.body.items, min_depth + 1),
            .loop => |l| decrementOuterLabels(l.body.items, min_depth + 1),
            .if_ => |i| {
                decrementOuterLabels(i.then_body.items, min_depth + 1);
                if (i.has_else) decrementOuterLabels(i.else_body.items, min_depth + 1);
            },
            else => {},
        }
    }
}

fn isBranchFreeStraightLine(instrs: []const Instr) bool {
    for (instrs) |inst| {
        switch (inst) {
            .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_ => return false,
            else => {},
        }
    }
    return true;
}

fn sliceStackDelta(instrs: []const Instr) ?isize {
    var height: isize = 0;
    for (instrs) |inst| {
        const pops_and_pushes: struct { pops: isize, pushes: isize } = switch (inst) {
            .nop => .{ .pops = 0, .pushes = 0 },
            .local_get, .i32_const, .i64_const, .ref_func => .{ .pops = 0, .pushes = 1 },
            .local_set => .{ .pops = 1, .pushes = 0 },
            .local_tee => .{ .pops = 1, .pushes = 1 },
            .numeric_op => |op| switch (op) {
                0x45, 0x50, 0x67...0x69, 0x79...0x7b, 0x8b...0x91, 0x99...0x9f, 0xa7...0xc4 => .{ .pops = 1, .pushes = 1 },
                0x46...0x4f, 0x51...0x66, 0x6a...0x78, 0x7c...0x8a, 0x92...0x98, 0xa0...0xa6 => .{ .pops = 2, .pushes = 1 },
                else => return null,
            },
            .raw => |r| blk: {
                if (r.len == 0) return null;
                break :blk switch (r[0]) {
                    0x1a, 0x24 => .{ .pops = 1, .pushes = 0 },
                    0x1b, 0x1c => .{ .pops = 3, .pushes = 1 },
                    0x36...0x3e => .{ .pops = 2, .pushes = 0 },
                    0x23, 0x3f, 0x43, 0x44, 0xd0 => .{ .pops = 0, .pushes = 1 },
                    0x28...0x35, 0x40, 0xd1 => .{ .pops = 1, .pushes = 1 },
                    0xfc => {
                        var p: usize = 1;
                        const sub = readU32(r, &p) catch return null;
                        break :blk switch (sub) {
                            0x00...0x07 => .{ .pops = 1, .pushes = 1 },
                            0x13, 0x14 => .{ .pops = 4, .pushes = 2 },
                            0x15, 0x16 => .{ .pops = 2, .pushes = 2 },
                            else => return null,
                        };
                    },
                    else => return null,
                };
            },
            else => return null,
        };
        if (height < pops_and_pushes.pops) return null;
        height = height - pops_and_pushes.pops + pops_and_pushes.pushes;
    }
    return height;
}

fn stripRedundantCondTests(out: *InstrList) bool {
    var stripped = false;
    while (out.items.len >= 2) {
        const prev = out.items[out.items.len - 2];
        const last = out.items[out.items.len - 1];
        if (prev == .i32_const and prev.i32_const == 0 and last == .numeric_op and last.numeric_op == 0x47) {
            out.items.len -= 2;
            stripped = true;
        } else if (prev == .numeric_op and prev.numeric_op == 0x45 and last == .numeric_op and last.numeric_op == 0x45) {
            out.items.len -= 2;
            stripped = true;
        } else {
            break;
        }
    }
    if (out.items.len >= 1 and out.items[out.items.len - 1] == .numeric_op and out.items[out.items.len - 1].numeric_op == 0x73) {
        out.items[out.items.len - 1] = .{ .numeric_op = 0x47 };
        stripped = true;
    }
    return stripped;
}

fn blockTypeArity(module: *const Mod.Module, bt: BlockTypeBytes) ?struct { params: usize, results: usize } {
    if (bt.len == 0) return null;
    if (bt.len == 1) {
        const b = bt.bytes[0];
        if (b == 0x40) return .{ .params = 0, .results = 0 };
        if (isAllowedValTypeByte(b)) return .{ .params = 0, .results = 1 };
    }
    var pos: usize = 0;
    const s33 = readS33(bt.slice(), &pos) catch return null;
    if (s33 < 0 or s33 >= module.module_types.items.len) return null;
    return switch (module.module_types.items[@intCast(s33)]) {
        .func_type => |ft| .{ .params = ft.params.len, .results = ft.results.len },
        else => null,
    };
}

fn blockEndsWithExactStack(module: *const Mod.Module, body: []const Instr, expected_results: usize) bool {
    var height: isize = 0;
    for (body) |inst| {
        switch (inst) {
            .nop => {},
            .local_get, .i32_const, .i64_const, .ref_func => height += 1,
            .local_set, .br_if => {
                if (height < 1) return false;
                height -= 1;
            },
            .local_tee => {
                if (height < 1) return false;
            },
            .block => |b| {
                const ar = blockTypeArity(module, b.block_type) orelse return false;
                const p: isize = @intCast(ar.params);
                const r: isize = @intCast(ar.results);
                if (height < p) return false;
                height = height - p + r;
            },
            .loop => |l| {
                const ar = blockTypeArity(module, l.block_type) orelse return false;
                const p: isize = @intCast(ar.params);
                const r: isize = @intCast(ar.results);
                if (height < p) return false;
                height = height - p + r;
            },
            .if_ => |i| {
                const ar = blockTypeArity(module, i.block_type) orelse return false;
                const p: isize = @intCast(ar.params + 1);
                const r: isize = @intCast(ar.results);
                if (height < p) return false;
                height = height - p + r;
            },
            .call => |fidx| {
                if (fidx >= module.funcs.items.len) return false;
                const sig = getFuncSignature(module, &module.funcs.items[fidx]) orelse return false;
                const p: isize = @intCast(sig.params.len);
                const r: isize = @intCast(sig.results.len);
                if (height < p) return false;
                height = height - p + r;
            },
            .numeric_op => |op| {
                const delta = depth0StackDelta(op) orelse return false;
                const pops: isize = if (delta == 0) 1 else if (delta == -1) 2 else return false;
                if (height < pops) return false;
                height += delta;
            },
            .raw => |r| {
                if (r.len == 0) return false;
                switch (r[0]) {
                    0x11 => {
                        var pos: usize = 1;
                        const tidx = readU32(r, &pos) catch return false;
                        if (tidx >= module.module_types.items.len) return false;
                        const ft = switch (module.module_types.items[tidx]) {
                            .func_type => |ft| ft,
                            else => return false,
                        };
                        const p: isize = @intCast(ft.params.len + 1);
                        const res: isize = @intCast(ft.results.len);
                        if (height < p) return false;
                        height = height - p + res;
                    },
                    0x1a, 0x24 => {
                        if (height < 1) return false;
                        height -= 1;
                    },
                    0x1b, 0x1c => {
                        if (height < 3) return false;
                        height -= 2;
                    },
                    0x23, 0x3f, 0x43, 0x44, 0xd0 => height += 1,
                    0x25, 0x28...0x35, 0x40, 0xd1 => {
                        if (height < 1) return false;
                    },
                    0x26, 0x36...0x3e => {
                        if (height < 2) return false;
                        height -= 2;
                    },
                    0xfc => {
                        var pos: usize = 1;
                        const sub = readU32(r, &pos) catch return false;
                        switch (sub) {
                            0x00...0x07 => if (height < 1) return false,
                            0x08, 0x0a, 0x0b, 0x0c, 0x0e, 0x11 => {
                                if (height < 3) return false;
                                height -= 3;
                            },
                            0x09, 0x0d => {},
                            0x10 => height += 1,
                            0x13, 0x14 => {
                                if (height < 4) return false;
                                height -= 2;
                            },
                            0x15, 0x16 => {
                                if (height < 2) return false;
                            },
                            else => return false,
                        }
                    },
                    0xfd => {
                        var pos: usize = 1;
                        const sub = readU32(r, &pos) catch return false;
                        const delta = depth0SimdStackDelta(sub) orelse return false;
                        const pops: isize = switch (sub) {
                            0x0c => 0,
                            0x0b, 0x58...0x5b => 2,
                            0x52, 0x105...0x10c, 0x113, 0x114 => 3,
                            else => if (delta == 0) @as(isize, 1) else if (delta == -1) @as(isize, 2) else return false,
                        };
                        if (height < pops) return false;
                        height += delta;
                    },
                    else => return false,
                }
            },
            .unreachable_, .br, .br_table, .return_, .return_call, .return_call_indirect => return false,
        }
    }
    return height == @as(isize, @intCast(expected_results));
}

const WasmTryGuardInfo = struct {
    err_local: u32,
    handler: []const Instr,
    handler_writes_err: bool,
};

fn matchWasmTryGuard(b: *const BlockInstr) ?WasmTryGuardInfo {
    if (!b.block_type.isEmpty()) return null;
    const items = b.body.items;
    if (items.len < 4) return null;
    if (items[0] != .local_get) return null;
    if (items[1] != .numeric_op or items[1].numeric_op != 0x45) return null; // i32.eqz
    if (items[2] != .br_if or items[2].br_if != 0) return null;
    const err_local = items[0].local_get;
    const handler = items[3..];
    if (handler.len == 0 or handler.len > 16) return null;
    const last = handler[handler.len - 1];
    switch (last) {
        .br => |l| if (l == 0) return null,
        .return_, .unreachable_, .return_call, .return_call_indirect => {},
        else => return null,
    }
    var writes_err = false;
    for (handler) |h| {
        switch (h) {
            .block, .loop, .if_, .br_if, .br_table => return null,
            .br => |l| if (l == 0) return null,
            .local_set => |x| if (x == err_local) {
                writes_err = true;
            },
            .local_tee => |x| if (x == err_local) {
                writes_err = true;
            },
            else => {},
        }
    }
    return .{
        .err_local = err_local,
        .handler = handler,
        .handler_writes_err = writes_err,
    };
}

fn findWasmConstErrAssignBefore(slice: []const Instr, exit_idx: usize, err_local: u32) ?i32 {
    var scanned: usize = 0;
    var idx = exit_idx;
    while (idx > 0 and scanned < 8) {
        idx -= 1;
        const inst = slice[idx];
        if (inst == .nop) continue;
        scanned += 1;
        switch (inst) {
            .local_set => |x| if (x == err_local) {
                if (idx == 0) return null;
                if (slice[idx - 1] == .i32_const) return slice[idx - 1].i32_const;
                return null;
            },
            .local_tee => |x| if (x == err_local) {
                if (idx == 0) return null;
                if (slice[idx - 1] == .i32_const) return slice[idx - 1].i32_const;
                return null;
            },
            .local_get => |x| if (x == err_local) return null,
            .block, .loop, .if_, .br, .br_if, .br_table, .return_, .unreachable_, .call, .return_call, .return_call_indirect => return null,
            .raw => |r| if (r.len > 0 and r[0] == 0x11) return null, // call_indirect
            else => {},
        }
    }
    return null;
}

fn checkWasmTryBlockExits(
    slice: []const Instr,
    depth: u32,
    val_blk: bool,
    err_local: u32,
    non_zero_exits: *usize,
    node_budget: *usize,
) bool {
    if (slice.len > node_budget.*) return false;
    node_budget.* -= slice.len;
    for (slice, 0..) |inst, idx| {
        switch (inst) {
            .block => |b| if (!checkWasmTryBlockExits(b.body.items, depth + 1, val_blk, err_local, non_zero_exits, node_budget)) return false,
            .loop => |l| if (!checkWasmTryBlockExits(l.body.items, depth + 1, val_blk, err_local, non_zero_exits, node_budget)) return false,
            .if_ => |i| {
                if (!checkWasmTryBlockExits(i.then_body.items, depth + 1, val_blk, err_local, non_zero_exits, node_budget)) return false;
                if (i.has_else and !checkWasmTryBlockExits(i.else_body.items, depth + 1, val_blk, err_local, non_zero_exits, node_budget)) return false;
            },
            .br_if => |l| if (l == depth) return false,
            .br_table => |targets| {
                for (targets) |t| {
                    if (t == depth) return false;
                }
            },
            .br => |l| if (l == depth) {
                const c: i32 = if (val_blk) blk_c: {
                    if (idx == 0 or slice[idx - 1] != .i32_const) return false;
                    break :blk_c slice[idx - 1].i32_const;
                } else (findWasmConstErrAssignBefore(slice, idx, err_local) orelse return false);
                if (c != 0) non_zero_exits.* += 1;
            },
            else => {},
        }
    }
    if (depth == 0) {
        if (slice.len == 0) return false;
        if (!slice[slice.len - 1].isUnconditionalTransfer()) {
            const c: i32 = if (val_blk) blk_fc: {
                if (slice[slice.len - 1] != .i32_const) return false;
                break :blk_fc slice[slice.len - 1].i32_const;
            } else (findWasmConstErrAssignBefore(slice, slice.len, err_local) orelse return false);
            if (c != 0) non_zero_exits.* += 1;
        }
    }
    return true;
}

fn appendClonedWasmHandler(
    arena: std.mem.Allocator,
    out: *InstrList,
    handler: []const Instr,
    err_local: u32,
    const_val: i32,
    substitute_err: bool,
    depth_shift: u32,
) Error!void {
    for (handler) |h| {
        var copy = h;
        if (substitute_err and copy == .local_get and copy.local_get == err_local) {
            copy = .{ .i32_const = const_val };
        } else if (copy == .br) {
            copy = .{ .br = copy.br + depth_shift };
        }
        out.append(arena, copy) catch return error.OutOfMemory;
    }
}

fn rewriteWasmTryBlockExits(
    arena: std.mem.Allocator,
    list: *InstrList,
    depth: u32,
    val_blk: bool,
    err_local: u32,
    handler: []const Instr,
    substitute_err: bool,
) Error!void {
    const items = list.items;
    var out: InstrList = .empty;
    out.ensureTotalCapacity(arena, items.len + 4) catch return error.OutOfMemory;

    for (items, 0..) |inst, idx| {
        switch (inst) {
            .block => |b_in| {
                var b = b_in.*;
                try rewriteWasmTryBlockExits(arena, &b.body, depth + 1, val_blk, err_local, handler, substitute_err);
                out.append(arena, .{ .block = try create(arena, b) }) catch return error.OutOfMemory;
            },
            .loop => |l_in| {
                var l = l_in.*;
                try rewriteWasmTryBlockExits(arena, &l.body, depth + 1, val_blk, err_local, handler, substitute_err);
                out.append(arena, .{ .loop = try create(arena, l) }) catch return error.OutOfMemory;
            },
            .if_ => |i_in| {
                var i = i_in.*;
                try rewriteWasmTryBlockExits(arena, &i.then_body, depth + 1, val_blk, err_local, handler, substitute_err);
                if (i.has_else) {
                    try rewriteWasmTryBlockExits(arena, &i.else_body, depth + 1, val_blk, err_local, handler, substitute_err);
                }
                out.append(arena, .{ .if_ = try create(arena, i) }) catch return error.OutOfMemory;
            },
            .br => |l| {
                if (l == depth) {
                    if (val_blk) {
                        const c = items[idx - 1].i32_const;
                        out.append(arena, .{ .local_set = err_local }) catch return error.OutOfMemory;
                        if (c != 0) {
                            try appendClonedWasmHandler(arena, &out, handler, err_local, c, substitute_err, depth);
                        } else {
                            out.append(arena, inst) catch return error.OutOfMemory;
                        }
                    } else {
                        const c = findWasmConstErrAssignBefore(items, idx, err_local).?;
                        if (c != 0) {
                            try appendClonedWasmHandler(arena, &out, handler, err_local, c, substitute_err, depth);
                        } else {
                            out.append(arena, inst) catch return error.OutOfMemory;
                        }
                    }
                } else {
                    out.append(arena, inst) catch return error.OutOfMemory;
                }
            },
            else => out.append(arena, inst) catch return error.OutOfMemory,
        }
    }

    if (depth == 0 and items.len > 0 and !items[items.len - 1].isUnconditionalTransfer()) {
        if (val_blk) {
            const c = items[items.len - 1].i32_const;
            out.append(arena, .{ .local_set = err_local }) catch return error.OutOfMemory;
            if (c != 0) {
                try appendClonedWasmHandler(arena, &out, handler, err_local, c, substitute_err, 0);
            }
        } else {
            const c = findWasmConstErrAssignBefore(items, items.len, err_local).?;
            if (c != 0) {
                try appendClonedWasmHandler(arena, &out, handler, err_local, c, substitute_err, 0);
            }
        }
    }

    list.* = out;
}

fn simplifyControlFlow(arena: std.mem.Allocator, module: *const Mod.Module, list: *InstrList) Error!bool {
    var changed = false;

    for (list.items) |*inst| {
        switch (inst.*) {
            .block => |b| {
                if (try simplifyControlFlow(arena, module, &b.body)) changed = true;
            },
            .loop => |l| {
                if (try simplifyControlFlow(arena, module, &l.body)) changed = true;
            },
            .if_ => |i| {
                if (try simplifyControlFlow(arena, module, &i.then_body)) changed = true;
                if (i.has_else and try simplifyControlFlow(arena, module, &i.else_body)) changed = true;
            },
            else => {},
        }
    }

    var out = try newInstrList(arena, list.items.len);

    for (list.items) |inst| {
        switch (inst) {
            .nop => {
                changed = true;
                continue;
            },
            .br_if => |label| {
                if (stripRedundantCondTests(&out)) {
                    changed = true;
                }
                if (out.items.len > 0 and out.items[out.items.len - 1] == .i32_const) {
                    const cond = out.pop().?.i32_const;
                    changed = true;
                    if (cond != 0) {
                        out.append(arena, .{ .br = label }) catch return error.OutOfMemory;
                    }
                    continue;
                }
            },
            .if_ => |if_inst| {
                if (stripRedundantCondTests(&out)) {
                    changed = true;
                }
                if (out.items.len > 0 and out.items[out.items.len - 1] == .i32_const) {
                    const cond = out.pop().?.i32_const;
                    changed = true;
                    const chosen_body = if (cond != 0) if_inst.then_body else if_inst.else_body;
                    if (canInlineBlock(chosen_body.items)) {
                        decrementOuterLabels(chosen_body.items, 0);
                        out.appendSlice(arena, chosen_body.items) catch return error.OutOfMemory;
                    } else {
                        out.append(arena, .{
                            .block = try create(arena, BlockInstr{
                                .block_type = if_inst.block_type,
                                .body = chosen_body,
                            }),
                        }) catch return error.OutOfMemory;
                    }
                    continue;
                }
            },
            .block => |b_inst_in| {
                var b_inst = b_inst_in.*;

                // Chained inline `try` jump-threading: thread a guard block
                // (`local.get $err; i32.eqz; br_if 0; <handler>`) directly into an immediately
                // preceding void block (Variant A) or `block (result i32); local.set $err` (Variant B).
                if (matchWasmTryGuard(&b_inst)) |guard| blk_thread: {
                    const val_blk: bool = if (out.items.len >= 1 and
                        out.items[out.items.len - 1] == .block and
                        out.items[out.items.len - 1].block.block_type.isEmpty())
                        false
                    else if (out.items.len >= 2 and
                        out.items[out.items.len - 1] == .local_set and
                        out.items[out.items.len - 1].local_set == guard.err_local and
                        out.items[out.items.len - 2] == .block and
                        out.items[out.items.len - 2].block.block_type.len == 1 and
                        out.items[out.items.len - 2].block.block_type.bytes[0] == 0x7f)
                        true
                    else
                        break :blk_thread;

                    const target_idx = if (val_blk) out.items.len - 2 else out.items.len - 1;
                    var non_zero_exits: usize = 0;
                    var node_budget: usize = 2048;
                    if (!checkWasmTryBlockExits(
                        out.items[target_idx].block.body.items,
                        0,
                        val_blk,
                        guard.err_local,
                        &non_zero_exits,
                        &node_budget,
                    )) break :blk_thread;

                    const max_exits: usize = if (guard.handler.len <= 4)
                        12
                    else if (guard.handler.len <= 12)
                        4
                    else
                        1;
                    if (non_zero_exits > max_exits) {
                        break :blk_thread;
                    }

                    if (val_blk) {
                        _ = out.pop(); // drop `local.set $err`
                        out.items[target_idx].block.block_type = .{ .bytes = .{ 0x40, 0, 0, 0, 0 }, .len = 1 };
                    }
                    try rewriteWasmTryBlockExits(
                        arena,
                        &out.items[target_idx].block.body,
                        0,
                        val_blk,
                        guard.err_local,
                        guard.handler,
                        !guard.handler_writes_err,
                    );
                    // Strip trailing `br 0` and immediately inline the threaded block if possible
                    // so enclosing `try` blocks in the same pass see direct constant error exits.
                    var tb = out.items[target_idx].block.*;
                    if (tb.body.items.len > 0 and
                        tb.body.items[tb.body.items.len - 1] == .br and
                        tb.body.items[tb.body.items.len - 1].br == 0 and
                        blockEndsWithExactStack(module, tb.body.items[0 .. tb.body.items.len - 1], 0))
                    {
                        tb.body.items.len -= 1;
                    }
                    if (canInlineBlock(tb.body.items)) {
                        _ = out.pop();
                        decrementOuterLabels(tb.body.items, 0);
                        out.appendSlice(arena, tb.body.items) catch return error.OutOfMemory;
                    } else {
                        out.items[target_idx].block = try create(arena, tb);
                    }
                    changed = true;
                    continue;
                }

                // Strip redundant trailing `br 0` at the end of a `block` when the block's
                // top-level stack height matches its result arity exactly.
                if (b_inst.body.items.len > 0 and
                    b_inst.body.items[b_inst.body.items.len - 1] == .br and
                    b_inst.body.items[b_inst.body.items.len - 1].br == 0)
                {
                    if (blockTypeArity(module, b_inst.block_type)) |ar| {
                        if (ar.params == 0 and
                            blockEndsWithExactStack(module, b_inst.body.items[0 .. b_inst.body.items.len - 1], ar.results))
                        {
                            b_inst.body.items.len -= 1;
                            changed = true;
                        }
                    }
                }

                // Identity `!void` error-forwarding block tail:
                // `local.set X; block { local.get X; i32.eqz; br_if 0; local.get X; br 1; end }; i32.const 0; br 0`
                // inside a `block (result i32)` is equivalent to `local.tee X; br 0` (leaving the value on stack).
                if (b_inst.block_type.len == 1 and b_inst.block_type.bytes[0] == 0x7f and b_inst.body.items.len >= 3) {
                    const n = b_inst.body.items.len;
                    const has_br0 = b_inst.body.items[n - 1] == .br and b_inst.body.items[n - 1].br == 0;
                    const base = if (has_br0) n - 1 else n;
                    if (base >= 3 and
                        b_inst.body.items[base - 1] == .i32_const and b_inst.body.items[base - 1].i32_const == 0 and
                        b_inst.body.items[base - 2] == .block and b_inst.body.items[base - 3] == .local_set)
                    {
                        const x = b_inst.body.items[base - 3].local_set;
                        const inner = b_inst.body.items[base - 2].block;
                        if (inner.block_type.isEmpty() and inner.body.items.len == 5 and
                            inner.body.items[0] == .local_get and inner.body.items[0].local_get == x and
                            inner.body.items[1] == .numeric_op and inner.body.items[1].numeric_op == 0x45 and
                            inner.body.items[2] == .br_if and inner.body.items[2].br_if == 0 and
                            inner.body.items[3] == .local_get and inner.body.items[3].local_get == x and
                            inner.body.items[4] == .br and inner.body.items[4].br == 1)
                        {
                            b_inst.body.items[base - 3] = .{ .local_tee = x };
                            b_inst.body.items.len = base - 2;
                            changed = true;
                        }
                    }
                }
                if ((b_inst.block_type.isEmpty() and b_inst.body.items.len == 0) or
                    canInlineBlock(b_inst.body.items))
                {
                    changed = true;
                    decrementOuterLabels(b_inst.body.items, 0);
                    out.appendSlice(arena, b_inst.body.items) catch return error.OutOfMemory;
                    continue;
                }
                if (b_inst.block_type.isEmpty()) {
                    const items = b_inst.body.items;
                    if (items.len >= 3 and
                        items[items.len - 2] == .br_if and items[items.len - 2].br_if == 0 and
                        items[items.len - 1] == .br and items[items.len - 1].br >= 1)
                    {
                        const cond_slice = items[0 .. items.len - 2];
                        if (isBranchFreeStraightLine(cond_slice) and
                            sliceStackDelta(cond_slice) == @as(?isize, 1))
                        {
                            out.appendSlice(arena, cond_slice) catch return error.OutOfMemory;
                            out.append(arena, .{ .numeric_op = 0x45 }) catch return error.OutOfMemory; // i32.eqz
                            out.append(arena, .{ .br_if = items[items.len - 1].br - 1 }) catch return error.OutOfMemory;
                            changed = true;
                            continue;
                        }
                    }
                    if (items.len == 3 and
                        isPureZeroPopInstr(items[0]) and
                        items[1] == .br_if and items[1].br_if == 0 and
                        items[2] == .unreachable_)
                    {
                        var then_body: InstrList = .empty;
                        then_body.append(arena, .unreachable_) catch return error.OutOfMemory;
                        out.append(arena, items[0]) catch return error.OutOfMemory;
                        out.append(arena, .{ .numeric_op = 0x45 }) catch return error.OutOfMemory;
                        out.append(arena, .{
                            .if_ = try create(arena, IfInstr{
                                .block_type = b_inst.block_type,
                                .then_body = then_body,
                            }),
                        }) catch return error.OutOfMemory;
                        changed = true;
                        continue;
                    }
                    if (items.len == 4 and
                        isPureZeroPopInstr(items[0]) and
                        items[1] == .numeric_op and items[1].numeric_op == 0x45 and
                        items[2] == .br_if and items[2].br_if == 0 and
                        items[3] == .unreachable_)
                    {
                        var then_body: InstrList = .empty;
                        then_body.append(arena, .unreachable_) catch return error.OutOfMemory;
                        out.append(arena, items[0]) catch return error.OutOfMemory;
                        out.append(arena, .{
                            .if_ = try create(arena, IfInstr{
                                .block_type = b_inst.block_type,
                                .then_body = then_body,
                            }),
                        }) catch return error.OutOfMemory;
                        changed = true;
                        continue;
                    }
                    if (items.len >= 2 and
                        items[items.len - 1] == .unreachable_ and
                        items[items.len - 2] == .block)
                    {
                        const inner_blk = items[items.len - 2].block;
                        const inner_items = inner_blk.body.items;
                        if (inner_blk.block_type.isEmpty() and
                            inner_items.len >= 3 and
                            inner_items[inner_items.len - 2] == .br_if and inner_items[inner_items.len - 2].br_if == 0 and
                            inner_items[inner_items.len - 1] == .br and inner_items[inner_items.len - 1].br == 1)
                        {
                            const setup_slice = items[0 .. items.len - 2];
                            const cond_slice = inner_items[0 .. inner_items.len - 2];
                            if (isBranchFreeStraightLine(setup_slice) and
                                isBranchFreeStraightLine(cond_slice) and
                                sliceStackDelta(setup_slice) == @as(?isize, 0) and
                                sliceStackDelta(cond_slice) == @as(?isize, 1))
                            {
                                var then_body: InstrList = .empty;
                                then_body.append(arena, .unreachable_) catch return error.OutOfMemory;
                                out.appendSlice(arena, setup_slice) catch return error.OutOfMemory;
                                out.appendSlice(arena, cond_slice) catch return error.OutOfMemory;
                                out.append(arena, .{
                                    .if_ = try create(arena, IfInstr{
                                        .block_type = b_inst.block_type,
                                        .then_body = then_body,
                                    }),
                                }) catch return error.OutOfMemory;
                                changed = true;
                                continue;
                            }
                        }
                    }
                }
                out.append(arena, .{ .block = try create(arena, b_inst) }) catch return error.OutOfMemory;
                continue;
            },
            else => {},
        }
        out.append(arena, inst) catch return error.OutOfMemory;
    }

    list.* = out;
    return changed;
}

// ── Pass C: Dead-Code Elimination (Intrafunction) ────────────────────────

fn eliminateDeadCode(list: *InstrList) bool {
    var changed = false;

    for (list.items, 0..) |*inst, i| {
        switch (inst.*) {
            .block => |b| {
                if (eliminateDeadCode(&b.body)) changed = true;
                // In a void block (`0x40`), an `unreachable` immediately after a loop
                // whose body ends with an unconditional transfer (e.g. `br 0`) can never
                // execute because branching to a loop label jumps to its start, not its end.
                if (b.block_type.len == 1 and b.block_type.bytes[0] == 0x40 and
                    b.body.items.len >= 2 and
                    b.body.items[b.body.items.len - 1] == .unreachable_ and
                    b.body.items[b.body.items.len - 2] == .loop)
                {
                    const lp_items = b.body.items[b.body.items.len - 2].loop.body.items;
                    if (lp_items.len > 0 and lp_items[lp_items.len - 1].isUnconditionalTransfer()) {
                        b.body.shrinkRetainingCapacity(b.body.items.len - 1);
                        changed = true;
                    }
                }
            },
            .loop => |l| {
                if (eliminateDeadCode(&l.body)) changed = true;
            },
            .if_ => |if_inst| {
                if (eliminateDeadCode(&if_inst.then_body)) changed = true;
                if (if_inst.has_else and eliminateDeadCode(&if_inst.else_body)) changed = true;
            },
            else => {},
        }

        if (inst.isUnconditionalTransfer()) {
            if (i + 1 < list.items.len) {
                list.shrinkRetainingCapacity(i + 1);
                changed = true;
            }
            break;
        }
    }

    return changed;
}

// ── Dead-function removal and index remapping ────────────────────────────

fn markLiveFunc(
    num_funcs: usize,
    live: []bool,
    worklist: *std.ArrayListUnmanaged(u32),
    allocator: std.mem.Allocator,
    idx: u32,
) Error!void {
    if (idx >= num_funcs) return;
    if (!live[idx]) {
        live[idx] = true;
        worklist.append(allocator, idx) catch return error.OutOfMemory;
    }
}

fn scanExprFuncRefs(
    bytes: []const u8,
    num_funcs: usize,
    live: []bool,
    worklist: *std.ArrayListUnmanaged(u32),
    uses_table: *bool,
    allocator: std.mem.Allocator,
) Error!void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
        if (usesTable(decoded)) uses_table.* = true;
        if (refersToFunc(decoded)) {
            const idx = readU32(bytes, &pos) catch return error.InvalidInput;
            try markLiveFunc(num_funcs, live, worklist, allocator, idx);
        } else {
            instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
        }
    }
}

fn rewriteExprFuncIndices(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    old_to_new: []const u32,
) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    out.ensureTotalCapacity(allocator, bytes.len) catch return error.OutOfMemory;

    var pos: usize = 0;
    while (pos < bytes.len) {
        const start = pos;
        const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
        if (refersToFunc(decoded)) {
            const old_idx = readU32(bytes, &pos) catch return error.InvalidInput;
            if (old_idx >= old_to_new.len) return error.InvalidInput;
            const new_idx = old_to_new[old_idx];
            out.append(allocator, @intCast(decoded.code)) catch return error.OutOfMemory;
            try appendU32Leb(allocator, &out, new_idx);
        } else {
            instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
            out.appendSlice(allocator, bytes[start..pos]) catch return error.OutOfMemory;
        }
    }

    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

const max_inline_params = 16;
const max_inline_locals = 64;
const max_inline_multi_caller_locals = 32;
const max_inline_results = 8;
const max_inline_total_locals = max_inline_params + max_inline_locals;

const TrivialLeaf = struct {
    callee_idx: u32 = types.invalid_index,
    body_bytes: []const u8 = &.{},
    effective_end: usize = 0,
    op_count: u32 = 0,
    param_count: u8 = 0,
    result_count: u8 = 0,
    local_count: u8 = 0,
    prefix_params: u8 = 0,
    leading_end_offsets: [max_inline_params]usize = @splat(0),
    needs_local_zero_init_mask: u64 = 0,
    needs_result_block: bool = false,
    has_early_return: bool = false,
    uses_global_op: bool = false,
    uses_sp_global: bool = false,
    has_loop: bool = false,
    is_single_internal: bool = false,
    inner_calls_count: u16 = 0,
};

const OrigKind = union(enum) {
    none,
    leaf,
    forward: struct {
        callee: u32,
        is_tail: bool,
    },
};

const TrivialKind = union(enum) {
    none,
    leaf: TrivialLeaf,
    forward: struct {
        callee: u32,
        is_tail: bool,
    },
};

fn getFuncSignature(module: *const Mod.Module, func: *const Mod.Func) ?Mod.FuncSignature {
    if (func.decl.type_var == .index and func.decl.type_var.index < module.module_types.items.len) {
        return switch (module.module_types.items[func.decl.type_var.index]) {
            .func_type => |ft| ft,
            else => null,
        };
    }
    if (func.decl.sig.params.len > 0 or func.decl.sig.results.len > 0) {
        return .{ .params = func.decl.sig.params, .results = func.decl.sig.results };
    }
    return null;
}

fn isTrivialTail(tail: []const u8) bool {
    return std.mem.eql(u8, tail, &.{ 0x0f, 0x0b });
}

fn isZeroInitSupportedType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128, .funcref, .externref => true,
        else => false,
    };
}

fn depth0StackDelta(code: u8) ?i32 {
    return switch (code) {
        0x1a, 0x21, 0x24 => -1,
        0x1b, 0x1c, 0x36...0x3e => -2,
        0x20, 0x23, 0x3f, 0x41...0x44, 0xd0, 0xd2 => 1,
        0x22, 0x28...0x35, 0x40, 0x45, 0x50, 0x67...0x69, 0x79...0x7b, 0x8b...0x91, 0x99...0x9f, 0xa7...0xc4, 0xd1 => 0,
        0x46...0x4f, 0x51...0x66, 0x6a...0x78, 0x7c...0x8a, 0x92...0x98, 0xa0...0xa6 => -1,
        else => null,
    };
}

fn depth0MiscStackDelta(misc_op: u32) ?i32 {
    return switch (misc_op) {
        0x00...0x07, 0x09, 0x0d, 0x15, 0x16 => 0,
        0x08, 0x0a, 0x0b, 0x0c, 0x0e, 0x11 => -3,
        0x13, 0x14 => -2,
        0x0f => -1,
        0x10 => 1,
        else => null,
    };
}

fn depth0SimdStackDelta(simd_op: u32) ?i32 {
    return switch (simd_op) {
        0x0c => 1,
        0x00...0x0a,
        0x0f...0x16,
        0x18,
        0x19,
        0x1b,
        0x1d,
        0x1f,
        0x21,
        0x4d,
        0x53,
        0x5c...0x64,
        0x67...0x6a,
        0x74,
        0x75,
        0x7a,
        0x7c...0x81,
        0x83,
        0x84,
        0x87...0x8a,
        0x94,
        0xa0,
        0xa1,
        0xa3,
        0xa4,
        0xa7...0xaa,
        0xc0,
        0xc1,
        0xc3,
        0xc4,
        0xc7...0xca,
        0xe0,
        0xe1,
        0xe3,
        0xec,
        0xed,
        0xef,
        0xf8...0xff,
        0x101...0x104,
        => 0,
        0x0d,
        0x0e,
        0x17,
        0x1a,
        0x1c,
        0x1e,
        0x20,
        0x22...0x4c,
        0x4e...0x51,
        0x54...0x57,
        0x65,
        0x66,
        0x6b...0x73,
        0x76...0x79,
        0x7b,
        0x82,
        0x85,
        0x86,
        0x8b...0x93,
        0x95...0x99,
        0x9b...0x9f,
        0xab...0xae,
        0xb1,
        0xb5...0xba,
        0xbc...0xbf,
        0xcb...0xce,
        0xd1,
        0xd5...0xdf,
        0xe4...0xeb,
        0xf0...0xf7,
        0x100,
        0x10d...0x112,
        => -1,
        0x0b,
        0x52,
        0x58...0x5b,
        0x105...0x10c,
        0x113,
        0x114,
        => -2,
        else => null,
    };
}

fn classifyTrivialFunc(
    module: *const Mod.Module,
    fidx: u32,
    func: *const Mod.Func,
    optimize_mode: OptimizeMode,
    call_count: u32,
    is_externally_used: bool,
) TrivialKind {
    if (func.is_import or func.code_bytes.len == 0) return .none;
    const single_internal = call_count == 1 and !is_externally_used;
    const mode_max_params: usize = switch (optimize_mode) {
        .small => 8,
        .fast => max_inline_params,
    };
    const mode_max_locals: usize = switch (optimize_mode) {
        .small => 12,
        .fast => if (single_internal) max_inline_locals else max_inline_multi_caller_locals,
    };
    const mode_max_results: usize = switch (optimize_mode) {
        .small => 4,
        .fast => max_inline_results,
    };
    if (func.local_types.items.len > mode_max_locals) return .none;
    const sig = getFuncSignature(module, func) orelse return .none;
    if (sig.params.len > mode_max_params or sig.results.len > mode_max_results) return .none;

    for (sig.params, 0..) |p, i| {
        if (!isAllowedValType(p, Mod.FuncSignature.concreteIdxAt(sig.param_type_idxs, i))) return .none;
    }
    for (sig.results, 0..) |r, i| {
        if (!isAllowedValType(r, Mod.FuncSignature.concreteIdxAt(sig.result_type_idxs, i))) return .none;
    }
    for (func.local_types.items, 0..) |lt, i| {
        const tidx = if (i < func.local_type_idxs.items.len) func.local_type_idxs.items[i] else types.invalid_index;
        if (!isAllowedValType(lt, tidx) or !isZeroInitSupportedType(lt)) return .none;
    }

    const bytes = func.code_bytes;
    if (bytes[bytes.len - 1] != 0x0b) return .none;

    if (sig.params.len == 0 and func.local_types.items.len == 0) {
        var fpos: usize = 0;
        if (instr.decode(bytes, &fpos)) |decoded| {
            if (decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12)) {
                if (readU32(bytes, &fpos)) |callee| {
                    if (isTrivialTail(bytes[fpos..]) and callee < module.funcs.items.len and callee != fidx) {
                        if (getFuncSignature(module, &module.funcs.items[callee])) |callee_sig| {
                            if (Mod.FuncSignature.eql(sig, callee_sig)) {
                                return .{ .forward = .{ .callee = callee, .is_tail = decoded.code == 0x12 } };
                            }
                        }
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    // Fast byte-size early reject before scanning instruction bodies.
    if (optimize_mode == .fast) {
        const max_scan_bytes: usize = if (single_internal) 2200 else 800;
        if (bytes.len > max_scan_bytes) return .none;
    }

    const body_end = bytes.len - 1;
    var effective_end: usize = body_end;
    var pos: usize = 0;
    var depth: u32 = 0;
    var loop_depth: u32 = 0;
    var block_types: [64]i64 = undefined;
    var block_is_loop: [64]bool = @splat(false);
    var op_count: u32 = 0;
    var depth0_stack: i32 = 0;
    var depth0_stack_exact: bool = true;
    var had_trailing_return: bool = false;

    const param_count: u32 = @intCast(sig.params.len);
    const local_count: u32 = @intCast(func.local_types.items.len);
    const total_locals: u32 = param_count + local_count;

    var local_use_counts: [max_inline_total_locals]u32 = @splat(0);
    var local_written_at_depth0: [max_inline_total_locals]bool = @splat(false);
    var needs_local_zero_init_mask: u64 = 0;

    var leading_matched: u8 = 0;
    var leading_still_matching: bool = true;
    var leading_end_offsets: [max_inline_params]usize = @splat(0);

    var needs_result_block: bool = false;
    var has_early_return: bool = false;
    var has_branch_to_func_block: bool = false;
    var has_br_table: bool = false;
    var uses_global_op: bool = false;
    var uses_global_set: bool = false;
    var uses_sp_global: bool = false;
    var has_loop: bool = false;
    var has_call_in_loop: bool = false;
    var seen_cond_branch: bool = false;
    var inner_calls_count: u16 = 0;

    const max_scan_ops: u32 = switch (optimize_mode) {
        .small => 46,
        .fast => if (single_internal) 1001 else 361,
    };

    while (pos < body_end) {
        const instr_start = pos;
        const decoded = instr.decode(bytes, &pos) catch return .none;
        if (decoded.prefix == 0) {
            switch (decoded.code) {
                0x01 => {
                    leading_still_matching = false;
                    continue;
                },
                0x0b => {
                    if (depth == 0) return .none;
                    depth -= 1;
                    if (block_is_loop[depth]) loop_depth -= 1;
                    if (depth == 0) {
                        if (block_types[0] < -64) {
                            depth0_stack += 1;
                        } else if (block_types[0] != -64) {
                            depth0_stack_exact = false;
                        }
                    }
                    leading_still_matching = false;
                    continue;
                },
                0x05 => {
                    if (depth == 0) return .none;
                    leading_still_matching = false;
                    continue;
                },
                else => {},
            }
        }

        op_count += 1;
        if (op_count > max_scan_ops) return .none;

        if (decoded.prefix == 0) {
            switch (decoded.code) {
                0x23, 0x24 => {
                    leading_still_matching = false;
                    const gidx = readU32(bytes, &pos) catch return .none;
                    uses_global_op = true;
                    if (decoded.code == 0x24) uses_global_set = true;
                    if (gidx == 0) uses_sp_global = true;
                    if (depth == 0) {
                        depth0_stack += if (decoded.code == 0x23) 1 else -1;
                        if (depth0_stack < 0) depth0_stack_exact = false;
                    }
                    continue;
                },
                0x12, 0x13 => return .none,
                0x11 => {
                    leading_still_matching = false;
                    if (optimize_mode != .fast or !single_internal or inner_calls_count >= 8) {
                        return .none;
                    }
                    const type_idx = readU32(bytes, &pos) catch return .none;
                    _ = readU32(bytes, &pos) catch return .none; // table_idx
                    if (type_idx >= module.module_types.items.len) return .none;
                    const callee_sig = switch (module.module_types.items[type_idx]) {
                        .func_type => |ft| ft,
                        else => return .none,
                    };
                    if (depth == 0) {
                        depth0_stack = depth0_stack - @as(i32, @intCast(callee_sig.params.len)) - 1 + @as(i32, @intCast(callee_sig.results.len));
                        if (depth0_stack < 0) depth0_stack_exact = false;
                    }
                    if (loop_depth > 0) has_call_in_loop = true;
                    inner_calls_count += 1;
                    continue;
                },
                0x10 => {
                    leading_still_matching = false;
                    const callee = readU32(bytes, &pos) catch return .none;
                    const is_cond_call = (depth > 0 or has_early_return) and seen_cond_branch;
                    const max_inner_calls: u16 = switch (optimize_mode) {
                        .small => 1,
                        .fast => if (single_internal) 8 else 4,
                    };
                    if ((optimize_mode == .small and has_loop) or
                        inner_calls_count >= max_inner_calls or
                        callee >= module.funcs.items.len or
                        callee == fidx or
                        (module.funcs.items[callee].is_import and (!is_cond_call or has_loop)))
                    {
                        return .none;
                    }
                    const callee_sig = getFuncSignature(module, &module.funcs.items[callee]) orelse return .none;
                    if (depth == 0) {
                        depth0_stack = depth0_stack - @as(i32, @intCast(callee_sig.params.len)) + @as(i32, @intCast(callee_sig.results.len));
                        if (depth0_stack < 0) depth0_stack_exact = false;
                    }
                    if (loop_depth > 0) has_call_in_loop = true;
                    inner_calls_count += 1;
                    continue;
                },
                0x00 => {
                    leading_still_matching = false;
                    if (depth == 0) {
                        if (optimize_mode == .small) return .none;
                        needs_result_block = true;
                        depth0_stack_exact = false;
                    }
                    continue;
                },
                0x02, 0x03, 0x04 => {
                    leading_still_matching = false;
                    if (depth >= block_types.len or pos >= body_end) return .none;
                    block_is_loop[depth] = decoded.code == 0x03;
                    if (decoded.code == 0x03) {
                        has_loop = true;
                        loop_depth += 1;
                        if (optimize_mode == .small and inner_calls_count > 0) return .none;
                    } else if (decoded.code == 0x04) {
                        seen_cond_branch = true;
                    }
                    const bt_byte = bytes[pos];
                    var bt_val: i64 = 0;
                    if (bt_byte == 0x40) {
                        pos += 1;
                        bt_val = -64;
                    } else if (bt_byte < 0x80) {
                        pos += 1;
                        bt_val = -@as(i64, bt_byte);
                        if (depth == 0 and bt_byte < 0x40) {
                            depth0_stack_exact = false;
                        }
                    } else {
                        if (optimize_mode == .small) return .none;
                        _ = readBlockTypeBytes(bytes, &pos) catch return .none;
                        bt_val = 0;
                        if (depth == 0) depth0_stack_exact = false;
                    }
                    if (depth == 0 and decoded.code == 0x04) {
                        depth0_stack -= 1;
                    }
                    block_types[depth] = bt_val;
                    depth += 1;
                    continue;
                },
                0x0f => {
                    leading_still_matching = false;
                    if (depth == 0 and pos == body_end) {
                        had_trailing_return = true;
                        if (depth0_stack_exact and depth0_stack == @as(i32, @intCast(sig.results.len))) {
                            effective_end = instr_start;
                            op_count -= 1;
                        } else {
                            has_early_return = true;
                            needs_result_block = true;
                        }
                    } else if (depth > 0 and pos < body_end and (bytes[pos] == 0x0b or bytes[pos] == 0x05)) {
                        if (optimize_mode == .small and sig.results.len > 1 and (!depth0_stack_exact or depth0_stack != 0)) return .none;
                        has_early_return = true;
                        needs_result_block = true;
                    } else {
                        return .none;
                    }
                    continue;
                },
                0x0c, 0x0d => {
                    leading_still_matching = false;
                    if (decoded.code == 0x0d) seen_cond_branch = true;
                    const target = readU32(bytes, &pos) catch return .none;
                    if (target > depth) return .none;
                    if (target == depth) {
                        needs_result_block = true;
                        has_branch_to_func_block = true;
                    }
                    if (depth == 0) {
                        if (decoded.code == 0x0d) {
                            depth0_stack -= 1;
                        } else {
                            depth0_stack_exact = false;
                        }
                    }
                    continue;
                },
                0x0e => {
                    leading_still_matching = false;
                    seen_cond_branch = true;
                    has_br_table = true;
                    const count = readU32(bytes, &pos) catch return .none;
                    for (0..@as(usize, count) + 1) |_| {
                        const target = readU32(bytes, &pos) catch return .none;
                        if (target > depth) return .none;
                        if (target == depth) {
                            needs_result_block = true;
                            has_branch_to_func_block = true;
                        }
                    }
                    if (depth == 0) depth0_stack_exact = false;
                    continue;
                },
                0x20 => {
                    const idx = readU32(bytes, &pos) catch return .none;
                    if (idx >= total_locals) return .none;
                    local_use_counts[idx] += 1;
                    if (depth == 0) depth0_stack += 1;
                    if (idx >= param_count and !local_written_at_depth0[idx]) {
                        needs_local_zero_init_mask |= (@as(u64, 1) << @intCast(idx - param_count));
                    }
                    if (leading_still_matching and
                        depth == 0 and
                        op_count == @as(u32, leading_matched) + 1 and
                        idx == @as(u32, leading_matched) and
                        leading_matched < sig.params.len)
                    {
                        leading_end_offsets[leading_matched] = pos;
                        leading_matched += 1;
                    } else {
                        leading_still_matching = false;
                    }
                    continue;
                },
                0x21, 0x22 => {
                    leading_still_matching = false;
                    const idx = readU32(bytes, &pos) catch return .none;
                    if (idx >= total_locals) return .none;
                    local_use_counts[idx] += 1;
                    if (depth == 0) {
                        local_written_at_depth0[idx] = true;
                        if (decoded.code == 0x21) depth0_stack -= 1;
                    }
                    continue;
                },
                else => {
                    if (depth == 0) {
                        if (depth0StackDelta(@intCast(decoded.code))) |delta| {
                            depth0_stack += delta;
                            if (depth0_stack < 0) depth0_stack_exact = false;
                        } else {
                            depth0_stack_exact = false;
                        }
                    }
                },
            }
        } else if (depth == 0) {
            const maybe_delta = switch (decoded.prefix) {
                0xfc => depth0MiscStackDelta(decoded.code),
                0xfd => depth0SimdStackDelta(decoded.code),
                else => null,
            };
            if (maybe_delta) |delta| {
                depth0_stack += delta;
                if (depth0_stack < 0) depth0_stack_exact = false;
            } else {
                depth0_stack_exact = false;
            }
        }

        leading_still_matching = false;
        instr.skipImmediates(decoded.shape, bytes, &pos) catch return .none;
    }

    if (pos != body_end or depth != 0) return .none;
    if (optimize_mode == .small) {
        if (needs_result_block and !depth0_stack_exact) return .none;
        if (sig.results.len > 1 and (has_branch_to_func_block or !depth0_stack_exact or depth0_stack != @as(i32, @intCast(sig.results.len)))) {
            return .none;
        }
    } else {
        if (sig.results.len > 1 and has_branch_to_func_block) {
            return .none;
        }
    }
    if (sig.params.len == 0 and op_count <= 1 and !had_trailing_return and !std.mem.eql(u8, bytes, &.{ 0x01, 0x0b })) {
        return .none;
    }

    var prefix_params: u8 = 0;
    if (!needs_result_block and depth0_stack_exact) {
        while (prefix_params < leading_matched) : (prefix_params += 1) {
            if (local_use_counts[prefix_params] != 1) break;
        }
    }

    switch (optimize_mode) {
        .small => {
            if (inner_calls_count > 0) {
                if (inner_calls_count > 1 or
                    has_loop or
                    uses_global_op or
                    needs_result_block or
                    func.local_types.items.len > 0 or
                    op_count > 7 or
                    bytes.len > 20)
                {
                    return .none;
                }
            } else if (single_internal) {
                if (op_count > 45 or func.local_types.items.len > 8 or sig.params.len > 8) return .none;
            } else {
                if (uses_global_op) return .none;
                const allow_zero_local = func.local_types.items.len == 0 and
                    op_count <= 8 and
                    sig.params.len <= 5;
                const allow_small_leaf = !needs_result_block and
                    !has_loop and
                    func.local_types.items.len <= 2 and
                    ((op_count <= 10 and sig.params.len <= 6 and (prefix_params == sig.params.len or (sig.params.len <= 3 and op_count <= 9))) or
                        (sig.params.len >= 1 and sig.params.len <= 5 and op_count <= 12 and bytes.len <= 38));
                if (!allow_zero_local and !allow_small_leaf) return .none;
            }
        },
        .fast => {
            const low_fanout = call_count <= 4 and !is_externally_used;
            if (single_internal) {
                // Tier 1: Single-caller internal helpers (zero net module code growth; callee dead-stripped).
                // Covers medium loop/sret/call helpers (e.g. foldMemArgOffset, single-caller
                // HashMap.getOrPutAssumeCapacityAdapted) without cascading large cold orchestration functions.
                if (op_count > 1000 or bytes.len > 2200 or inner_calls_count > 8) return .none;
            } else if (inner_calls_count == 0) {
                if (!uses_global_op) {
                    // Pure 0-call, 0-global helpers (e.g. leb128.readSignedMulti).
                    if (op_count > 135) {
                        if (has_br_table or call_count > 12 or op_count > 200 or bytes.len > 450) return .none;
                    }
                } else if (!uses_global_set) {
                    // Red-zone / read-only global leaf accessors (e.g. MultiArrayList.slice,
                    // InternPool.itemPtr, extraData/extraDataTrail, Wyhash.init).
                    // Reject multi-exit / switch-table helpers to avoid bloat.
                    if (has_early_return or has_br_table) return .none;
                    const max_ops: u32 = if (low_fanout) 200 else 165;
                    const max_bytes: usize = if (low_fanout) 450 else if (!has_loop) 400 else 350;
                    if (op_count > max_ops or bytes.len > max_bytes) return .none;
                } else {
                    return .none;
                }
            } else if (inner_calls_count == 1) {
                if (uses_global_op or has_br_table) return .none;
                if (!has_loop) {
                    if (op_count > 115 or bytes.len > 240) return .none;
                } else if (!has_call_in_loop) {
                    // Small loop helpers with a single pre-loop call (e.g. HashMap.getIndex at 258 B / 133 ops,
                    // and low-fanout HashMap.getOrPutAssumeCapacityAdapted at ~700 B / <= 2 calls).
                    const allow_small_loop = op_count <= 165 and bytes.len <= 320;
                    const allow_low_fanout_loop = call_count <= 2 and !is_externally_used and op_count <= 360 and bytes.len <= 730;
                    if (!allow_small_loop and !allow_low_fanout_loop) return .none;
                } else {
                    return .none;
                }
            } else if (inner_calls_count <= 3) {
                if (has_br_table) return .none;
                if (!has_loop) {
                    if (uses_global_op) return .none;
                    if (inner_calls_count == 2) {
                        if (op_count > 95 or bytes.len > 260) return .none;
                    } else {
                        if (op_count > 40 or bytes.len > 96) return .none;
                    }
                } else {
                    // Small multi-call loop helpers (e.g. Optimize.invalidateLocal: 368 B, 177 ops, 8 calls).
                    if (call_count > 8 or is_externally_used or op_count > 185 or bytes.len > 400) return .none;
                }
            } else {
                if (has_loop or uses_global_op or inner_calls_count > 4 or op_count > 40 or bytes.len > 96) return .none;
            }
        },
    }

    return .{ .leaf = .{
        .callee_idx = fidx,
        .body_bytes = bytes,
        .effective_end = effective_end,
        .op_count = op_count,
        .param_count = @intCast(sig.params.len),
        .result_count = @intCast(sig.results.len),
        .local_count = @intCast(func.local_types.items.len),
        .prefix_params = prefix_params,
        .leading_end_offsets = leading_end_offsets,
        .needs_local_zero_init_mask = needs_local_zero_init_mask,
        .needs_result_block = needs_result_block,
        .has_early_return = has_early_return,
        .uses_global_op = uses_global_op,
        .uses_sp_global = uses_sp_global,
        .has_loop = has_loop,
        .is_single_internal = single_internal,
        .inner_calls_count = inner_calls_count,
    } };
}

fn markExprExternalRefs(
    bytes: []const u8,
    num_funcs: usize,
    is_externally_used: []bool,
) Error!void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
        if (refersToFunc(decoded)) {
            const idx = readU32(bytes, &pos) catch return error.InvalidInput;
            if (idx < num_funcs) is_externally_used[idx] = true;
        } else {
            instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
        }
    }
}

fn hasRedZoneStackPrologue(bytes: []const u8, is_64: bool) bool {
    var pos: usize = 0;
    if (pos + 2 > bytes.len or bytes[pos] != 0x23) return false;
    pos += 1;
    const gidx = readU32(bytes, &pos) catch return false;
    if (gidx != 0) return false;
    const const_op: u8 = if (is_64) 0x42 else 0x41;
    if (pos >= bytes.len or bytes[pos] != const_op) return false;
    pos += 1;
    if (is_64) {
        const val = readS64(bytes, &pos) catch return false;
        if (val <= 0) return false;
    } else {
        const val = readS32(bytes, &pos) catch return false;
        if (val <= 0) return false;
    }
    const sub_op: u8 = if (is_64) 0x7d else 0x6b;
    if (pos >= bytes.len or bytes[pos] != sub_op) return false;
    pos += 1;
    if (pos >= bytes.len or (bytes[pos] != 0x21 and bytes[pos] != 0x22)) return false;
    pos += 1;
    _ = readU32(bytes, &pos) catch return false;
    if (pos < bytes.len and bytes[pos] == 0x24) {
        var gpos = pos + 1;
        if (readU32(bytes, &gpos)) |set_gidx| {
            if (set_gidx == 0) return false;
        } else |_| {}
    }
    return true;
}

fn computeLiveFunctions(
    allocator: std.mem.Allocator,
    module: *const Mod.Module,
    refs: []const ?FuncRefs,
    live: []bool,
) Error!bool {
    const num_funcs = module.funcs.items.len;
    @memset(live, false);

    var worklist: std.ArrayListUnmanaged(u32) = .empty;
    defer worklist.deinit(allocator);

    for (0..module.num_func_imports) |i| {
        try markLiveFunc(num_funcs, live, &worklist, allocator, @intCast(i));
    }

    var uses_table = module.num_table_imports > 0;
    for (module.exports.items) |exp| {
        if (exp.kind == .func and exp.var_ == .index) {
            try markLiveFunc(num_funcs, live, &worklist, allocator, exp.var_.index);
        } else if (exp.kind == .table) {
            uses_table = true;
        }
    }

    if (module.start_var) |sv| {
        if (sv == .index) {
            try markLiveFunc(num_funcs, live, &worklist, allocator, sv.index);
        }
    }

    for (module.globals.items) |global| {
        if (!global.is_import and global.init_expr_bytes.len > 0) {
            try scanExprFuncRefs(global.init_expr_bytes, num_funcs, live, &worklist, &uses_table, allocator);
        }
    }

    for (module.tables.items) |table| {
        if (!table.is_import and table.hasInitExpr() and table.init_expr_bytes.len > 0) {
            try scanExprFuncRefs(table.init_expr_bytes, num_funcs, live, &worklist, &uses_table, allocator);
        }
    }

    for (module.data_segments.items) |seg| {
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            try scanExprFuncRefs(seg.offset_expr_bytes, num_funcs, live, &worklist, &uses_table, allocator);
        }
    }

    var elems_seeded = false;
    while (true) {
        if (uses_table and !elems_seeded) {
            elems_seeded = true;
            for (module.elem_segments.items) |seg| {
                for (seg.elem_var_indices.items) |v| {
                    if (v == .index and v.index != types.invalid_index) {
                        try markLiveFunc(num_funcs, live, &worklist, allocator, v.index);
                    }
                }
                if (seg.elem_expr_bytes.len > 0) {
                    try scanExprFuncRefs(seg.elem_expr_bytes, num_funcs, live, &worklist, &uses_table, allocator);
                }
                if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
                    try scanExprFuncRefs(seg.offset_expr_bytes, num_funcs, live, &worklist, &uses_table, allocator);
                }
            }
        }
        const fidx = worklist.pop() orelse {
            if (uses_table and !elems_seeded) continue;
            break;
        };
        if (fidx < module.num_func_imports or fidx >= num_funcs) continue;
        const func = module.funcs.items[fidx];
        if (refs[fidx]) |func_refs| {
            for (func_refs.list) |ref| try markLiveFunc(num_funcs, live, &worklist, allocator, ref.func);
            if (func_refs.uses_table) uses_table = true;
        } else if (func.code_bytes.len > 0) {
            try scanExprFuncRefs(func.code_bytes, num_funcs, live, &worklist, &uses_table, allocator);
        }
    }

    return elems_seeded;
}

fn funcCallsAnyTrivial(
    bytes: []const u8,
    num_funcs: usize,
    caller_is_small_multi: bool,
    only_zero_call_leaves: bool,
    trivials: []const TrivialKind,
) Error!bool {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
        if (decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12)) {
            const callee = readU32(bytes, &pos) catch return error.InvalidInput;
            if (callee < num_funcs) {
                switch (trivials[callee]) {
                    .none => {},
                    .forward => return true,
                    .leaf => |leaf| {
                        if (only_zero_call_leaves and leaf.inner_calls_count > 0) continue;
                        if (caller_is_small_multi and leaf.is_single_internal and leaf.body_bytes.len > 600) {
                            continue;
                        }
                        return true;
                    },
                }
            }
        } else {
            instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
        }
    }
    return false;
}

fn inlineTrivialFunctions(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    module: *Mod.Module,
    optimize_mode: OptimizeMode,
    prune_unreachable: bool,
    keeps_code: []const bool,
    refs: []const ?FuncRefs,
    modified_funcs: []bool,
) Error!bool {
    const num_funcs = module.funcs.items.len;
    if (num_funcs <= module.num_func_imports) return false;
    const is_64 = moduleIsMemory64(module);

    const live = allocator.alloc(bool, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(live);
    if (prune_unreachable) {
        _ = try computeLiveFunctions(allocator, module, refs, live);
    } else {
        @memset(live, true);
    }

    const call_counts = allocator.alloc(u32, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(call_counts);
    @memset(call_counts, 0);

    const is_externally_used = allocator.alloc(bool, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(is_externally_used);
    @memset(is_externally_used, false);

    for (0..module.num_func_imports) |i| {
        is_externally_used[i] = true;
    }
    for (module.exports.items) |exp| {
        if (exp.kind == .func and exp.var_ == .index and exp.var_.index < num_funcs) {
            is_externally_used[exp.var_.index] = true;
        }
    }
    if (module.start_var) |sv| {
        if (sv == .index and sv.index < num_funcs) {
            is_externally_used[sv.index] = true;
        }
    }
    for (module.elem_segments.items) |seg| {
        for (seg.elem_var_indices.items) |v| {
            if (v == .index and v.index < num_funcs) {
                is_externally_used[v.index] = true;
            }
        }
        if (seg.elem_expr_bytes.len > 0) {
            try markExprExternalRefs(seg.elem_expr_bytes, num_funcs, is_externally_used);
        }
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            try markExprExternalRefs(seg.offset_expr_bytes, num_funcs, is_externally_used);
        }
    }
    for (module.globals.items) |g| {
        if (!g.is_import and g.init_expr_bytes.len > 0) {
            try markExprExternalRefs(g.init_expr_bytes, num_funcs, is_externally_used);
        }
    }
    for (module.tables.items) |t| {
        if (!t.is_import and t.hasInitExpr() and t.init_expr_bytes.len > 0) {
            try markExprExternalRefs(t.init_expr_bytes, num_funcs, is_externally_used);
        }
    }
    try forEachDefinedFunc(io, module, CallCounter{
        .module = module,
        .refs = refs,
        .live = live,
        .call_counts = call_counts,
        .is_externally_used = is_externally_used,
    }, CallCounter.count);

    const trivials = allocator.alloc(TrivialKind, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(trivials);
    @memset(trivials, .none);

    const orig_kinds = allocator.alloc(OrigKind, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(orig_kinds);
    @memset(orig_kinds, .none);

    var any_trivial = false;
    for (module.num_func_imports..num_funcs) |i| {
        if (!live[i]) continue;
        const kind = classifyTrivialFunc(
            module,
            @intCast(i),
            &module.funcs.items[i],
            optimize_mode,
            call_counts[i],
            is_externally_used[i],
        );
        trivials[i] = kind;
        orig_kinds[i] = switch (kind) {
            .none => .none,
            .leaf => .leaf,
            .forward => |fwd| .{ .forward = .{ .callee = fwd.callee, .is_tail = fwd.is_tail } },
        };
        if (kind != .none) any_trivial = true;
    }
    if (!any_trivial) return false;

    // Resolve forwarding chains (e.g. getFactoryThunk -> host.getFactoryThunk -> export.getFactoryThunk).
    for (module.num_func_imports..num_funcs) |i| {
        if (orig_kinds[i] != .forward) continue;
        var curr = orig_kinds[i].forward.callee;
        const orig_tail = orig_kinds[i].forward.is_tail;
        var chain_single_use: bool = (@as(u32, @intFromBool(is_externally_used[i])) + call_counts[i]) <= 1;
        var resolved: TrivialKind = .none;
        for (0..16) |_| {
            if (curr < module.num_func_imports) {
                resolved = .{ .forward = .{ .callee = curr, .is_tail = orig_tail } };
                break;
            }
            if ((@as(u32, @intFromBool(is_externally_used[curr])) + call_counts[curr]) > 1) {
                chain_single_use = false;
            }
            switch (orig_kinds[curr]) {
                .leaf => {
                    const leaf = trivials[curr].leaf;
                    const small_leaf_ok = (optimize_mode == .fast) or
                        chain_single_use or
                        (leaf.op_count <= 7 and leaf.local_count == 0 and !leaf.uses_global_op);
                    if (small_leaf_ok and
                        leaf.param_count == 0 and
                        leaf.local_count == 0 and
                        !leaf.needs_result_block and
                        !leaf.has_early_return and
                        leaf.inner_calls_count == 0)
                    {
                        resolved = .{ .leaf = leaf };
                    } else {
                        resolved = .{ .forward = .{ .callee = curr, .is_tail = orig_tail } };
                    }
                    break;
                },
                .forward => |fwd| {
                    if (fwd.callee == i or fwd.callee == curr) {
                        resolved = .none;
                        break;
                    }
                    curr = fwd.callee;
                },
                .none => {
                    resolved = .{ .forward = .{ .callee = curr, .is_tail = orig_tail } };
                    break;
                },
            }
        }
        trivials[i] = resolved;
    }

    // Preserve bottom-up inlining order and guarantee no `.leaf` callee's `code_bytes` is mutated
    // or freed during the caller rewrite loop while another caller holds `leaf.body_bytes`.
    // Pass 1 defers callers of 0-call leaves/forwards first so index-order `A < B` chains do not
    // stall `A` behind a `B` that is itself being deferred to inline `C`.
    for ([2]bool{ true, false }) |only_zero_call| {
        for (module.num_func_imports..num_funcs) |i| {
            if (trivials[i] == .leaf and trivials[i].leaf.inner_calls_count > 0) {
                const caller_bytes_len = module.funcs.items[i].code_bytes.len;
                const caller_is_small_multi = !trivials[i].leaf.is_single_internal and
                    call_counts[i] >= 2 and
                    caller_bytes_len <= 500;
                if (try funcCallsAnyTrivial(module.funcs.items[i].code_bytes, num_funcs, caller_is_small_multi, only_zero_call, trivials)) {
                    trivials[i] = .none;
                }
            }
        }
    }

    var any_inlined: std.atomic.Value(bool) = .init(false);
    try forEachDefinedFunc(io, module, Inliner{
        .module = module,
        .optimize_mode = optimize_mode,
        .is_64 = is_64,
        .live = live,
        .call_counts = call_counts,
        .trivials = trivials,
        .orig_kinds = orig_kinds,
        .keeps_code = keeps_code,
        .modified_funcs = modified_funcs,
        .any_inlined = &any_inlined,
    }, Inliner.inlineInto);
    return any_inlined.load(.monotonic);
}

const CallCounter = struct {
    module: *const Mod.Module,
    refs: []const ?FuncRefs,
    live: []const bool,
    call_counts: []u32,
    is_externally_used: []bool,

    fn count(c: CallCounter, i: usize) Error!void {
        const num_funcs = c.module.funcs.items.len;
        const bytes = c.module.funcs.items[i].code_bytes;
        if (!c.live[i]) return;
        if (c.refs[i]) |refs| {
            for (refs.list) |ref| {
                if (ref.func >= num_funcs) continue;
                if (ref.is_call) {
                    _ = @atomicRmw(u32, &c.call_counts[ref.func], .Add, 1, .monotonic);
                } else {
                    @atomicStore(bool, &c.is_externally_used[ref.func], true, .monotonic);
                }
            }
            return;
        }
        var pos: usize = 0;
        while (pos < bytes.len) {
            const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
            if (decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12)) {
                const callee = readU32(bytes, &pos) catch return error.InvalidInput;
                if (callee < num_funcs) _ = @atomicRmw(u32, &c.call_counts[callee], .Add, 1, .monotonic);
            } else if (decoded.prefix == 0 and decoded.code == 0xd2) {
                const idx = readU32(bytes, &pos) catch return error.InvalidInput;
                if (idx < num_funcs) @atomicStore(bool, &c.is_externally_used[idx], true, .monotonic);
            } else {
                instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
            }
        }
    }
};

/// Changes only the function that it is called for, and reads only the code of those that are
/// inlined, which do not change. So it can run for several functions at once.
const Inliner = struct {
    module: *Mod.Module,
    optimize_mode: OptimizeMode,
    is_64: bool,
    live: []const bool,
    call_counts: []const u32,
    trivials: []const TrivialKind,
    orig_kinds: []const OrigKind,
    keeps_code: []const bool,
    modified_funcs: []bool,
    any_inlined: *std.atomic.Value(bool),

    fn inlineInto(inliner: Inliner, i: usize) Error!void {
        const module = inliner.module;
        const num_funcs = module.funcs.items.len;
        const optimize_mode = inliner.optimize_mode;
        const trivials = inliner.trivials;
        const orig_kinds = inliner.orig_kinds;

        if (!inliner.live[i] or inliner.keeps_code[i]) return;
        const func = &module.funcs.items[i];

        if (orig_kinds[i] == .forward) {
            switch (trivials[i]) {
                .leaf => |leaf| {
                    var out: std.ArrayListUnmanaged(u8) = .empty;
                    errdefer out.deinit(module.allocator);
                    out.ensureTotalCapacity(module.allocator, leaf.effective_end + 1) catch return error.OutOfMemory;
                    out.appendSliceAssumeCapacity(leaf.body_bytes[0..leaf.effective_end]);
                    out.appendAssumeCapacity(0x0b);
                    const new_bytes = out.toOwnedSlice(module.allocator) catch return error.OutOfMemory;
                    if (func.owns_code_bytes and func.code_bytes.len > 0) {
                        module.allocator.free(func.code_bytes);
                    }
                    func.code_bytes = new_bytes;
                    func.owns_code_bytes = true;
                    inliner.modified_funcs[i] = true;
                    inliner.any_inlined.store(true, .monotonic);
                },
                .forward => |fwd| {
                    if (fwd.callee != orig_kinds[i].forward.callee) {
                        var out: std.ArrayListUnmanaged(u8) = .empty;
                        errdefer out.deinit(module.allocator);
                        out.append(module.allocator, if (fwd.is_tail) 0x12 else 0x10) catch return error.OutOfMemory;
                        try appendU32Leb(module.allocator, &out, fwd.callee);
                        out.append(module.allocator, 0x0b) catch return error.OutOfMemory;
                        const new_bytes = out.toOwnedSlice(module.allocator) catch return error.OutOfMemory;
                        if (func.owns_code_bytes and func.code_bytes.len > 0) {
                            module.allocator.free(func.code_bytes);
                        }
                        func.code_bytes = new_bytes;
                        func.owns_code_bytes = true;
                        inliner.any_inlined.store(true, .monotonic);
                    }
                },
                .none => {},
            }
            return;
        }
        // Never mutate a function whose `code_bytes` may be inlined into callers in this round.
        if (trivials[i] == .leaf) return;

        const caller_sig = getFuncSignature(module, func) orelse return;
        const caller_param_count: u32 = @intCast(caller_sig.params.len);
        const caller_has_redzone = hasRedZoneStackPrologue(func.code_bytes, inliner.is_64);
        const caller_is_small_multi = inliner.call_counts[i] >= 2 and func.code_bytes.len <= 500;
        const fast_caller_max_bytes: usize = 28672;
        const fast_single_caller_init_max_bytes: usize = 30720;
        const fast_single_caller_proj_max_bytes: usize = 36864;
        const can_inline_tiny_leaves = func.local_types.items.len <= 4096;

        // Check whether this non-trivial function calls any trivial function.
        var has_trivial_call = false;
        {
            var pos: usize = 0;
            const bytes = func.code_bytes;
            while (pos < bytes.len) {
                const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
                if (decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12)) {
                    const callee = readU32(bytes, &pos) catch return error.InvalidInput;
                    if (callee != i and callee >= module.num_func_imports and callee < num_funcs) {
                        switch (trivials[callee]) {
                            .leaf => |leaf| {
                                if (leaf.callee_idx == i) continue;
                                if (caller_has_redzone and leaf.uses_sp_global) continue;
                                if (optimize_mode == .fast and caller_is_small_multi and leaf.is_single_internal and leaf.body_bytes.len > 600) continue;
                                const is_tiny = leaf.inner_calls_count == 0 and !leaf.uses_global_op and !leaf.has_loop and
                                    ((leaf.op_count <= 25 and leaf.body_bytes.len <= 80) or
                                        (!leaf.needs_result_block and leaf.op_count <= 30 and leaf.body_bytes.len <= 70));
                                const can_full = (optimize_mode == .small) or
                                    (func.local_types.items.len <= 512 and if (leaf.is_single_internal)
                                        (func.code_bytes.len <= fast_single_caller_init_max_bytes and
                                            func.code_bytes.len + leaf.body_bytes.len <= fast_single_caller_proj_max_bytes)
                                    else
                                        (func.code_bytes.len + leaf.body_bytes.len <= fast_caller_max_bytes));
                                if (can_full or (can_inline_tiny_leaves and is_tiny)) {
                                    has_trivial_call = true;
                                    break;
                                }
                            },
                            .forward => {
                                has_trivial_call = true;
                                break;
                            },
                            .none => {},
                        }
                    }
                } else {
                    instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
                }
            }
        }
        if (!has_trivial_call) return;

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(module.allocator);
        out.ensureTotalCapacity(module.allocator, func.code_bytes.len) catch return error.OutOfMemory;

        var inlined_leaf = false;
        var pos: usize = 0;
        const bytes = func.code_bytes;
        while (pos < bytes.len) {
            const start = pos;
            const decoded = instr.decode(bytes, &pos) catch return error.InvalidInput;
            if (decoded.prefix == 0 and (decoded.code == 0x10 or decoded.code == 0x12)) {
                const callee = readU32(bytes, &pos) catch return error.InvalidInput;
                if (callee != i and callee >= module.num_func_imports and callee < num_funcs) {
                    switch (trivials[callee]) {
                        .leaf => |*leaf| {
                            if (leaf.callee_idx != i) {
                                const src_func = &module.funcs.items[leaf.callee_idx];
                                const src_sig = getFuncSignature(module, src_func).?;
                                const extra_result_locals: usize = if (leaf.needs_result_block and leaf.result_count > 1) leaf.result_count else 0;
                                const needed_locals: usize = (leaf.param_count - leaf.prefix_params) + leaf.local_count + extra_result_locals;
                                const is_tiny = leaf.inner_calls_count == 0 and !leaf.uses_global_op and !leaf.has_loop and
                                    ((leaf.op_count <= 25 and leaf.body_bytes.len <= 80) or
                                        (!leaf.needs_result_block and leaf.op_count <= 30 and leaf.body_bytes.len <= 70));
                                const sp_safe = !(caller_has_redzone and leaf.uses_sp_global);
                                const bloat_safe = !(optimize_mode == .fast and caller_is_small_multi and leaf.is_single_internal and leaf.body_bytes.len > 600);
                                const current_bytes = out.items.len + (bytes.len - pos);
                                const projected_bytes = current_bytes + leaf.body_bytes.len;
                                const fits_fast_full = if (leaf.is_single_internal)
                                    (current_bytes <= fast_single_caller_init_max_bytes and
                                        projected_bytes <= fast_single_caller_proj_max_bytes)
                                else
                                    (projected_bytes <= fast_caller_max_bytes);
                                const can_inline_site = sp_safe and bloat_safe and switch (optimize_mode) {
                                    .small => func.local_types.items.len + needed_locals <= 4096,
                                    .fast => (fits_fast_full and func.local_types.items.len + needed_locals <= 512) or
                                        (is_tiny and func.local_types.items.len + needed_locals <= 4096),
                                };
                                if (can_inline_site) {
                                    var local_map: [max_inline_total_locals]u32 = undefined;
                                    for (leaf.prefix_params..leaf.param_count) |p| {
                                        const new_idx: u32 = caller_param_count + @as(u32, @intCast(func.local_types.items.len));
                                        if (func.local_type_idxs.items.len == func.local_types.items.len and func.local_type_idxs.items.len > 0) {
                                            func.local_type_idxs.append(module.allocator, types.invalid_index) catch return error.OutOfMemory;
                                        } else {
                                            func.local_type_idxs.clearRetainingCapacity();
                                        }
                                        func.local_types.append(module.allocator, src_sig.params[p]) catch return error.OutOfMemory;
                                        local_map[p] = new_idx;
                                    }
                                    for (0..leaf.local_count) |l| {
                                        const new_idx: u32 = caller_param_count + @as(u32, @intCast(func.local_types.items.len));
                                        if (func.local_type_idxs.items.len == func.local_types.items.len and func.local_type_idxs.items.len > 0) {
                                            func.local_type_idxs.append(module.allocator, types.invalid_index) catch return error.OutOfMemory;
                                        } else {
                                            func.local_type_idxs.clearRetainingCapacity();
                                        }
                                        func.local_types.append(module.allocator, src_func.local_types.items[l]) catch return error.OutOfMemory;
                                        local_map[leaf.param_count + l] = new_idx;
                                    }
                                    var result_locals: [max_inline_results]u32 = @splat(0);
                                    if (leaf.needs_result_block and leaf.result_count > 1) {
                                        for (0..leaf.result_count) |r| {
                                            result_locals[r] = caller_param_count + @as(u32, @intCast(func.local_types.items.len));
                                            if (func.local_type_idxs.items.len == func.local_types.items.len and func.local_type_idxs.items.len > 0) {
                                                func.local_type_idxs.append(module.allocator, types.invalid_index) catch return error.OutOfMemory;
                                            } else {
                                                func.local_type_idxs.clearRetainingCapacity();
                                            }
                                            func.local_types.append(module.allocator, src_sig.results[r]) catch return error.OutOfMemory;
                                        }
                                    }

                                    var p: usize = leaf.param_count;
                                    while (p > leaf.prefix_params) {
                                        p -= 1;
                                        out.append(module.allocator, 0x21) catch return error.OutOfMemory;
                                        try appendU32Leb(module.allocator, &out, local_map[p]);
                                    }

                                    for (0..leaf.local_count) |l| {
                                        if ((leaf.needs_local_zero_init_mask & (@as(u64, 1) << @intCast(l))) == 0) continue;
                                        switch (src_func.local_types.items[l]) {
                                            .i32 => out.appendSlice(module.allocator, &.{ 0x41, 0x00 }) catch return error.OutOfMemory,
                                            .i64 => out.appendSlice(module.allocator, &.{ 0x42, 0x00 }) catch return error.OutOfMemory,
                                            .f32 => out.appendSlice(module.allocator, &.{ 0x43, 0, 0, 0, 0 }) catch return error.OutOfMemory,
                                            .f64 => out.appendSlice(module.allocator, &.{ 0x44, 0, 0, 0, 0, 0, 0, 0, 0 }) catch return error.OutOfMemory,
                                            .v128 => out.appendSlice(module.allocator, &([_]u8{ 0xfd, 0x0c } ++ (@as([16]u8, @splat(0))))) catch return error.OutOfMemory,
                                            .funcref => out.appendSlice(module.allocator, &.{ 0xd0, 0x70 }) catch return error.OutOfMemory,
                                            .externref => out.appendSlice(module.allocator, &.{ 0xd0, 0x6f }) catch return error.OutOfMemory,
                                            else => unreachable,
                                        }
                                        out.append(module.allocator, 0x21) catch return error.OutOfMemory;
                                        try appendU32Leb(module.allocator, &out, local_map[leaf.param_count + l]);
                                    }

                                    if (leaf.needs_result_block) {
                                        out.append(module.allocator, 0x02) catch return error.OutOfMemory;
                                        if (leaf.result_count != 1) {
                                            out.append(module.allocator, 0x40) catch return error.OutOfMemory;
                                        } else {
                                            const vt_byte: u8 = @bitCast(@as(i8, @intCast(@backingInt(src_sig.results[0]))));
                                            out.append(module.allocator, vt_byte) catch return error.OutOfMemory;
                                        }
                                    }

                                    const body_start: usize = if (leaf.prefix_params > 0)
                                        leaf.leading_end_offsets[leaf.prefix_params - 1]
                                    else
                                        0;
                                    var bpos: usize = body_start;
                                    var inner_depth: u32 = 0;
                                    while (bpos < leaf.effective_end) {
                                        const bstart = bpos;
                                        const bdecoded = instr.decode(leaf.body_bytes, &bpos) catch return error.InvalidInput;
                                        if (bdecoded.prefix == 0) {
                                            switch (bdecoded.code) {
                                                0x02, 0x03, 0x04 => {
                                                    inner_depth += 1;
                                                    instr.skipImmediates(bdecoded.shape, leaf.body_bytes, &bpos) catch return error.InvalidInput;
                                                    out.appendSlice(module.allocator, leaf.body_bytes[bstart..bpos]) catch return error.OutOfMemory;
                                                    continue;
                                                },
                                                0x0b => {
                                                    if (inner_depth > 0) inner_depth -= 1;
                                                    out.append(module.allocator, 0x0b) catch return error.OutOfMemory;
                                                    continue;
                                                },
                                                0x20, 0x21, 0x22 => {
                                                    const old_local = readU32(leaf.body_bytes, &bpos) catch return error.InvalidInput;
                                                    out.append(module.allocator, @intCast(bdecoded.code)) catch return error.OutOfMemory;
                                                    try appendU32Leb(module.allocator, &out, local_map[old_local]);
                                                    continue;
                                                },
                                                0x0f => {
                                                    if (leaf.needs_result_block and leaf.result_count > 1) {
                                                        var ri: usize = leaf.result_count;
                                                        while (ri > 0) {
                                                            ri -= 1;
                                                            out.append(module.allocator, 0x21) catch return error.OutOfMemory;
                                                            try appendU32Leb(module.allocator, &out, result_locals[ri]);
                                                        }
                                                    }
                                                    out.append(module.allocator, 0x0c) catch return error.OutOfMemory;
                                                    try appendU32Leb(module.allocator, &out, inner_depth);
                                                    continue;
                                                },
                                                else => {},
                                            }
                                        }
                                        instr.skipImmediates(bdecoded.shape, leaf.body_bytes, &bpos) catch return error.InvalidInput;
                                        out.appendSlice(module.allocator, leaf.body_bytes[bstart..bpos]) catch return error.OutOfMemory;
                                    }

                                    if (leaf.needs_result_block) {
                                        if (leaf.result_count > 1) {
                                            var ri: usize = leaf.result_count;
                                            while (ri > 0) {
                                                ri -= 1;
                                                out.append(module.allocator, 0x21) catch return error.OutOfMemory;
                                                try appendU32Leb(module.allocator, &out, result_locals[ri]);
                                            }
                                        }
                                        out.append(module.allocator, 0x0b) catch return error.OutOfMemory;
                                        if (leaf.result_count > 1) {
                                            for (0..leaf.result_count) |ri| {
                                                out.append(module.allocator, 0x20) catch return error.OutOfMemory;
                                                try appendU32Leb(module.allocator, &out, result_locals[ri]);
                                            }
                                        }
                                    }
                                    if (decoded.code == 0x12) {
                                        out.append(module.allocator, 0x0f) catch return error.OutOfMemory;
                                    }
                                    inlined_leaf = true;
                                    inliner.any_inlined.store(true, .monotonic);
                                    continue;
                                }
                            }
                        },
                        .forward => |fwd| {
                            out.append(module.allocator, @intCast(decoded.code)) catch return error.OutOfMemory;
                            try appendU32Leb(module.allocator, &out, fwd.callee);
                            if (fwd.callee != callee) inliner.any_inlined.store(true, .monotonic);
                            continue;
                        },
                        .none => {},
                    }
                }
                out.appendSlice(module.allocator, bytes[start..pos]) catch return error.OutOfMemory;
            } else {
                instr.skipImmediates(decoded.shape, bytes, &pos) catch return error.InvalidInput;
                out.appendSlice(module.allocator, bytes[start..pos]) catch return error.OutOfMemory;
            }
        }

        const new_bytes = out.toOwnedSlice(module.allocator) catch return error.OutOfMemory;
        if (func.owns_code_bytes and func.code_bytes.len > 0) {
            module.allocator.free(func.code_bytes);
        }
        func.code_bytes = new_bytes;
        func.owns_code_bytes = true;

        if (inlined_leaf) {
            inliner.modified_funcs[i] = true;
        }
    }
};

fn removeDeadFunctions(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    module: *Mod.Module,
    refs: []const ?FuncRefs,
    locals_compacted: []const bool,
) Error!void {
    const num_funcs = module.funcs.items.len;
    if (num_funcs <= module.num_func_imports) return;

    var any_locals_compacted = false;
    for (locals_compacted) |c| {
        if (c) {
            any_locals_compacted = true;
            break;
        }
    }

    const live = allocator.alloc(bool, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(live);
    const elems_seeded = try computeLiveFunctions(allocator, module, refs, live);

    if (!elems_seeded) {
        for (module.elem_segments.items) |*seg| {
            seg.elem_var_indices.deinit(module.allocator);
            if (seg.owns_offset_expr_bytes and seg.offset_expr_bytes.len > 0) {
                module.allocator.free(seg.offset_expr_bytes);
            }
            if (seg.owns_elem_expr_bytes and seg.elem_expr_bytes.len > 0) {
                module.allocator.free(seg.elem_expr_bytes);
            }
        }
        module.elem_segments.clearRetainingCapacity();

        for (module.tables.items) |*table| {
            if (table.owns_init_expr_bytes and table.init_expr_bytes.len > 0) {
                module.allocator.free(table.init_expr_bytes);
            }
        }
        module.tables.clearRetainingCapacity();
    }

    var all_live = true;
    for (live) |is_live| {
        if (!is_live) {
            all_live = false;
            break;
        }
    }
    if (all_live and !any_locals_compacted) return;

    const old_to_new = allocator.alloc(u32, num_funcs) catch return error.OutOfMemory;
    defer allocator.free(old_to_new);
    var next_idx: u32 = 0;
    for (0..num_funcs) |i| {
        if (live[i]) {
            old_to_new[i] = next_idx;
            next_idx += 1;
        } else {
            old_to_new[i] = types.invalid_index;
        }
    }

    if (all_live) {
        if (module.customs.items.len > 0) {
            var custom_write_idx: usize = 0;
            for (module.customs.items) |custom| {
                if (!std.mem.eql(u8, custom.name, "name")) {
                    module.customs.items[custom_write_idx] = custom;
                    custom_write_idx += 1;
                    continue;
                }
                if (rewriteNameSectionPayload(module.allocator, custom.data, old_to_new, locals_compacted, any_locals_compacted)) |rewritten| {
                    if (custom.owns_data and custom.data.len > 0) {
                        module.allocator.free(custom.data);
                    }
                    var updated = custom;
                    updated.data = rewritten;
                    updated.owns_data = true;
                    module.customs.items[custom_write_idx] = updated;
                    custom_write_idx += 1;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidNameSection => {
                        if (custom.owns_data and custom.data.len > 0) {
                            module.allocator.free(custom.data);
                        }
                    },
                }
            }
            module.customs.shrinkRetainingCapacity(custom_write_idx);
        }
        return;
    }

    // Rewrite function indices in live defined functions before compacting module.funcs.
    const Renumberer = struct {
        module: *Mod.Module,
        refs: []const ?FuncRefs,
        live: []const bool,
        old_to_new: []const u32,

        fn renumber(r: @This(), i: usize) Error!void {
            const func = &r.module.funcs.items[i];
            if (!r.live[i] or func.code_bytes.len == 0) return;
            replaceFuncCode(r.module.allocator, func, if (r.refs[i]) |func_refs|
                try func_refs.renumber(r.module.allocator, func.code_bytes, r.old_to_new)
            else
                try rewriteExprFuncIndices(r.module.allocator, func.code_bytes, r.old_to_new));
        }
    };
    try forEachDefinedFunc(io, module, Renumberer{ .module = module, .refs = refs, .live = live, .old_to_new = old_to_new }, Renumberer.renumber);

    for (module.elem_segments.items) |*seg| {
        for (seg.elem_var_indices.items) |*v| {
            if (v.* == .index and v.index < num_funcs) {
                v.index = old_to_new[v.index];
            }
        }
        if (seg.elem_expr_bytes.len > 0) {
            const rewritten = try rewriteExprFuncIndices(module.allocator, seg.elem_expr_bytes, old_to_new);
            if (seg.owns_elem_expr_bytes and seg.elem_expr_bytes.len > 0) {
                module.allocator.free(seg.elem_expr_bytes);
            }
            seg.elem_expr_bytes = rewritten;
            seg.owns_elem_expr_bytes = true;
        }
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            const rewritten = try rewriteExprFuncIndices(module.allocator, seg.offset_expr_bytes, old_to_new);
            if (seg.owns_offset_expr_bytes and seg.offset_expr_bytes.len > 0) {
                module.allocator.free(seg.offset_expr_bytes);
            }
            seg.offset_expr_bytes = rewritten;
            seg.owns_offset_expr_bytes = true;
        }
    }

    for (module.globals.items) |*global| {
        if (!global.is_import and global.init_expr_bytes.len > 0) {
            const rewritten = try rewriteExprFuncIndices(module.allocator, global.init_expr_bytes, old_to_new);
            if (global.owns_init_expr_bytes and global.init_expr_bytes.len > 0) {
                module.allocator.free(global.init_expr_bytes);
            }
            global.init_expr_bytes = rewritten;
            global.owns_init_expr_bytes = true;
        }
    }

    for (module.tables.items) |*table| {
        if (!table.is_import and table.hasInitExpr() and table.init_expr_bytes.len > 0) {
            const rewritten = try rewriteExprFuncIndices(module.allocator, table.init_expr_bytes, old_to_new);
            if (table.owns_init_expr_bytes and table.init_expr_bytes.len > 0) {
                module.allocator.free(table.init_expr_bytes);
            }
            table.init_expr_bytes = rewritten;
            table.owns_init_expr_bytes = true;
        }
    }

    for (module.data_segments.items) |*seg| {
        if (seg.kind == .active and seg.offset_expr_bytes.len > 0) {
            const rewritten = try rewriteExprFuncIndices(module.allocator, seg.offset_expr_bytes, old_to_new);
            if (seg.owns_offset_expr_bytes and seg.offset_expr_bytes.len > 0) {
                module.allocator.free(seg.offset_expr_bytes);
            }
            seg.offset_expr_bytes = rewritten;
            seg.owns_offset_expr_bytes = true;
        }
    }

    for (module.exports.items) |*exp| {
        if (exp.kind == .func and exp.var_ == .index and exp.var_.index < num_funcs) {
            exp.var_.index = old_to_new[exp.var_.index];
        }
    }

    if (module.start_var) |*sv| {
        if (sv.* == .index and sv.index < num_funcs) {
            sv.index = old_to_new[sv.index];
        }
    }

    if (next_idx != num_funcs and module.customs.items.len > 0) {
        var custom_write_idx: usize = 0;
        for (module.customs.items) |custom| {
            if (!std.mem.eql(u8, custom.name, "name")) {
                module.customs.items[custom_write_idx] = custom;
                custom_write_idx += 1;
                continue;
            }
            if (rewriteNameSectionPayload(module.allocator, custom.data, old_to_new, locals_compacted, any_locals_compacted)) |rewritten| {
                if (custom.owns_data and custom.data.len > 0) {
                    module.allocator.free(custom.data);
                }
                var updated = custom;
                updated.data = rewritten;
                updated.owns_data = true;
                module.customs.items[custom_write_idx] = updated;
                custom_write_idx += 1;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidNameSection => {
                    if (custom.owns_data and custom.data.len > 0) {
                        module.allocator.free(custom.data);
                    }
                },
            }
        }
        module.customs.shrinkRetainingCapacity(custom_write_idx);
    }

    var write_idx: usize = 0;
    for (module.funcs.items, 0..) |*func, i| {
        if (live[i]) {
            module.funcs.items[write_idx] = func.*;
            write_idx += 1;
        } else {
            func.local_types.deinit(module.allocator);
            func.local_type_idxs.deinit(module.allocator);
            if (func.owns_code_bytes and func.code_bytes.len > 0) {
                module.allocator.free(func.code_bytes);
            }
        }
    }
    module.funcs.shrinkRetainingCapacity(write_idx);
}

const RewriteNameSectionError = std.mem.Allocator.Error || error{InvalidNameSection};

fn rewriteNameSectionPayload(
    allocator: std.mem.Allocator,
    data: []const u8,
    old_to_new: []const u32,
    locals_compacted: []const bool,
    any_locals_compacted: bool,
) RewriteNameSectionError![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var entries_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer entries_buf.deinit(allocator);

    var pos: usize = 0;
    while (pos < data.len) {
        const subsec_id = data[pos];
        pos += 1;
        const subsec_size = readU32(data, &pos) catch return error.InvalidNameSection;
        if (subsec_size > data.len - pos) return error.InvalidNameSection;
        const subsec_body = data[pos .. pos + subsec_size];
        pos += subsec_size;

        switch (subsec_id) {
            1 => {
                entries_buf.clearRetainingCapacity();
                var sub_pos: usize = 0;
                const count = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                var surviving_count: u32 = 0;
                for (0..count) |_| {
                    const func_idx = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                    const name_len = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                    if (name_len > subsec_body.len - sub_pos) return error.InvalidNameSection;
                    const name_bytes = subsec_body[sub_pos .. sub_pos + name_len];
                    sub_pos += name_len;

                    if (func_idx < old_to_new.len and old_to_new[func_idx] != types.invalid_index) {
                        try appendU32Leb(allocator, &entries_buf, old_to_new[func_idx]);
                        try appendU32Leb(allocator, &entries_buf, name_len);
                        try entries_buf.appendSlice(allocator, name_bytes);
                        surviving_count += 1;
                    }
                }
                if (sub_pos != subsec_body.len) return error.InvalidNameSection;

                var count_tmp: [leb128.max_u32_bytes]u8 = undefined;
                const count_len = leb128.writeU32Leb128(&count_tmp, surviving_count);
                const new_subsec_size: u32 = @intCast(count_len + entries_buf.items.len);
                try out.append(allocator, subsec_id);
                try appendU32Leb(allocator, &out, new_subsec_size);
                try out.appendSlice(allocator, count_tmp[0..count_len]);
                try out.appendSlice(allocator, entries_buf.items);
            },
            2, 3 => {
                entries_buf.clearRetainingCapacity();
                var sub_pos: usize = 0;
                const count = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                var surviving_count: u32 = 0;
                for (0..count) |_| {
                    const func_idx = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                    const inner_start = sub_pos;
                    const inner_count = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                    for (0..inner_count) |_| {
                        _ = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                        const name_len = readU32(subsec_body, &sub_pos) catch return error.InvalidNameSection;
                        if (name_len > subsec_body.len - sub_pos) return error.InvalidNameSection;
                        sub_pos += name_len;
                    }
                    const inner_bytes = subsec_body[inner_start..sub_pos];

                    const keep_entry = func_idx < old_to_new.len and
                        old_to_new[func_idx] != types.invalid_index and
                        !(subsec_id == 2 and func_idx < locals_compacted.len and locals_compacted[func_idx]);
                    if (keep_entry) {
                        try appendU32Leb(allocator, &entries_buf, old_to_new[func_idx]);
                        try entries_buf.appendSlice(allocator, inner_bytes);
                        surviving_count += 1;
                    }
                }
                if (sub_pos != subsec_body.len) return error.InvalidNameSection;

                if (surviving_count > 0 or !(subsec_id == 2 and any_locals_compacted)) {
                    var count_tmp: [leb128.max_u32_bytes]u8 = undefined;
                    const count_len = leb128.writeU32Leb128(&count_tmp, surviving_count);
                    const new_subsec_size: u32 = @intCast(count_len + entries_buf.items.len);
                    try out.append(allocator, subsec_id);
                    try appendU32Leb(allocator, &out, new_subsec_size);
                    try out.appendSlice(allocator, count_tmp[0..count_len]);
                    try out.appendSlice(allocator, entries_buf.items);
                }
            },
            else => {
                try out.append(allocator, subsec_id);
                try appendU32Leb(allocator, &out, subsec_size);
                try out.appendSlice(allocator, subsec_body);
            },
        }
    }

    return try out.toOwnedSlice(allocator);
}

// ── Unit Tests ───────────────────────────────────────────────────────────

const testing = std.testing;

fn buildSingleFuncModule(
    allocator: std.mem.Allocator,
    params: []const types.ValType,
    results: []const types.ValType,
    locals: []const types.ValType,
    code_bytes: []const u8,
) ![]u8 {
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    const p_copy = try allocator.dupe(types.ValType, params);
    const r_copy = try allocator.dupe(types.ValType, results);
    try mod.module_types.append(allocator, .{ .func_type = .{ .params = p_copy, .results = r_copy } });
    try mod.type_meta.append(allocator, .{});

    var func = Mod.Func{
        .decl = .{
            .type_var = .{ .index = 0 },
            .sig = .{ .params = p_copy, .results = r_copy },
        },
        .code_bytes = code_bytes,
    };
    try func.local_types.appendSlice(allocator, locals);
    try mod.funcs.append(allocator, func);
    try mod.exports.append(allocator, .{
        .name = "f",
        .kind = .func,
        .var_ = .{ .index = 0 },
    });

    return try writer.writeModule(allocator, &mod);
}

test "Optimizer: i32 and i64 constant folding" {
    const allocator = testing.allocator;
    // (i32.add (i32.mul (i32.const 6) (i32.const 7)) (i32.sub (i32.const 10) (i32.const 2))) -> i32.const 50
    const code = [_]u8{
        0x41, 0x06, // i32.const 6
        0x41, 0x07, // i32.const 7
        0x6c, // i32.mul
        0x41, 0x0a, // i32.const 10
        0x41, 0x02, // i32.const 2
        0x6b, // i32.sub
        0x6a, // i32.add
        0x0b, // end
    };
    const wasm = try buildSingleFuncModule(allocator, &.{}, &.{.i32}, &.{}, &code);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var mod = try reader.readModule(allocator, opt_bytes);
    defer mod.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 50, 0x0b }, mod.funcs.items[0].code_bytes);
}

test "Optimizer: control-flow simplification and intrafunction DCE" {
    const allocator = testing.allocator;
    // nop, (block (result i32) (i32.const 1) (if (result i32) (then (i32.const 42)) (else (i32.const 99)))), return, i32.const 77
    const code = [_]u8{
        0x01, // nop
        0x02, 0x7f, // block (result i32)
        0x41, 0x01, // i32.const 1
        0x04, 0x7f, // if (result i32)
        0x41, 42, // i32.const 42
        0x05, // else
        0x41, 99, // i32.const 99
        0x0b, // end if
        0x0b, // end block
        0x0f, // return
        0x41, 77, // dead i32.const 77
        0x0b, // end func
    };
    const wasm = try buildSingleFuncModule(allocator, &.{}, &.{.i32}, &.{}, &code);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var mod = try reader.readModule(allocator, opt_bytes);
    defer mod.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 42, 0x0f, 0x0b }, mod.funcs.items[0].code_bytes);
}

test "Optimizer: dead-function removal prunes unreachable stubs and remaps indices" {
    const allocator = testing.allocator;
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    const r_copy = try allocator.dupe(types.ValType, &.{.i32});
    try mod.module_types.append(allocator, .{ .func_type = .{ .params = &.{}, .results = r_copy } });
    try mod.type_meta.append(allocator, .{});

    const sig = types.FuncType{ .params = &.{}, .results = r_copy };
    // func 0: dead Zig-style stub (unreachable; end)
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x00, 0x0b },
    });
    // func 1: live helper returning 42
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x41, 42, 0x0b },
    });
    // func 2: exported caller calling func 1
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x10, 0x01, 0x0b },
    });
    try mod.exports.append(allocator, .{
        .name = "main",
        .kind = .func,
        .var_ = .{ .index = 2 },
    });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    try testing.expectEqual(@as(u32, 1), opt_mod.exports.items[0].var_.index);
    // func 1 (was func 2) now calls func 0 (was func 1)
    try testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00, 0x0b }, opt_mod.funcs.items[1].code_bytes);
}

test "Optimizer: CustomSectionPolicy.preserve and SIMD/atomics passthrough" {
    const allocator = testing.allocator;
    // Function with v128 local, 0xfe memory.atomic.notify, and foldable i32.add
    const code = [_]u8{
        0x41, 0x00, // i32.const 0
        0x41, 0x01, // i32.const 1
        0xfe, 0x00, 0x02, 0x00, // memory.atomic.notify align=2 offset=0
        0x1a, // drop
        0x41, 20, // i32.const 20
        0x41, 22, // i32.const 22
        0x6a, // i32.add -> 42
        0x0b, // end
    };

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    const r_copy = try allocator.dupe(types.ValType, &.{.i32});
    try mod.module_types.append(allocator, .{ .func_type = .{ .params = &.{}, .results = r_copy } });
    try mod.type_meta.append(allocator, .{});

    try mod.memories.append(allocator, .{
        .type = .{ .limits = .{ .initial = 1, .max = 2, .has_max = true, .is_shared = true } },
    });

    var func = Mod.Func{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = .{ .params = &.{}, .results = r_copy } },
        .code_bytes = &code,
    };
    try func.local_types.append(allocator, .v128);
    try mod.funcs.append(allocator, func);
    try mod.exports.append(allocator, .{ .name = "f", .kind = .func, .var_ = .{ .index = 0 } });
    try mod.customs.append(allocator, .{ .name = "component-type:world", .data = &[_]u8{ 1, 2, 3 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{ .custom_sections = .preserve });
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    try testing.expectEqual(@as(usize, 1), opt_mod.customs.items.len);
    try testing.expectEqualStrings("component-type:world", opt_mod.customs.items[0].name);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x41, 0x00, 0x41, 0x01, 0xfe, 0x00, 0x02, 0x00, 0x1a, 0x41, 42, 0x0b },
        opt_mod.funcs.items[0].code_bytes,
    );
}

test "Optimizer: CustomSectionPolicy.preserve rewrites name section on dead-function removal" {
    const allocator = testing.allocator;
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    const r_copy = try allocator.dupe(types.ValType, &.{.i32});
    try mod.module_types.append(allocator, .{ .func_type = .{ .params = &.{}, .results = r_copy } });
    try mod.type_meta.append(allocator, .{});

    const sig = types.FuncType{ .params = &.{}, .results = r_copy };

    // func 0: imported function
    try mod.imports.append(allocator, .{
        .module_name = "env",
        .field_name = "imp",
        .kind = .func,
        .func = .{ .type_var = .{ .index = 0 }, .sig = sig },
    });
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .is_import = true,
    });
    mod.num_func_imports = 1;

    // func 1: dead function
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x00, 0x0b },
    });

    // func 2: live helper returning 42
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x41, 42, 0x0b },
    });

    // func 3: exported caller calling func 0 and func 2
    try mod.funcs.append(allocator, .{
        .decl = .{ .type_var = .{ .index = 0 }, .sig = sig },
        .code_bytes = &[_]u8{ 0x10, 0x00, 0x1a, 0x10, 0x02, 0x0b },
    });

    try mod.exports.append(allocator, .{
        .name = "main",
        .kind = .func,
        .var_ = .{ .index = 3 },
    });

    // Build a "name" custom section with:
    // - subsec 0 (module name): "m"
    // - subsec 1 (function names): 0->"imp", 1->"dead", 2->"live", 3->"main"
    // - subsec 2 (local names): 1->{0->"d0"}, 2->{0->"l0", 1->"l1"}, 3->{0->"m0"}
    // - subsec 7 (global names): 0->"g0"
    // - subsec 9 (data segment names): 0->"dseg"
    const name_payload = [_]u8{
        // subsec 0: module name "m"
        0x00, 0x02, 0x01, 'm',
        // subsec 1: 4 entries:
        // (0, 3, "imp") = 5 bytes
        // (1, 4, "dead") = 6 bytes
        // (2, 4, "live") = 6 bytes
        // (3, 4, "main") = 6 bytes
        // count (1) + 5 + 6 + 6 + 6 = 24 (0x18)
        0x01, 24,   0x04, 0x00,
        0x03, 'i',  'm',  'p',
        0x01, 0x04, 'd',  'e',
        'a',  'd',  0x02, 0x04,
        'l',  'i',  'v',  'e',
        0x03, 0x04, 'm',  'a',
        'i',  'n',
        // subsec 2: 3 entries:
        // func 1: count 1, (0, 2, "d0") -> 1 + 1 + 4 = 6 bytes
        // func 2: count 2, (0, 2, "l0"), (1, 2, "l1") -> 1 + 1 + 4 + 4 = 10 bytes
        // func 3: count 1, (0, 2, "m0") -> 1 + 1 + 4 = 6 bytes
        // count (1) + 6 + 10 + 6 = 23 (0x17)
         0x02, 23,
        0x03, 0x01, 0x01, 0x00,
        0x02, 'd',  '0',  0x02,
        0x02, 0x00, 0x02, 'l',
        '0',  0x01, 0x02, 'l',
        '1',  0x03, 0x01, 0x00,
        0x02, 'm',  '0',
        // subsec 7: global names: count 1, (0, 2, "g0") -> size 5
         0x07,
        0x05, 0x01, 0x00, 0x02,
        'g',  '0',
        // subsec 9: data names: count 1, (0, 4, "dseg") -> size 7
         0x09, 0x07,
        0x01, 0x00, 0x04, 'd',
        's',  'e',  'g',
    };
    try mod.customs.append(allocator, .{ .name = "name", .data = &name_payload });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{ .custom_sections = .preserve });
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    // 3 functions survive: 0 (imp), 1 (was 2, live), 2 (was 3, main)
    try testing.expectEqual(@as(usize, 3), opt_mod.funcs.items.len);
    try testing.expectEqual(@as(usize, 1), opt_mod.customs.items.len);
    try testing.expectEqualStrings("name", opt_mod.customs.items[0].name);

    const expected_name_payload = [_]u8{
        // subsec 0: module name "m" preserved verbatim
        0x00, 0x02, 0x01, 'm',
        // subsec 1: 3 entries:
        // (0, 3, "imp") = 5 bytes
        // (1, 4, "live") = 6 bytes
        // (2, 4, "main") = 6 bytes
        // count (1) + 5 + 6 + 6 = 18
        0x01, 18,   0x03, 0x00,
        0x03, 'i',  'm',  'p',
        0x01, 0x04, 'l',  'i',
        'v',  'e',  0x02, 0x04,
        'm',  'a',  'i',  'n',
        // subsec 2: 2 entries:
        // func 1 (was 2): count 2, (0, 2, "l0"), (1, 2, "l1") -> 10 bytes
        // func 2 (was 3): count 1, (0, 2, "m0") -> 6 bytes
        // count (1) + 10 + 6 = 17
        0x02, 17,   0x02, 0x01,
        0x02, 0x00, 0x02, 'l',
        '0',  0x01, 0x02, 'l',
        '1',  0x02, 0x01, 0x00,
        0x02, 'm',  '0',
        // subsec 7: global names preserved verbatim
         0x07,
        0x05, 0x01, 0x00, 0x02,
        'g',  '0',
        // subsec 9: data names preserved verbatim
         0x09, 0x07,
        0x01, 0x00, 0x04, 'd',
        's',  'e',  'g',
    };
    try testing.expectEqualSlices(u8, &expected_name_payload, opt_mod.customs.items[0].data);
}

test "Optimizer: untyped post-link i32.add and i64.add are not folded into MemArg.offset" {
    const allocator = testing.allocator;
    // Post-link bytecode may contain negative LLVM LSR induction variables added to
    // relocated static addresses (`local.get $neg_iv; i64.const <end_addr>; i64.add; i64.load offset=0`),
    // which rely on wrapping modular addition rather than non-wrapping MemArg.offset addition.
    var code_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer code_buf.deinit(allocator);
    try code_buf.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x42 });
    try appendS64Leb(allocator, &code_buf, 74967360);
    try code_buf.appendSlice(allocator, &[_]u8{ 0x7c, 0x29, 0x03, 0x00, 0x0b });

    const wasm = try buildSingleFuncModule(allocator, &.{.i64}, &.{.i64}, &.{}, code_buf.items);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var mod = try reader.readModule(allocator, opt_bytes);
    defer mod.deinit();
    try testing.expectEqualSlices(u8, code_buf.items, mod.funcs.items[0].code_bytes);
}

test "Optimizer: i32 and i64 additive, bitwise, shift, and rotate identities" {
    const allocator = testing.allocator;

    // i32 right-constant identities and left-constant commutative identities
    // local.get 0; +0; -0; |0; ^0; &-1; <<0; >>_s 0; >>_u 0; rotl 0; rotr 0 -> local.get 0
    const i32_code = [_]u8{
        0x41, 0x00, // i32.const 0 (left identity: 0 + local.get 0)
        0x20, 0x00, // local.get 0
        0x6a, // i32.add
        0x41, 0x00, 0x6a, // + 0
        0x41, 0x00, 0x6b, // - 0
        0x41, 0x00, 0x72, // | 0
        0x41, 0x00, 0x73, // ^ 0
        0x41, 0x7f, 0x71, // & -1
        0x41, 0x00, 0x74, // << 0
        0x41, 0x00, 0x75, // >>_s 0
        0x41, 0x00, 0x76, // >>_u 0
        0x41, 0x00, 0x77, // rotl 0
        0x41, 0x00, 0x78, // rotr 0
        0x0b, // end
    };
    const wasm32 = try buildSingleFuncModule(allocator, &.{.i32}, &.{.i32}, &.{}, &i32_code);
    defer allocator.free(wasm32);
    const opt32 = try optimize(allocator, wasm32, .{});
    defer allocator.free(opt32);
    var mod32 = try reader.readModule(allocator, opt32);
    defer mod32.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x20, 0x00, 0x0b }, mod32.funcs.items[0].code_bytes);

    // i64 right-constant identities and left-constant commutative identities
    const i64_code = [_]u8{
        0x42, 0x7f, // i64.const -1 (left identity: -1 & local.get 0)
        0x20, 0x00, // local.get 0
        0x83, // i64.and
        0x42, 0x00, 0x7c, // + 0
        0x42, 0x00, 0x7d, // - 0
        0x42, 0x00, 0x84, // | 0
        0x42, 0x00, 0x85, // ^ 0
        0x42, 0x7f, 0x83, // & -1
        0x42, 0x00, 0x86, // << 0
        0x42, 0x00, 0x87, // >>_s 0
        0x42, 0x00, 0x88, // >>_u 0
        0x42, 0x00, 0x89, // rotl 0
        0x42, 0x00, 0x8a, // rotr 0
        0x0b, // end
    };
    const wasm64 = try buildSingleFuncModule(allocator, &.{.i64}, &.{.i64}, &.{}, &i64_code);
    defer allocator.free(wasm64);
    const opt64 = try optimize(allocator, wasm64, .{});
    defer allocator.free(opt64);
    var mod64 = try reader.readModule(allocator, opt64);
    defer mod64.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x20, 0x00, 0x0b }, mod64.funcs.items[0].code_bytes);
}

test "Optimizer: zero comparison, comparison negation, double-boolean, and condition normalization" {
    const allocator = testing.allocator;

    // 1. x == 0 -> i32.eqz and i64.eqz
    const eq0_code = [_]u8{
        0x20, 0x00, // local.get 0 (i32)
        0x41, 0x00, // i32.const 0
        0x46, // i32.eq -> i32.eqz (0x45)
        0x1a, // drop
        0x20, 0x01, // local.get 1 (i64)
        0x42, 0x00, // i64.const 0
        0x51, // i64.eq -> i64.eqz (0x50)
        0x0b,
    };
    const wasm_eq0 = try buildSingleFuncModule(allocator, &.{ .i32, .i64 }, &.{.i32}, &.{}, &eq0_code);
    defer allocator.free(wasm_eq0);
    const opt_eq0 = try optimize(allocator, wasm_eq0, .{});
    defer allocator.free(opt_eq0);
    var mod_eq0 = try reader.readModule(allocator, opt_eq0);
    defer mod_eq0.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x20, 0x00, 0x45, 0x1a, 0x20, 0x01, 0x50, 0x0b },
        mod_eq0.funcs.items[0].code_bytes,
    );

    // 2. <cmp>; i32.eqz -> inverted comparison, and <cmp>; i32.const 0; i32.ne -> <cmp>
    // local.get 0; local.get 1; i32.lt_s; i32.eqz; i32.const 0; i32.ne -> local.get 0; local.get 1; i32.ge_s
    const cmp_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x48, // i32.lt_s
        0x45, // i32.eqz -> i32.ge_s (0x4e)
        0x41, 0x00, // i32.const 0
        0x47, // i32.ne -> redundant on bool producer
        0x41, 0x01, // i32.const 1
        0x71, // i32.and -> redundant on bool producer
        0x0b,
    };
    const wasm_cmp = try buildSingleFuncModule(allocator, &.{ .i32, .i32 }, &.{.i32}, &.{}, &cmp_code);
    defer allocator.free(wasm_cmp);
    const opt_cmp = try optimize(allocator, wasm_cmp, .{});
    defer allocator.free(opt_cmp);
    var mod_cmp = try reader.readModule(allocator, opt_cmp);
    defer mod_cmp.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x20, 0x00, 0x20, 0x01, 0x4e, 0x0b },
        mod_cmp.funcs.items[0].code_bytes,
    );

    // 3. br_if / if condition normalization:
    // (block
    //   local.get 0; i32.const 0; i32.ne; br_if 0
    //   local.get 0; i32.eqz; i32.eqz; br_if 0
    // )
    // local.get 0; i32.const 0; i32.eq; i32.eqz; if (result i32) (i32.const 10) else (i32.const 20) end
    const br_if_code = [_]u8{
        0x02, 0x40, // block
        0x20, 0x00, // local.get 0
        0x41, 0x00, // i32.const 0
        0x47, // i32.ne
        0x0d, 0x00, // br_if 0
        0x20, 0x00, // local.get 0
        0x45, // i32.eqz
        0x45, // i32.eqz
        0x0d, 0x00, // br_if 0
        0x0b, // end block
        0x20, 0x00, // local.get 0
        0x41, 0x00, // i32.const 0
        0x46, // i32.eq -> i32.eqz
        0x45, // i32.eqz -> i32.eqz; i32.eqz stripped before if
        0x04, 0x7f, // if (result i32)
        0x41, 10,
        0x05, // else
        0x41,
        20,
        0x0b, // end if
        0x0b, // end func
    };
    const wasm_br = try buildSingleFuncModule(allocator, &.{.i32}, &.{.i32}, &.{}, &br_if_code);
    defer allocator.free(wasm_br);
    const opt_br = try optimize(allocator, wasm_br, .{});
    defer allocator.free(opt_br);
    var mod_br = try reader.readModule(allocator, opt_br);
    defer mod_br.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x02, 0x40,
            0x20, 0x00,
            0x0d, 0x00,
            0x20, 0x00,
            0x0d, 0x00,
            0x0b, 0x20,
            0x00, 0x04,
            0x7f, 0x41,
            10,   0x05,
            0x41, 20,
            0x0b, 0x0b,
        },
        mod_br.funcs.items[0].code_bytes,
    );
}

test "Optimizer: multiplicative identities, power-of-two strength reductions, and division folding" {
    const allocator = testing.allocator;

    // i32: (local.get 0 * 1 /_s 1 /_u 1 * 8) -> local.get 0; i32.const 3; i32.shl
    //      (local.get 0 /_u 16) -> local.get 0; i32.const 4; i32.shr_u
    //      (local.get 0 %_u 32) -> local.get 0; i32.const 31; i32.and
    const i32_strength_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 0x01, 0x6c, // * 1
        0x41, 0x01, 0x6d, // /_s 1
        0x41, 0x01, 0x6e, // /_u 1
        0x41, 0x08, 0x6c, // * 8 -> << 3
        0x41, 0x10, 0x6e, // /_u 16 -> >>_u 4
        0x41, 0x20, 0x70, // %_u 32 -> & 31
        0x0b,
    };
    const wasm32 = try buildSingleFuncModule(allocator, &.{.i32}, &.{.i32}, &.{}, &i32_strength_code);
    defer allocator.free(wasm32);
    const opt32 = try optimize(allocator, wasm32, .{});
    defer allocator.free(opt32);
    var mod32 = try reader.readModule(allocator, opt32);
    defer mod32.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00,
            0x41, 0x03, 0x74, // i32.const 3; i32.shl
            0x41, 0x04, 0x76, // i32.const 4; i32.shr_u
            0x41, 0x1f, 0x71, // i32.const 31; i32.and
            0x0b,
        },
        mod32.funcs.items[0].code_bytes,
    );

    // i64: (4 * local.get 0 * 1 /_s 1 /_u 1 /_u 8 %_u 16)
    const i64_strength_code = [_]u8{
        0x42, 0x04, // i64.const 4
        0x20, 0x00, // local.get 0
        0x7e, // * -> local.get 0; i64.const 2; i64.shl
        0x42, 0x01, 0x7e, // * 1
        0x42, 0x01, 0x7f, // /_s 1
        0x42, 0x01, 0x80, // /_u 1
        0x42, 0x08, 0x80, // /_u 8 -> >>_u 3
        0x42, 0x10, 0x82, // %_u 16 -> & 15
        0x0b,
    };
    const wasm64 = try buildSingleFuncModule(allocator, &.{.i64}, &.{.i64}, &.{}, &i64_strength_code);
    defer allocator.free(wasm64);
    const opt64 = try optimize(allocator, wasm64, .{});
    defer allocator.free(opt64);
    var mod64 = try reader.readModule(allocator, opt64);
    defer mod64.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00,
            0x42, 0x02, 0x86, // i64.const 2; i64.shl
            0x42, 0x03, 0x88, // i64.const 3; i64.shr_u
            0x42, 0x0f, 0x83, // i64.const 15; i64.and
            0x0b,
        },
        mod64.funcs.items[0].code_bytes,
    );

    // Two-constant non-trapping division/remainder folding:
    // (-20 /_s 3) = -6, (-20 %_s 3) = -2 -> (-6 + -2 = -8)
    const div_fold_code = [_]u8{
        0x41, 0x6c, // i32.const -20
        0x41, 0x03, // i32.const 3
        0x6d, // i32.div_s -> -6
        0x41, 0x6c, // i32.const -20
        0x41, 0x03, // i32.const 3
        0x6f, // i32.rem_s -> -2
        0x6a, // i32.add -> -8 (0x78)
        0x0b,
    };
    const wasm_div = try buildSingleFuncModule(allocator, &.{}, &.{.i32}, &.{}, &div_fold_code);
    defer allocator.free(wasm_div);
    const opt_div = try optimize(allocator, wasm_div, .{});
    defer allocator.free(opt_div);
    var mod_div = try reader.readModule(allocator, opt_div);
    defer mod_div.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 0x78, 0x0b }, mod_div.funcs.items[0].code_bytes);
}

test "Optimizer: constant reassociation without folding into MemArg.offset" {
    const allocator = testing.allocator;

    // 1. Cancelling reassociation: (x + 12) - 12 -> x
    const cancel_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 12, // i32.const 12
        0x6a, // i32.add
        0x41, 12, // i32.const 12
        0x6b, // i32.sub
        0x0b,
    };
    const wasm_cancel = try buildSingleFuncModule(allocator, &.{.i32}, &.{.i32}, &.{}, &cancel_code);
    defer allocator.free(wasm_cancel);
    const opt_cancel = try optimize(allocator, wasm_cancel, .{});
    defer allocator.free(opt_cancel);
    var mod_cancel = try reader.readModule(allocator, opt_cancel);
    defer mod_cancel.deinit();
    try testing.expectEqualSlices(u8, &[_]u8{ 0x20, 0x00, 0x0b }, mod_cancel.funcs.items[0].code_bytes);

    // 2. (x + 16) - 4 before i32.load reassociates to (x + 12) without folding into MemArg.offset
    const mem_reassoc_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 16, // i32.const 16
        0x6a, // i32.add
        0x41, 0x04, // i32.const 4
        0x6b, // i32.sub -> reassociates to (local.get 0 + 12)
        0x28, 0x02, 0x04, // i32.load align=2 offset=4
        0x0b,
    };
    const wasm_mem = try buildSingleFuncModule(allocator, &.{.i32}, &.{.i32}, &.{}, &mem_reassoc_code);
    defer allocator.free(wasm_mem);
    const opt_mem = try optimize(allocator, wasm_mem, .{});
    defer allocator.free(opt_mem);
    var mod_mem = try reader.readModule(allocator, opt_mem);
    defer mod_mem.deinit();
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x20, 0x00, 0x41, 12, 0x6a, 0x28, 0x02, 0x04, 0x0b },
        mod_mem.funcs.items[0].code_bytes,
    );
}

test "Optimizer: trivial 0-param constant and forwarding callee chain inlining" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    const r_i32 = try allocator.dupe(types.ValType, &.{.i32});
    try mod.module_types.append(allocator, .{ .func_type = .{ .params = &.{}, .results = r_i32 } });
    try mod.type_meta.append(allocator, .{});

    // func 0 (getFactoryThunk): call 1; return; end
    const code0 = [_]u8{ 0x10, 0x01, 0x0f, 0x0b };
    // func 1 (host.getFactoryThunk): call 2; return; end
    const code1 = [_]u8{ 0x10, 0x02, 0x0f, 0x0b };
    // func 2 (export.getFactoryThunk): i32.const 1; return; end
    const code2 = [_]u8{ 0x41, 0x01, 0x0f, 0x0b };
    // func 3 (caller arithmetic): call 0; i32.const 41; i32.add; end
    const code3 = [_]u8{ 0x10, 0x00, 0x41, 41, 0x6a, 0x0b };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code0 });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code1 });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code2 });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code3 });

    try mod.exports.append(allocator, .{ .name = "getFactoryThunk", .kind = .func, .var_ = .{ .index = 0 } });
    try mod.exports.append(allocator, .{ .name = "compute", .kind = .func, .var_ = .{ .index = 3 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    // Intermediate funcs 1 and 2 are pruned; only getFactoryThunk (0) and compute (1) remain.
    try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    // getFactoryThunk collapsed to `i32.const 1; end` (0x41 0x01 0x0b).
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 0x01, 0x0b }, opt_mod.funcs.items[0].code_bytes);
    // compute inlined `call 0` -> `i32.const 1` and folded `1 + 41` -> `i32.const 42; end`.
    try testing.expectEqualSlices(u8, &[_]u8{ 0x41, 42, 0x0b }, opt_mod.funcs.items[1].code_bytes);
}

test "Optimizer: 1-parameter leaf inlining (field load, std.debug.assert, and std.math.isNan)" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{
        .type = .{ .limits = .{ .initial = 1 } },
    });

    // Type 0: (param i32) -> (result f32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.f32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 1: (param i32) -> ()
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = &.{},
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 2: (param f32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.f32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 3: (param i32, i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // func 0 (Rect.x): local.get 0; f32.load align=2 offset=4; return; end
    const rect_x_code = [_]u8{ 0x20, 0x00, 0x2a, 0x02, 0x04, 0x0f, 0x0b };
    // func 1 (std.debug.assert): block (empty) { local.get 0; br_if 0; unreachable } end; return; end
    const assert_code = [_]u8{ 0x02, 0x40, 0x20, 0x00, 0x0d, 0x00, 0x00, 0x0b, 0x0f, 0x0b };
    // func 2 (std.math.isNan): local.get 0; local.get 0; f32.ne; return; end
    const is_nan_code = [_]u8{ 0x20, 0x00, 0x20, 0x00, 0x5c, 0x0f, 0x0b };
    // func 3 (caller_pure):
    //   local.get 0; local.get 1; i32.lt_u; call $assert;
    //   local.get 0; call $rect_x; call $is_nan; end
    const caller_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x49, // i32.lt_u
        0x10, 0x01, // call $assert
        0x20, 0x00, // local.get 0
        0x10, 0x00, // call $rect_x
        0x10, 0x02, // call $is_nan
        0x0b, // end
    };
    // func 4 (caller_pure_isnan): local.get 0; call $is_nan; end
    const caller_pure_isnan_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x10, 0x02, // call $is_nan
        0x0b, // end
    };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &rect_x_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &assert_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 2 } }, .code_bytes = &is_nan_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 3 } }, .code_bytes = &caller_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 2 } }, .code_bytes = &caller_pure_isnan_code });

    try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 3 } });
    try mod.exports.append(allocator, .{ .name = "caller_pure_isnan", .kind = .func, .var_ = .{ .index = 4 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{});
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    // Helpers 0, 1, 2 were inlined and pruned; only the 2 exported callers remain.
    try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);

    // caller (func 0):
    // - `local.get 0; local.get 1; i32.lt_u; call $assert` inlined with zero scratch locals and
    //   folded `i32.lt_u; i32.eqz` -> `i32.ge_u; if (empty) { unreachable } end`
    // - `local.get 0; call $rect_x` inlined with zero scratch locals -> `local.get 0; f32.load align=2 offset=4`
    // - `call $is_nan` on non-pure `f32.load` folded `local.set 2; local.get 2` -> `local.tee 2; local.get 2; f32.ne`
    try testing.expectEqualSlices(types.ValType, &.{.f32}, opt_mod.funcs.items[0].local_types.items);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x4f, // i32.ge_u
            0x04, 0x40, // if (empty)
            0x00, // unreachable
            0x0b, // end
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x22, 0x02, // local.tee 2
            0x20, 0x02, // local.get 2
            0x5c, // f32.ne
            0x0b, // end
        },
        opt_mod.funcs.items[0].code_bytes,
    );

    // caller_pure_isnan (func 1):
    // `local.get 0; call $is_nan` propagated `local.get 0` to both uses and compacted away the scratch local!
    try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[1].local_types.items.len);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00, // local.get 0
            0x20, 0x00, // local.get 0
            0x5c, // f32.ne
            0x0b, // end
        },
        opt_mod.funcs.items[1].code_bytes,
    );
}

test "Optimizer: multi-parameter leaf inlining with simplifyLocals and compactLocals" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{
        .type = .{ .limits = .{ .initial = 1 } },
    });

    // Type 0: (param i32, i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 1: (param i32, i32, i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 2: (param i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // func 0 (sub2): local.get 0; local.get 1; i32.sub; return; end (prefix_params = 2)
    const sub2_code = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6b, 0x0f, 0x0b };
    // func 1 (fma_reuse): (a * b) + (c - a)
    // Uses param 0 (`a`) twice and accesses `c` then `a`, so params 0..2 use scratch locals on inline.
    const fma_code = [_]u8{
        0x20, 0x00, // local.get 0 (a)
        0x20, 0x01, // local.get 1 (b)
        0x6c, // i32.mul
        0x20, 0x02, // local.get 2 (c)
        0x20, 0x00, // local.get 0 (a)
        0x6b, // i32.sub
        0x6a, // i32.add
        0x0f, // return
        0x0b, // end
    };
    // func 2 (exported caller):
    //   local.get 0; i32.const 4; i32.const 20; call $fma_reuse;
    //   i32.const 5; call $sub2; end
    // Expected after inlining + simplifyLocals + foldConstants + compactLocals:
    //   ((x << 2) + (20 - x)) - 5, with 0 scratch locals remaining!
    const caller_code = [_]u8{
        0x20, 0x00, // local.get 0 (x)
        0x41, 0x04, // i32.const 4
        0x41, 20, // i32.const 20
        0x10, 0x01, // call $fma_reuse
        0x41, 0x05, // i32.const 5
        0x10, 0x00, // call $sub2
        0x0b, // end
    };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &sub2_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &fma_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 2 } }, .code_bytes = &caller_code });

    try mod.exports.append(allocator, .{ .name = "compute", .kind = .func, .var_ = .{ .index = 2 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    // All 3 temporary parameter locals from $fma_reuse were propagated and compacted away!
    try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00, // local.get 0
            0x41, 0x02, // i32.const 2 (strength-reduced from * 4)
            0x74, // i32.shl
            0x41, 20, // i32.const 20
            0x20, 0x00, // local.get 0
            0x6b, // i32.sub
            0x6a, // i32.add
            0x41, 0x05, // i32.const 5
            0x6b, // i32.sub
            0x0b, // end
        },
        opt_mod.funcs.items[0].code_bytes,
    );
}

test "Optimizer: OptimizeMode.small vs OptimizeMode.fast leaf inlining thresholds" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    // Type 0: (param i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // func 0: 13-op leaf hash step (exceeds .small multi-call limit of 6 ops, within .fast limit of 64 ops)
    const medium_leaf_code = [_]u8{
        0x20, 0x00, // 1: local.get 0
        0x41, 16, // 2: i32.const 16
        0x76, // 3: i32.shr_u
        0x20, 0x00, // 4: local.get 0
        0x73, // 5: i32.xor
        0x41, 0x45, // 6: i32.const 0x45
        0x6c, // 7: i32.mul
        0x20, 0x00, // 8: local.get 0
        0x41, 0x07, // 9: i32.const 7
        0x77, // 10: i32.rotl
        0x73, // 11: i32.xor
        0x41, 0x01, // 12: i32.const 1
        0x6a, // 13: i32.add
        0x0f, // return
        0x0b, // end
    };

    // func 1 (exported caller calling func 0 twice):
    const dual_caller_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x10, 0x00, // call 0
        0x10, 0x00, // call 0
        0x0b, // end
    };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &medium_leaf_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &dual_caller_code });
    try mod.exports.append(allocator, .{ .name = "hash2", .kind = .func, .var_ = .{ .index = 1 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    // In .small mode, func 0 has 2 call sites and 13 ops (> 6), so it is NOT inlined.
    const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
    defer allocator.free(opt_small);
    var mod_small = try reader.readModule(allocator, opt_small);
    defer mod_small.deinit();
    try testing.expectEqual(@as(usize, 2), mod_small.funcs.items.len);
    try testing.expectEqualSlices(u8, &dual_caller_code, mod_small.funcs.items[1].code_bytes);

    // In .fast mode, func 0 (13 ops <= 64) IS inlined at both call sites and pruned!
    const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt_fast);
    var mod_fast = try reader.readModule(allocator, opt_fast);
    defer mod_fast.deinit();
    try testing.expectEqual(@as(usize, 1), mod_fast.funcs.items.len);
}

test "Optimizer: early return, depth-0 br_if, return_call, and zero-init local in loop" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    // Type 0: (param i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 1: (param i32) -> ()
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = &.{},
    } });
    try mod.type_meta.append(allocator, .{});

    // func 0 (early_ret_1):
    //   local.get 0; if (empty) { i32.const 99; return } end; local.get 0; i32.const 1; i32.add; return; end
    const early_ret_1_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x04, 0x40, // if (empty)
        0x41, 99, // i32.const 99
        0x0f, // return -> rewritten to `br 1` inside `block (result i32)`
        0x0b, // end
        0x20, 0x00, // local.get 0
        0x41, 0x01, // i32.const 1
        0x6a, // i32.add
        0x0f, // return
        0x0b, // end
    };

    // func 1 (depth0_br_if_0):
    //   local.get 0; br_if 0; nop; return; end (0-result, depth-0 br_if triggers needs_result_block)
    const depth0_br_if_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x0d, 0x00, // br_if 0 (targets function root -> needs_result_block = true)
        0x0f, // return
        0x0b, // end
    };

    // func 2 (zero_init_local):
    //   has 1 non-param local (local 1: i32) read before write at depth 0:
    //   local.get 1; local.get 0; i32.add; local.tee 1; return; end
    const zero_init_code = [_]u8{
        0x20, 0x01, // local.get 1 (unwritten non-param local -> needs_local_zero_init[0] = true)
        0x20, 0x00, // local.get 0
        0x6a, // i32.add
        0x0f, // return
        0x0b, // end
    };

    // func 3 (tail_callee): local.get 0; i32.const 7; i32.add; return; end
    const tail_callee_code = [_]u8{ 0x20, 0x00, 0x41, 0x07, 0x6a, 0x0f, 0x0b };

    // func 4 (exported caller exercising early return, depth-0 br_if, zero-init inside loop, and return_call):
    const caller_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x10, 0x01, // call $depth0_br_if_0
        0x03, 0x40, // loop (empty)
        0x20, 0x00, // local.get 0
        0x10, 0x02, // call $zero_init_local
        0x1a, // drop
        0x0b, // end loop
        0x20, 0x00, // local.get 0
        0x10, 0x00, // call $early_ret_1
        0x12, 0x03, // return_call $tail_callee -> emits `<spliced>; return`
        0x0b, // end
    };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &early_ret_1_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &depth0_br_if_code });
    var func2 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &zero_init_code };
    try func2.local_types.append(allocator, .i32);
    try mod.funcs.append(allocator, func2);
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &tail_callee_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });

    try mod.exports.append(allocator, .{ .name = "run", .kind = .func, .var_ = .{ .index = 4 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_bytes = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt_bytes);

    var opt_mod = try reader.readModule(allocator, opt_bytes);
    defer opt_mod.deinit();

    // All 4 helpers were inlined into `run` and pruned!
    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    // Verify `return_call $tail_callee` emitted trailing `0x0f` (`return`) before `0x0b` (`end`).
    const run_bytes = opt_mod.funcs.items[0].code_bytes;
    try testing.expect(run_bytes.len >= 2);
    try testing.expectEqual(@as(u8, 0x0f), run_bytes[run_bytes.len - 2]);
    try testing.expectEqual(@as(u8, 0x0b), run_bytes[run_bytes.len - 1]);

    // Trailing `return` (0x0f) with extra stack values (`i32.const 1; local.get 0; return; end`)
    // is wrapped in `block (result i32)` and rewritten to `br 0` so extra stack values are unwound!
    var mod_stack = Mod.Module.init(allocator);
    defer mod_stack.deinit();
    try mod_stack.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod_stack.type_meta.append(allocator, .{});

    const extra_stack_callee = [_]u8{
        0x41, 0x01, // i32.const 1 (extra stack value)
        0x20, 0x00, // local.get 0 (actual return value)
        0x0f, // return (unwinds extra i32.const 1)
        0x0b, // end
    };
    const extra_stack_caller = [_]u8{
        0x20, 0x00, // local.get 0
        0x10, 0x00, // call 0
        0x0b, // end
    };
    try mod_stack.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &extra_stack_callee });
    try mod_stack.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &extra_stack_caller });
    try mod_stack.exports.append(allocator, .{ .name = "f", .kind = .func, .var_ = .{ .index = 1 } });

    const wasm_stack = try writer.writeModule(allocator, &mod_stack);
    defer allocator.free(wasm_stack);
    const opt_stack = try optimize(allocator, wasm_stack, .{ .optimize_mode = .fast });
    defer allocator.free(opt_stack);
    var mod_stack_opt = try reader.readModule(allocator, opt_stack);
    defer mod_stack_opt.deinit();

    try testing.expectEqual(@as(usize, 1), mod_stack_opt.funcs.items.len);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x02, 0x7f, // block (result i32)
            0x41, 0x01, // i32.const 1
            0x20, 0x00, // local.get 0
            0x0c, 0x00, // br 0
            0x0b, // end block
            0x0b, // end func
        },
        mod_stack_opt.funcs.items[0].code_bytes,
    );
}

test "Optimizer: multi-caller forwarder to single-use medium leaf and large constant preservation in .small mode" {
    const allocator = testing.allocator;

    // 1. Multi-caller forwarder F -> 10-op single-use leaf L in .small mode:
    //    F is called twice, L is called once (by F). Resolving F -> L must NOT inline L twice in .small mode.
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = &.{},
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
    });

    // func 0 (L): 9-op leaf reading global 0 (cannot be constant-folded, > 6 ops)
    const leaf_code = [_]u8{
        0x23, 0x00, // 1: global.get 0
        0x41, 0x03, // 2: i32.const 3
        0x73, // 3: i32.xor
        0x23, 0x00, // 4: global.get 0
        0x6a, // 5: i32.add
        0x23, 0x00, // 6: global.get 0
        0x73, // 7: i32.xor
        0x23, 0x00, // 8: global.get 0
        0x6a, // 9: i32.add
        0x0f, // return
        0x0b, // end
    };
    // func 1 (F): forwarder `call 0; return; end`
    const fwd_code = [_]u8{ 0x10, 0x00, 0x0f, 0x0b };
    // func 2 (exported caller): calls F twice (`call 1; call 1; i32.add; end`)
    const caller_code = [_]u8{ 0x10, 0x01, 0x10, 0x01, 0x6a, 0x0b };

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &leaf_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &fwd_code });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
    try mod.exports.append(allocator, .{ .name = "main", .kind = .func, .var_ = .{ .index = 2 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
    defer allocator.free(opt_small);
    var mod_small = try reader.readModule(allocator, opt_small);
    defer mod_small.deinit();

    // Forwarder F (func 1) was bypassed and pruned, but L (func 0) was NOT inlined twice in .small mode!
    try testing.expectEqual(@as(usize, 2), mod_small.funcs.items.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00, 0x10, 0x00, 0x6a, 0x0b }, mod_small.funcs.items[1].code_bytes);

    // 2. Large constant local read 3 times is kept in a local in .small mode, but propagated in .fast mode:
    const large_const_code = [_]u8{
        0x41, 0x80, 0x80, 0x04, // i32.const 65536 (4 bytes)
        0x21, 0x00, // local.set 0
        0x20, 0x00, // local.get 0
        0x20, 0x00, // local.get 0
        0x20, 0x00, // local.get 0
        0x6c, // i32.mul
        0x6a, // i32.add
        0x0b, // end
    };
    const wasm_lc = try buildSingleFuncModule(allocator, &.{}, &.{.i32}, &.{.i32}, &large_const_code);
    defer allocator.free(wasm_lc);

    const opt_lc_small = try optimize(allocator, wasm_lc, .{ .optimize_mode = .small });
    defer allocator.free(opt_lc_small);
    var mod_lc_small = try reader.readModule(allocator, opt_lc_small);
    defer mod_lc_small.deinit();
    // In .small mode, local 0 is kept (`local.tee 0; local.get 0; local.get 0; i32.mul; i32.add`).
    try testing.expectEqual(@as(usize, 1), mod_lc_small.funcs.items[0].local_types.items.len);

    const opt_lc_fast = try optimize(allocator, wasm_lc, .{ .optimize_mode = .fast });
    defer allocator.free(opt_lc_fast);
    var mod_lc_fast = try reader.readModule(allocator, opt_lc_fast);
    defer mod_lc_fast.deinit();
    // In .fast mode, local 0 is propagated, constant-folded, and compacted away!
    try testing.expectEqual(@as(usize, 0), mod_lc_fast.funcs.items[0].local_types.items.len);
}

test "Optimizer: stage2_wasm assert inner-block and Rect.x shadow-stack copy inlining in .small mode" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{
        .type = .{ .limits = .{ .initial = 1 } },
    });
    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
    });

    // Type 0: (param i32) -> ()  (std.debug.assert)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = &.{},
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 1: (param i32) -> (result f32)  (Rect.y)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.f32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // func 0: stage2_wasm lowering of `std.debug.assert(ok: bool)`:
    //   (local i32)
    //   block (0x40)
    //     local.get 0; i32.eqz; local.set 1;
    //     block (0x40)
    //       local.get 1; br_if 0; br 1
    //     end
    //     unreachable
    //   end
    //   return; end
    const stage2_assert_code = [_]u8{
        0x02, 0x40, // block (empty)
        0x20, 0x00, // local.get 0
        0x45, // i32.eqz
        0x21, 0x01, // local.set 1
        0x02, 0x40, // block (empty)
        0x20, 0x01, // local.get 1
        0x0d, 0x00, // br_if 0
        0x0c, 0x01, // br 1
        0x0b, // end inner block
        0x00, // unreachable
        0x0b, // end outer block
        0x0f, // return
        0x0b, // end
    };

    // func 1: stage2_wasm lowering of `Rect.y(self: Rect) f32` with 16-byte shadow-stack copy:
    //   (local i32)
    //   global.get 0; i32.const 16; i32.sub; local.tee 1;
    //   local.get 0; i32.const 16; memory.copy 0 0;
    //   local.get 1; f32.load align=2 offset=4; return; end
    const stage2_rect_y_code = [_]u8{
        0x23, 0x00, // global.get 0
        0x41, 16, // i32.const 16
        0x6b, // i32.sub
        0x22, 0x01, // local.tee 1
        0x20, 0x00, // local.get 0
        0x41, 16, // i32.const 16
        0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0
        0x20, 0x01, // local.get 1
        0x2a, 0x02, 0x04, // f32.load align=2 offset=4
        0x0f, // return
        0x0b, // end
    };

    // func 2 (exported caller):
    //   local.get 0; i32.const 0; i32.ne; call $assert;
    //   local.get 0; call $rect_y; end
    const caller_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 0x00, // i32.const 0
        0x47, // i32.ne
        0x10, 0x00, // call $assert
        0x20, 0x00, // local.get 0
        0x10, 0x01, // call $rect_y
        0x0b, // end
    };

    var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &stage2_assert_code };
    try f0.local_types.append(allocator, .i32);
    try mod.funcs.append(allocator, f0);

    var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &stage2_rect_y_code };
    try f1.local_types.append(allocator, .i32);
    try mod.funcs.append(allocator, f1);

    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &caller_code });
    try mod.exports.append(allocator, .{ .name = "get_y", .kind = .func, .var_ = .{ .index = 2 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
    defer allocator.free(opt_small);

    var opt_mod = try reader.readModule(allocator, opt_small);
    defer opt_mod.deinit();

    // Both `std.debug.assert` and `Rect.y` were simplified to 0-local prefix_params=1 leaves,
    // inlined into `get_y` in .small mode, and pruned!
    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x20, 0x00, // local.get 0
            0x45, // i32.eqz (folded from `i32.const 0; i32.ne; i32.eqz`)
            0x04, 0x40, // if (empty)
            0x00, // unreachable
            0x0b, // end
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x0b, // end
        },
        opt_mod.funcs.items[0].code_bytes,
    );

    // 2. `eliminateLeafStackCopy` must NOT strip the prologue if the tail contains a 0xfd SIMD store (`v128.store`):
    var mod_simd = Mod.Module.init(allocator);
    defer mod_simd.deinit();
    try mod_simd.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    try mod_simd.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
    });
    try mod_simd.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .v128 }),
        .results = try allocator.dupe(types.ValType, &.{.f32}),
    } });
    try mod_simd.type_meta.append(allocator, .{});

    const simd_store_code = [_]u8{
        0x23, 0x00, // global.get 0
        0x41, 16, // i32.const 16
        0x6b, // i32.sub
        0x22, 0x02, // local.tee 2
        0x20, 0x00, // local.get 0
        0x41, 16, // i32.const 16
        0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1 (v128)
        0xfd, 0x0b, 0x04, 0x00, // v128.store align=4 offset=0
        0x20, 0x02, // local.get 2
        0x2a, 0x02, 0x00, // f32.load align=2 offset=0
        0x0b, // end
    };
    var f_simd = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &simd_store_code };
    try f_simd.local_types.append(allocator, .i32);
    try mod_simd.funcs.append(allocator, f_simd);
    try mod_simd.exports.append(allocator, .{ .name = "simd_fn", .kind = .func, .var_ = .{ .index = 0 } });

    const wasm_simd = try writer.writeModule(allocator, &mod_simd);
    defer allocator.free(wasm_simd);
    const opt_simd = try optimize(allocator, wasm_simd, .{ .optimize_mode = .small });
    defer allocator.free(opt_simd);
    var mod_simd_opt = try reader.readModule(allocator, opt_simd);
    defer mod_simd_opt.deinit();
    // Prologue and scratch local 2 are preserved because of `v128.store`!
    try testing.expectEqual(@as(usize, 1), mod_simd_opt.funcs.items[0].local_types.items.len);
    try testing.expectEqualSlices(u8, &simd_store_code, mod_simd_opt.funcs.items[0].code_bytes);

    // 3. `rewriteNameSectionPayload` on the `all_live` path (no dead functions removed) prunes
    //    stale subsection 2 (local names) when `compactLocals` removes an unused local:
    var mod_names = Mod.Module.init(allocator);
    defer mod_names.deinit();
    try mod_names.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod_names.type_meta.append(allocator, .{});

    // Exported function 0 has 1 unused non-parameter local (local 1: i32) that `compactLocals` removes.
    const unused_local_code = [_]u8{ 0x20, 0x00, 0x0b };
    var f_names = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &unused_local_code };
    try f_names.local_types.append(allocator, .i32);
    try mod_names.funcs.append(allocator, f_names);
    try mod_names.exports.append(allocator, .{ .name = "id", .kind = .func, .var_ = .{ .index = 0 } });

    // Name section with subsec 1 (func 0 -> "id") and subsec 2 (func 0 -> { local 0 -> "x", local 1 -> "unused" })
    const name_sec = [_]u8{
        1, 5, 1, 0, 2, 'i', 'd', // subsec 1: 1 entry (func 0 -> "id")
        2, 14, 1, 0, 2, 0, 1, 'x', 1, 6, 'u', 'n', 'u', 's', 'e', 'd', // subsec 2: 1 func (0) with 2 local names
    };
    try mod_names.customs.append(allocator, .{ .name = "name", .data = &name_sec });

    const wasm_names = try writer.writeModule(allocator, &mod_names);
    defer allocator.free(wasm_names);
    const opt_names = try optimize(allocator, wasm_names, .{ .custom_sections = .preserve, .optimize_mode = .small });
    defer allocator.free(opt_names);
    var mod_names_opt = try reader.readModule(allocator, opt_names);
    defer mod_names_opt.deinit();

    try testing.expectEqual(@as(usize, 0), mod_names_opt.funcs.items[0].local_types.items.len);
    try testing.expectEqual(@as(usize, 1), mod_names_opt.customs.items.len);
    // Subsec 1 (func names) is preserved, while stale subsec 2 (local names for compacted func 0) is dropped!
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 5, 1, 0, 2, 'i', 'd' }, mod_names_opt.customs.items[0].data);

    // 4. 2-result leaf function without early returns is inlined in .fast mode:
    var mod_mv = Mod.Module.init(allocator);
    defer mod_mv.deinit();
    try mod_mv.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .f32, .f32, .f32 }),
        .results = try allocator.dupe(types.ValType, &.{ .f32, .f32 }),
    } });
    try mod_mv.type_meta.append(allocator, .{});
    try mod_mv.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .f32, .f32, .f32 }),
        .results = try allocator.dupe(types.ValType, &.{.f32}),
    } });
    try mod_mv.type_meta.append(allocator, .{});

    const curve_extent_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x96, // f32.min
        0x20, 0x02, // local.get 2
        0x96, // f32.min
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x97, // f32.max
        0x20, 0x02, // local.get 2
        0x97, // f32.max
        0x0f, // return
        0x0b, // end
    };
    const mv_caller_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x20, 0x02, // local.get 2
        0x10, 0x00, // call $curveExtent
        0x92, // f32.add
        0x0f, // return
        0x0b, // end
    };
    try mod_mv.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &curve_extent_code });
    try mod_mv.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &mv_caller_code });
    try mod_mv.exports.append(allocator, .{ .name = "sum_extent", .kind = .func, .var_ = .{ .index = 1 } });

    const wasm_mv = try writer.writeModule(allocator, &mod_mv);
    defer allocator.free(wasm_mv);
    const opt_mv = try optimize(allocator, wasm_mv, .{ .optimize_mode = .fast });
    defer allocator.free(opt_mv);
    var mod_mv_opt = try reader.readModule(allocator, opt_mv);
    defer mod_mv_opt.deinit();

    // `curveExtent` was inlined into `sum_extent` and pruned by dead-function removal!
    try testing.expectEqual(@as(usize, 1), mod_mv_opt.funcs.items.len);
}

test "Optimizer: .small mode single-caller leaf and multi-caller 7-op/1-local accessor inlining" {
    const allocator = testing.allocator;

    // 1. Single-caller internal leaf with 18 ops and 2 locals is inlined in .small mode and removed:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: single-caller internal leaf (2 params, 2 locals, 18 ops)
        const single_caller_leaf = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x28, 0x02, 0x00, // 2: i32.load align=2 offset=0
            0x22, 0x02, // 3: local.tee 2
            0x20, 0x01, // 4: local.get 1
            0x6a, // 5: i32.add
            0x22, 0x03, // 6: local.tee 3
            0x20, 0x00, // 7: local.get 0
            0x28, 0x02, 0x04, // 8: i32.load align=2 offset=4
            0x73, // 9: i32.xor
            0x20, 0x02, // 10: local.get 2
            0x6c, // 11: i32.mul
            0x20, 0x03, // 12: local.get 3
            0x41, 0x03, // 13: i32.const 3
            0x74, // 14: i32.shl
            0x6a, // 15: i32.add
            0x20, 0x01, // 16: local.get 1
            0x73, // 17: i32.xor
            0x0f, // 18: return (stripped at effective_end)
            0x0b, // end
        };
        const sole_caller = [_]u8{
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call 0
            0x41, 0x01, // i32.const 1
            0x6a, // i32.add
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &single_caller_leaf };
        try f0.local_types.appendSlice(allocator, &.{ .i32, .i32 });
        try mod.funcs.append(allocator, f0);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &sole_caller });
        try mod.exports.append(allocator, .{ .name = "entry", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var opt_mod = try reader.readModule(allocator, opt_small);
        defer opt_mod.deinit();

        // Single-caller leaf (func 0) was inlined into `entry` and pruned by removeDeadFunctions!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 2. Multi-caller 7-op, 2-param, 0-local accessor with prefix_params == 0 (like ArrayList.appendAssumeCapacity)
    //    and multi-caller 9-op, 2-param, 1-local accessor (like ElementPool.get) are inlined in .small mode,
    //    while a multi-caller accessor touching globals (`uses_global_op`) is NOT inlined:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
        });

        // Type 0: (param i32, i32) -> ()
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // Type 1: (param i32, i32) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (appendAssumeCapacity-like): 2 params, 0 locals, 7 ops, reads param 0 twice (prefix_params == 0)
        //   local.get 0; local.get 0; i32.load offset=4; i32.add; local.get 1; i32.store offset=0; return; end
        const append_assume_cap = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x20, 0x00, // 2: local.get 0
            0x28, 0x02, 0x04, // 3: i32.load align=2 offset=4
            0x6a, // 4: i32.add
            0x20, 0x01, // 5: local.get 1
            0x36, 0x02, 0x00, // 6: i32.store align=2 offset=0
            0x0f, // 7: return
            0x0b, // end
        };

        // func 1 (ElementPool.get-like): 2 params, 1 local, 9 ops
        //   local.get 0; i32.load offset=0; local.get 1; i32.const 12; i32.mul; local.tee 2; i32.add; i32.load offset=0; return; end
        const pool_get = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x28, 0x02, 0x00, // 2: i32.load align=2 offset=0
            0x20, 0x01, // 3: local.get 1
            0x41, 12, // 4: i32.const 12
            0x6c, // 5: i32.mul
            0x22, 0x02, // 6: local.tee 2
            0x6a, // 7: i32.add
            0x20, 0x02, // 8: local.get 2
            0x73, // 9: i32.xor
            0x0f, // return (stripped -> 9 ops)
            0x0b, // end
        };

        // func 2 (global-touching helper): 1 param, 0 locals, 4 ops, uses global.get 0
        const global_helper = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x23, 0x00, // 2: global.get 0
            0x6a, // 3: i32.add
            0x20, 0x01, // 4: local.get 1
            0x6a, // 5: i32.add
            0x0f, // return
            0x0b, // end
        };

        // func 3 (exported caller calling each helper twice):
        const multi_caller = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $append_assume_cap (1)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $append_assume_cap (2)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $pool_get (1)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $pool_get (2)
            0x6a, 0x20,
            0x00, 0x20,
            0x01,
            0x10, 0x02, // call $global_helper (1)
            0x6a, 0x20,
            0x00, 0x20,
            0x01,
            0x10, 0x02, // call $global_helper (2)
            0x6a, 0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &append_assume_cap });
        var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &pool_get };
        try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &global_helper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &multi_caller });
        try mod.exports.append(allocator, .{ .name = "run", .kind = .func, .var_ = .{ .index = 3 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var opt_mod = try reader.readModule(allocator, opt_small);
        defer opt_mod.deinit();

        // `append_assume_cap` (func 0) and `pool_get` (func 1) were inlined and pruned;
        // only `global_helper` (now func 0) and `run` (now func 1) remain!
        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    }
}

test "Optimizer: .fast mode 1-cold-call wrapper inlining and trivial inner-callee chaining" {
    const allocator = testing.allocator;

    // 1. 1-cold-call wrapper (`if (len == cap) call $slow_grow`) is inlined in .fast mode,
    //    NOT inlined in .small mode, and a depth-0 call wrapper is NOT inlined as a 1-cold-call wrapper:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Imported slow-path function (index 0): (param i32, i32) -> ()
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "slow_grow",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 0 } },
        });
        try mod.funcs.append(allocator, .{
            .is_import = true,
            .decl = .{ .type_var = .{ .index = 0 } },
        });
        mod.num_func_imports = 1;

        // func 1 (ensureUnusedCapacity):
        //   local.get 0; i32.load offset=4 (len); local.get 0; i32.load offset=8 (cap); i32.eq;
        //   if (empty) { local.get 0; local.get 1; call $slow_grow } end; return; end
        const ensure_cap_wrapper = [_]u8{
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x04, // i32.load align=2 offset=4
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x08, // i32.load align=2 offset=8
            0x46, // i32.eq
            0x04, 0x40, // if (empty) (depth becomes 1 > 0)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $slow_grow (at depth 1)
            0x0b, // end if
            0x0f, // return
            0x0b, // end
        };

        // func 2 (depth-0 unconditional call wrapper — must NOT be inlined):
        const depth0_call_wrapper = [_]u8{
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x04, // i32.load align=2 offset=4
            0x20, 0x01, // local.get 1
            0x6a, // i32.add
            0x20, 0x00, // local.get 0
            0x10, 0x00, // call $slow_grow (at depth 0 -> rejected!)
            0x0f, // return
            0x0b, // end
        };

        // func 3 (exported caller): calls both func 1 and func 2
        const caller_code = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $ensure_cap_wrapper
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x02, // call $depth0_call_wrapper
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &ensure_cap_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &depth0_call_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "push", .kind = .func, .var_ = .{ .index = 3 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        // In .small mode, neither wrapper is inlined (all 4 funcs remain: 1 import + 3 defined).
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();
        try testing.expectEqual(@as(usize, 4), mod_small.funcs.items.len);

        // In .fast mode, `ensure_cap_wrapper` (func 1) IS inlined and pruned, while `depth0_call_wrapper` (func 2) is NOT!
        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        try testing.expectEqual(@as(usize, 3), mod_fast.funcs.items.len);
    }

    // 2. Chained case: 1-cold-call wrapper calls a trivial leaf/forward function (verifies no UAF across rounds):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32, i32) -> ()
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (wrapper): 1-cold-call wrapper calling trivial leaf func 1 at depth 1
        //   Placed BEFORE func 1 and before caller func 2 so if func 0 were inlined in the same round
        //   that func 0 inlines func 1, freeing func 0's code_bytes would UAF when func 2 inlines func 0!
        const wrapper_code = [_]u8{
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x04, // i32.load align=2 offset=4
            0x04, 0x40, // if (empty)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x01, // call $trivial_leaf (func 1)
            0x0b, // end if
            0x0f, // return
            0x0b, // end
        };

        // func 1 (trivial_leaf): `local.get 0; local.get 1; i32.store offset=0; return; end`
        const trivial_leaf_code = [_]u8{
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x0f, // return
            0x0b, // end
        };

        // func 2 (exported caller): calls wrapper (func 0) twice
        const caller_code = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $wrapper
            0x20, 0x00,
            0x41, 42,
            0x10, 0x00, // call $wrapper
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &wrapper_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &trivial_leaf_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "run_chained", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();

        // Round 1: `trivial_leaf` (func 1) is inlined into `wrapper` (func 0).
        // Round 2: `wrapper` (func 0, now a pure leaf) is inlined into `run_chained` (func 2).
        // Both helpers are pruned, leaving only `run_chained`!
        try testing.expectEqual(@as(usize, 1), mod_fast.funcs.items.len);
    }

    // 3. Conditional guard (`seen_cond_branch`) and `!has_loop` requirements for .fast 1-cold-call wrappers,
    //    plus multi-hop forward-chain `orig_forwards` / `!leaf.uses_global_op` check in .small mode:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "slow_grow",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 0 } },
        });
        try mod.funcs.append(allocator, .{
            .is_import = true,
            .decl = .{ .type_var = .{ .index = 0 } },
        });
        mod.num_func_imports = 1;

        // func 1 (br_if guarded block wrapper — `seen_cond_branch == true, !has_loop` -> inlined in .fast):
        const br_if_wrapper = [_]u8{
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x04, // i32.load align=2 offset=4
            0x20, 0x01, // local.get 1
            0x49, // i32.lt_u
            0x0d, 0x00, // br_if 0 (sets seen_cond_branch = true)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $slow_grow
            0x0b, // end block
            0x0f, // return
            0x0b, // end
        };

        // func 2 (unconditional block wrapper — `seen_cond_branch == false` -> rejected!):
        const uncond_block_wrapper = [_]u8{
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $slow_grow (depth 1, but seen_cond_branch == false!)
            0x0b, // end block
            0x0f, // return
            0x0b, // end
        };

        // func 3 (loop wrapper — `has_loop == true` -> rejected!):
        const loop_wrapper = [_]u8{
            0x03, 0x40, // loop (empty)
            0x20, 0x00, // local.get 0
            0x04, 0x40, // if (empty)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $slow_grow (inside loop -> rejected!)
            0x0b, // end if
            0x0b, // end loop
            0x0f, // return
            0x0b, // end
        };

        // func 4 (exported caller): calls funcs 1, 2, 3
        const caller_code = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $br_if_wrapper (inlined)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x02, // call $uncond_block_wrapper (not inlined)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x03, // call $loop_wrapper (not inlined)
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &br_if_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &uncond_block_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &loop_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "test_guards", .kind = .func, .var_ = .{ .index = 4 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();

        // Only `br_if_wrapper` (func 1) was inlined and pruned; import (0), uncond_block_wrapper, loop_wrapper, and caller remain (4 funcs).
        try testing.expectEqual(@as(usize, 4), mod_fast.funcs.items.len);
    }

    // 4. Multi-hop forward chain `F2 -> F1 -> F0 -> L` in .small mode where F0 has 2 callers and L uses a global:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = &.{},
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
        });

        // func 0 (L): 5-op leaf using global.get 0 (called once by F0, so classified as single-caller .leaf in round 1)
        const leaf_global = [_]u8{
            0x23, 0x00, // 1: global.get 0
            0x41, 0x07, // 2: i32.const 7
            0x73, // 3: i32.xor
            0x23, 0x00, // 4: global.get 0
            0x6a, // 5: i32.add
            0x0f, // return
            0x0b, // end
        };
        // func 1 (F0): forwards to L (0), called twice (by F1 and directly by caller)
        const f0_code = [_]u8{ 0x10, 0x00, 0x0f, 0x0b };
        // func 2 (F1): forwards to F0 (1), called once (by F2)
        const f1_code = [_]u8{ 0x10, 0x01, 0x0f, 0x0b };
        // func 3 (F2): forwards to F1 (2), called once (by caller)
        const f2_code = [_]u8{ 0x10, 0x02, 0x0f, 0x0b };
        // func 4 (exported caller): calls F0 (1) and F2 (3)
        const caller_code = [_]u8{ 0x10, 0x01, 0x10, 0x03, 0x6a, 0x0b };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &leaf_global });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f0_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f1_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f2_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "main", .kind = .func, .var_ = .{ .index = 4 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();

        // F0, F1, F2 are bypassed and pruned, but L (func 0, uses_global_op) is NOT inlined twice into `main`!
        try testing.expectEqual(@as(usize, 2), mod_small.funcs.items.len);
        try testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00, 0x10, 0x00, 0x6a, 0x0b }, mod_small.funcs.items[1].code_bytes);
    }
}

test "Optimizer: eliminateLeafStackCopy with padded stack frame (copy_size < stack_size) and read-only control flow" {
    const allocator = testing.allocator;

    // 1. 24-byte `Curve` copy in 32-byte aligned stack frame with read-only `block`/`if` control flow (`band.curveExtent` pattern):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{ .f32, .f32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        const curve_extent_body = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32 (stack_size = 32)
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (tmp_local)
            0x20, 0x00, // local.get 0 (src_param)
            0x41, 24, // i32.const 24 (copy_size = 24 < 32)
            0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0
            0x02, 0x7d, // block (result f32)
            0x20, 0x01, // local.get 1
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x20, 0x01, // local.get 1
            0x2a, 0x02, 0x0c, // f32.load align=2 offset=12
            0x96, // f32.min
            0x0b, // end block
            0x20, 0x01, // local.get 1
            0x28, 0x02, 0x10, // i32.load align=2 offset=16 (within [0, 24))
            0x04, 0x7d, // if (result f32)
            0x20, 0x01, // local.get 1
            0x2a, 0x02, 0x14, // f32.load align=2 offset=20 (20 + 4 <= 24)
            0x05, // else
            0x20, 0x01, // local.get 1
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x0b, // end if
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &curve_extent_body };
        try f0.local_types.append(allocator, .i32); // local 1 (tmp_local)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "curveExtent", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Scratch local 1 and the 7-op stack copy prologue are completely eliminated!
        try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
        const expected = [_]u8{
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x0c, // f32.load align=2 offset=12
            0x96, // f32.min
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x10, // i32.load align=2 offset=16
            0x04, 0x7d, // if (result f32)
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x14, // f32.load align=2 offset=20
            0x05, // else
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x0b, // end if
            0x0f, // return
            0x0b, // end
        };
        try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    }

    // 2. Load accessing uncopied padding `[24, 32)` (offset 24 when copy_size == 24) is NOT rewritten:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const out_of_range_body = [_]u8{
            0x23, 0x00,
            0x41, 32,
            0x6b, 0x22,
            0x01, 0x20,
            0x00, 0x41,
            24,   0xfc,
            0x0a, 0x00,
            0x00, 0x20,
            0x01,
            0x28, 0x02, 24, // i32.load offset=24 (24 + 4 > 24 -> out of copied range!)
            0x0b,
        };
        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &out_of_range_body };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "oob", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items[0].local_types.items.len);
        try testing.expectEqualSlices(u8, &out_of_range_body, opt_mod.funcs.items[0].code_bytes);
    }
}

test "Optimizer: caller dead stack-slot memory.copy load forwarding and frame stripping" {
    const allocator = testing.allocator;

    // 1. Dead stack copy at offset D=16 (`local.get fp; i32.const 16; i32.add; local.get src; i32.const 16; memory.copy`)
    //    followed by loads from `fp` at offsets 16 and 20: rewrites loads to `src` at offsets 0 and 4,
    //    deletes the `memory.copy`, and strips the now-unused stack frame prologue & epilogue!
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.f32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // Caller after inlining `Padding.left` + `Padding.right`:
        //   global.get 0; i32.const 32; i32.sub; local.tee 1; global.set 0;
        //   local.get 1; i32.const 16; i32.add; local.get 0; i32.const 16; memory.copy 0 0;
        //   local.get 1; f32.load align=2 offset=16;
        //   local.get 1; f32.load align=2 offset=20;
        //   f32.add;
        //   local.get 1; i32.const 32; i32.add; global.set 0;
        //   return; end
        const caller_body = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x01, // local.get 1 (fp)
            0x41, 16, // i32.const 16 (D = 16)
            0x6a, // i32.add
            0x20, 0x00, // local.get 0 (src)
            0x41, 16, // i32.const 16 (N = 16)
            0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0
            0x20, 0x01, // local.get 1 (fp)
            0x2a, 0x02, 16, // f32.load align=2 offset=16
            0x20, 0x01, // local.get 1 (fp)
            0x2a, 0x02, 20, // f32.load align=2 offset=20
            0x92, // f32.add
            0x20, 0x01, // local.get 1 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_body };
        try f0.local_types.append(allocator, .i32); // local 1 (fp)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "sumPadding", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Both the `memory.copy` AND the stack frame prologue/epilogue + `fp` local are eliminated!
        try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
        const expected = [_]u8{
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x00, // f32.load align=2 offset=0
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x92, // f32.add
            0x0f, // return
            0x0b, // end
        };
        try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    }

    // 2. When `fp` still has a disjoint store/load at `[0, 4)`, the dead `memory.copy` at `[16, 32)` is
    //    eliminated while the prologue/epilogue for `[0, 4)` are preserved:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const caller_disjoint = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x00, // i32.store align=2 offset=0 (disjoint slot [0, 4))
            0x20, 0x02, // local.get 2 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x20, 0x00, // local.get 0 (src)
            0x41, 16, // i32.const 16
            0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 20, // i32.load align=2 offset=20 (inside [16, 32))
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 0x00, // i32.load align=2 offset=0 (disjoint slot [0, 4))
            0x6a, // i32.add
            0x20, 0x02, // local.get 2 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_disjoint };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "disjointFrame", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const expected = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x20, 0x00, // local.get 0 (src — forwarded from fp+20!)
            0x28, 0x02, 0x04, // i32.load align=2 offset=4
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 0x00, // i32.load align=2 offset=0
            0x6a, // i32.add
            0x20, 0x02, // local.get 2 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };
        try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    }
}

test "Optimizer: 0xfc stack delta tracking, post-early-return cold calls, 2-result early return, and .small 12-op leaf cap" {
    const allocator = testing.allocator;

    // 1. `0xfc` stack delta tracking (`memory.copy` and `i32.trunc_sat_f32_s`) at depth 0 preserves
    //    `depth0_stack_exact` in a function with early return (`needs_result_block`):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .f32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // Helper with early return AND depth-0 `memory.copy` (`0xfc 0x0a`, delta -3) + `i32.trunc_sat_f32_s` (`0xfc 0x00`, delta 0)
        const fc_helper = [_]u8{
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0
            0x0d, 0x00, // br_if 0
            0x41, 0x00, // i32.const 0
            0x0f, // return (early return -> needs_result_block = true)
            0x0b, // end block
            0x20, 0x00, // local.get 0 (dst)
            0x20, 0x01, // local.get 1 (src)
            0x41, 0x08, // i32.const 8 (len)
            0xfc, 0x0a, 0x00, 0x00, // memory.copy 0 0 (depth 0: pops 3 -> depth0_stack remains 0!)
            0x20, 0x02, // local.get 2 (f32)
            0xfc, 0x00, // i32.trunc_sat_f32_s (depth 0: pops 1, pushes 1 -> depth0_stack == 1!)
            0x0f, // return
            0x0b, // end
        };
        const caller = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x20, 0x02,
            0x10, 0x00, // call $fc_helper
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &fc_helper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "run_fc", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `fc_helper` was classified as trivial (depth0_stack_exact preserved) and inlined into `run_fc`!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 2. `.fast` mode inlining of post-early-return depth-0 cold call (`ensureTotalCapacity` pattern)
    //    AND 2-result early-return cold-call wrapper (`ArrayList.addOne` pattern):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32, i32) -> (result i32) (`ensureTotalCapacityPrecise` / `ensureTotalCapacity`)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        // Type 1: (param i32) -> (result i32, i32) (`addOne`: returns `(ptr, err)`)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (imported `ensureTotalCapacityPrecise`):
        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "ensureTotalCapacityPrecise",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 0 } },
        });
        try mod.funcs.append(allocator, .{
            .is_import = true,
            .decl = .{ .type_var = .{ .index = 0 } },
        });
        mod.num_func_imports = 1;

        // func 1 (`ensureTotalCapacity` with post-early-return cold call at depth 0):
        //   block (empty) { local.get 0; i32.load offset=8; local.get 1; i32.lt_u; br_if 0; i32.const 0; return; }
        //   local.get 0; local.get 1; call $ensureTotalCapacityPrecise; return; end
        const ensure_total_cap = [_]u8{
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x08, // i32.load align=2 offset=8 (cap)
            0x20, 0x01, // local.get 1 (new_cap)
            0x49, // i32.lt_u
            0x0d, 0x00, // br_if 0
            0x41, 0x00, // i32.const 0 (ok)
            0x0f, // return (early return at depth 1)
            0x0b, // end block
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $ensureTotalCapacityPrecise (at depth 0 after has_early_return!)
            0x0f, // return
            0x0b, // end
        };

        // func 2 (`addOne` returning 2 results `(i32, i32)` with early return + cold call):
        //   local.get 0; local.get 0; i32.load offset=4; i32.const 1; i32.add; local.tee 1;
        //   block (empty) {
        //     local.get 0; i32.load offset=8; local.get 1; i32.ge_u; br_if 0;
        //     local.get 0; local.get 1; call $ensureTotalCapacityPrecise; local.tee 2;
        //     if (empty) { i32.const 0; local.get 2; return; }
        //   }
        //   local.get 0; local.get 1; i32.store offset=4;
        //   local.get 0; i32.load offset=0; i32.const 0; return; end
        const add_one = [_]u8{
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x04, // i32.load offset=4 (len)
            0x41, 0x01, // i32.const 1
            0x6a, // i32.add
            0x21, 0x01, // local.set 1 (new_len)
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x08, // i32.load offset=8 (cap)
            0x20, 0x01, // local.get 1
            0x4f, // i32.ge_u
            0x0d, 0x00, // br_if 0
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x10, 0x00, // call $ensureTotalCapacityPrecise
            0x22, 0x02, // local.tee 2 (err)
            0x04, 0x40, // if (empty)
            0x41, 0x00, // i32.const 0 (undef ptr)
            0x20, 0x02, // local.get 2 (err)
            0x0f, // return (2-result early return!)
            0x0b, // end if
            0x0b, // end block
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x04, // i32.store offset=4
            0x20, 0x00, // local.get 0
            0x28, 0x02, 0x00, // i32.load offset=0 (ptr)
            0x41, 0x00, // i32.const 0 (ok err)
            0x0f, // return
            0x0b, // end
        };

        // func 3 (exported caller): calls both `ensureTotalCapacity` (func 1) and `addOne` (func 2)
        const caller = [_]u8{
            0x20, 0x00,
            0x41, 16,
            0x10, 0x01, // call $ensureTotalCapacity
            0x1a, // drop
            0x20,
            0x00,
            0x10, 0x02, // call $addOne
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &ensure_total_cap });
        var f_add_one = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &add_one };
        try f_add_one.local_types.appendSlice(allocator, &.{ .i32, .i32 }); // locals 1, 2
        try mod.funcs.append(allocator, f_add_one);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 3 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Both `ensureTotalCapacity` (func 1) and `addOne` (func 2) were inlined into `caller` and pruned,
        // leaving only import 0 (`ensureTotalCapacityPrecise`) and `caller` (func 1)!
        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    }

    // 3. `.small` mode inlining of 1-local, 11–12 op (`<= 32B`) multi-caller leaf accessors
    //    (`ElementPool.get` = 2 params, 1 local, 11 ops, 27B; `hash_map.header` = 1 param, 1 local, 12 ops, 29B):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32, i32) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        // Type 1: (param i32) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (`ElementPool.get` pattern: 2 params, 1 local, 11 ops, 27 bytes, prefix_params < 2):
        const elem_pool_get = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x28, 0x02, 0x00, // 2: i32.load align=2 offset=0
            0x20, 0x01, // 3: local.get 1
            0x41, 24, // 4: i32.const 24
            0x6c, // 5: i32.mul
            0x22, 0x02, // 6: local.tee 2
            0x6a, // 7: i32.add
            0x28, 0x02, 0x04, // 8: i32.load align=2 offset=4
            0x20, 0x02, // 9: local.get 2
            0x6a, // 10: i32.add
            0x20, 0x00, // 11: local.get 0
            0x6a, // 12: i32.add
            0x0f, // return (stripped -> 12 ops, 26 bytes)
            0x0b, // end
        };

        // func 1 (`hash_map.header` pattern: 1 param, 1 local, 12 ops, 26 bytes, prefix_params == 0):
        const hm_header_valid = [_]u8{
            0x20, 0x00, // 1: local.get 0
            0x28, 0x02, 0x00, // 2: i32.load align=2 offset=0
            0x22, 0x01, // 3: local.tee 1
            0x41, 16, // 4: i32.const 16
            0x6b, // 5: i32.sub
            0x28, 0x02, 0x00, // 6: i32.load align=2 offset=0
            0x20, 0x01, // 7: local.get 1
            0x6a, // 8: i32.add
            0x20, 0x00, // 9: local.get 0
            0x28, 0x02, 0x04, // 10: i32.load align=2 offset=4
            0x6a, // 11: i32.add
            0x67, // 12: i32.clz (12 ops, 26 bytes <= 32B)
            0x0f, // return (stripped -> 12 ops)
            0x0b, // end
        };

        // func 2 (exported caller calling both func 0 and func 1 twice):
        const caller = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $elem_pool_get (1)
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $elem_pool_get (2)
            0x6a, 0x20,
            0x00,
            0x10, 0x01, // call $hm_header_valid (1)
            0x6a, 0x20,
            0x00,
            0x10, 0x01, // call $hm_header_valid (2)
            0x6a, 0x0b,
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &elem_pool_get };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);
        var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &hm_header_valid };
        try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "small_12op", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Both multi-caller 12-op 1-local helpers were inlined in .small mode and pruned!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }
}

test "Optimizer: 0xfd SIMD stack delta tracking and trivial function inlining" {
    const allocator = testing.allocator;

    // 1. Exhaustive verification that every `std.wasm.SimdOpcode` has a non-null delta in `depth0SimdStackDelta`:
    for (std.enums.values(std.wasm.SimdOpcode)) |op| {
        const delta = depth0SimdStackDelta(@backingInt(op));
        try testing.expect(delta != null);
    }
    // Unassigned opcodes in 0xfd space return null:
    try testing.expectEqual(@as(?i32, null), depth0SimdStackDelta(0x9a));
    try testing.expectEqual(@as(?i32, null), depth0SimdStackDelta(0xaf));
    try testing.expectEqual(@as(?i32, null), depth0SimdStackDelta(0x115));

    // 2. Inlining a SIMD helper with early return (`needs_result_block = true`), `v128.load`, `v128.const`,
    //    `f32x4.extract_lane`, `f32x4.replace_lane`, `f32x4.eq`, `i32x4.all_true`, and trailing `return`:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32, f32) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .f32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const simd_helper = [_]u8{
            0x02, 0x40, // block (empty)
            0x20, 0x00, // local.get 0 (ptr)
            0x0d, 0x00, // br_if 0
            0x41, 0x00, // i32.const 0
            0x0f, // return (early return -> needs_result_block = true)
            0x0b, // end block
            0x20, 0x00, // local.get 0 (ptr) -> stack: 1
            0xfd, 0x00, 0x04, 0x00, // v128.load align=4 offset=0 (delta 0) -> stack: 1
            0x20, 0x01, // local.get 1 (f32) -> stack: 2
            0xfd, 0x20, 0x01, // f32x4.replace_lane 1 (delta -1) -> stack: 1
            0xfd, 0x0c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const 0 (delta +1) -> stack: 2
            0xfd, 0x1f, 0x00, // f32x4.extract_lane 0 (delta 0) -> stack: 2
            0xfd, 0x20, 0x02, // f32x4.replace_lane 2 (delta -1) -> stack: 1
            0xfd, 0x0c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const 0 (delta +1) -> stack: 2
            0xfd, 0x41, // f32x4.eq (delta -1) -> stack: 1
            0xfd, 0xa3, 0x01, // i32x4.all_true (0xa3 LEB128, delta 0) -> stack: 1
            0x0f, // trailing return (stripped since depth0_stack_exact and depth0_stack == 1)
            0x0b, // end
        };
        const caller = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $simd_helper
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &simd_helper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "run_simd", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `simd_helper` was classified as trivial (depth0_stack_exact preserved) and inlined into `run_simd`!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 3. Multi-value return helper using `0xfd` SIMD instructions (`sig.results.len == 2`, requires `depth0_stack_exact`):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32) -> (result f32, i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{ .f32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        const simd_pair_helper = [_]u8{
            0x20, 0x00, // local.get 0 -> stack: 1
            0xfd, 0x00, 0x04, 0x00, // v128.load (delta 0) -> stack: 1
            0x22, 0x01, // local.tee 1 (v128) -> stack: 1
            0xfd, 0x1f, 0x00, // f32x4.extract_lane 0 (delta 0) -> stack: 1 (first result: f32)
            0x20, 0x01, // local.get 1 (v128) -> stack: 2
            0xfd, 0xa3, 0x01, // i32x4.all_true (delta 0) -> stack: 2 (second result: i32)
            0x0f, // return
            0x0b, // end
        };
        const caller = [_]u8{
            0x20, 0x00,
            0x10, 0x00, // call $simd_pair_helper
            0x0b,
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &simd_pair_helper };
        try f0.local_types.append(allocator, .v128);
        try mod.funcs.append(allocator, f0);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "run_simd_pair", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `simd_pair_helper` was inlined and pruned in `.small` mode as well!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }
}

test "Optimizer: post-inlining shadow-stack slot scalarization (SROA) and derived pointer offset folding" {
    const allocator = testing.allocator;

    // 1. `DrawList.commandBounds` + `Box.add` at `fp + 0` inside a loop with `if (result f32)` and derived field pointers `+4, +8, +12`:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // Type 0: `Box.add(self: i32, x: f32, y: f32) -> ()`
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .f32, .f32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});
        // Type 1: `commandBounds(pts_ptr: i32, count: i32) -> (result f32)`
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.f32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (`Box.add`): locals: 3 = i32 (field_ptr), 4 = f32 (scratch)
        const box_add_code = [_]u8{
            // self.x0 = min(self.x0, x) via `if (result f32)`
            0x20, 0x00, // local.get 0 (self)
            0x2a, 0x02, 0x00, // f32.load align=2 offset=0
            0x22, 0x04, // local.tee 4
            0x20, 0x01, // local.get 1 (x)
            0x5e, // f32.gt
            0x04, 0x7d, // if (result f32)
            0x20, 0x01, // local.get 1
            0x05, // else
            0x20, 0x04, // local.get 4
            0x0b, // end if
            0x21, 0x04, // local.set 4
            0x20, 0x00, // local.get 0
            0x20, 0x04, // local.get 4
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            // self.y0 = min(self.y0, y) via derived field pointer `self + 4`
            0x20, 0x00, // local.get 0
            0x41, 0x04, // i32.const 4
            0x6a, // i32.add
            0x21, 0x03, // local.set 3 (self + 4)
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x04, // f32.load align=2 offset=4
            0x22, 0x04, // local.tee 4
            0x20, 0x02, // local.get 2 (y)
            0x5e, // f32.gt
            0x04, 0x7d, // if (result f32)
            0x20, 0x02, // local.get 2
            0x05, // else
            0x20, 0x04, // local.get 4
            0x0b, // end if
            0x21, 0x04, // local.set 4
            0x20, 0x03, // local.get 3 (self + 4)
            0x20, 0x04, // local.get 4
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            // self.x1 = max(self.x1, x) via derived field pointer `self + 8`
            0x20, 0x00, // local.get 0
            0x41, 0x08, // i32.const 8
            0x6a, // i32.add
            0x21, 0x03, // local.set 3 (self + 8)
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x08, // f32.load align=2 offset=8
            0x20, 0x01, // local.get 1 (x)
            0x97, // f32.max
            0x21, 0x04, // local.set 4
            0x20, 0x03, // local.get 3 (self + 8)
            0x20, 0x04, // local.get 4
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            // self.y1 = max(self.y1, y) via derived field pointer `self + 12`
            0x20, 0x00, // local.get 0
            0x41, 0x0c, // i32.const 12
            0x6a, // i32.add
            0x21, 0x03, // local.set 3 (self + 12)
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x0c, // f32.load align=2 offset=12
            0x20, 0x02, // local.get 2 (y)
            0x97, // f32.max
            0x21, 0x04, // local.set 4
            0x20, 0x03, // local.get 3 (self + 12)
            0x20, 0x04, // local.get 4
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            0x0f, // return
            0x0b, // end
        };

        // func 1 (`commandBounds`): params 0=pts_ptr, 1=count; locals: 2=fp (i32), 3=idx (i32)
        const command_bounds_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            // box = .{ .x0 = inf, .y0 = inf, .x1 = -inf, .y1 = -inf }
            0x20, 0x02, // local.get 2 (fp)
            0x43, 0x00, 0x00, 0x80, 0x7f, // f32.const +inf
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            0x20, 0x02, // local.get 2 (fp)
            0x43, 0x00, 0x00, 0x80, 0x7f, // f32.const +inf
            0x38, 0x02, 0x04, // f32.store align=2 offset=4
            0x20, 0x02, // local.get 2 (fp)
            0x43, 0x00, 0x00, 0x80, 0xff, // f32.const -inf
            0x38, 0x02, 0x08, // f32.store align=2 offset=8
            0x20, 0x02, // local.get 2 (fp)
            0x43, 0x00, 0x00, 0x80, 0xff, // f32.const -inf
            0x38, 0x02, 0x0c, // f32.store align=2 offset=12
            // loop over points
            0x02, 0x40, // block (empty)
            0x03, 0x40, // loop (empty)
            0x20, 0x03, // local.get 3 (idx)
            0x20, 0x01, // local.get 1 (count)
            0x4f, // i32.ge_u
            0x0d, 0x01, // br_if 1
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x00, // local.get 0 (pts_ptr)
            0x2a, 0x02, 0x00, // f32.load offset=0 (x)
            0x20, 0x00, // local.get 0 (pts_ptr)
            0x2a, 0x02, 0x04, // f32.load offset=4 (y)
            0x10, 0x00, // call $Box_add
            0x20, 0x03, // local.get 3 (idx)
            0x41, 0x01, // i32.const 1
            0x6a, // i32.add
            0x21, 0x03, // local.set 3
            0x0c, 0x00, // br 0
            0x0b, // end loop
            0x0b, // end block
            // return (box.x1 - box.x0) + (box.y1 - box.y0)
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x08, // f32.load offset=8 (x1)
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x00, // f32.load offset=0 (x0)
            0x93, // f32.sub
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x0c, // f32.load offset=12 (y1)
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x04, // f32.load offset=4 (y0)
            0x93, // f32.sub
            0x92, // f32.add
            0x20, 0x02, // local.get 2 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &box_add_code };
        try f0.local_types.appendSlice(allocator, &.{ .i32, .f32 });
        try mod.funcs.append(allocator, f0);

        var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &command_bounds_code };
        try f1.local_types.appendSlice(allocator, &.{ .i32, .i32 }); // fp, idx
        try mod.funcs.append(allocator, f1);
        try mod.exports.append(allocator, .{ .name = "commandBounds", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `Box.add` was inlined and pruned!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
        const opt_fn = &opt_mod.funcs.items[0];

        // Parse instructions of the optimized `commandBounds` to verify:
        // - 0 `global.get 0` / `global.set 0` (shadow-stack prologue/epilogue completely stripped)
        // - 0 `f32.store` (all 4 Box fields promoted to locals)
        // - Only 2 `f32.load` (reading `pts_ptr` x and y; 0 stack loads!)
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_fn.code_bytes, &parse_pos, false, &parsed);

        const Counts = struct {
            global_ops: usize = 0,
            f32_stores: usize = 0,
            f32_loads: usize = 0,
            fn scan(slice: []const Instr, self: *@This()) void {
                for (slice) |inst| {
                    switch (inst) {
                        .raw => |r| if (r.len > 0) switch (r[0]) {
                            0x23, 0x24 => self.global_ops += 1,
                            0x38 => self.f32_stores += 1,
                            0x2a => self.f32_loads += 1,
                            else => {},
                        },
                        .block => |b| scan(b.body.items, self),
                        .loop => |l| scan(l.body.items, self),
                        .if_ => |i| {
                            scan(i.then_body.items, self);
                            if (i.has_else) scan(i.else_body.items, self);
                        },
                        else => {},
                    }
                }
            }
        };
        var counts: Counts = .{};
        Counts.scan(parsed.items, &counts);
        try testing.expectEqual(@as(usize, 0), counts.global_ops);
        try testing.expectEqual(@as(usize, 0), counts.f32_stores);
        try testing.expectEqual(@as(usize, 2), counts.f32_loads);
    }

    // 2. Non-zero base offset `Box.add(fp + 16, x, y)` in a 32-byte shadow-stack frame (transitive derived pointers
    //    `$self = fp + 16` and `$field = $self + 4/8/12 -> fp + 20/24/28`):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // Type 0: `Box.add(self: i32, x: f32, y: f32) -> ()`
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .f32, .f32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});
        // Type 1: `caller(x: f32, y: f32) -> (result f32)`
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .f32, .f32 }),
            .results = try allocator.dupe(types.ValType, &.{.f32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (`Box.add` using `f32.min`/`f32.max` and derived field pointers `self + 4/8/12`):
        const box_add_simple = [_]u8{
            0x20, 0x00, // local.get 0 (self)
            0x20, 0x00, // local.get 0
            0x2a, 0x02, 0x00, // f32.load offset=0
            0x20, 0x01, // local.get 1 (x)
            0x96, // f32.min
            0x38, 0x02, 0x00, // f32.store offset=0
            // self + 4
            0x20, 0x00, 0x41,
            0x04, 0x6a,
            0x21, 0x03, // local.set 3 (self + 4)
            0x20, 0x03,
            0x20, 0x00,
            0x2a, 0x02,
            0x04, 0x20,
            0x02,
            0x96, // f32.min
            0x38,
            0x02,
            0x00,
            // self + 8
            0x20,
            0x00,
            0x41,
            0x08,
            0x6a,
            0x21, 0x04, // local.set 4 (self + 8)
            0x20, 0x04,
            0x20, 0x00,
            0x2a, 0x02,
            0x08, 0x20,
            0x01,
            0x97, // f32.max
            0x38,
            0x02,
            0x00,
            // self + 12
            0x20,
            0x00,
            0x41,
            0x0c,
            0x6a,
            0x21, 0x05, // local.set 5 (self + 12)
            0x20, 0x05,
            0x20, 0x00,
            0x2a, 0x02,
            0x0c, 0x20,
            0x02,
            0x97, // f32.max
            0x38,
            0x02,
            0x00,
            0x0f, // return
            0x0b, // end
        };

        // func 1 (`caller` with `box` at `fp + 16`):
        const caller_k16 = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            // init `box` at `fp + 16..28` (including a direct `fp + 16` add store!)
            0x20, 0x02, // local.get 2 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x43, 0x00, 0x00, 0x00, 0x00, // f32.const 0
            0x38, 0x02, 0x00, // f32.store offset=0 -> folded to fp offset=16
            0x20, 0x02, 0x43,
            0x00, 0x00, 0x00,
            0x00,
            0x38, 0x02, 20, // f32.store offset=20
            0x20, 0x02, 0x43,
            0x00, 0x00, 0x00,
            0x00,
            0x38, 0x02, 24, // f32.store offset=24
            0x20, 0x02, 0x43,
            0x00, 0x00, 0x00,
            0x00,
            0x38, 0x02, 28, // f32.store offset=28
            // call `Box.add(fp + 16, x, y)`
            0x20, 0x02, // local.get 2 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x20, 0x00, // local.get 0 (x)
            0x20, 0x01, // local.get 1 (y)
            0x10, 0x00, // call $Box_add
            // return `box.x0 + box.y1`
            0x20, 0x02, // local.get 2 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x2a, 0x02, 0x00, // f32.load offset=0 -> folded to fp offset=16
            0x20, 0x02,
            0x2a, 0x02, 28, // f32.load offset=28
            0x92, // f32.add
            0x20,
            0x02,
            0x41,
            32,
            0x6a,
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &box_add_simple };
        try f0.local_types.appendSlice(allocator, &.{ .i32, .i32, .i32 });
        try mod.funcs.append(allocator, f0);

        var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &caller_k16 };
        try f1.local_types.append(allocator, .i32); // local 2 (fp)
        try mod.funcs.append(allocator, f1);
        try mod.exports.append(allocator, .{ .name = "caller_k16", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
        const opt_fn = &opt_mod.funcs.items[0];
        // Even more: after SROA + simplifyLocals, x0 and y1 are pure expressions of params x and y,
        // and y0/x1 stores become dead local stores and are completely eliminated!
        for (opt_fn.code_bytes) |b| {
            try testing.expect(b != 0x23 and b != 0x24 and b != 0x2a and b != 0x38);
        }
    }

    // 3. Mixed/type-punned slot `[0..4)` (`i32.store` + `f32.load`) is NOT promoted and preserves
    //    the shadow-stack frame, while disjoint consistent slot `[8..12)` (`f32.store` + 2 `f32.load`s)
    //    in the same frame IS promoted to a local:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .f32 }),
            .results = try allocator.dupe(types.ValType, &.{.f32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const mixed_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            // Slot [0..4): i32.store followed by f32.load (type-punning / bitcast via memory -> not promotable)
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x00, // local.get 0 (i32 param)
            0x36, 0x02, 0x00, // i32.store offset=0
            // Slot [8..12): consistent f32 store + 2 f32 loads -> promoted!
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x01, // local.get 1 (f32 param)
            0x20, 0x01, // local.get 1
            0x92, // f32.add
            0x38, 0x02, 0x08, // f32.store offset=8
            // Load [0..4) as f32 + load [8..12) as f32 twice
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x00, // f32.load offset=0 (preserved!)
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x08, // f32.load offset=8 (promoted!)
            0x92, // f32.add
            0x20, 0x02, // local.get 2 (fp)
            0x2a, 0x02, 0x08, // f32.load offset=8 (promoted!)
            0x92, // f32.add
            // Epilogue (preserved because slot [0..4) still uses fp)
            0x20,
            0x02,
            0x41,
            16,
            0x6a,
            0x24, 0x00, // global.set 0
            0x0f, // return
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &mixed_code };
        try f0.local_types.append(allocator, .i32); // local 2 (fp)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "mixed", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const opt_fn = &opt_mod.funcs.items[0];
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_fn.code_bytes, &parse_pos, false, &parsed);

        var i32_stores: usize = 0;
        var f32_stores: usize = 0;
        var f32_loads: usize = 0;
        var global_ops: usize = 0;
        for (parsed.items) |inst| {
            if (inst == .raw and inst.raw.len > 0) {
                switch (inst.raw[0]) {
                    0x23, 0x24 => global_ops += 1,
                    0x36 => i32_stores += 1,
                    0x38 => f32_stores += 1,
                    0x2a => f32_loads += 1,
                    else => {},
                }
            }
        }
        try testing.expectEqual(@as(usize, 3), global_ops); // frame preserved for slot [0..4)
        try testing.expectEqual(@as(usize, 1), i32_stores); // slot [0..4) i32.store preserved
        try testing.expectEqual(@as(usize, 0), f32_stores); // slot [8..12) f32.store promoted!
        try testing.expectEqual(@as(usize, 1), f32_loads); // only slot [0..4) f32.load remains!
    }

    // 4. Edge cases: `.nop` before stacked `local.set`s is not misidentified as a 1-value expression,
    //    and non-inlined raw parameter `local.get 0; i32.const 4; i32.add; local.get 1; i32.store offset=0`
    //    is not folded into `memarg.offset` when `base != fp` and `derived_bases[0] == false`:
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // `.nop` pushes 0 values; `findPrevSingleValueExprStart` must return `null` rather than matching `.nop`:
        const nop_slice = [_]Instr{
            .{ .i32_const = 10 },
            .{ .i32_const = 20 },
            .nop,
        };
        try testing.expectEqual(@as(?usize, null), findPrevSingleValueExprStart(&nop_slice, nop_slice.len));

        var unstack_list: InstrList = .empty;
        try unstack_list.appendSlice(arena, &.{
            .{ .i32_const = 10 },
            .{ .i32_const = 20 },
            .nop,
            .{ .local_set = 3 },
            .{ .local_set = 2 },
        });
        try testing.expect(!(try unstackMultiParamLocalSets(arena, &unstack_list)));

        // Non-inlined `local.get 0; i32.const 4; i32.add; local.get 1; i32.store offset=0`:
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();
        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        const raw_store_code = [_]u8{
            0x20, 0x00, // local.get 0
            0x41, 0x04, // i32.const 4
            0x6a, // i32.add
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x0b, // end
        };
        const f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &raw_store_code };
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "raw_store", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        try testing.expectEqualSlices(u8, &raw_store_code, opt_mod.funcs.items[0].code_bytes);
    }
}

test "Optimizer: structured Wasm LICM (hoistLoopInvariantCode)" {
    const allocator = testing.allocator;

    // 1. Hoists multi-instruction pure expression (`(a << 4) + b`), proven-safe non-aliasing load (`*ptr`),
    //    and single-assignment `local.set` out of `.loop`:
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    // Type 0: (param i32 ptr, i32 a, i32 b, i32 n) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // locals: 4 = i (loop counter), 5 = acc, 6 = inv_single_set
    const loop_code = [_]u8{
        0x02, 0x40, // block
        0x03, 0x40, // loop
        // Single-assignment local.set 6 = a ^ b in loop entry prefix:
        0x20, 0x01, // local.get 1 (a)
        0x20, 0x02, // local.get 2 (b)
        0x73, // i32.xor
        0x21, 0x06, // local.set 6
        // Proven-safe invariant load from ptr offset=0 (loop only stores to ptr offset=8) + ((a << 4) + b):
        0x20, 0x05, // local.get 5 (acc)
        0x20, 0x00, // local.get 0 (ptr)
        0x28, 0x02, 0x00, // i32.load align=2 offset=0 (disjoint from store at offset=8)
        0x20, 0x01, // local.get 1 (a)
        0x41, 0x04, // i32.const 4
        0x74, // i32.shl
        0x20, 0x02, // local.get 2 (b)
        0x6a, // i32.add
        0x6a, // i32.add
        0x20, 0x06, // local.get 6
        0x6a, // i32.add
        0x21, 0x05, // local.set 5 (acc)
        // Store to ptr offset=8 (disjoint from [0..4)):
        0x20, 0x00, // local.get 0 (ptr)
        0x20, 0x05, // local.get 5 (acc)
        0x36, 0x02, 0x08, // i32.store align=2 offset=8
        // i += 1; br_if 0 (i < n)
        0x20, 0x04, // local.get 4 (i)
        0x41, 0x01, // i32.const 1
        0x6a, // i32.add
        0x22, 0x04, // local.tee 4
        0x20, 0x03, // local.get 3 (n)
        0x49, // i32.lt_u
        0x0d, 0x00, // br_if 0 (continue loop)
        0x0b, // end loop
        0x0b, // end block
        0x20, 0x05, // local.get 5 (acc)
        0x0b, // end
    };

    var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &loop_code };
    try f0.local_types.appendSlice(allocator, &.{ .i32, .i32, .i32 });
    try mod.funcs.append(allocator, f0);
    try mod.exports.append(allocator, .{ .name = "licm_loop", .kind = .func, .var_ = .{ .index = 0 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var parse_pos: usize = 0;
    var parsed: InstrList = .empty;
    _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

    // Find the `.loop` (either top-level after unused `.block` unwrapping or inside `.block`)
    // and verify `i32.load`, `i32.shl`, and `i32.xor` were hoisted out of `.loop`:
    var found_loop = false;
    for (parsed.items) |inst| {
        const maybe_lp_items: ?[]const Instr = switch (inst) {
            .loop => |lp| lp.body.items,
            .block => |b| blk: {
                for (b.body.items) |b_inst| {
                    if (b_inst == .loop) break :blk b_inst.loop.body.items;
                }
                break :blk null;
            },
            else => null,
        };
        if (maybe_lp_items) |lp_items| {
            found_loop = true;
            for (lp_items) |lp_inst| {
                if (lp_inst == .numeric_op) {
                    try testing.expect(lp_inst.numeric_op != 0x73); // i32.xor hoisted
                    try testing.expect(lp_inst.numeric_op != 0x74); // i32.shl hoisted
                }
                if (lp_inst == .raw and lp_inst.raw.len > 0) {
                    try testing.expect(lp_inst.raw[0] != 0x28); // i32.load hoisted
                }
            }
        }
    }
    try testing.expect(found_loop);

    // 2. Hoist loop-invariant `i64` `select` expression and verify scratch local has type `.i64`:
    {
        var mod2 = Mod.Module.init(allocator);
        defer mod2.deinit();

        // Type 0: (param i64 a, i64 b, i32 cond, i32 n) -> (result i64)
        try mod2.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i64, .i64, .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i64}),
        } });
        try mod2.type_meta.append(allocator, .{});

        // local 4 = i (i32), local 5 = acc (i64)
        const select_loop_code = [_]u8{
            0x03, 0x40, // loop (empty)
            0x20, 0x05, // local.get 5 (acc)
            // Loop-invariant i64 select: `select(a, b, cond)`
            0x20, 0x00, // local.get 0 (a: i64)
            0x20, 0x01, // local.get 1 (b: i64)
            0x20, 0x02, // local.get 2 (cond: i32)
            0x1b, // select (result is i64!)
            0x7c, // i64.add
            0x21, 0x05, // local.set 5 (acc)
            0x20, 0x04, // local.get 4 (i)
            0x41, 0x01, // i32.const 1
            0x6a, // i32.add
            0x22, 0x04, // local.tee 4 (i)
            0x20, 0x03, // local.get 3 (n)
            0x49, // i32.lt_u
            0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x20, 0x05, // local.get 5 (acc)
            0x0b, // end
        };

        var f_sel = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &select_loop_code };
        try f_sel.local_types.appendSlice(allocator, &.{ .i32, .i64 });
        try mod2.funcs.append(allocator, f_sel);
        try mod2.exports.append(allocator, .{ .name = "licm_i64_select", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm2 = try writer.writeModule(allocator, &mod2);
        defer allocator.free(wasm2);
        const opt2 = try optimize(allocator, wasm2, .{ .optimize_mode = .fast });
        defer allocator.free(opt2);
        var opt_mod2 = try reader.readModule(allocator, opt2);
        defer opt_mod2.deinit();

        var arena2 = std.heap.ArenaAllocator.init(allocator);
        defer arena2.deinit();
        var pos2: usize = 0;
        var parsed2: InstrList = .empty;
        _ = try parseInstrBlock(arena2.allocator(), opt_mod2.funcs.items[0].code_bytes, &pos2, false, &parsed2);

        // Verify `select` (`0x1b`) was hoisted out of `.loop` and the new scratch local is `.i64`:
        var i64_locals: usize = 0;
        for (opt_mod2.funcs.items[0].local_types.items) |lt| {
            if (lt == .i64) i64_locals += 1;
        }
        try testing.expectEqual(@as(usize, 2), i64_locals); // `acc` + hoisted `select` scratch local
        for (parsed2.items) |inst| {
            if (inst == .loop) {
                for (inst.loop.body.items) |lp_inst| {
                    if (lp_inst == .raw and lp_inst.raw.len > 0) {
                        try testing.expect(lp_inst.raw[0] != 0x1b);
                    }
                }
            }
        }
    }
}

test "Optimizer: store-to-load forwarding, redundant-load elimination, narrow bit-slice extraction, and DSE" {
    const allocator = testing.allocator;

    // 1. Overwrite DSE, exact store-to-load forwarding, narrow load8_u bit-slice extraction,
    //    and cross-block load-to-load forwarding across a non-aliasing store:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Type 0: (param i32 ptr, i32 val, i32 cond) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // local 3 = loaded_v
        const mem_code = [_]u8{
            // Dead overwritten store at offset=0:
            0x20, 0x00, // local.get 0 (ptr)
            0x41, 0x01, // i32.const 1
            0x36, 0x02, 0x00, // i32.store offset=0 (DEAD: overwritten below!)
            // Live store at offset=0:
            0x20, 0x00, // local.get 0 (ptr)
            0x20, 0x01, // local.get 1 (val)
            0x36, 0x02, 0x00, // i32.store offset=0
            // Load from offset=4 and tee into local 3:
            0x20, 0x00, // local.get 0 (ptr)
            0x28, 0x02, 0x04, // i32.load offset=4
            0x22, 0x03, // local.tee 3
            // Non-overlapping store at offset=8 inside `if`:
            0x20, 0x02, // local.get 2 (cond)
            0x04, 0x40, // if (empty)
            0x20, 0x00, // local.get 0 (ptr)
            0x41, 0x2a, // i32.const 42
            0x36, 0x02, 0x08, // i32.store offset=8 (disjoint from offset=0 and offset=4!)
            0x0b, // end if
            // Redundant load from offset=4 (forwarded from local 3!)
            0x20, 0x00, // local.get 0 (ptr)
            0x28, 0x02, 0x04, // i32.load offset=4 -> local.get 3
            0x6a, // i32.add
            // Exact load from offset=0 (forwarded from local 1!)
            0x20, 0x00, // local.get 0 (ptr)
            0x28, 0x02, 0x00, // i32.load offset=0 -> local.get 1
            0x6a, // i32.add
            // Narrow load8_u at offset=2 within stored [0..4) (extracted via `(val >> 16) & 0xff`!)
            0x20, 0x00, // local.get 0 (ptr)
            0x2d, 0x00, 0x02, // i32.load8_u offset=2 -> (local.get 1 >> 16) & 255
            0x6a, // i32.add
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &mem_code };
        try f0.local_types.append(allocator, .i32); // local 3
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "mem_forward", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        var top_stores: usize = 0;
        var top_i32_loads: usize = 0;
        var top_i32_load8_u: usize = 0;
        for (parsed.items) |inst| {
            if (inst == .raw and inst.raw.len > 0) {
                switch (inst.raw[0]) {
                    0x36 => top_stores += 1,
                    0x28 => top_i32_loads += 1,
                    0x2d => top_i32_load8_u += 1,
                    else => {},
                }
            }
        }
        // Only 1 top-level store remains (the overwritten store at offset=0 was eliminated by DSE),
        // only 1 `i32.load` remains (the initial load at offset=4; the second offset=4 load and offset=0 load were forwarded),
        // and 0 `i32.load8_u` remain (extracted via bit shift + mask)!
        try testing.expectEqual(@as(usize, 1), top_stores);
        try testing.expectEqual(@as(usize, 1), top_i32_loads);
        try testing.expectEqual(@as(usize, 0), top_i32_load8_u);
    }

    // 2. Dead Frame Epilogue DSE eliminates unread stores to `fp` and strips the dead shadow-stack frame:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const dead_frame_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x01, // local.get 1 (fp)
            0x20, 0x00, // local.get 0 (x)
            0x36, 0x02, 0x00, // i32.store offset=0 (never read before epilogue!)
            0x20, 0x00, // local.get 0 (x)
            0x20, 0x01, // local.get 1 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &dead_frame_code };
        try f0.local_types.append(allocator, .i32); // local 1 (fp)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "dead_epilogue_dse", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const expected = [_]u8{
            0x20, 0x00, // local.get 0
            0x0b, // end
        };
        try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    }

    // 3. Storing `fp + 16` into `[fp + 0]` escapes `fp` into memory; store to `[fp + 16]` must NOT be eliminated:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const escaped_fp_store_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (fp)
            0x24, 0x00, // global.set 0
            // Store `fp + 16` as a pointer value into `[fp + 0]`:
            0x20, 0x01, // local.get 1 (fp)
            0x20, 0x01, // local.get 1 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x36, 0x02, 0x00, // i32.store offset=0
            // Store `x` into `[fp + 16]`:
            0x20, 0x01, // local.get 1 (fp)
            0x20, 0x00, // local.get 0 (x)
            0x36, 0x02, 16, // i32.store offset=16 (LIVE: read indirectly via `[fp + 0]` below!)
            // Load pointer `p = [fp + 0]` and dereference `[p + 0]`:
            0x20, 0x01, // local.get 1 (fp)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x28, 0x02, 0x00, // i32.load offset=0
            // Epilogue:
            0x20, 0x01, // local.get 1 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &escaped_fp_store_code };
        try f0.local_types.append(allocator, .i32); // local 1 (fp)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "escaped_fp_val", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        var stores_to_16: usize = 0;
        for (parsed.items) |inst| {
            if (decodeStoreAccess(inst)) |acc| {
                if (acc.offset == 16) stores_to_16 += 1;
            }
        }
        try testing.expectEqual(@as(usize, 1), stores_to_16);
    }
}

test "Optimizer: post-link arithmetic strength reduction, possibleOnes mask stripping, and peepholes" {
    const allocator = testing.allocator;

    // 1. Verify `magicU32` and `magicS32` exactness across divisors and sample dividends:
    {
        const divisors = [_]u32{ 3, 5, 6, 7, 9, 10, 11, 12, 13, 25, 100, 1000 };
        const u_samples = [_]u32{ 0, 1, 2, 3, 7, 9, 10, 11, 99, 100, 101, 12345678, 0x7fff_ffff, 0x8000_0000, 0xffff_fffe, 0xffff_ffff };
        for (divisors) |d| {
            const mu = magicU32(d);
            for (u_samples) |n| {
                const q: u32 = if (!mu.add)
                    @truncate((@as(u64, n) * mu.mul) >> @intCast(32 + @as(u32, mu.shift)))
                else
                    @truncate((((@as(u64, n) * mu.mul) >> 32) + @as(u64, n)) >> @intCast(mu.shift));
                try testing.expectEqual(n / d, q);
            }

            const sd: i32 = @intCast(d);
            const ms = magicS32(d);
            const s_samples = [_]i32{ -2147483648, -2147483647, -12345678, -101, -100, -99, -11, -10, -9, -1, 0, 1, 9, 10, 11, 99, 100, 101, 12345678, 2147483647 };
            for (s_samples) |sn| {
                const prod: i64 = @as(i64, sn) * ms.mul;
                const sq: i32 = @as(i32, @truncate(prod >> ms.shift)) +% @as(i32, @intCast(@as(u32, @bitCast(sn)) >> 31));
                try testing.expectEqual(@divTrunc(sn, sd), sq);
            }
        }
    }

    // 2. `.fast` mode `mul` by 2^k +- 1 and `div_u`/`rem_u`/`div_s`/`rem_s` by constant:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const fast_arith_code = [_]u8{
            // (p0 * 9) + (p0 /u 10) + (p1 %s 10)
            0x20, 0x00, // local.get 0
            0x41, 0x09, // i32.const 9 (2^3 + 1)
            0x6c, // i32.mul -> (p0 << 3) + p0
            0x20, 0x00, // local.get 0
            0x41, 0x0a, // i32.const 10
            0x6e, // i32.div_u -> 64-bit magic mul
            0x6a, // i32.add
            0x20, 0x01, // local.get 1
            0x41, 0x0a, // i32.const 10
            0x6f, // i32.rem_s -> 64-bit magic mul + sub
            0x6a, // i32.add
            0x0b, // end
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &fast_arith_code });
        try mod.exports.append(allocator, .{ .name = "fast_arith", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        for (parsed.items) |inst| {
            if (inst == .numeric_op) {
                try testing.expect(inst.numeric_op != 0x6e); // i32.div_u eliminated
                try testing.expect(inst.numeric_op != 0x6f); // i32.rem_s eliminated
            }
        }
    }

    // 3. `possibleOnes` mask stripping, `wrap(extend)`, `extend8_s(load8_u)`, `eqz(xor)`, `select(..., eqz)`,
    //    float `abs`/`neg` idempotents, and same-local identities:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();
        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .f32 }),
            .results = try allocator.dupe(types.ValType, &.{ .i32, .f32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        const peephole_code = [_]u8{
            // 1) `i32.extend8_s(i32.load8_u)` -> `i32.load8_s`
            0x20, 0x00, // local.get 0
            0x2d, 0x00, 0x00, // i32.load8_u offset=0
            0xc0, // i32.extend8_s -> fused into 0x2c i32.load8_s!
            // 2) `((p1 >>u 24) & 0xff)` -> redundant mask stripped!
            0x20, 0x01, // local.get 1
            0x41, 24, // i32.const 24
            0x76, // i32.shr_u (possibleOnes = 0xff)
            0x41, 0xff, 0x01, // i32.const 255
            0x71, // i32.and (stripped!)
            0x6a, // i32.add
            // 3) `i32.wrap_i64(i64.extend_i32_u(p0))` -> `p0`
            0x20, 0x00, // local.get 0
            0xad, // i64.extend_i32_u
            0xa7, // i32.wrap_i64
            0x6a, // i32.add
            // 4) `select(p0, p1, i32.eqz(i32.xor(p0, p1)))` -> `select(p1, p0, i32.eq(p0, p1))`
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x73, // i32.xor
            0x45, // i32.eqz -> folded with xor to i32.eq!
            0x1b, // select
            0x6a, // i32.add
            // 5) `f32.abs(f32.neg(f32.neg(f2)))` -> `f32.abs(f2)`
            0x20, 0x02, // local.get 2 (f32)
            0x8c, // f32.neg
            0x8c, // f32.neg (elided!)
            0x8b, // f32.abs
            0x0b, // end
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &peephole_code });
        try mod.exports.append(allocator, .{ .name = "peepholes", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const expected = [_]u8{
            0x20, 0x00, // local.get 0
            0x2c, 0x00, 0x00, // i32.load8_s offset=0
            0x20, 0x01, // local.get 1
            0x41, 24, // i32.const 24
            0x76, // i32.shr_u
            0x6a, // i32.add
            0x20, 0x00, // local.get 0
            0x6a, // i32.add
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x46, // i32.eq
            0x1b, // select
            0x6a, // i32.add
            0x20, 0x02, // local.get 2
            0x8b, // f32.abs
            0x0b, // end
        };
        try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    }
}

test "Optimizer: 2-pass bottom-up inlining, unconditional 1-call wrapper inlining, and partial-frame SROA" {
    const allocator = testing.allocator;

    // 1. 2-pass bottom-up inlining of unconditional 1-call wrapper chain (`caller -> scissorEql -> rectEql`):
    //    `scissorEql` compares `(a ^ b)` and then unconditionally calls `rectEql(a, b)` and combines with `i32.or`.
    //    Pass 1 inlines leaf `rectEql` into `scissorEql`, turning `scissorEql` into a leaf, and Pass 2 inlines
    //    `scissorEql` into `caller`, pruning both helpers!
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (`rectEql`): leaf comparing `[a + 0] == [b + 0]`
        const rect_eql = [_]u8{
            0x20, 0x00, // local.get 0 (a)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x20, 0x01, // local.get 1 (b)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x46, // i32.eq
            0x0b, // end
        };

        // func 1 (`scissorEql`): unconditional 1-call wrapper calling `rectEql`
        const scissor_eql = [_]u8{
            0x20, 0x00, // local.get 0 (a)
            0x28, 0x02, 0x04, // i32.load offset=4
            0x20, 0x01, // local.get 1 (b)
            0x28, 0x02, 0x04, // i32.load offset=4
            0x46, // i32.eq
            0x20, 0x00, // local.get 0 (a)
            0x20, 0x01, // local.get 1 (b)
            0x10, 0x00, // call $rectEql (unconditional depth-0 call!)
            0x71, // i32.and
            0x0b, // end
        };

        // func 2 (`caller`): calls `scissorEql` twice
        const caller = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $scissorEql
            0x20, 0x01,
            0x20, 0x00,
            0x10, 0x01, // call $scissorEql
            0x72, // i32.or
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &rect_eql });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &scissor_eql });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller });
        try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Both `rectEql` and `scissorEql` were inlined across the 2 passes and pruned!
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 2. Partial-frame per-slot shadow-stack scalarization when `[fp + 16]` has overlapping mixed-type
    //    accesses (`i64.store` + `i32.load`) while `[fp + 0]` is a clean scalar `i32` slot:
    //    Slot `[fp + 0]` is promoted to a local while keeping the stack frame for `[fp + 16]`.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // Type 0: (param i32, i64) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i64 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const partial_frame_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            // Clean scalar slot at `fp + 0`:
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x00, // local.get 0 (p0: i32)
            0x41, 0x07, // i32.const 7
            0x6a, // i32.add
            0x36, 0x02, 0x00, // i32.store offset=0
            // Non-promotable overlapping mixed-type slot at `fp + 16` (`i64.store` + `i32.load` at offset=20):
            0x20, 0x02, // local.get 2 (fp)
            0x20, 0x01, // local.get 1 (p1: i64)
            0x37, 0x03, 16, // i64.store offset=16
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 20, // i32.load offset=20 (overlaps [16..24))
            // Read clean scalar slot `fp + 0` twice:
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x6a, // i32.add
            0x20, 0x02, // local.get 2 (fp)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x6a, // i32.add
            // Epilogue:
            0x20, 0x02, // local.get 2 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0b, // end
        };

        var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &partial_frame_code };
        try f0.local_types.append(allocator, .i32); // local 2 (fp)
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "partial_sroa", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        var stores_at_0: usize = 0;
        var loads_at_0: usize = 0;
        for (parsed.items) |inst| {
            if (decodeStoreAccess(inst)) |acc| {
                if (acc.offset == 0) stores_at_0 += 1;
            }
            if (decodeLoadAccess(inst)) |acc| {
                if (acc.offset == 0) loads_at_0 += 1;
            }
        }
        // Clean scalar slot `fp + 0` was promoted to a local (0 stores/loads at offset 0)!
        try testing.expectEqual(@as(usize, 0), stores_at_0);
        try testing.expectEqual(@as(usize, 0), loads_at_0);
    }

    // 3. `@fieldParentPtr` safety: when `fp + 16` escapes to an opaque `call`, `[fp + 0]` is NOT promoted
    //    because the callee could compute `@fieldParentPtr` (`(fp + 16) - 16`) to access `[fp + 0]`:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "use_field_ptr",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 0 } },
        });
        try mod.funcs.append(allocator, .{
            .is_import = true,
            .decl = .{ .type_var = .{ .index = 0 } },
        });
        mod.num_func_imports = 1;

        const escaped_call_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 32, // i32.const 32
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x01, // local.get 1 (fp)
            0x20, 0x00, // local.get 0 (param)
            0x36, 0x02, 0x00, // i32.store offset=0
            0x20, 0x01, // local.get 1 (fp)
            0x41, 16, // i32.const 16
            0x6a, // i32.add
            0x10, 0x00, // call $use_field_ptr (could subtract 16 via @fieldParentPtr!)
            0x20, 0x01, // local.get 1 (fp)
            0x28, 0x02, 0x00, // i32.load offset=0
            0x20, 0x01, // local.get 1 (fp)
            0x41, 32, // i32.const 32
            0x6a, // i32.add
            0x24, 0x00, // global.set 0
            0x0b, // end
        };

        var f1 = Mod.Func{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &escaped_call_code };
        try f1.local_types.append(allocator, .i32); // local 1 (fp)
        try mod.funcs.append(allocator, f1);
        try mod.exports.append(allocator, .{ .name = "field_parent_ptr_safe", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[1].code_bytes, &parse_pos, false, &parsed);

        var i32_stores: usize = 0;
        var i32_loads: usize = 0;
        for (parsed.items) |inst| {
            if (inst == .raw and inst.raw.len > 0) {
                if (inst.raw[0] == 0x36) i32_stores += 1;
                if (inst.raw[0] == 0x28) i32_loads += 1;
            }
        }
        // Both store and load at `[fp + 0]` remain in memory because `fp + 16` escaped to `use_field_ptr`!
        try testing.expectEqual(@as(usize, 1), i32_stores);
        try testing.expectEqual(@as(usize, 1), i32_loads);
    }
}

test "Optimizer: .fast mode 8-param 4-result inlining and 2-call wrapper inlining" {
    const allocator = testing.allocator;

    // 1. 8-parameter, 4-result function with early return (`needs_result_block = true`) is inlined
    //    in `.fast` mode (and pruned), while remaining out-of-line in `.small` mode (`max_params = 6`, `max_results = 2`):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        // Type 0: 8 i32 params -> 4 i32 results
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});
        // Type 1: 8 i32 params -> 1 i32 result (caller)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (`lerp4_early`): if (p0 == 0) return (p4, p5, p6, p7); return (p0+p4, p1+p5, p2+p6, p3+p7)
        const lerp4_early = [_]u8{
            0x20, 0x00, // local.get 0
            0x45, // i32.eqz
            0x04, 0x40, // if (empty)
            0x20, 0x04, // local.get 4
            0x20, 0x05, // local.get 5
            0x20, 0x06, // local.get 6
            0x20, 0x07, // local.get 7
            0x0f, // return (4-result early return!)
            0x0b, // end if
            0x20, 0x00, // local.get 0
            0x20, 0x04, // local.get 4
            0x6a, // i32.add
            0x20, 0x01, // local.get 1
            0x20, 0x05, // local.get 5
            0x6a, // i32.add
            0x20, 0x02, // local.get 2
            0x20, 0x06, // local.get 6
            0x6a, // i32.add
            0x20, 0x03, // local.get 3
            0x20, 0x07, // local.get 7
            0x6a, // i32.add
            0x0f, // return
            0x0b, // end
        };

        // func 1 (`caller`): calls `lerp4_early` twice and sums the 4 results each time
        const caller_code = [_]u8{
            0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x20, 0x03,
            0x20, 0x04, 0x20, 0x05, 0x20, 0x06, 0x20, 0x07,
            0x10, 0x00, // call $lerp4_early (1)
            0x6a, 0x6a, 0x6a, // sum 4 results
            0x20, 0x07, 0x20,
            0x06, 0x20, 0x05,
            0x20, 0x04, 0x20,
            0x03, 0x20, 0x02,
            0x20, 0x01, 0x20,
            0x00,
            0x10, 0x00, // call $lerp4_early (2)
            0x6a, 0x6a, 0x6a, // sum 4 results
            0x6a, // combine
            0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &lerp4_early });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "run_lerp4", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        // In `.small` mode, `lerp4_early` (8 params, 4 results) is NOT inlined:
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();
        try testing.expectEqual(@as(usize, 2), mod_small.funcs.items.len);

        // In `.fast` mode, `lerp4_early` IS inlined at both call sites and pruned!
        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        try testing.expectEqual(@as(usize, 1), mod_fast.funcs.items.len);
    }

    // 2. 2-call wrapper function (`inner_calls_count == 2`) calling two non-trivial internal functions
    //    is inlined into its multi-caller in `.fast` mode, while remaining out-of-line in `.small` mode:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: imported function `imp`
        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "imp",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 0 } },
        });
        try mod.funcs.append(allocator, .{
            .is_import = true,
            .decl = .{ .type_var = .{ .index = 0 } },
        });
        mod.num_func_imports = 1;

        // func 1 & func 2: non-trivial internal functions (unconditional call to import 0)
        const callee_a = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x00, // call $imp (unconditional call to import -> not inlined)
            0x41, 0x01,
            0x6a, 0x0b,
        };
        const callee_b = [_]u8{
            0x20, 0x01,
            0x20, 0x00,
            0x10, 0x00, // call $imp (unconditional call to import -> not inlined)
            0x41, 0x02,
            0x6a, 0x0b,
        };

        // func 3 (`two_call_wrapper`): makes 2 direct calls (`call 1` and `call 2`) and combines results
        const two_call_wrapper = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x01, // call $callee_a (inner call 1)
            0x20, 0x01,
            0x20, 0x00,
            0x10, 0x02, // call $callee_b (inner call 2)
            0x6a, // i32.add
            0x0f, // return
            0x0b, // end
        };

        // func 4 (exported caller): calls `two_call_wrapper` twice, and also references 1 & 2 so they are multi-caller
        const caller_code = [_]u8{
            0x20, 0x00,
            0x20, 0x01,
            0x10, 0x03, // call $two_call_wrapper (1)
            0x20, 0x01,
            0x20, 0x00,
            0x10, 0x03, // call $two_call_wrapper (2)
            0x6a, 0x20,
            0x00, 0x20,
            0x01,
            0x10, 0x01, // extra call to 1
            0x6a, 0x20,
            0x00, 0x20,
            0x01,
            0x10, 0x02, // extra call to 2
            0x6a, 0x0b,
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &callee_a });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &callee_b });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &two_call_wrapper });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "run_2call", .kind = .func, .var_ = .{ .index = 4 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        // In `.small` mode, `two_call_wrapper` is NOT inlined (all 5 funcs remain):
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();
        try testing.expectEqual(@as(usize, 5), mod_small.funcs.items.len);

        // In `.fast` mode, `two_call_wrapper` IS inlined at both sites and pruned (4 funcs remain):
        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        try testing.expectEqual(@as(usize, 4), mod_fast.funcs.items.len);
    }
}

test "Optimizer: contiguous constant scalar store coalescing and trailing self-offset store folding" {
    const allocator = testing.allocator;

    // 1. Coalesce 4 `f32.const` stores (`0..16`) into `v128.store`, fold trailing `dst += 72; store(dst, 0)`
    //    into `store(dst, 72)`, DSE the overwritten store at offset 72, and coalesce `68..76` into `i64.store`:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // Mark module as SIMD-enabled via a v128 global.
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .v128, .mutability = .immutable },
            .init_expr_bytes = &([_]u8{ 0xfd, 0x0c } ++ (@as([16]u8, @splat(0)))),
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .f32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        const slug_init_code = [_]u8{
            // Offsets 0..16: 4 constant f32 stores (1.0, 2.0, 3.0, 4.0)
            0x20, 0x00, // local.get 0 (dst)
            0x43, 0x00, 0x00, 0x80, 0x3f, // f32.const 1.0
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x00, 0x40, // f32.const 2.0
            0x38, 0x02, 0x04, // f32.store align=2 offset=4
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x40, 0x40, // f32.const 3.0
            0x38, 0x02, 0x08, // f32.store align=2 offset=8
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x80, 0x40, // f32.const 4.0
            0x38, 0x02, 0x0c, // f32.store align=2 offset=12
            // Non-constant store at offset 16:
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1 (dyn)
            0x38, 0x02, 16, // f32.store align=2 offset=16
            // Offsets 68..76: 2 constant f32 stores (5.0 at 68, dead 9.0 at 72)
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0xa0, 0x40, // f32.const 5.0
            0x38, 0x02, 68, // f32.store align=2 offset=68
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x10, 0x41, // f32.const 9.0 (overwritten below!)
            0x38, 0x02, 72, // f32.store align=2 offset=72
            // Trailing in-place self-offset store: `dst = dst + 72; *dst = 0.0`
            0x20, 0x00, // local.get 0
            0x41, 0xc8, 0x00, // i32.const 72
            0x6a, // i32.add
            0x21, 0x00, // local.set 0
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x00, 0x00, // f32.const 0.0
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            0x0b, // end
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &slug_init_code });
        try mod.exports.append(allocator, .{ .name = "slug_init", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        var v128_stores: usize = 0;
        var i64_stores: usize = 0;
        var f32_stores: usize = 0;
        var i32_adds: usize = 0;
        var last_i64_const: ?i64 = null;
        for (parsed.items) |inst| {
            if (inst == .i64_const) last_i64_const = inst.i64_const;
            if (inst == .numeric_op and inst.numeric_op == 0x6a) i32_adds += 1;
            if (decodeStoreAccess(inst)) |acc| {
                if (acc.opcode == 0xfd and acc.simd_sub == 0x0b) v128_stores += 1;
                if (acc.opcode == 0x37) i64_stores += 1;
                if (acc.opcode == 0x38) f32_stores += 1;
            }
        }
        // 1 `v128.store` (offsets 0..16), 1 dynamic `f32.store` (offset 16), 1 `i64.store` (offsets 68..76), 0 `i32.add`!
        try testing.expectEqual(@as(usize, 1), v128_stores);
        try testing.expectEqual(@as(usize, 1), i64_stores);
        try testing.expectEqual(@as(usize, 1), f32_stores);
        try testing.expectEqual(@as(usize, 0), i32_adds);
        // The `i64.store` at offset 68 packs `5.0` (0x40a00000) in the low 32 bits and `0.0` (0x00000000) in the high 32 bits!
        try testing.expectEqual(@as(?i64, 0x0000_0000_40a0_0000), last_i64_const);
    }

    // 2. Negative case: when `dst` is read after the store (returned), `dst += 72` must NOT be eliminated:
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        const live_ptr_code = [_]u8{
            0x20, 0x00, // local.get 0
            0x41, 0xc8, 0x00, // i32.const 72
            0x6a, // i32.add
            0x21, 0x00, // local.set 0
            0x20, 0x00, // local.get 0
            0x43, 0x00, 0x00, 0x00, 0x00, // f32.const 0.0
            0x38, 0x02, 0x00, // f32.store align=2 offset=0
            0x20, 0x00, // local.get 0 (returned!)
            0x0b, // end
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &live_ptr_code });
        try mod.exports.append(allocator, .{ .name = "live_ptr", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var parse_pos: usize = 0;
        var parsed: InstrList = .empty;
        _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

        var i32_adds: usize = 0;
        for (parsed.items) |inst| {
            if (inst == .numeric_op and inst.numeric_op == 0x6a) i32_adds += 1;
        }
        try testing.expectEqual(@as(usize, 1), i32_adds);
    }

    // 3. Non-SIMD module with multiple functions containing >= 16B contiguous constant stores and `0xfd`
    //    immediate bytes (`i32.const 125` encoded as `0x41, 0xfd, 0x00`): coalesces into `2 x i64.store`
    //    (0 `v128.store`s) in all functions while reusing `has_simd_cache` (`has_simd_cache.* == false`):
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // 4 contiguous i32 stores (16 bytes total) with `0xfd` in the `i32.const 125` LEB128 immediate:
        const non_simd_store_code = [_]u8{
            0x20, 0x00, // local.get 0
            0x41, 0xfd, 0x00, // i32.const 125 (contains 0xfd immediate byte)
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x20, 0x00, // local.get 0
            0x41, 0xfd, 0x00, // i32.const 125
            0x36, 0x02, 0x04, // i32.store align=2 offset=4
            0x20, 0x00, // local.get 0
            0x41, 0xfd, 0x00, // i32.const 125
            0x36, 0x02, 0x08, // i32.store align=2 offset=8
            0x20, 0x00, // local.get 0
            0x41, 0xfd, 0x00, // i32.const 125
            0x36, 0x02, 0x0c, // i32.store align=2 offset=12
            0x0b, // end
        };

        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &non_simd_store_code });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &non_simd_store_code });
        try mod.exports.append(allocator, .{ .name = "fill_a", .kind = .func, .var_ = .{ .index = 0 } });
        try mod.exports.append(allocator, .{ .name = "fill_b", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        var has_simd_cache: ?bool = null;
        var ro_cache = [_]u8{ 0, 0 };
        var pr_cache: ParamRangeCache = .empty;
        defer pr_cache.deinit(allocator);
        var func_arena = std.heap.ArenaAllocator.init(allocator);
        defer func_arena.deinit();
        const body0 = try runPasses(allocator, func_arena.allocator(), &mod, &mod.funcs.items[0], .fast, false, &has_simd_cache, &.{ .read_only = &ro_cache, .param_ranges = &pr_cache });
        defer allocator.free(body0.code_bytes);
        _ = func_arena.reset(.retain_capacity);
        try testing.expectEqual(@as(?bool, false), has_simd_cache);
        // Verify `has_simd_cache` is reused directly without rescanning `mod`:
        has_simd_cache = true;
        const body1 = try runPasses(allocator, func_arena.allocator(), &mod, &mod.funcs.items[1], .fast, false, &has_simd_cache, &.{ .read_only = &ro_cache, .param_ranges = &pr_cache });
        defer allocator.free(body1.code_bytes);
        try testing.expectEqual(@as(?bool, true), has_simd_cache);
        {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            var parse_pos: usize = 0;
            var parsed: InstrList = .empty;
            _ = try parseInstrBlock(arena_state.allocator(), body1.code_bytes, &parse_pos, false, &parsed);
            var cached_v128_stores: usize = 0;
            for (parsed.items) |inst| {
                if (decodeStoreAccess(inst)) |acc| {
                    if (acc.opcode == 0xfd and acc.simd_sub == 0x0b) cached_v128_stores += 1;
                }
            }
            try testing.expectEqual(@as(usize, 1), cached_v128_stores);
        }

        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
        for (opt_mod.funcs.items) |f| {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            var parse_pos: usize = 0;
            var parsed: InstrList = .empty;
            _ = try parseInstrBlock(arena_state.allocator(), f.code_bytes, &parse_pos, false, &parsed);

            var v128_stores: usize = 0;
            var i64_stores: usize = 0;
            var i32_stores: usize = 0;
            for (parsed.items) |inst| {
                if (decodeStoreAccess(inst)) |acc| {
                    if (acc.opcode == 0xfd and acc.simd_sub == 0x0b) v128_stores += 1;
                    if (acc.opcode == 0x37) i64_stores += 1;
                    if (acc.opcode == 0x36) i32_stores += 1;
                }
            }
            try testing.expectEqual(@as(usize, 0), v128_stores);
            try testing.expectEqual(@as(usize, 2), i64_stores);
            try testing.expectEqual(@as(usize, 0), i32_stores);
        }
    }
}

test "Optimizer: unrolled SIMD stack-copy forwarding with derived pointer and indexed load" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
    });
    // Type 0: (param i32 self_ptr, i32 bit_idx) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Simulate `self.layers_dirty.isSet(bit_idx)` after inlining in `ReleaseFast` (+simd128):
    //   local 2 = fp, local 3 = derived_ptr, local 4 = word_idx
    //   Prologue allocates 64-byte frame (`fp = global 0 - 64`).
    //   Unrolled 32-byte copy from `self_ptr + 2140..2172` to `fp + 32..64`:
    //     local.get 2; local.get 0; v128.load offset=2140;
    //     local.get 2; local.get 0; v128.load offset=2156;
    //     v128.store offset=48;
    //     v128.store offset=32;
    //   Followed by inlined `ArrayBitSet.isSet` inside a block:
    //     local.get 2; i32.const 32; i32.add; local.set 3;
    //     local.get 1; i32.const 5; i32.shr_u; local.set 4;
    //     block (result i32)
    //       local.get 3; local.get 4; i32.const 2; i32.shl; i32.add; i32.load offset=0;
    //     end
    //   Epilogue restores `global 0 = fp + 64`.
    const is_set_code = [_]u8{
        // Prologue (frame_size = 64, fp = local 2):
        0x23, 0x00, // global.get 0
        0x41, 0xc0, 0x00, // i32.const 64
        0x6b, // i32.sub
        0x22, 0x02, // local.tee 2 (fp)
        0x24, 0x00, // global.set 0
        // Unrolled 32-byte SIMD stack copy (`self_ptr + 2140..2172` -> `fp + 32..64`):
        0x20, 0x02, // local.get 2 (fp)
        0x20, 0x00, // local.get 0 (self_ptr)
        0xfd, 0x00, 0x02, 0xdc, 0x10, // v128.load align=2 offset=2140
        0x20, 0x02, // local.get 2 (fp)
        0x20, 0x00, // local.get 0 (self_ptr)
        0xfd, 0x00, 0x02, 0xec, 0x10, // v128.load align=2 offset=2156
        0xfd, 0x0b, 0x04, 0x30, // v128.store align=4 offset=48
        0xfd, 0x0b, 0x04, 0x20, // v128.store align=4 offset=32
        // Single-write, single-read derived pointer `local 3 = fp + 32`:
        0x20, 0x02, // local.get 2 (fp)
        0x41, 0x20, // i32.const 32
        0x6a, // i32.add
        0x21, 0x03, // local.set 3
        // `local 4 = bit_idx >> 5`:
        0x20, 0x01, // local.get 1 (bit_idx)
        0x41, 0x05, // i32.const 5
        0x76, // i32.shr_u
        0x21, 0x04, // local.set 4
        // Indexed load `(local 3 + (local 4 << 2))`:
        0x20, 0x03, // local.get 3
        0x20, 0x04, // local.get 4
        0x41, 0x02, // i32.const 2
        0x74, // i32.shl
        0x6a, // i32.add
        0x28, 0x02, 0x00, // i32.load align=2 offset=0
        // Epilogue:
        0x20, 0x02, // local.get 2 (fp)
        0x41, 0xc0, 0x00, // i32.const 64
        0x6a, // i32.add
        0x24, 0x00, // global.set 0
        0x0b, // end
    };

    var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &is_set_code };
    try f0.local_types.appendSlice(allocator, &.{ .i32, .i32, .i32 }); // locals 2, 3, 4
    try mod.funcs.append(allocator, f0);
    try mod.exports.append(allocator, .{ .name = "is_layer_dirty", .kind = .func, .var_ = .{ .index = 0 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var parse_pos: usize = 0;
    var parsed: InstrList = .empty;
    _ = try parseInstrBlock(arena_state.allocator(), opt_mod.funcs.items[0].code_bytes, &parse_pos, false, &parsed);

    // Verify the unrolled `v128.load`/`v128.store` copy and the entire shadow-stack frame were eliminated,
    // leaving only 1 `i32.load` directly from `self_ptr + 2140 + ((bit_idx >> 5) << 2)` and 0 `v128` ops!
    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items[0].local_types.items.len);
    var v128_ops: usize = 0;
    var i32_loads: usize = 0;
    for (parsed.items) |inst| {
        if (inst == .raw and inst.raw.len > 0 and inst.raw[0] == 0xfd) v128_ops += 1;
        if (decodeLoadAccess(inst)) |acc| {
            if (acc.opcode == 0x28) i32_loads += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), v128_ops);
    try testing.expectEqual(@as(usize, 1), i32_loads);
}

test "Optimizer: shift and rotate redundant bitmask elision and wide_arithmetic (0xfc 0x13..0x16)" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    // Type 0: (param i32 x, i32 s) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Type 1: (param i64 x, i64 s64, i32 s32) -> (result i64)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i64, .i64, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i64}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Func 0: 32-bit shift/rotate `& 31` elided, non-redundant `& 15` preserved:
    //   ((x << (s & 31)) >>> (s & 0xff)) ^ rotl(x, s & 15)
    const f0_code = [_]u8{
        0x20, 0x00, // local.get 0 (x)
        0x20, 0x01, // local.get 1 (s)
        0x41, 0x1f, // i32.const 31
        0x71, // i32.and (elided)
        0x74, // i32.shl
        0x20, 0x01, // local.get 1 (s)
        0x41, 0xff, 0x01, // i32.const 255
        0x71, // i32.and (elided: 255 & 31 == 31)
        0x76, // i32.shr_u
        0x20, 0x00, // local.get 0 (x)
        0x20, 0x01, // local.get 1 (s)
        0x41, 0x0f, // i32.const 15
        0x71, // i32.and (NOT elided: 15 & 31 != 31)
        0x77, // i32.rotl
        0x73, // i32.xor
        0x0b, // end
    };
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f0_code });
    try mod.exports.append(allocator, .{ .name = "shift32", .kind = .func, .var_ = .{ .index = 0 } });

    // Func 1: 64-bit shift/rotate `i64.const 63; i64.and` and `i32.const 63; i32.and; i64.extend_i32_u` elided,
    // plus non-redundant `i32.const 31; i32.and; i64.extend_i32_u` preserved:
    const f1_code = [_]u8{
        0x20, 0x00, // local.get 0 (x)
        0x20, 0x01, // local.get 1 (s64)
        0x42, 0x3f, // i64.const 63
        0x83, // i64.and (elided)
        0x86, // i64.shl
        0x20, 0x02, // local.get 2 (s32)
        0x41, 0x3f, // i32.const 63
        0x71, // i32.and (elided)
        0xad, // i64.extend_i32_u (kept!)
        0x88, // i64.shr_u
        0x20, 0x02, // local.get 2 (s32)
        0x41, 0x1f, // i32.const 31
        0x71, // i32.and (NOT elided: 31 & 63 != 63)
        0xad, // i64.extend_i32_u
        0x8a, // i64.rotr
        0x0b, // end
    };
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &f1_code });
    try mod.exports.append(allocator, .{ .name = "shift64", .kind = .func, .var_ = .{ .index = 1 } });

    // Func 2: wide_arithmetic (`0xfc 0x13..0x16`: `i64.add128`, `i64.sub128`, `i64.mul_wide_s`, `i64.mul_wide_u`)
    const f2_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xfc, 0x15, // i64.mul_wide_s -> pushes 2 i64s
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xfc, 0x16, // i64.mul_wide_u -> pushes 2 i64s (total 4 i64s on stack)
        0xfc, 0x13, // i64.add128 -> pops 4, pushes 2 i64s
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xfc, 0x14, // i64.sub128 -> pops 4, pushes 2 i64s
        0x7c, // i64.add -> pops 2, pushes 1 i64
        0x0b, // end
    };
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &f2_code });
    try mod.exports.append(allocator, .{ .name = "wide128", .kind = .func, .var_ = .{ .index = 2 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    // Expected f0: `& 31` and `& 255` removed, only `& 15` before `i32.rotl` remains.
    const expected_f0 = [_]u8{
        0x20, 0x00,
        0x20, 0x01,
        0x74, // i32.shl
        0x20,
        0x01,
        0x76, // i32.shr_u
        0x20,
        0x00,
        0x20,
        0x01,
        0x41,
        0x0f,
        0x71, // i32.and 15
        0x77, // i32.rotl
        0x73, // i32.xor
        0x0b,
    };
    try testing.expectEqualSlices(u8, &expected_f0, opt_mod.funcs.items[0].code_bytes);

    // Expected f1: `i64.const 63; i64.and` and `i32.const 63; i32.and` removed (`i64.extend_i32_u` kept),
    // while `i32.const 31; i32.and; i64.extend_i32_u` before `i64.rotr` is preserved.
    const expected_f1 = [_]u8{
        0x20, 0x00,
        0x20, 0x01,
        0x86, // i64.shl
        0x20,
        0x02,
        0xad, // i64.extend_i32_u
        0x88, // i64.shr_u
        0x20,
        0x02,
        0x41,
        0x1f,
        0x71, // i32.and 31
        0xad, // i64.extend_i32_u
        0x8a, // i64.rotr
        0x0b,
    };
    try testing.expectEqualSlices(u8, &expected_f1, opt_mod.funcs.items[1].code_bytes);

    // Expected f2: wide arithmetic instructions preserved intact.
    try testing.expectEqualSlices(u8, &f2_code, opt_mod.funcs.items[2].code_bytes);
}

test "Optimizer: eliminates overwritten local stores on reused locals and pops pure expressions" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    // (param i32 i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Local 2 is written three times; first two writes (`p0 + 4` and `local.tee 2` of `p1 + 8`)
    // are overwritten before any read, while third write (`p1 - 1`) is read and returned.
    const f0_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 0x04, // i32.const 4
        0x6a, // i32.add
        0x21, 0x02, // local.set 2 (dead overwrite #1)
        0x20, 0x01, // local.get 1
        0x41, 0x08, // i32.const 8
        0x6a, // i32.add
        0x22, 0x02, // local.tee 2 (dead tee -> nop, value consumed by i32.add below)
        0x20, 0x00, // local.get 0
        0x6a, // i32.add
        0x21, 0x03, // local.set 3 (dead at function exit!)
        0x20, 0x01, // local.get 1
        0x41, 0x01, // i32.const 1
        0x6b, // i32.sub
        0x21, 0x02, // local.set 2 (live!)
        0x20, 0x02, // local.get 2
        0x0b, // end
    };
    var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f0_code };
    try f0.local_types.appendSlice(allocator, &[_]types.ValType{ .i32, .i32 });
    try mod.funcs.append(allocator, f0);
    try mod.exports.append(allocator, .{ .name = "reused_locals", .kind = .func, .var_ = .{ .index = 0 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .small });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    // All three dead local writes and their pure producer expressions are eliminated,
    // leaving `local.get 1; i32.const -1 (0x7f); i32.add; end` (or `i32.const 1; i32.sub`) with 0 locals!
    try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
    try testing.expect(opt_mod.funcs.items[0].code_bytes.len <= 8);
}

test "Optimizer: memory64 (wasm64) shadow-stack SROA and derived pointer offset folding" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    // 64-bit linear memory (`memory64`) + i64 `__stack_pointer` global 0.
    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1, .is_64 = true } } });
    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i64, .mutability = .mutable },
        .init_expr_bytes = &[_]u8{ 0x42, 0x80, 0x80, 0x04 }, // i64.const 65536
    });

    // (param i64 i64) -> (result i64)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{ .i64, .i64 }),
        .results = try allocator.dupe(types.ValType, &.{.i64}),
    } });
    try mod.type_meta.append(allocator, .{});

    // wasm64 shadow-stack frame (16 bytes), derived pointer `local 3 = fp + 8`,
    // two i64 slots stored & loaded back, then frame restored:
    const f0_code = [_]u8{
        0x23, 0x00, // global.get 0 (__stack_pointer: i64)
        0x42, 0x10, // i64.const 16
        0x7d, // i64.sub
        0x22, 0x02, // local.tee 2 (fp)
        0x24, 0x00, // global.set 0
        0x20, 0x02, // local.get fp
        0x20, 0x00, // local.get p0
        0x37, 0x03, 0x00, // i64.store align=3 offset=0
        0x20, 0x02, // local.get fp
        0x42, 0x08, // i64.const 8
        0x7c, // i64.add
        0x21, 0x03, // local.set 3 (derived ptr = fp + 8)
        0x20, 0x03, // local.get 3
        0x20, 0x01, // local.get p1
        0x37, 0x03, 0x00, // i64.store align=3 offset=0
        0x20, 0x02, // local.get fp
        0x29, 0x03, 0x00, // i64.load align=3 offset=0
        0x20, 0x03, // local.get 3
        0x29, 0x03, 0x00, // i64.load align=3 offset=0
        0x7c, // i64.add
        0x21, 0x04, // local.set 4 (res)
        0x20, 0x04, // local.get 4 (return value pushed before epilogue, matching stage2_wasm)
        0x20, 0x02, // local.get fp
        0x42, 0x10, // i64.const 16
        0x7c, // i64.add
        0x24, 0x00, // global.set 0
        0x0f, // return
        0x0b, // end
    };
    var f0 = Mod.Func{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &f0_code };
    try f0.local_types.appendSlice(allocator, &[_]types.ValType{ .i64, .i64, .i64 });
    try mod.funcs.append(allocator, f0);
    try mod.exports.append(allocator, .{ .name = "sum64", .kind = .func, .var_ = .{ .index = 0 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    // Entire wasm64 shadow-stack frame and both memory slots must scalarize away,
    // collapsing to `local.get 0; local.get 1; i64.add; return; end`.
    const expected = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x7c, 0x0f, 0x0b };
    try testing.expectEqualSlices(u8, &expected, opt_mod.funcs.items[0].code_bytes);
    try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
}

test "Optimizer: .fast mode inlines tiny leaf helpers into large (>16KB) callers" {
    const allocator = testing.allocator;

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();

    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    // type 0: (param i32) -> (result i32)
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    // Callee (func 0): tiny early-return leaf (FuelBudget.consume shape: 39 bytes, 16 ops)
    const leaf_code = [_]u8{
        0x02, 0x40, // block
        0x20, 0x00, // local.get 0
        0x28, 0x02, 0x00, // i32.load
        0x45, // i32.eqz
        0x0d, 0x00, // br_if 0
        0x20, 0x00, // local.get 0
        0x20, 0x00, // local.get 0
        0x28, 0x02, 0x00, // i32.load
        0x41, 0x01, // i32.const 1
        0x6b, // i32.sub
        0x36, 0x02, 0x00, // i32.store
        0x41, 0x00, // i32.const 0
        0x0f, // return
        0x0b, // end
        0x41, 0x01, // i32.const 1
        0x0b, // end
    };
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &leaf_code });

    // Caller (func 1): > 16 KB body with non-foldable `local.get 0; i32.load; drop` padding
    // plus a call to `func 0`.
    var caller_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer caller_buf.deinit(allocator);
    for (0..2800) |_| {
        // `local.get 0; i32.load align=2 offset=4; drop` (6 bytes x 2800 = 16,800 bytes > 16 KB)
        try caller_buf.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x04, 0x1a });
    }
    try caller_buf.appendSlice(allocator, &[_]u8{
        0x20, 0x00, // local.get 0
        0x10, 0x00, // call 0 (tiny leaf)
        0x0b, // end
    });
    try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = caller_buf.items });
    try mod.exports.append(allocator, .{ .name = "big_caller", .kind = .func, .var_ = .{ .index = 1 } });

    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);
    const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
    defer allocator.free(opt);
    var opt_mod = try reader.readModule(allocator, opt);
    defer opt_mod.deinit();

    // `func 0` must be inlined into the >16KB caller and dead-stripped, leaving 1 function.
    try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
}

test "Optimizer: cond_br block folding, never-written zeroing, live-interval coloring, and shared epilogue (#245)" {
    const allocator = testing.allocator;

    // 1. cond_br wrapper folding + never-written i32 local zero replacement
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        const params = try allocator.dupe(types.ValType, &.{ .i32, .i32 });
        const results = try allocator.dupe(types.ValType, &.{.i32});
        try mod.module_types.append(allocator, .{ .func_type = .{ .params = params, .results = results } });

        // local 2 (i32): never written -> local.get 2 becomes i32.const 0
        // local 3 (i32): temp holding comparison before `block { local.get 3; br_if 0; br 1; end }`
        const code = [_]u8{
            0x02, 0x40, // block (@outer)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x4f, // i32.ge_u
            0x21, 0x03, // local.set 3
            0x02, 0x40, // block (@inner)
            0x20, 0x03, // local.get 3
            0x0d, 0x00, // br_if 0
            0x0c, 0x01, // br 1
            0x0b, // end (@inner)
            0x20, 0x02, // local.get 2 (never written -> i32.const 0)
            0x0f, // return
            0x0b, // end (@outer)
            0x41, 0x07, // i32.const 7
            0x0b, // end
        };
        var f: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code };
        try f.local_types.appendSlice(allocator, &.{ .i32, .i32 });
        try mod.funcs.append(allocator, f);
        try mod.exports.append(allocator, .{ .name = "f", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Both locals eliminated (never-written local 2 -> i32.const 0; temp local 3 folded away).
        try testing.expectEqual(@as(usize, 0), opt_mod.funcs.items[0].local_types.items.len);
        // Should contain i32.lt_u (0x49) and only 1 block (0x02), no i32.ge_u (0x4f).
        var block_cnt: usize = 0;
        var has_lt_u = false;
        for (opt_mod.funcs.items[0].code_bytes) |b| {
            if (b == 0x02) block_cnt += 1;
            if (b == 0x49) has_lt_u = true;
        }
        try testing.expectEqual(@as(usize, 1), block_cnt);
        try testing.expect(has_lt_u);
    }

    // 2. Live-interval local coloring coalesces disjoint switch-arm locals while preserving
    //    read-before-write zero-init locals and loop-carried locals.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        const params = try allocator.dupe(types.ValType, &.{.i32});
        const results = try allocator.dupe(types.ValType, &.{.i32});
        try mod.module_types.append(allocator, .{ .func_type = .{ .params = params, .results = results } });

        // local 1 (i32): arm 0 write-before-read temp (reads from memory so not const-folded)
        // local 2 (i32): arm 1 write-before-read temp (disjoint from arm 0 -> coalesced with local 1!)
        // local 3 (i32): read-before-write zero-init local (read in loop before write -> NOT merged!)
        const code = [_]u8{
            0x02, 0x40, // block (@exit)
            0x02, 0x40, // block (@arm1)
            0x02, 0x40, // block (@arm0)
            0x20, 0x00, // local.get 0
            0x0e, 0x01, 0x00, 0x01, // br_table 0 1
            0x0b, // end (@arm0)
            0x20, 0x00, 0x28, 0x02, 0x00, // local.get 0; i32.load
            0x21, 0x01, // local.set 1
            0x20, 0x01, 0x20, 0x01, 0x6c, // local.get 1; local.get 1; i32.mul
            0x20, 0x00, 0x36, 0x02, 0x04, // store so local 1 is genuinely live across a side effect
            0x0c, 0x01, // br @exit
            0x0b, // end (@arm1)
            0x20, 0x00, 0x28, 0x02, 0x08, // local.get 0; i32.load offset=8
            0x21, 0x02, // local.set 2
            0x20, 0x02, 0x20, 0x02, 0x6c, // local.get 2; local.get 2; i32.mul
            0x20, 0x00, 0x36, 0x02, 0x0c, // store
            0x0c, 0x00, // br @exit
            0x0b, // end (@exit)
            0x03, 0x40, // loop
            0x20, 0x03, // local.get 3 (read before write -> zero-init on first iter!)
            0x41, 0x01, 0x6a, // i32.const 1; i32.add
            0x22, 0x03, // local.tee 3
            0x20, 0x00, 0x49, // local.get 0; i32.lt_u
            0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x20, 0x03, // local.get 3
            0x0b, // end
        };
        var f: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code };
        try f.local_types.appendSlice(allocator, &.{ .i32, .i32, .i32 });
        try mod.funcs.append(allocator, f);
        try mod.exports.append(allocator, .{ .name = "g", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // 3 locals collapse to 2 (arm 0 local 1 + arm 1 local 2 share 1 slot; zero-init local 3 stays distinct).
        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items[0].local_types.items.len);
    }

    // 3. Shared shadow-stack return epilogue outlining for multi-return multivalue function
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        const params = try allocator.dupe(types.ValType, &.{.i32});
        const results = try allocator.dupe(types.ValType, &.{ .i32, .i32 });
        try mod.module_types.append(allocator, .{ .func_type = .{ .params = params, .results = results } });

        // Non-leaf shadow-stack frame (local 1 = sp_save, local 2 = fp) with 4 early returns
        // returning `(i32, i32)` and touching `fp` via an external call so frame isn't stripped.
        const callee_params = try allocator.dupe(types.ValType, &.{.i32});
        try mod.module_types.append(allocator, .{ .func_type = .{ .params = callee_params, .results = &.{} } });
        try mod.imports.append(allocator, .{
            .module_name = "env",
            .field_name = "sink",
            .kind = .func,
            .func = .{ .type_var = .{ .index = 1 } },
        });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .is_import = true });
        mod.num_func_imports = 1;

        const code = [_]u8{
            0x23, 0x00, // global.get 0
            0x22, 0x01, // local.tee 1 (sp_save)
            0x41, 0x10, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x02, 0x10, 0x00, // local.get 2; call $sink (prevents frame stripping)
            0x02, 0x40, // block
            0x20, 0x00, 0x41, 0x01, 0x47, 0x0d, 0x00, // if p0 == 1
            0x41, 0x0a, 0x41, 0x01, 0x20, 0x01, 0x24, 0x00, 0x0f, // return (10, 1)
            0x0b,
            0x02, 0x40, // block
            0x20, 0x00, 0x41, 0x02, 0x47, 0x0d, 0x00, // if p0 == 2
            0x41, 0x14, 0x41, 0x02, 0x20, 0x01, 0x24, 0x00, 0x0f, // return (20, 2)
            0x0b,
            0x02, 0x40, // block
            0x20, 0x00, 0x41, 0x03, 0x47, 0x0d, 0x00, // if p0 == 3
            0x41, 0x1e, 0x41, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, // return (30, 3)
            0x0b,
            0x41, 0x28, 0x41, 0x04, 0x20, 0x01, 0x24, 0x00, 0x0f, // return (40, 4)
            0x0b, // end
        };
        var f: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code };
        try f.local_types.appendSlice(allocator, &.{ .i32, .i32 });
        try mod.funcs.append(allocator, f);
        try mod.exports.append(allocator, .{ .name = "multi_ret", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // All 4 `global.set 0; return` epilogues collapse into 1 shared epilogue (2 total global.set 0: prologue + epilogue).
        var global_set_cnt: usize = 0;
        var ret_cnt: usize = 0;
        const opt_bytes = opt_mod.funcs.items[1].code_bytes;
        var p: usize = 0;
        while (p < opt_bytes.len) {
            const dec = try instr.decode(opt_bytes, &p);
            if (dec.prefix == 0 and dec.code == 0x24) global_set_cnt += 1;
            if (dec.prefix == 0 and dec.code == 0x0f) ret_cnt += 1;
            try instr.skipImmediates(dec.shape, opt_bytes, &p);
        }
        try testing.expectEqual(@as(usize, 2), global_set_cnt);
        try testing.expectEqual(@as(usize, 0), ret_cnt);
    }

    // 4. Structured backward liveness DSE kills dead local.tee before `i32.eqz; br_if 0`
    //    even when the same local is live in a later block, unlocking `i32.ge_u; i32.eqz -> i32.lt_u`,
    //    and collapses the `!void` error-forwarding identity block.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        const params = try allocator.dupe(types.ValType, &.{ .i32, .i32 });
        const results = try allocator.dupe(types.ValType, &.{.i32});
        try mod.module_types.append(allocator, .{ .func_type = .{ .params = params, .results = results } });

        // local 2 (i32): tee'd between `i32.ge_u` and `i32.eqz; br_if 0` (dead on BOTH sides of br_if 0!),
        // then written and read later inside a loop (so global read_counts[2] > 0!).
        const code = [_]u8{
            0x02, 0x7f, // block (result i32) (@outer)
            0x02, 0x7f, // block (result i32) (@inner_eu)
            0x02, 0x40, // block (@cond)
            0x20, 0x00, // local.get 0
            0x20, 0x01, // local.get 1
            0x4f, // i32.ge_u
            0x22, 0x02, // local.tee 2 (dead before overwrite!)
            0x45, // i32.eqz
            0x0d, 0x00, // br_if 0 (@cond)
            0x41, 0x2a, // i32.const 42
            0x0c, 0x01, // br 1 (@inner_eu)
            0x0b, // end (@cond)
            0x41, 0x00, // i32.const 0
            0x0c, 0x00, // br 0 (@inner_eu)
            0x0b, // end (@inner_eu)
            // `!void` error-forwarding identity tail:
            0x21, 0x02, // local.set 2
            0x02, 0x40, // block
            0x20, 0x02, // local.get 2
            0x45, // i32.eqz
            0x0d, 0x00, // br_if 0
            0x20, 0x02, // local.get 2
            0x0c, 0x01, // br 1 (@outer)
            0x0b, // end
            0x41, 0x00, // i32.const 0
            0x0c, 0x00, // br 0 (@outer)
            0x0b, // end (@outer)
            // Use local 2 in a loop afterwards so local 2 is genuinely live later:
            0x21, 0x02, // local.set 2
            0x03, 0x40, // loop
            0x20, 0x02, // local.get 2
            0x41, 0x01, 0x6a, // + 1
            0x22, 0x02, // local.tee 2
            0x20, 0x01, 0x49, // < p1
            0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x20, 0x02, // local.get 2
            0x0b, // end
        };
        var f: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code };
        try f.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f);
        try mod.exports.append(allocator, .{ .name = "liveness_test", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `i32.ge_u` (0x4f) + `local.tee 2` + `i32.eqz` (0x45) must have folded to `i32.lt_u` (0x49),
        // and the identity `!void` error-forwarding block must be gone (no `0x45` remaining!).
        const opt_bytes = opt_mod.funcs.items[0].code_bytes;
        var has_ge_u = false;
        var has_eqz = false;
        var lt_u_cnt: usize = 0;
        var p: usize = 0;
        while (p < opt_bytes.len) {
            const dec = try instr.decode(opt_bytes, &p);
            if (dec.prefix == 0 and dec.code == 0x4f) has_ge_u = true;
            if (dec.prefix == 0 and dec.code == 0x45) has_eqz = true;
            if (dec.prefix == 0 and dec.code == 0x49) lt_u_cnt += 1;
            try instr.skipImmediates(dec.shape, opt_bytes, &p);
        }
        try testing.expect(!has_ge_u);
        try testing.expect(!has_eqz);
        try testing.expectEqual(@as(usize, 2), lt_u_cnt);
    }
}

test "Optimizer: .fast sret/red-zone inlining, fp preservation, multivalue epilogue strip, reachability call_counts, and large-caller caps (#246)" {
    const allocator = testing.allocator;

    // 1. Multi-caller red-zone sret accessor with loop-tail `unreachable` (`MultiArrayList.slice` shape)
    //    called by a multivalue wrapper whose `fp` dies before `return` (testing `compactLocals` `fp`
    //    preservation and multivalue epilogue matching where `global.set 0` precedes return `local.get`s).
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // type 0: (param i32, i32) -> ()  (sret accessor: sret_ptr, val)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});
        // type 1: (param i32) -> (result i32, i32)  (multivalue caller)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: red-zone leaf sret accessor (`global.get 0; sub 16; local.tee 2`, void block with
        // loop ending in `br 0` followed by dead `unreachable`, stores two i32s to `sret` param 0).
        const sret_leaf_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (red-zone fp)
            0x20, 0x01, // local.get 1
            0x36, 0x02, 0x00, // i32.store offset=0
            0x41, 0x00, // i32.const 0
            0x21, 0x03, // local.set 3 (idx)
            0x02, 0x40, // block
            0x03, 0x40, // loop
            0x20, 0x03, // local.get 3
            0x41, 0x01, // i32.const 1
            0x4d, // i32.ge_u
            0x0d, 0x01, // br_if 1
            0x20, 0x03, // local.get 3
            0x41, 0x01, // i32.const 1
            0x6a, // i32.add
            0x21, 0x03, // local.set 3
            0x0c, 0x00, // br 0
            0x0b, // end loop
            0x00, // dead unreachable after non-falling-through loop
            0x0b, // end block
            0x20, 0x00, // local.get 0 (sret)
            0x20, 0x02, // local.get 2
            0x28, 0x02, 0x00, // i32.load offset=0
            0x36, 0x02, 0x00, // i32.store offset=0
            0x20, 0x00, // local.get 0 (sret)
            0x20, 0x01, // local.get 1
            0x41, 0x07, // i32.const 7
            0x6a, // i32.add
            0x36, 0x02, 0x04, // i32.store offset=4
            0x0f, // return
            0x0b, // end
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &sret_leaf_code };
        try f0.local_types.appendSlice(allocator, &.{ .i32, .i32 });
        try mod.funcs.append(allocator, f0);

        // func 1 & func 2: two exported multivalue callers so func 0 is multi-caller (`call_count == 2`).
        // Notice: `fp` (local 2) dies right after loading offset=4, a non-overlapping local 4 is written
        // afterward, and `local.get sp_save; global.set 0` appears BEFORE the trailing `local.get 3; local.get 4`.
        const mv_caller_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x22, 0x01, // local.tee 1 (sp_save)
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x02, // local.tee 2 (fp)
            0x24, 0x00, // global.set 0
            0x20, 0x02, // local.get 2 (sret = fp)
            0x20, 0x00, // local.get 0
            0x10, 0x00, // call 0 (sret_leaf)
            0x20, 0x02, // local.get 2
            0x28, 0x02, 0x00, // i32.load offset=0
            0x21, 0x03, // local.set 3
            0x20, 0x02, // local.get 2
            0x28, 0x02, 0x04, // i32.load offset=4
            0x21, 0x04, // local.set 4 (non-overlapping after fp's last use!)
            0x20, 0x01, // local.get 1 (sp_save)
            0x24, 0x00, // global.set 0 (precedes trailing return value pushes!)
            0x20, 0x03, // local.get 3
            0x20, 0x04, // local.get 4
            0x0f, // return
            0x0b, // end
        };
        for (0..2) |ci| {
            var fc: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &mv_caller_code };
            try fc.local_types.appendSlice(allocator, &.{ .i32, .i32, .i32, .i32 });
            try mod.funcs.append(allocator, fc);
            try mod.exports.append(allocator, .{
                .name = if (ci == 0) "caller_a" else "caller_b",
                .kind = .func,
                .var_ = .{ .index = @intCast(ci + 1) },
            });
        }

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        // In .small mode, multi-caller red-zone leaf must NOT inline (all 3 funcs remain).
        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();
        try testing.expectEqual(@as(usize, 3), mod_small.funcs.items.len);

        // In .fast mode, func 0 inlines into both callers, dead loop-tail unreachable is stripped,
        // callers' outer `global.set 0` frames are eliminated via SROA, and func 0 is dead-stripped.
        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        try testing.expectEqual(@as(usize, 2), mod_fast.funcs.items.len);
        for (mod_fast.funcs.items) |cf| {
            var p: usize = 0;
            while (p < cf.code_bytes.len) {
                const dec = try instr.decode(cf.code_bytes, &p);
                // Outer `global.set 0` frame and dead `unreachable` must both be gone.
                try testing.expect(!(dec.prefix == 0 and dec.code == 0x24));
                try testing.expect(!(dec.prefix == 0 and dec.code == 0x00));
                try instr.skipImmediates(dec.shape, cf.code_bytes, &p);
            }
        }
    }

    // 2. Red-zone caller safety guard: a caller with a red-zone prologue (`global.get 0; sub; local.tee`
    //    without `global.set 0`) must NEVER inline a callee that uses `global 0`.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: tiny red-zone leaf using `global.get 0`.
        const rz_callee = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1
            0x20, 0x00, // local.get 0
            0x36, 0x02, 0x00, // i32.store
            0x20, 0x01, // local.get 1
            0x28, 0x02, 0x00, // i32.load
            0x0b, // end
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &rz_callee };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1: caller with a red-zone prologue (no `global.set 0`) calling func 0.
        const rz_caller = [_]u8{
            0x23, 0x00, // global.get 0
            0x41, 16, // i32.const 16
            0x6b, // i32.sub
            0x22, 0x01, // local.tee 1 (red-zone, no global.set 0)
            0x20, 0x00, // local.get 0
            0x36, 0x02, 0x00, // i32.store
            0x20, 0x00, // local.get 0
            0x10, 0x00, // call 0
            0x20, 0x01, // local.get 1
            0x28, 0x02, 0x00, // i32.load
            0x6a, // i32.add
            0x0b, // end
        };
        var f1: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &rz_caller };
        try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);
        try mod.exports.append(allocator, .{ .name = "rz_caller", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Callee must remain out-of-line (2 funcs).
        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    }

    // 3. Reachability-aware `call_counts`: when a single-caller wrapper is inlined in Round 0,
    //    the now-dead wrapper left in `module.funcs` must not inflate `call_counts` in Round 1
    //    and block single-caller inlining of a `uses_global_set` loop helper in `.fast` mode.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: loop + global.set helper — only eligible when `single_internal` (`call_count == 1`).
        const single_loop_code = [_]u8{
            0x23, 0x00, // global.get 0
            0x22, 0x01, // local.tee 1
            0x41, 16, 0x6b, // - 16
            0x24, 0x00, // global.set 0
            0x03, 0x40, // loop
            0x20, 0x00, 0x41, 0x01, 0x6b, 0x22, 0x00, // p0 -= 1
            0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x20, 0x01, 0x24, 0x00, // restore global 0
            0x20, 0x00, // local.get 0
            0x0b, // end
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &single_loop_code };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1: tiny 1-call wrapper calling func 0 (inlined into func 2 in Round 0, becoming dead).
        const wrapper_code = [_]u8{ 0x20, 0x00, 0x10, 0x00, 0x41, 0x01, 0x6a, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &wrapper_code });

        // func 2: live exported caller calling wrapper (func 1).
        const caller_code = [_]u8{ 0x20, 0x00, 0x10, 0x01, 0x41, 0x02, 0x6a, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "live_caller", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Round 0 inlines func 1 into func 2; Round 1 prunes dead func 1 so func 0 has call_count == 1
        // and inlines into func 2, leaving only 1 function.
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 4. Relaxed `.fast` large-caller caps: a 26-op / ~55 B straight-line helper (`appendAssumeCapacity` shape)
    //    inlines into a >28 KB caller (branch-free `is_tiny` <= 30 ops, <= 70 B).
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: 26-op, 55-byte leaf (`ArrayList.appendAssumeCapacity` shape).
        const append_code = [_]u8{
            0x20, 0x00, 0x28, 0x02, 0x04, 0x21, 0x02, // len = self.len
            0x20, 0x00, 0x28, 0x02, 0x08, 0x1a, // _ = self.cap
            0x20, 0x02, 0x41, 0x01, 0x6a, 0x21, 0x02, // len += 1
            0x20, 0x00, 0x20, 0x02, 0x36, 0x02, 0x04, // self.len = len
            0x20, 0x02, 0x41, 0x01, 0x6b, 0x21, 0x02, // idx = len - 1
            0x20, 0x00, 0x28, 0x02, 0x00, // self.ptr
            0x20, 0x02, 0x41, 0x02, 0x74, 0x6a, // + (idx << 2)
            0x20, 0x01, 0x28, 0x02, 0x00, // *item
            0x36, 0x02, 0x00, // store
            0x0f, // return
            0x0b, // end
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &append_code };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1: >34 KB giant caller calling func 0 twice.
        var giant_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer giant_buf.deinit(allocator);
        for (0..5800) |_| {
            try giant_buf.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x0c, 0x1a });
        }
        try giant_buf.appendSlice(allocator, &[_]u8{
            0x20, 0x00, 0x20, 0x01, 0x10, 0x00,
            0x20, 0x00, 0x20, 0x01, 0x10, 0x00,
            0x0b,
        });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = giant_buf.items });
        try mod.exports.append(allocator, .{ .name = "giant_caller", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // `appendAssumeCapacity`-shaped 26-op helper must inline into the >34 KB caller and be dead-stripped.
        try testing.expectEqual(@as(usize, 1), opt_mod.funcs.items.len);
    }

    // 5. Regular `.fast` caller cap raised from 16 KB to 28 KB: a >80 B leaf (not `is_tiny`)
    //    inlines into a ~20 KB caller (`<= 28 KB`), but NOT into a >30 KB giant caller.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: ~114 B, 56-op leaf (exceeds `is_tiny`, eligible for regular `.fast` callers <= 28 KB).
        var med_leaf: std.ArrayListUnmanaged(u8) = .empty;
        defer med_leaf.deinit(allocator);
        try med_leaf.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x00 }); // i32.load 0
        for (0..18) |k| {
            // `local.get 0; i32.load offset=(k+1)*4; i32.xor` -> 6 bytes x 18 = 108 B + 5 B + 1 B = 114 B
            try med_leaf.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, @intCast((k + 1) * 4), 0x73 });
        }
        try med_leaf.append(allocator, 0x0b);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = med_leaf.items });

        // func 1: ~20 KB caller (`16 KB < len <= 28 KB`) -> MUST inline func 0.
        var mid_caller: std.ArrayListUnmanaged(u8) = .empty;
        defer mid_caller.deinit(allocator);
        for (0..3300) |_| {
            try mid_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x04, 0x1a });
        }
        try mid_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x10, 0x00, 0x0b });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = mid_caller.items });

        // func 2: ~31 KB giant caller (`> 28 KB`) -> must NOT inline >80 B func 0.
        var giant_caller: std.ArrayListUnmanaged(u8) = .empty;
        defer giant_caller.deinit(allocator);
        for (0..5200) |_| {
            try giant_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x04, 0x1a });
        }
        try giant_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x10, 0x00, 0x0b });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = giant_caller.items });

        try mod.exports.append(allocator, .{ .name = "mid_caller", .kind = .func, .var_ = .{ .index = 1 } });
        try mod.exports.append(allocator, .{ .name = "giant_caller", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // func 0 stays alive because giant_caller still calls it, while mid_caller has 0 calls remaining.
        try testing.expectEqual(@as(usize, 3), opt_mod.funcs.items.len);
        const mid_bytes = opt_mod.funcs.items[1].code_bytes;
        var mid_calls: usize = 0;
        var p: usize = 0;
        while (p < mid_bytes.len) {
            const dec = try instr.decode(mid_bytes, &p);
            if (dec.prefix == 0 and (dec.code == 0x10 or dec.code == 0x12)) mid_calls += 1;
            try instr.skipImmediates(dec.shape, mid_bytes, &p);
        }
        try testing.expectEqual(@as(usize, 0), mid_calls);

        const giant_bytes = opt_mod.funcs.items[2].code_bytes;
        var giant_calls: usize = 0;
        p = 0;
        while (p < giant_bytes.len) {
            const dec = try instr.decode(giant_bytes, &p);
            if (dec.prefix == 0 and (dec.code == 0x10 or dec.code == 0x12)) giant_calls += 1;
            try instr.skipImmediates(dec.shape, giant_bytes, &p);
        }
        try testing.expectEqual(@as(usize, 1), giant_calls);
    }

    // 6. Bloat guard: multi-caller red-zone helpers with early returns / `br_table` (e.g. Syscall.finish, popV128)
    //    must NOT inline in `.fast` mode.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: red-zone helper with early return (`has_early_return == true`).
        const eret_rz_code = [_]u8{
            0x23, 0x00, 0x41, 16, 0x6b, 0x22, 0x01, // red-zone fp = sp - 16
            0x20, 0x00, 0x36, 0x02, 0x00, // store p0
            0x02, 0x40, // block
            0x20, 0x00, 0x0d, 0x00, // br_if 0
            0x41, 0x00, 0x0f, // return 0 (early return!)
            0x0b, // end block
            0x20, 0x01, 0x28, 0x02, 0x00, // load fp[0]
            0x41, 0x01, 0x6a, // + 1
            0x0b, // end
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &eret_rz_code };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        const caller_code = [_]u8{ 0x20, 0x00, 0x10, 0x00, 0x20, 0x00, 0x10, 0x00, 0x6a, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        // Early-return multi-caller red-zone helper stays out-of-line (2 funcs).
        try testing.expectEqual(@as(usize, 2), opt_mod.funcs.items.len);
    }
}

test "Optimizer: .fast single-caller medium loop/call_indirect, pre-loop-call helpers, multi-return sret SROA, and deferral guards (#247)" {
    const allocator = testing.allocator;

    // 1. Single-caller medium loop + `call_indirect` + >32 locals (`foldMemArgOffset` shape)
    //    inlines into a ~29 KB caller (`<= 30 KB` initial, `<= 36 KB` projected) in `.fast` mode,
    //    while `.small` mode leaves it untouched.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.tables.append(allocator, .{ .type = .{ .elem_type = .funcref, .limits = .{ .initial = 2 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // type 0: (param i32) -> (result i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: table target for `call_indirect` (exported so kept live).
        const cb_code = [_]u8{ 0x20, 0x00, 0x41, 0x03, 0x6a, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &cb_code });
        var elem_seg: Mod.ElemSegment = .{
            .kind = .active,
            .table_var = .{ .index = 0 },
            .offset_expr_bytes = &[_]u8{ 0x41, 0x00 },
            .elem_type = .funcref,
        };
        try elem_seg.elem_var_indices.append(allocator, .{ .index = 0 });
        try mod.elem_segments.append(allocator, elem_seg);

        // func 1: single-caller medium loop helper with 38 locals (>32), shadow stack, and `call_indirect`.
        var sc_body: std.ArrayListUnmanaged(u8) = .empty;
        defer sc_body.deinit(allocator);
        try sc_body.appendSlice(allocator, &[_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 16, 0x6b, 0x24, 0x00, // sp_save=1, sp -= 16
            0x02, 0x40, // block
            0x03, 0x40, // loop
            0x20, 0x00, 0x45, 0x0d, 0x01, // if p0 == 0 break
            0x20, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, // call_indirect type=0 table=0
            0x21, 38, // local.set 38 (uses local > 32)
            0x20, 0x00, 0x41, 0x01, 0x6b, 0x21, 0x00, // p0 -= 1
            0x0c, 0x00, // br 0
            0x0b, // end loop
            0x0b, // end block
            0x20, 0x01, 0x24, 0x00, // restore sp
            0x20, 38, // return local 38
            0x0b,
        });
        var f1: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = sc_body.items };
        for (0..38) |_| try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);

        // func 2: ~29.4 KB caller (`28 KB < len <= 30 KB`) calling func 1 once.
        var big_caller: std.ArrayListUnmanaged(u8) = .empty;
        defer big_caller.deinit(allocator);
        for (0..4900) |_| {
            try big_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, 0x04, 0x1a });
        }
        try big_caller.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x10, 0x01, 0x0b });
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = big_caller.items });
        try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 2 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_small = try optimize(allocator, wasm, .{ .optimize_mode = .small });
        defer allocator.free(opt_small);
        var mod_small = try reader.readModule(allocator, opt_small);
        defer mod_small.deinit();
        try testing.expectEqual(@as(usize, 3), mod_small.funcs.items.len);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        // func 1 inlined into func 2 and dead-stripped (only cb func 0 and caller remain).
        try testing.expectEqual(@as(usize, 2), mod_fast.funcs.items.len);
    }

    // 2. Multi-caller 0-call, 0-global medium loop `sret` helper (`readSignedMulti__func_394` shape,
    //    >135 ops, early returns, writing wide `i64.store` on error path and narrow `i32.store16`/`i32.store`
    //    on success path) inlined into a multi-return `sret` caller (`readSignedLossySlow__func_163` shape):
    //    scalarizes narrow `u16`/`u32` slots + dead-upper-byte `i64.store`s and strips the entire shadow-stack frame.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // type 0: (param i32, i32) -> ()  (sret callee: sret_ptr, n)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});
        // type 1: (param i32) -> (result i64, i32)  (multi-return caller)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{ .i64, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: ~155-op, 0-call, 0-global loop `sret` helper with early return writing wide `i64.store`
        // at offsets 0, 8, 16 on error and `i64.store@0`, `i32.store@8`, `i32.store16@16` on success.
        var callee_body: std.ArrayListUnmanaged(u8) = .empty;
        defer callee_body.deinit(allocator);
        try callee_body.appendSlice(allocator, &[_]u8{
            0x02, 0x40, // block
            0x03, 0x40, // loop
            0x20, 0x01, 0x41, 0x05, 0x4f, // n >= 5 (ge_u)
            0x04, 0x40, // if
            0x20, 0x00, 0x42, 0x00, 0x37, 0x03, 0x00, // i64.store offset=0
            0x20, 0x00, 0x42, 0x00, 0x37, 0x03, 0x08, // i64.store offset=8 (dead upper 4B)
            0x20, 0x00, 0x42, 0x01, 0x37, 0x03, 0x10, // i64.store offset=16 (err=1, dead upper 6B)
            0x0f, // early return
            0x0b, // end if
            0x20, 0x01, 0x41, 0x01, 0x6b, 0x22, 0x01, // n -= 1
            0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x0b, // end block
        });
        // Pad with non-foldable memory-dependent ops so op_count is ~150 (> 135, <= 200).
        try callee_body.appendSlice(allocator, &[_]u8{ 0x20, 0x01, 0x21, 0x02 });
        for (0..22) |k| {
            try callee_body.appendSlice(allocator, &[_]u8{
                0x20, 0x02, 0x20, 0x01, 0x28, 0x02, @intCast(k * 4), 0x73, 0x21, 0x02, // l2 ^= load(n + k*4)
            });
        }
        try callee_body.appendSlice(allocator, &[_]u8{
            0x20, 0x00, 0x20, 0x02, 0xad, 0x37, 0x03, 0x00, // i64.store offset=0
            0x20, 0x00, 0x20, 0x02, 0x36, 0x02, 0x08, // i32.store offset=8
            0x20, 0x00, 0x41, 0x00, 0x3b, 0x01, 0x10, // i32.store16 offset=16 (err=0)
            0x0f, 0x0b,
        });
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = callee_body.items };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1 & func 2: two exported multi-return `sret` callers (so func 0 is multi-caller).
        // Each allocates a 32-byte shadow-stack frame and has 3 returns with `local.get sp_save; global.set 0`.
        const caller_body = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 32, 0x6b, 0x22, 0x02, 0x24, 0x00, // sp_save=1, fp=2
            0x02, 0x40, // block
            0x20, 0x00, 0x0d, 0x00, // if p0 != 0 skip early return
            0x42, 0x00, 0x41, 0x00, 0x20, 0x01, 0x24, 0x00, 0x0f, // early return 1
            0x0b,
            0x20, 0x02, 0x20, 0x00, 0x10, 0x00, // call sret_callee(fp, p0)
            0x02, 0x40, // block
            0x20, 0x02, 0x2f, 0x01, 0x10, 0x45, 0x0d, 0x00, // if load16_u(fp+16) == 0 skip error return
            0x42, 0x00, 0x41, 0x01, 0x20, 0x01, 0x24, 0x00, 0x0f, // early return 2
            0x0b,
            0x20, 0x02, 0x29, 0x03, 0x00, // i64.load fp+0
            0x20, 0x02, 0x28, 0x02, 0x08, // i32.load fp+8
            0x20, 0x01, 0x24, 0x00, // trailing sp restore
            0x0f, 0x0b,
        };
        for (0..2) |ci| {
            var fc: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &caller_body };
            try fc.local_types.appendSlice(allocator, &.{ .i32, .i32 });
            try mod.funcs.append(allocator, fc);
            try mod.exports.append(allocator, .{
                .name = if (ci == 0) "sret_a" else "sret_b",
                .kind = .func,
                .var_ = .{ .index = @intCast(ci + 1) },
            });
        }

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        // Callee dead-stripped; both multi-return callers have ZERO `global.set 0` left.
        try testing.expectEqual(@as(usize, 2), mod_fast.funcs.items.len);
        for (mod_fast.funcs.items) |cf| {
            var p: usize = 0;
            while (p < cf.code_bytes.len) {
                const dec = try instr.decode(cf.code_bytes, &p);
                try testing.expect(!(dec.prefix == 0 and dec.code == 0x24));
                try instr.skipImmediates(dec.shape, cf.code_bytes, &p);
            }
        }
    }

    // 3. Multi-caller 1-call loop helper (`HashMap.getIndex` shape): a pre-loop call (`has_call_in_loop == false`)
    //    inlines in `.fast` mode, whereas an identical helper with the call inside the loop stays out-of-line.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: non-trivial hash callee (exported so kept live and never inlined into func 1/2).
        var hash_body: std.ArrayListUnmanaged(u8) = .empty;
        defer hash_body.deinit(allocator);
        try hash_body.appendSlice(allocator, &[_]u8{ 0x20, 0x00 });
        for (0..80) |k| {
            try hash_body.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, @intCast(k % 64), 0x73 });
        }
        try hash_body.append(allocator, 0x0b);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = hash_body.items });
        try mod.exports.append(allocator, .{ .name = "big_hash", .kind = .func, .var_ = .{ .index = 0 } });

        // func 1: pre-loop call + linear-probe loop (`HashMap.getIndex` shape).
        const pre_loop_helper = [_]u8{
            0x20, 0x00, 0x10, 0x00, 0x21, 0x01, // h = big_hash(p0) BEFORE loop
            0x02, 0x40, // block
            0x03, 0x40, // loop
            0x20, 0x01, 0x28, 0x02, 0x00, 0x45, 0x0d, 0x01, // if mem[h] == 0 break
            0x20, 0x01, 0x41, 0x04, 0x6a, 0x21, 0x01, // h += 4
            0x0c, 0x00, // br 0
            0x0b, 0x0b,
            0x20, 0x01,
            0x0b,
        };
        var f1: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &pre_loop_helper };
        try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);

        // func 2: in-loop call (`has_call_in_loop == true`) -> must NOT multi-caller inline.
        const in_loop_helper = [_]u8{
            0x20, 0x00, 0x21, 0x01,
            0x02, 0x40, // block
            0x03, 0x40, // loop
            0x20, 0x01, 0x10, 0x00, 0x21, 0x01, // h = big_hash(h) INSIDE loop
            0x20, 0x01, 0x28, 0x02, 0x00, 0x45,
            0x0d, 0x01, 0x0c, 0x00, 0x0b, 0x0b,
            0x20, 0x01, 0x0b,
        };
        var f2: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &in_loop_helper };
        try f2.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f2);

        // func 3: calls both func 1 and func 2 twice (multi-caller).
        const caller_code = [_]u8{
            0x20, 0x00, 0x10, 0x01, 0x20, 0x00, 0x10, 0x01, 0x6a,
            0x20, 0x00, 0x10, 0x02, 0x6a, 0x20, 0x00, 0x10, 0x02,
            0x6a, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &caller_code });
        try mod.exports.append(allocator, .{ .name = "caller", .kind = .func, .var_ = .{ .index = 3 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        // func 1 inlined & stripped; big_hash (0), in_loop_helper (2), and caller (3) remain -> 3 funcs.
        try testing.expectEqual(@as(usize, 3), mod_fast.funcs.items.len);
    }

    // 4. Small multi-caller bloat guard + index-order deferral (`invalidateLocal` calling >600 B
    //    single-caller `fetchSwapRemove` where `caller_idx < callee_idx`): large single-caller callee
    //    must NOT bloat the small multi-caller helper, and the small helper must inline into its callers.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0 (lower index than func 1!): small multi-caller loop helper calling func 1 (>600 B single-caller)
        // and func 2 (tiny 0-call leaf).
        const small_multi_code = [_]u8{
            0x02, 0x40,
            0x20, 0x00,
            0x0d, 0x00,
            0x41, 0x00, 0x0f, // early return fast path
            0x0b,
            0x20, 0x00, 0x10, 0x01, 0x21, 0x01, // call large single-caller func 1
            0x02, 0x40, 0x03, 0x40, 0x20, 0x01,
            0x45, 0x0d, 0x01,
            0x20, 0x01, 0x10, 0x02, 0x21, 0x01, // call tiny leaf func 2
            0x0c, 0x00, 0x0b, 0x0b, 0x20, 0x01,
            0x0b,
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &small_multi_code };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1 (higher index!): ~700 B single-caller cold callee (`fetchSwapRemove` shape).
        var cold_sc: std.ArrayListUnmanaged(u8) = .empty;
        defer cold_sc.deinit(allocator);
        try cold_sc.appendSlice(allocator, &[_]u8{ 0x20, 0x00 });
        for (0..115) |k| {
            try cold_sc.appendSlice(allocator, &[_]u8{ 0x20, 0x00, 0x28, 0x02, @intCast((k % 30) * 4), 0x73 });
        }
        try cold_sc.append(allocator, 0x0b);
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = cold_sc.items });

        // func 2: tiny 0-call leaf.
        const tiny_leaf = [_]u8{ 0x20, 0x00, 0x41, 0x01, 0x6b, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &tiny_leaf });

        // func 3: exported caller calling func 0 twice.
        const outer_caller = [_]u8{ 0x20, 0x00, 0x10, 0x00, 0x20, 0x00, 0x10, 0x00, 0x6a, 0x0b };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &outer_caller });
        try mod.exports.append(allocator, .{ .name = "outer", .kind = .func, .var_ = .{ .index = 3 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        // func 2 inlined into func 0, func 0 inlined into func 3 (leaving cold_sc + outer = 2 funcs).
        try testing.expectEqual(@as(usize, 2), mod_fast.funcs.items.len);
    }

    // 5. Dead-upper-byte wide-store negative safety check in `scalarizeShadowStackSlots`:
    //    when upper bytes `[4..8)` of an `i64.store offset=0` ARE read via `i32.load offset=4`,
    //    the wide store must NOT be narrowed to only `[0..4)`.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i64}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // Stores i64 at fp+0, then reads BOTH lo (`i32.load fp+0`) and hi (`i32.load fp+4`).
        const overlap_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 16, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x37, 0x03, 0x00, // i64.store fp+0
            0x20, 0x02, 0x28, 0x02, 0x00, // i32.load fp+0
            0x20, 0x02, 0x28, 0x02, 0x04, // i32.load fp+4 (reads upper bytes!)
            0x6a, // i32.add
            0x20,
            0x01,
            0x24,
            0x00,
            0x0f,
            0x0b,
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &overlap_code };
        try f0.local_types.appendSlice(allocator, &.{ .i32, .i32 });
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "split_i64", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        // Either forwardAndEliminateMemoryOps extracts hi via shift or shadow stack stays intact —
        // verify no invalid/dropped hi load by checking `i64.shr_u` (0x88) or `i32.load` (0x28) survives.
        var has_hi_extract_or_load = false;
        var p: usize = 0;
        const cb = mod_fast.funcs.items[0].code_bytes;
        while (p < cb.len) {
            const dec = try instr.decode(cb, &p);
            if (dec.prefix == 0 and (dec.code == 0x88 or dec.code == 0x28)) has_hi_extract_or_load = true;
            try instr.skipImmediates(dec.shape, cb, &p);
        }
        try testing.expect(has_hi_extract_or_load);
    }

    // 6. Multi-byte s33 block type + multivalue `!depth0_stack_exact` + `uses_global_set` + `has_early_return`:
    //    inlines into a normal shadow-stack caller in `.fast` mode, while still blocked on a red-zone caller.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // Add 65 dummy types so type index 65 requires a 2-byte s33 LEB128 block type (`0xc1, 0x00`).
        for (0..65) |_| {
            try mod.module_types.append(allocator, .{ .func_type = .{
                .params = try allocator.dupe(types.ValType, &.{.i32}),
                .results = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            } });
            try mod.type_meta.append(allocator, .{});
        }
        // type 65: () -> (i32, i32) for `block (type 65)`
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = &.{},
            .results = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: single-caller multivalue callee with 2-byte s33 `block (type 65)` and shadow stack.
        const mv_s33_callee = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 16, 0x6b, 0x24, 0x00, // sp_save=1, sp -= 16
            0x02, 0xc1, 0x00, // block (type 65) -> (result i32, i32), 2-byte s33 LEB128!
            0x20, 0x00, 0x41, 0x01, 0x6a, // p0 + 1
            0x20, 0x00, 0x41, 0x02, 0x6a, // p0 + 2
            0x0b, // end block
            0x20, 0x01, 0x24, 0x00, // restore sp
            0x0b, // end func
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &mv_s33_callee };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);

        // func 1: normal shadow-stack caller -> MUST inline func 0.
        const norm_caller = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 16, 0x6b, 0x24, 0x00,
            0x20, 0x00, 0x10, 0x00, // call func 0
            0x20, 0x01, 0x24, 0x00,
            0x0b,
        };
        var f1: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &norm_caller };
        try f1.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f1);
        try mod.exports.append(allocator, .{ .name = "norm_caller", .kind = .func, .var_ = .{ .index = 1 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);

        const opt_fast = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt_fast);
        var mod_fast = try reader.readModule(allocator, opt_fast);
        defer mod_fast.deinit();
        try testing.expectEqual(@as(usize, 1), mod_fast.funcs.items.len);
    }
}

test "Optimizer: defer/constant-exit tail merging, chained try jump-threading, untee'd load forwarding, and read-only stack-copy call elision (#248)" {
    const allocator = testing.allocator;

    // 1. Multi-exit shadow-stack function with 1 pre-defer early return + 6 post-defer
    //    constant error returns (5x `(0, 160)` via chained `try` + 1x `(0, 159)`):
    //    verifies `defer` store hoisting (6 stores -> 1), pre-defer return bypassing `@defer`,
    //    shared constant-error wrapper block, post-outline `cond_br` folding + comparison inversion,
    //    and straight-line untee'd duplicate load forwarding (`i32.load 4` x2 -> 1).
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // type 0: (param i32, i32) -> (result i32, i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
        } });
        try mod.type_meta.append(allocator, .{});

        // locals: 0=env, 1=saved_label, 2=sp_save, 3=fp, 4=err_inner, 5=err_outer, 6=val
        var code: std.ArrayListUnmanaged(u8) = .empty;
        defer code.deinit(allocator);
        // Shadow-stack prologue (64 bytes; SLEB128 +64 = 0xc0, 0x00)
        try code.appendSlice(allocator, &[_]u8{
            0x23, 0x00, 0x22, 0x02, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x03, 0x24, 0x00,
            // Pre-defer early return (must NOT run `defer` store!)
            0x02, 0x40, // block
            0x20, 0x01, 0x0d, 0x00, // local.get 1; br_if 0
            0x41, 0x00, 0x41, 0xa8, 0x01, // i32.const 0; i32.const 168
            0x20, 0x02, 0x24, 0x00, 0x0f, // restore sp; return
            0x0b, // end
        });
        // 5 chained `try` checks sharing `defer env[16] = saved_label` + `(0, 160)` (0xa0, 0x01),
        // with duplicate untee'd `local.get 0; i32.load 4` on the first check.
        for (0..5) |arm| {
            try code.appendSlice(allocator, &[_]u8{
                // Outer void block (popI32 shape)
                0x02, 0x40,
                // Inner void block (pop shape)
                0x02, 0x40,
                0x02, 0x40,
                0x20, 0x00, 0x28, 0x02, 0x04, // local.get 0; i32.load offset=4
                0x20, 0x01, 0x49, // i32.lt_u (inverts to i32.ge_u 0x4f after cond_br fold!)
                0x0d, 0x00, // br_if 0
                0x41, 0xa0, 0x01, 0x21, 0x04, // i32.const 160; local.set 4
                0x0c, 0x01, // br 1
                0x0b, // end
                // Duplicate untee'd load of offset=4 (no intervening store!):
                0x20, 0x00, 0x28, 0x02, 0x04, 0x21, 0x06, // local.get 0; i32.load 4; local.set 6
                0x41, 0x00, 0x21, 0x04, // i32.const 0; local.set 4
                0x0c, 0x00, // br 0
                0x0b, // end inner
                // Inner guard
                0x02,
                0x40,
                0x20,
                0x04,
                0x45,
                0x0d,
                0x00,
                0x20,
                0x04,
                0x21,
                0x05,
                0x0c,
                0x01,
                0x0b,
                0x41,
                0x00,
                0x21,
                0x05,
                0x0c,
                0x00,
                0x0b, // end outer
                // Outer guard with defer store `env[16] = saved_label`
                0x02,
                0x40,
                0x20,
                0x05,
                0x45,
                0x0d,
                0x00,
                0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x10, // env.store16 = saved_label
                0x41, 0x00, 0x20, 0x05, 0x20, 0x02, 0x24,
                0x00, 0x0f, 0x0b,
            });
            // Intervening store to break load forwarding between arms and keep `fp` live
            try code.appendSlice(allocator, &[_]u8{
                0x20, 0x03, 0x20, 0x06, 0x41, @intCast(arm + 1), 0x6a, 0x36, 0x02, 0x00,
            });
        }
        // Value-block `block (result i32)` + `local.set` + `try` guard (pushI32 shape) with error 159
        try code.appendSlice(allocator, &[_]u8{
            0x02, 0x7f, // redundant outer wrapper
            0x02, 0x7f, // inner push()
            0x02, 0x40,
            0x20, 0x00, 0x28, 0x02, 0x08, // load 8
            0x20, 0x01, 0x49, // i32.lt_u
            0x0d, 0x00, // br_if 0
            0x41, 0x9f, 0x01, 0x0c, 0x01, // i32.const 159; br 1
            0x0b, 0x41, 0x00, 0x0c, 0x00,
            0x0b, 0x0c, 0x00, 0x0b, 0x21,
            0x05, 0x02, 0x40, 0x20, 0x05,
            0x45, 0x0d, 0x00,
            0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x10, // defer store
            0x41, 0x00, 0x20, 0x05, 0x20, 0x02, 0x24,
            0x00, 0x0f, 0x0b,
            // Normal exit with `defer` store
            0x20, 0x00, 0x20, 0x01,
            0x36, 0x02, 0x10, 0x20, 0x03, 0x28, 0x02,
            0x00, 0x21, 0x06, 0x20, 0x06, 0x41, 0x00,
            0x20, 0x02, 0x24, 0x00, 0x0f, 0x0b,
        });

        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = code.items };
        for (0..5) |_| try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "switch_defer", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const opt_bytes = opt_mod.funcs.items[0].code_bytes;
        var store16_cnt: usize = 0;
        var load4_cnt: usize = 0;
        var const160_cnt: usize = 0;
        var has_ge_u = false;
        var p: usize = 0;
        while (p < opt_bytes.len) {
            const dec = try instr.decode(opt_bytes, &p);
            if (dec.prefix == 0 and dec.code == 0x36) {
                var mp = p;
                _ = try readU32(opt_bytes, &mp);
                const off = try readU64(opt_bytes, &mp);
                if (off == 16) store16_cnt += 1;
            } else if (dec.prefix == 0 and dec.code == 0x28) {
                var mp = p;
                _ = try readU32(opt_bytes, &mp);
                const off = try readU64(opt_bytes, &mp);
                if (off == 4) load4_cnt += 1;
            } else if (dec.prefix == 0 and dec.code == 0x41) {
                var mp = p;
                const c = try readS32(opt_bytes, &mp);
                if (c == 160) const160_cnt += 1;
            } else if (dec.prefix == 0 and dec.code == 0x4f) {
                has_ge_u = true;
            }
            try instr.skipImmediates(dec.shape, opt_bytes, &p);
        }
        // All 7 duplicated `defer` stores (`offset=16`) merged into 1!
        try testing.expectEqual(@as(usize, 1), store16_cnt);
        // All 5 duplicated `(0, 160)` error pushes merged into 1 shared constant-error block!
        try testing.expectEqual(@as(usize, 1), const160_cnt);
        // All 10 duplicate `i32.load 4` loads collapsed to 1 via untee'd load forwarding + non-aliasing `fp` stores!
        try testing.expectEqual(@as(usize, 1), load4_cnt);
        // `i32.lt_u` inside pushI32's folded cond_br inverted to `i32.ge_u` (0x4d)!
        try testing.expect(has_ge_u);
    }

    // 2. `local.tee X; drop` folds to `local.set X`, and non-exact-stack trailing `br 0` is preserved.
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: `local.get 0; i32.const 1; i32.add; local.tee 1; drop; block { i32.const 99; br 0 }; local.get 1`
        const code = [_]u8{
            0x20, 0x00, 0x41, 0x01, 0x6a,
            0x22, 0x01, 0x1a, // local.tee 1; drop -> local.set 1
            0x02, 0x40, 0x41, 0x63, 0x0c, 0x00, 0x0b, // non-exact stack trailing br 0 (must keep!)
            0x20, 0x01, 0x0b,
        };
        var f0: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &code };
        try f0.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f0);
        try mod.exports.append(allocator, .{ .name = "tee_drop_and_br0", .kind = .func, .var_ = .{ .index = 0 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const opt_bytes = opt_mod.funcs.items[0].code_bytes;
        var has_drop = false;
        var has_br = false;
        var p: usize = 0;
        while (p < opt_bytes.len) {
            const dec = try instr.decode(opt_bytes, &p);
            if (dec.prefix == 0 and dec.code == 0x1a) has_drop = true;
            if (dec.prefix == 0 and dec.code == 0x0c) has_br = true;
            try instr.skipImmediates(dec.shape, opt_bytes, &p);
        }
        try testing.expect(!has_drop);
        try testing.expect(has_br);
    }

    // 3. `eliminateReadOnlyStackCopyCalls`:
    //    - Positive: eliminates dead 32-byte `memory.copy(fp+0, src, 32)` before read-only callee
    //      inside a loop alongside a bounded `fp`-receiving helper (`fp + 32`).
    //    - Negative A: preserves `memory.copy` before a mutating callee (contains `i32.store`).
    //    - Negative B: preserves `memory.copy` when `fp + 0` is read after the read-only call.
    //    - Negative C: preserves `memory.copy` when callee reads past `copy_len` (`offset=32` > 32).
    {
        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        // type 0: (i32) -> (i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        // type 1: (i32) -> ()
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // Build non-inlinable (>450 B, exported, with `br_table`) callees so calls remain direct:
        // func 0: read-only callee reading only within `[0, 20)` (`offset=0` and `offset=16`).
        const ro_code = [_]u8{
            0x02, 0x7f, // block (result i32)
            0x02, 0x40, // block
            0x20, 0x00, 0x28, 0x02, 0x10, // local.get 0; i32.load offset=16
            0x0e, 0x01, 0x00, 0x00, // br_table 0 0 (prevents inlining)
            0x0b, // end
            0x20, 0x00, 0x28, 0x02, 0x00, // local.get 0; i32.load offset=0
            0x0b, // end
            0x0b, // end func
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &ro_code });

        // func 1: mutating callee (writes memory) -> must NOT elide `memory.copy`!
        const mut_code = [_]u8{
            0x02, 0x7f,
            0x02, 0x40,
            0x41, 0x00, 0x41, 0x01, 0x36, 0x02, 0x00, // mem[0] = 1
            0x20, 0x00, 0x28, 0x02, 0x10, 0x0e, 0x01,
            0x00, 0x00, 0x0b, 0x20, 0x00, 0x28, 0x02,
            0x00, 0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &mut_code });

        // func 2: read-only callee reading past `copy_len = 32` (`offset=32`) -> must NOT elide!
        const oob_code = [_]u8{
            0x02, 0x7f,
            0x02, 0x40,
            0x20, 0x00, 0x28, 0x02, 0x20, // i32.load offset=32 (> copy_len 32!)
            0x0e, 0x01, 0x00, 0x00, 0x0b,
            0x20, 0x00, 0x28, 0x02, 0x00,
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &oob_code });

        // func 3: bounded helper taking `fp + 32` (reads/writes only `[0, 4)` -> `fp + [32, 36)`).
        const bounded_code = [_]u8{
            0x02, 0x40,
            0x20, 0x00,
            0x20, 0x00,
            0x28, 0x02,
            0x00, 0x41,
            0x01, 0x6a,
            0x36, 0x02,
            0x00, 0x20,
            0x00, 0x28,
            0x02, 0x00,
            0x0e, 0x01,
            0x00, 0x00,
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &bounded_code });

        // func 4 (positive): loop with `memory.copy(fp+0, p0, 32); call $ro(fp+0)` + `call $bounded(fp+32)`.
        const pos_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00, // sp_save=1, fp=2, frame=64
            0x03, 0x40, // loop
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, // memory.copy(fp, p0, 32)
            0x20, 0x02, 0x10, 0x00, 0x21, 0x03, // local.set 3 = call ro(fp)
            0x20, 0x02, 0x41, 0x20, 0x6a, 0x10, 0x03, // call bounded(fp + 32)
            0x20, 0x03, 0x0d, 0x00, // br_if 0
            0x0b, // end loop
            0x20,
            0x03,
            0x20,
            0x01,
            0x24,
            0x00,
            0x0f,
            0x0b,
        };
        var f4: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &pos_code };
        for (0..3) |_| try f4.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f4);

        // func 5 (neg A): calls mutating func 1 -> MUST keep `memory.copy`!
        const neg_mut_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x01, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var f5: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_mut_code };
        for (0..3) |_| try f5.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f5);

        // func 6 (neg B): reads `fp + 0` AFTER `call $ro(fp)` -> MUST keep `memory.copy`!
        const neg_live_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x00, 0x21, 0x03,
            0x20, 0x02, 0x28, 0x02, 0x00, 0x20, 0x03, 0x6a, // load fp+0 + res!
            0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00,
            0x0f, 0x0b,
        };
        var f6: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_live_code };
        for (0..3) |_| try f6.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f6);

        // func 7 (neg C): calls func 2 reading offset=32 (> copy_len=32) -> MUST keep `memory.copy`!
        const neg_oob_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x02, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var f7: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_oob_code };
        for (0..3) |_| try f7.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, f7);

        try mod.exports.append(allocator, .{ .name = "ro", .kind = .func, .var_ = .{ .index = 0 } });
        try mod.exports.append(allocator, .{ .name = "mut", .kind = .func, .var_ = .{ .index = 1 } });
        try mod.exports.append(allocator, .{ .name = "oob", .kind = .func, .var_ = .{ .index = 2 } });
        try mod.exports.append(allocator, .{ .name = "bounded", .kind = .func, .var_ = .{ .index = 3 } });
        try mod.exports.append(allocator, .{ .name = "pos", .kind = .func, .var_ = .{ .index = 4 } });
        try mod.exports.append(allocator, .{ .name = "neg_mut", .kind = .func, .var_ = .{ .index = 5 } });
        try mod.exports.append(allocator, .{ .name = "neg_live", .kind = .func, .var_ = .{ .index = 6 } });
        try mod.exports.append(allocator, .{ .name = "neg_oob", .kind = .func, .var_ = .{ .index = 7 } });

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const hasMemCopy = struct {
            fn check(bytes: []const u8) bool {
                return std.mem.indexOf(u8, bytes, &.{ 0xfc, 0x0a, 0x00, 0x00 }) != null;
            }
        }.check;

        try testing.expect(!hasMemCopy(opt_mod.funcs.items[4].code_bytes));
        try testing.expect(hasMemCopy(opt_mod.funcs.items[5].code_bytes));
        try testing.expect(hasMemCopy(opt_mod.funcs.items[6].code_bytes));
        try testing.expect(hasMemCopy(opt_mod.funcs.items[7].code_bytes));
    }

    // 4. Adversarial soundness regressions for `eliminateReadOnlyStackCopyCalls`:
    //    - Neg D: read-only callee compares pointer identity (`param == 0`).
    //    - Neg E: read-only callee reads memory via `global.get 0` (non-param base).
    //    - Neg F: caller reads `global.get 0` inside frame body.
    //    - Neg G: conditional callee may-write must not kill liveness before later `fp+0` load.
    //    - Neg H: forward-sticky alias escape (`a = fp; ...; call ro(fp); global.set 1, a`).
    //    - Neg I: multi-hop alias+offset escape (`a = fp; b = a + 4; ...; global.set 1, b`).
    //    - Neg J: intervening load in another call argument before `call ro2`.
    //    - Overflow guard on `fpMarkRead` / `fpMarkWrite` / `fpIsRangeDead` near `maxInt(u64)`.
    {
        var live = fpBitsZero();
        fpMarkWrite(&live, std.math.maxInt(u64) - 1, 8);
        try testing.expect(!fpIsRangeDead(live, std.math.maxInt(u64) - 1, 8));
        fpMarkRead(&live, std.math.maxInt(u64) - 1, 8);
        try testing.expect(fpBitsEql(live, fpBitsAll()));

        var mod = Mod.Module.init(allocator);
        defer mod.deinit();

        try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
        // global 0: __stack_pointer; global 1: escape sink
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.globals.append(allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &[_]u8{ 0x41, 0x00 },
        });
        // type 0: (i32) -> (i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{.i32}),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        // type 1: (i32, i32) -> (i32)
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = try allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(allocator, .{});
        // type 2: (i32, i32) -> ()
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, &.{ .i32, .i32 }),
            .results = &.{},
        } });
        try mod.type_meta.append(allocator, .{});

        // func 0: pure read-only callee (`[0, 20)`).
        const ro_code = [_]u8{
            0x02, 0x7f, 0x02, 0x40,
            0x20, 0x00, 0x28, 0x02,
            0x10, 0x0e, 0x01, 0x00,
            0x00, 0x0b, 0x20, 0x00,
            0x28, 0x02, 0x00, 0x0b,
            0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &ro_code });

        // func 1: read-only callee inspecting pointer identity (`local.get 0; i32.eqz`).
        const ptr_cmp_code = [_]u8{
            0x02, 0x7f, 0x02, 0x40,
            0x20, 0x00, 0x28, 0x02,
            0x00, 0x0e, 0x01, 0x00,
            0x00, 0x0b,
            0x20, 0x00, 0x45, // local.get 0; i32.eqz
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &ptr_cmp_code });

        // func 2: read-only callee also reading memory via `global.get 0`.
        const other_load_code = [_]u8{
            0x02, 0x7f, 0x02, 0x40,
            0x20, 0x00, 0x28, 0x02,
            0x00, 0x0e, 0x01, 0x00,
            0x00, 0x0b,
            0x23, 0x00, 0x28, 0x02, 0x00, // global.get 0; i32.load
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &other_load_code });

        // func 3: conditional may-write callee `if (p1) *(p0) = 0`.
        const cond_write_code = [_]u8{
            0x02, 0x40,
            0x20, 0x01,
            0x0e, 0x01,
            0x00, 0x00,
            0x0b,
            0x20, 0x01, 0x04, 0x40, // if (p1)
            0x20, 0x00, 0x41, 0x00, 0x36, 0x02, 0x00, // *p0 = 0
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 2 } }, .code_bytes = &cond_write_code });

        // func 4: 2-arg read-only callee `(extra, ptr) -> i32`.
        const ro2_code = [_]u8{
            0x02, 0x7f, 0x02, 0x40,
            0x20, 0x01, 0x28, 0x02,
            0x00, 0x0e, 0x01, 0x00,
            0x00, 0x0b, 0x20, 0x01,
            0x28, 0x02, 0x00, 0x20,
            0x00, 0x6a, 0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &ro2_code });

        // func 5 (Neg D): calls ptr_cmp (func 1).
        const neg_d_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x01, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var fd: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_d_code };
        for (0..3) |_| try fd.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fd);

        // func 6 (Neg E): calls other_load (func 2).
        const neg_e_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x02, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var fe: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_e_code };
        for (0..3) |_| try fe.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fe);

        // func 7 (Neg F): caller reads `global.get 0; i32.load` after `call ro(fp)`.
        const neg_f_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x00, 0x21, 0x03, 0x23, 0x00, 0x28, 0x02, 0x00, 0x20, 0x03, 0x6a,
            0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var ff: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_f_code };
        for (0..3) |_| try ff.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, ff);

        // func 8 (Neg G): `call cond_write(fp, p1)` between `call ro(fp)` and `load(fp+0)`.
        const neg_g_code = [_]u8{
            0x23, 0x00, 0x22, 0x02, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x03, 0x24, 0x00, // sp_save=2, fp=3
            0x20, 0x03, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x03,
            0x10, 0x00, 0x21, 0x04,
            0x20, 0x03, 0x20, 0x01, 0x10, 0x03, // call cond_write(fp, p1)
            0x20, 0x03, 0x28, 0x02, 0x00, 0x20, 0x04, 0x6a, 0x21, 0x04, // load fp+0 + res
            0x20, 0x04, 0x20, 0x02, 0x24, 0x00, 0x0f, 0x0b,
        };
        var fg: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &neg_g_code };
        for (0..3) |_| try fg.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fg);

        // func 9 (Neg H): forward-sticky alias escape (`a = fp; copy; call ro(fp); global.set 1, a`).
        const neg_h_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x21, 0x04, // local 4 = fp
            0x20, 0x02, 0x20, 0x00,
            0x41, 0x20, 0xfc, 0x0a,
            0x00, 0x00, 0x20, 0x02,
            0x10, 0x00, 0x21, 0x03,
            0x20, 0x04, 0x24, 0x01, // global.set 1 = local 4 (escapes fp after ro!)
            0x20, 0x03, 0x20, 0x01,
            0x24, 0x00, 0x0f, 0x0b,
        };
        var fh: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_h_code };
        for (0..4) |_| try fh.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fh);

        // func 10 (Neg I): multi-hop alias+offset escape (`a = fp; b = a + 4; copy; call ro(fp); global.set 1, b`).
        const neg_i_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x21, 0x04, // local 4 = fp
            0x20, 0x04, 0x41, 0x04, 0x6a, 0x21, 0x05, // local 5 = local 4 + 4
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc,
            0x0a, 0x00, 0x00, 0x20, 0x02, 0x10, 0x00,
            0x21, 0x03,
            0x20, 0x05, 0x24, 0x01, // global.set 1 = local 5
            0x20, 0x03, 0x20, 0x01,
            0x24, 0x00, 0x0f, 0x0b,
        };
        var fi: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_i_code };
        for (0..5) |_| try fi.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fi);

        // func 11 (Neg J): intervening load in another argument (`memory.copy; load(p1); fp; call ro2`).
        const neg_j_code = [_]u8{
            0x23, 0x00, 0x22, 0x02, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x03, 0x24, 0x00, // sp_save=2, fp=3
            0x20, 0x03, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00,
            0x20, 0x01, 0x28, 0x02, 0x00, // load(p1) could alias fp!
            0x20, 0x03, 0x10, 0x04, 0x21,
            0x04, 0x20, 0x04, 0x20, 0x02,
            0x24, 0x00, 0x0f, 0x0b,
        };
        var fj: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 1 } }, .code_bytes = &neg_j_code };
        for (0..3) |_| try fj.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fj);

        // func 12: read-only callee reading memory via SIMD lane load (`v128.load32_lane`).
        const simd_lane_load_code = [_]u8{
            0x02, 0x7f, 0x02, 0x40,
            0x20, 0x00, 0x28, 0x02,
            0x00, 0x0e, 0x01, 0x00,
            0x00, 0x0b,
            0x23, 0x00, // global.get 0 (addr)
            0xfd, 0x0c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const 0
            0xfd, 0x56, 0x02, 0x00, 0x00, // v128.load32_lane align=2 offset=0 lane=0
            0xfd, 0x1b, 0x00, // i32x4.extract_lane 0
            0x0b, 0x0b,
        };
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &simd_lane_load_code });

        // func 13 (Neg K): calls simd_lane_load (func 12).
        const neg_k_code = [_]u8{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00,
            0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, 0x20, 0x02,
            0x10, 0x0c, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b,
        };
        var fk: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = &neg_k_code };
        for (0..3) |_| try fk.local_types.append(allocator, .i32);
        try mod.funcs.append(allocator, fk);

        for (0..14) |fidx| {
            const exp_names = [_][]const u8{
                "ro",    "ptr_cmp", "other_load", "cond_write", "ro2",
                "neg_d", "neg_e",   "neg_f",      "neg_g",      "neg_h",
                "neg_i", "neg_j",   "simd_lane",  "neg_k",
            };
            try mod.exports.append(allocator, .{ .name = exp_names[fidx], .kind = .func, .var_ = .{ .index = @intCast(fidx) } });
        }

        const wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(wasm);
        const opt = try optimize(allocator, wasm, .{ .optimize_mode = .fast });
        defer allocator.free(opt);
        var opt_mod = try reader.readModule(allocator, opt);
        defer opt_mod.deinit();

        const hasMemCopy = struct {
            fn check(bytes: []const u8) bool {
                return std.mem.indexOf(u8, bytes, &.{ 0xfc, 0x0a, 0x00, 0x00 }) != null;
            }
        }.check;

        for (5..12) |fidx| {
            try testing.expect(hasMemCopy(opt_mod.funcs.items[fidx].code_bytes));
        }
        try testing.expect(hasMemCopy(opt_mod.funcs.items[13].code_bytes));
    }
}

/// Appends the opcode of each load, store and copy, plus 256 for each loop that it is in.
fn appendMemoryAccesses(
    allocator: std.mem.Allocator,
    list: []const Instr,
    loop_depth: u16,
    accesses: *std.ArrayListUnmanaged(u16),
) std.mem.Allocator.Error!void {
    for (list) |inst| switch (inst) {
        .block => |b| try appendMemoryAccesses(allocator, b.body.items, loop_depth, accesses),
        .loop => |lp| try appendMemoryAccesses(allocator, lp.body.items, loop_depth + 1, accesses),
        .if_ => |i| {
            try appendMemoryAccesses(allocator, i.then_body.items, loop_depth, accesses);
            try appendMemoryAccesses(allocator, i.else_body.items, loop_depth, accesses);
        },
        .raw => |raw| switch (raw[0]) {
            0x28...0x3e, 0xfc => try accesses.append(allocator, raw[0] + 256 * loop_depth),
            else => {},
        },
        else => {},
    };
}

test "Optimizer: loads and stores of shared memory stay as they are" {
    // Calls `func 0` with a copy of what the parameter points to.
    const call_with_copy = [_]u8{
        0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00, // sp_save = 1, fp = 2
        0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, // memory.copy(fp, p, 32)
        0x20, 0x02, 0x10, 0x00, 0x21, 0x03, // local 3 = call 0 (fp)
        0x20, 0x03, 0x20, 0x01, 0x24, 0x00,
        0x0f, 0x0b,
    };
    const cases = [_][]const u8{
        // func 0: two loads from the parameter
        &.{
            0x02, 0x7f, 0x02, 0x40, 0x20, 0x00, 0x28, 0x02, 0x10, 0x0e, 0x01, 0x00, 0x00, 0x0b,
            0x20, 0x00, 0x28, 0x02, 0x00, 0x0b, 0x0b,
        },
        // `while (*p == 0) {}`, for `hoistLoopInvariantCode`
        &.{ 0x03, 0x40, 0x20, 0x00, 0x28, 0x02, 0x00, 0x45, 0x0d, 0x00, 0x0b, 0x41, 0x00, 0x0b },
        // `*p + *p`, for `forwardAndEliminateMemoryOps`
        &.{ 0x20, 0x00, 0x28, 0x02, 0x00, 0x20, 0x00, 0x28, 0x02, 0x00, 0x6a, 0x0b },
        // `*p = 1; *p = 2`, for the same
        &.{ 0x20, 0x00, 0x41, 0x01, 0x36, 0x02, 0x00, 0x20, 0x00, 0x41, 0x02, 0x36, 0x02, 0x00, 0x41, 0x00, 0x0b },
        // `p[0] = 1; p[1] = 2`, for `coalesceConstantStores`
        &.{ 0x20, 0x00, 0x41, 0x01, 0x36, 0x02, 0x00, 0x20, 0x00, 0x41, 0x02, 0x36, 0x02, 0x04, 0x41, 0x00, 0x0b },
        // `copy = *p; copy.a + copy.a`, for `eliminateLeafStackCopy`
        &.{
            0x23, 0x00, 0x41, 0x10, 0x6b, 0x22, 0x01, 0x20, 0x00, 0x41, 0x10, 0xfc, 0x0a, 0x00, 0x00,
            0x20, 0x01, 0x28, 0x02, 0x00, 0x20, 0x01, 0x28, 0x02, 0x00, 0x6a, 0x0b,
        },
        // The same in a function that changes the stack pointer, for `forwardDeadStackCopyLoads`
        &.{
            0x23, 0x00, 0x41, 0x20, 0x6b, 0x22, 0x01, 0x24, 0x00,
            0x20, 0x01, 0x41, 0x10, 0x6a, 0x20, 0x00, 0x41, 0x10,
            0xfc, 0x0a, 0x00, 0x00, 0x20, 0x01, 0x28, 0x02, 0x10,
            0x20, 0x01, 0x28, 0x02, 0x10, 0x6a, 0x20, 0x01, 0x41,
            0x20, 0x6a, 0x24, 0x00, 0x0f, 0x0b,
        },
        // `int x = 1; while (x) {}` with `x` on the stack, for `scalarizeShadowStackSlots`
        &.{
            0x23, 0x00, 0x41, 0x10, 0x6b, 0x22, 0x01, 0x24, 0x00, 0x20, 0x01, 0x41, 0x01, 0x36, 0x02, 0x08,
            0x03, 0x40, 0x20, 0x01, 0x28, 0x02, 0x08, 0x0d, 0x00, 0x0b, 0x20, 0x01, 0x41, 0x10, 0x6a, 0x24,
            0x00, 0x41, 0x00, 0x0b,
        },
        // `eliminateReadOnlyStackCopyCalls`
        &call_with_copy,
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]bool{ false, true }) |shared| {
        var mod = Mod.Module.init(testing.allocator);
        defer mod.deinit();
        try mod.memories.append(testing.allocator, .{ .type = .{
            .limits = .{ .initial = 1, .max = 1, .has_max = true, .is_shared = shared },
        } });
        try mod.globals.append(testing.allocator, .{
            .type = .{ .val_type = .i32, .mutability = .mutable },
            .init_expr_bytes = &.{ 0x41, 0x80, 0x80, 0x04 },
        });
        try mod.module_types.append(testing.allocator, .{ .func_type = .{
            .params = try testing.allocator.dupe(types.ValType, &.{.i32}),
            .results = try testing.allocator.dupe(types.ValType, &.{.i32}),
        } });
        try mod.type_meta.append(testing.allocator, .{});
        for (cases, 0..) |code, i| {
            var func: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = code };
            try func.local_types.appendNTimes(testing.allocator, .i32, 3);
            try mod.funcs.append(testing.allocator, func);
            try mod.exports.append(testing.allocator, .{
                .name = &.{'a' + @as(u8, @intCast(i))},
                .kind = .func,
                .var_ = .{ .index = @intCast(i) },
            });
        }

        const wasm = try writer.writeModule(testing.allocator, &mod);
        defer testing.allocator.free(wasm);
        const optimized = try optimize(testing.allocator, wasm, .{ .optimize_mode = .fast });
        defer testing.allocator.free(optimized);
        var optimized_mod = try reader.readModule(testing.allocator, optimized);
        defer optimized_mod.deinit();

        for (mod.funcs.items[1..], optimized_mod.funcs.items[1..], 1..) |*before, *after, i| {
            var expected: std.ArrayListUnmanaged(u16) = .empty;
            try appendMemoryAccesses(arena, (try parseFuncBody(arena, before)).items, 0, &expected);
            var actual: std.ArrayListUnmanaged(u16) = .empty;
            try appendMemoryAccesses(arena, (try parseFuncBody(arena, after)).items, 0, &actual);

            // Inlining adds the two loads of `func 0` to the last function.
            if (i == cases.len - 1) try expected.appendSlice(arena, &.{ 0x28, 0x28 });
            // Without shared memory, each function shows that its pass does something.
            const unchanged = std.mem.eql(u16, expected.items, actual.items);
            testing.expectEqual(shared, unchanged) catch |err| {
                std.debug.print("function {d}, shared {}\n", .{ i, shared });
                return err;
            };
        }
    }
}

test "Optimizer: several functions at once give the same module as one after the other" {
    const allocator = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();
    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &.{ 0x41, 0x80, 0x80, 0x04 },
    });
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    const group_count = 50;
    const group_len = 5;
    for (0..group_count) |group| {
        const first: u32 = @intCast(group * group_len);
        const zero = first;
        const one = first + 1;
        const read_only_later = first + 2;

        var codes: [group_len]std.ArrayListUnmanaged(u8) = @splat(.empty);
        // Gets inlined in the first round.
        try codes[0].appendSlice(arena, &.{ 0x41, 0x00, 0x0b });
        // Gets inlined in the second round, because it has a call in the first.
        try codes[1].appendSlice(arena, &.{ 0x20, 0x00, 0x10 });
        try appendU32Leb(arena, &codes[1], zero);
        try codes[1].appendSlice(arena, &.{ 0x41, 0x01, 0x6a, 0x0b });
        // `if (zero(p)) *p = 0;` and then only loads, so it is read-only after the first round.
        try codes[2].appendSlice(arena, &.{ 0x20, 0x00, 0x10 });
        try appendU32Leb(arena, &codes[2], zero);
        try codes[2].appendSlice(arena, &.{
            0x04, 0x40, 0x20, 0x00, 0x41, 0x00, 0x36, 0x02, 0x00, 0x0b, //
            0x02, 0x7f, 0x02, 0x40, 0x20, 0x00, 0x28, 0x02, 0x10, 0x0e, 0x01, 0x00, 0x00, 0x0b, //
            0x20, 0x00, 0x28, 0x02, 0x00,
        });
        // Too long to inline it.
        for (0..60) |_| try codes[2].appendSlice(arena, &.{ 0x41, 0x05, 0x6c, 0x41, 0x03, 0x73 });
        try codes[2].appendSlice(arena, &.{ 0x0b, 0x0b });
        // These call it with a copy of what the parameter points to, which is not necessary if it
        // is read-only. Something is inlined into them in the first or in the second round.
        for (codes[3..], [_]u32{ zero, one }) |*code, inlined| {
            try code.appendSlice(arena, &.{
                0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00, // sp_save = 1, fp = 2
                0x20, 0x02, 0x20, 0x00, 0x41, 0x20, 0xfc, 0x0a, 0x00, 0x00, // memory.copy(fp, p, 32)
                0x20, 0x02, 0x10, // local 3 = read_only_later(fp)
            });
            try appendU32Leb(arena, code, read_only_later);
            try code.appendSlice(arena, &.{ 0x21, 0x03, 0x20, 0x03, 0x20, 0x00, 0x10 });
            try appendU32Leb(arena, code, inlined);
            try code.appendSlice(arena, &.{ 0x6a, 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b });
        }

        for (codes, first..) |code, i| {
            var func: Mod.Func = .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = code.items };
            try func.local_types.appendNTimes(allocator, .i32, 3);
            try mod.funcs.append(allocator, func);
            // Those that get inlined are not needed any more, so the others get new indexes.
            if (i < read_only_later) continue;
            try mod.exports.append(allocator, .{
                .name = try std.fmt.allocPrint(arena, "f{d}", .{i}),
                .kind = .func,
                .var_ = .{ .index = @intCast(i) },
            });
        }
    }
    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    for ([_]OptimizeMode{ .small, .fast }) |optimize_mode| {
        const in_order = try optimize(allocator, wasm, .{ .optimize_mode = optimize_mode });
        defer allocator.free(in_order);
        const at_once = try optimize(allocator, wasm, .{ .optimize_mode = optimize_mode, .io = testing.io });
        defer allocator.free(at_once);
        try testing.expectEqualSlices(u8, in_order, at_once);

        // With a cache: at first, again, and after a change of one function. It is not read-only any more,
        // so the two that call it need their copies.
        var cache: Cache = .{};
        defer cache.deinit(allocator);
        for (0..2) |_| {
            const cached = try optimize(allocator, wasm, .{ .optimize_mode = optimize_mode, .io = testing.io, .cache = &cache });
            defer allocator.free(cached);
            try testing.expectEqualSlices(u8, in_order, cached);
        }
        const entries_len = cache.entries.count();
        const changed_func = &mod.funcs.items[2];
        const code_before = changed_func.code_bytes;
        changed_func.code_bytes = try std.mem.concat(arena, u8, &.{ &.{ 0x20, 0x00, 0x41, 0x07, 0x36, 0x02, 0x04 }, code_before });
        defer changed_func.code_bytes = code_before;
        const changed_wasm = try writer.writeModule(allocator, &mod);
        defer allocator.free(changed_wasm);
        const expected = try optimize(allocator, changed_wasm, .{ .optimize_mode = optimize_mode });
        defer allocator.free(expected);
        const actual = try optimize(allocator, changed_wasm, .{ .optimize_mode = optimize_mode, .cache = &cache });
        defer allocator.free(actual);
        try testing.expectEqualSlices(u8, expected, actual);
        try testing.expectEqual(2, std.mem.count(u8, actual, &.{ 0xfc, 0x0a, 0x00, 0x00 }));
        try testing.expect(cache.entries.count() <= entries_len + 4);
        // Neither of the two copies is left.
        try testing.expect(std.mem.indexOf(u8, in_order, &.{ 0xfc, 0x0a, 0x00, 0x00 }) == null);
        var optimized = try reader.readModule(allocator, in_order);
        defer optimized.deinit();
        try testing.expectEqual(group_count * 3, optimized.funcs.items.len);
    }
}

test "Optimizer: functions that keep their code" {
    const allocator = testing.allocator;
    var mod = Mod.Module.init(allocator);
    defer mod.deinit();
    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    try mod.module_types.append(allocator, .{ .func_type = .{
        .params = try allocator.dupe(types.ValType, &.{.i32}),
        .results = try allocator.dupe(types.ValType, &.{.i32}),
    } });
    try mod.type_meta.append(allocator, .{});

    const unused = [_]u8{ 0x41, 0x00, 0x0b };
    const seven = [_]u8{ 0x41, 0x07, 0x0b };
    // `seven(p) + seven(p) + 1 + 2`
    const sum = [_]u8{ 0x20, 0x00, 0x10, 0x01, 0x20, 0x00, 0x10, 0x01, 0x6a, 0x41, 0x01, 0x6a, 0x41, 0x02, 0x6a, 0x0b };
    // `ref.func 5; drop; call 1`, with long numbers
    const reference = [_]u8{ 0xd2, 0x85, 0x80, 0x00, 0x1a, 0x20, 0x80, 0x00, 0x10, 0x81, 0x80, 0x00, 0x0b };
    const load = [_]u8{ 0x20, 0x00, 0x28, 0x02, 0x84, 0x80, 0x00, 0x0b };
    const codes = [_][]const u8{ &unused, &seven, &sum, &sum, &reference, &load, &load };
    const keeps_code = [_]bool{ true, true, true, false, true, true, false };
    const exported = [_]bool{ false, false, true, true, true, false, true };
    for (codes, exported, 0..) |code, is_exported, i| {
        try mod.funcs.append(allocator, .{ .decl = .{ .type_var = .{ .index = 0 } }, .code_bytes = code });
        if (is_exported) try mod.exports.append(allocator, .{ .name = &.{'a' + @as(u8, @intCast(i))}, .kind = .func, .var_ = .{ .index = @intCast(i) } });
    }
    // Without this, `ref.func 5` is not valid.
    try mod.elem_segments.append(allocator, .{ .kind = .declared });
    try mod.elem_segments.items[0].elem_var_indices.append(allocator, .{ .index = 5 });
    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const optimized = try optimize(allocator, wasm, .{ .optimize_mode = .small, .keeps_code = &keeps_code, .short_numbers = true });
    defer allocator.free(optimized);
    var optimized_mod = try reader.readModule(allocator, optimized);
    defer optimized_mod.deinit();
    const expected = [_][]const u8{
        // `unused` is not there any more, so all indexes are smaller.
        &seven,
        &.{ 0x20, 0x00, 0x10, 0x00, 0x20, 0x00, 0x10, 0x00, 0x6a, 0x41, 0x01, 0x6a, 0x41, 0x02, 0x6a, 0x0b },
        // `seven` is inlined into this one, although it keeps its code.
        &.{ 0x41, 0x11, 0x0b },
        &.{ 0xd2, 0x04, 0x1a, 0x20, 0x80, 0x00, 0x10, 0x00, 0x0b },
        &load,
        &.{ 0x20, 0x00, 0x28, 0x02, 0x04, 0x0b },
    };
    try testing.expectEqual(expected.len, optimized_mod.funcs.items.len);
    for (expected, optimized_mod.funcs.items) |code, func| try testing.expectEqualSlices(u8, code, func.code_bytes);
    try testing.expectEqual(1, optimized_mod.elem_segments.items.len);
    try testing.expectEqual(4, optimized_mod.elem_segments.items[0].elem_var_indices.items[0].index);
}

test "Optimizer: compactLargeFunction" {
    // Two parameters, 50,001 locals of type i32, and one of type i64.
    // `block (type 70); local.set 2 (local.get 0); end; local.get 2; local.set 50002; local.set 50003 (i64.const 1)`
    const body = "\x02\xd1\x86\x03\x7f\x01\x7e" ++ "\x02\xc6\x00\x20\x00\x21\x02\x0b" ++
        "\x20\x02\x21\xd2\x86\x03" ++ "\x42\x01\x21\xd3\x86\x03" ++
        "\x20\xd2\x86\x03\x24\x01\x20\xd3\x86\x03\x24\x02\x0b";
    const new_body = try compactLargeFunction(testing.allocator, &.{ .i32, .f32 }, false, body);
    defer testing.allocator.free(new_body);
    // Only the three locals that are used stay. The type of the block has its two bytes.
    try testing.expectEqualStrings("\x02\x02\x7f\x01\x7e" ++ "\x02\xc6\x00\x20\x00\x21\x02\x0b" ++
        "\x20\x02\x21\x03" ++ "\x42\x01\x21\x04" ++ "\x20\x03\x24\x01\x20\x04\x24\x02\x0b", new_body);
}

test "Optimizer: functions that are optimized at once need different new block types" {
    const allocator = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mod = Mod.Module.init(allocator);
    defer mod.deinit();
    try mod.memories.append(allocator, .{ .type = .{ .limits = .{ .initial = 1 } } });
    try mod.globals.append(allocator, .{
        .type = .{ .val_type = .i32, .mutability = .mutable },
        .init_expr_bytes = &.{ 0x41, 0x80, 0x80, 0x04 },
    });
    const results = [_][]const types.ValType{ &.{ .i32, .i32 }, &.{ .i32, .i64 }, &.{ .i32, .i32 }, &.{ .i64, .i32 } };
    // The new types get the numbers 62, 63 and 64, and only the last one needs two bytes in a block.
    for (0..62) |i| {
        try mod.module_types.append(allocator, .{ .func_type = .{
            .params = try allocator.dupe(types.ValType, if (i < results.len) &.{.i32} else &.{ .i64, .i64 }),
            .results = try allocator.dupe(types.ValType, if (i < results.len) results[i] else &.{}),
        } });
        try mod.type_meta.append(allocator, .{});
    }
    for (results, 0..) |result_types, i| {
        // Puts the parameter on the stack, and returns constants for 0 to 4 and for the rest.
        var code: std.ArrayListUnmanaged(u8) = .empty;
        try code.appendSlice(arena, &.{
            0x23, 0x00, 0x22, 0x01, 0x41, 0xc0, 0x00, 0x6b, 0x22, 0x02, 0x24, 0x00, // sp_save = 1, fp = 2
            0x20, 0x02, 0x20, 0x00, 0x36, 0x02, 0x08, 0x20, 0x02, 0x10, @intCast(i), // calls itself with fp
        });
        for (result_types) |_| try code.append(arena, 0x1a);
        for (0..6) |k| {
            if (k < 5) try code.appendSlice(arena, &.{ 0x20, 0x00, 0x41, @intCast(k), 0x46, 0x04, 0x40 });
            for (result_types) |t| try code.appendSlice(arena, &.{ if (t == .i32) 0x41 else 0x42, @intCast(k + 10) });
            try code.appendSlice(arena, &.{ 0x20, 0x01, 0x24, 0x00, 0x0f, 0x0b });
        }
        var func: Mod.Func = .{ .decl = .{ .type_var = .{ .index = @intCast(i) } }, .code_bytes = code.items };
        try func.local_types.appendNTimes(allocator, .i32, 2);
        try mod.funcs.append(allocator, func);
        try mod.exports.append(allocator, .{ .name = &.{'a' + @as(u8, @intCast(i))}, .kind = .func, .var_ = .{ .index = @intCast(i) } });
    }
    const wasm = try writer.writeModule(allocator, &mod);
    defer allocator.free(wasm);

    const in_order = try optimize(allocator, wasm, .{ .optimize_mode = .small });
    defer allocator.free(in_order);
    var optimized = try reader.readModule(allocator, in_order);
    defer optimized.deinit();
    try testing.expectEqual(65, optimized.module_types.items.len);
    try testing.expect(std.mem.indexOf(u8, optimized.funcs.items[3].code_bytes, &.{ 0x02, 0xc0, 0x00 }) != null);

    // The first time, each function takes 62 for its new type.
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    for (0..2) |_| {
        const at_once = try optimize(allocator, wasm, .{ .optimize_mode = .small, .cache = &cache });
        defer allocator.free(at_once);
        try testing.expectEqualSlices(u8, in_order, at_once);
    }
}
