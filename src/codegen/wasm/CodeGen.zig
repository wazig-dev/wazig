const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const testing = std.testing;
const math = std.math;
const mem = std.mem;
const log = std.log.scoped(.codegen);

const CodeGen = @This();
const codegen = @import("../../codegen.zig");
const Zcu = @import("../../Zcu.zig");
const InternPool = @import("../../InternPool.zig");
const Decl = Zcu.Decl;
const Type = @import("../../Type.zig");
const Value = @import("../../Value.zig");
const Compilation = @import("../../Compilation.zig");
const link = @import("../../link.zig");
const Air = @import("../../Air.zig");
const Mir = @import("Mir.zig");
const assembly = @import("assembly.zig");
const abi = @import("../../codegen/wasm/abi.zig");
const Alignment = InternPool.Alignment;
const errUnionPayloadOffset = codegen.errUnionPayloadOffset;
const errUnionErrorOffset = codegen.errUnionErrorOffset;

pub fn legalizeFeatures(target: *const std.Target) *const Air.Legalize.Features {
    @setEvalBranchQuota(4000);
    if (target.cpu.has(.wasm, .simd128) or target.cpu.has(.wasm, .relaxed_simd)) {
        return comptime &.initMany(&.{
            .expand_bit_cast_safe,
            .expand_int_cast_safe,
            .expand_int_from_float_safe,
            .expand_int_from_float_optimized_safe,
            .expand_add_safe,
            .expand_sub_safe,
            .expand_mul_safe,

            .expand_packed_load,
            .expand_packed_store,
            .expand_packed_agg_field_val,
            .expand_packed_aggregate_init,
            .expand_array_splat,
            .expand_array_to_vector,
            .expand_float_mod,
            .expand_nested_optional_cmp,

            .scalarize_mul_sat,
            .scalarize_div_trunc,
            .scalarize_div_trunc_optimized,
            .scalarize_div_floor,
            .scalarize_div_floor_optimized,
            .scalarize_div_ceil,
            .scalarize_div_ceil_optimized,
            .scalarize_div_exact,
            .scalarize_rem,
            .scalarize_rem_optimized,
            .scalarize_mod,
            .scalarize_mod_optimized,
            .scalarize_add_with_overflow,
            .scalarize_sub_with_overflow,
            .scalarize_mul_with_overflow,
            .scalarize_shl_with_overflow,
            .scalarize_shl_sat,
            .scalarize_clz,
            .scalarize_ctz,
            .scalarize_byte_swap,
            .scalarize_bit_reverse,
            .scalarize_sin,
            .scalarize_cos,
            .scalarize_tan,
            .scalarize_exp,
            .scalarize_exp2,
            .scalarize_log,
            .scalarize_log2,
            .scalarize_log10,
            .scalarize_round,
            .scalarize_fptrunc,
            .scalarize_fpext,
            .scalarize_int_cast,
            .scalarize_ptr_cast,
            .scalarize_ptr_from_int,
            .scalarize_int_from_ptr,
            .scalarize_trunc,
            .scalarize_int_from_float,
            .scalarize_int_from_float_optimized,
            .scalarize_float_from_int,
            .scalarize_shuffle_one,
            .scalarize_shuffle_two,

            .scalarize_bit_cast_padded_elems,
        });
    }
    return comptime &.initMany(&.{
        .expand_bit_cast_safe,
        .expand_int_cast_safe,
        .expand_int_from_float_safe,
        .expand_int_from_float_optimized_safe,
        .expand_add_safe,
        .expand_sub_safe,
        .expand_mul_safe,

        .expand_packed_load,
        .expand_packed_store,
        .expand_packed_agg_field_val,
        .expand_packed_aggregate_init,
        .expand_array_splat,
        .expand_array_to_vector,
        .expand_float_mod,
        .expand_nested_optional_cmp,

        .scalarize_add,
        .scalarize_add_optimized,
        .scalarize_add_wrap,
        .scalarize_add_sat,
        .scalarize_sub,
        .scalarize_sub_optimized,
        .scalarize_sub_wrap,
        .scalarize_sub_sat,
        .scalarize_mul,
        .scalarize_mul_optimized,
        .scalarize_mul_wrap,
        .scalarize_mul_sat,
        .scalarize_div_float,
        .scalarize_div_float_optimized,
        .scalarize_div_trunc,
        .scalarize_div_trunc_optimized,
        .scalarize_div_floor,
        .scalarize_div_floor_optimized,
        .scalarize_div_ceil,
        .scalarize_div_ceil_optimized,
        .scalarize_div_exact,
        .scalarize_div_exact_optimized,
        .scalarize_rem,
        .scalarize_rem_optimized,
        .scalarize_mod,
        .scalarize_mod_optimized,
        .scalarize_max,
        .scalarize_min,
        .scalarize_add_with_overflow,
        .scalarize_sub_with_overflow,
        .scalarize_mul_with_overflow,
        .scalarize_shl_with_overflow,
        .scalarize_bit_and,
        .scalarize_bit_or,
        .scalarize_shr,
        .scalarize_shr_exact,
        .scalarize_shl,
        .scalarize_shl_exact,
        .scalarize_shl_sat,
        .scalarize_xor,
        .scalarize_not,
        .scalarize_clz,
        .scalarize_ctz,
        .scalarize_popcount,
        .scalarize_byte_swap,
        .scalarize_bit_reverse,
        .scalarize_sqrt,
        .scalarize_sin,
        .scalarize_cos,
        .scalarize_tan,
        .scalarize_exp,
        .scalarize_exp2,
        .scalarize_log,
        .scalarize_log2,
        .scalarize_log10,
        .scalarize_abs,
        .scalarize_floor,
        .scalarize_ceil,
        .scalarize_round,
        .scalarize_trunc_float,
        .scalarize_neg,
        .scalarize_neg_optimized,
        .scalarize_cmp_vector,
        .scalarize_cmp_vector_optimized,
        .scalarize_fptrunc,
        .scalarize_fpext,
        .scalarize_int_cast,
        .scalarize_ptr_cast,
        .scalarize_ptr_from_int,
        .scalarize_int_from_ptr,
        .scalarize_trunc,
        .scalarize_int_from_float,
        .scalarize_int_from_float_optimized,
        .scalarize_float_from_int,
        .scalarize_reduce,
        .scalarize_reduce_optimized,
        .scalarize_shuffle_one,
        .scalarize_shuffle_two,
        .scalarize_select,
        .scalarize_mul_add,

        .scalarize_bit_cast_padded_elems,
    });
}

/// Reference to the function declaration the code
/// section belongs to
owner_nav: InternPool.Nav.Index,
/// Current block depth. Used to calculate the relative difference between a break
/// and block
block_depth: u32 = 0,
air: Air,
liveness: Air.Liveness,
gpa: mem.Allocator,
func_index: InternPool.Index,
/// Contains a list of current branches. Stores LocalPool before entering branch.
branches: std.ArrayList(LocalPool) = .empty,
/// Table to save `WValue`'s generated by an `Air.Inst`
values: ValueTable = .empty,
/// Mapping from Air.Inst.Index to block ids
blocks: std.array_hash_map.Auto(Air.Inst.Index, struct {
    label: u32,
    value: WValue,
    elided: bool = false,
}) = .{},
/// Maps `loop` instructions to their label. `br` to here repeats the loop.
loops: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
/// The index of the current argument.
/// Used to track which argument is being referenced in `airArg`.
arg_index: u32 = 0,
/// List of simd128 immediates. Each value is stored as an array of bytes.
/// This list will only be populated for 128bit-simd values when the target features
/// are enabled also.
simd_immediates: std.ArrayList([16]u8) = .empty,
/// The Target we're emitting (used to call intInfo)
target: *const std.Target,
ptr_size: enum { wasm32, wasm64 },
pt: Zcu.PerThread,
asm_operands: ?*const assembly.OperandMap = null,
/// List of MIR Instructions
mir_instructions: std.MultiArrayList(Mir.Inst),
/// Contains extra data for MIR
mir_extra: std.ArrayList(u32),
/// List of all locals' types generated throughout this declaration
/// used to emit locals count at start of 'code' section.
mir_locals: std.ArrayList(std.wasm.Valtype),
/// Set of all UAVs referenced by this function. Key is the UAV value, value is the alignment.
/// `.none` means naturally aligned. An explicit alignment is never less than the natural alignment.
mir_uavs: std.array_hash_map.Auto(InternPool.Index, Alignment),
/// Set of all functions whose address this function has taken and which therefore might be called
/// via a `call_indirect` function.
mir_indirect_function_set: std.array_hash_map.Auto(InternPool.Nav.Index, void),
/// Set of all function types used by this function. These must be interned by the linker.
mir_func_tys: std.array_hash_map.Auto(InternPool.Index, void),
/// The number of `error_name_table_ref` instructions emitted.
error_name_table_ref_count: u32,
/// When a function is executing, we store the the current stack pointer's value within this local.
/// This value is then used to restore the stack pointer to the original value at the return of the function.
initial_stack_value: WValue = .none,
/// The current stack pointer subtracted with the stack size. From this value, we will calculate
/// all offsets of the stack values.
bottom_stack_value: WValue = .none,
/// Arguments of this function declaration
/// This will be set after `resolveCallingConventionValues`
args: []WValue,
/// This will only be `.none` if the function returns void, or returns an immediate.
/// When it returns a pointer to the stack, the `.local` tag will be active and must be populated
/// before this function returns its execution to the caller.
return_value: WValue,
/// Only populated for variadic functions.
/// Holds the hidden final parameter pointing to the varargs buffer.
varargs: WValue,
/// The size of the stack this function occupies. In the function prologue
/// we will move the stack pointer by this number, forward aligned with the `stack_alignment`.
stack_size: u32 = 0,
/// The stack alignment, which is 16 bytes by default. This is specified by the
/// tool-conventions: https://github.com/WebAssembly/tool-conventions/blob/main/BasicCABI.md
/// and also what the llvm backend will emit.
/// However, local variables or the usage of `incoming_stack_alignment` in a `CallingConvention` can overwrite this default.
stack_alignment: Alignment = .@"16",

local_pool: LocalPool = .{},
wasm_param_count: u32 = undefined,

promoted_slots: std.ArrayList(PromotedSlot) = .empty,
promoted_fields: std.ArrayList(PromotedField) = .empty,
promoted_insts: std.AutoArrayHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
cmp_vector_reduce_only: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
bitcast_load_aligns: std.AutoHashMapUnmanaged(Air.Inst.Index, Alignment) = .empty,
readonly_alloc_aliases: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Ref) = .empty,
elided_init_stores: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
elided_readonly_loads: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
call_copy_args: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
deferred_union_inits: std.AutoHashMapUnmanaged(Air.Inst.Index, DeferredUnionInit) = .empty,
current_air_inst: ?Air.Inst.Index = null,

/// When in debug mode, this tracks if no `finishAir` was missed.
/// Forgetting to call `finishAir` will cause the result to not be
/// stored in our `values` map and therefore cause bugs.
air_bookkeeping: @TypeOf(bookkeeping_init) = bookkeeping_init,

const max_sroa_bytes: u32 = 128;
const max_sroa_leaves: u32 = 32;

const PromotedField = struct {
    offset: u32,
    size: u32,
    ty: Type,
    local: u32,
    is_read: bool = false,
    has_full_access: bool = false,
    has_sublane_access: bool = false,
};

const PromotedSlot = struct {
    ty: Type,
    size: u32,
    fields_start: u32,
    fields_len: u32,
    claimed: bool = false,
    is_split_eu: bool = false,
};

const DeferredUnionInit = struct {
    field_ty: Type,
    tag_ty: Type,
    tag_int: WValue = .none,
    payload_offset: u64 = 0,
    tag_offset: u64 = 0,
    tag_size: u64 = 0,
    payload_is_undef: bool = false,
};

/// Wasm Value, created when generating an instruction
const WValue = union(enum) {
    /// `WValue` which has been freed and may no longer hold
    /// any references.
    dead: void,
    /// May be referenced but is unused
    none: void,
    /// The value lives on top of the stack
    stack: void,
    local: u32, // index
    /// An immediate 32bit value
    imm32: u32,
    /// An immediate 64bit value
    imm64: u64,
    /// Index into the list of simd128 immediates. This `WValue` is
    /// only possible in very rare cases, therefore it would be
    /// a waste of memory to store the value in a 128 bit integer.
    imm128: u32,
    /// A constant 32bit float value
    float32: f32,
    /// A constant 64bit float value
    float64: f64,
    nav_ref: struct {
        nav_index: InternPool.Nav.Index,
        offset: u64 = 0,
    },
    uav_ref: struct {
        ip_index: InternPool.Index,
        offset: u64 = 0,
        orig_ptr_ty: InternPool.Index = .none,
    },
    /// Offset from the bottom of the virtual stack, with the offset
    /// pointing to where the value lives.
    stack_offset: struct {
        /// Contains the actual value of the offset
        value: u64,
    },
    /// Scalarized aggregate or stack slot promoted to one or more Wasm locals.
    promoted: struct {
        slot: u32,
        offset: u32 = 0,
    },

    /// Returns the offset from the bottom of the stack.
    fn memOffset(value: WValue) u64 {
        return switch (value) {
            .stack_offset => |stack_offset| stack_offset.value,
            .dead => unreachable,
            else => 0,
        };
    }

    /// Promotes a `WValue` to a local when given value is on top of the stack.
    /// When encountering a `local` or `stack_offset` this is essentially a no-op.
    /// All other tags are illegal.
    fn toLocal(value: WValue, gen: *CodeGen, ty: Type) InnerError!WValue {
        switch (value) {
            .stack => {
                const new_local = try gen.allocLocal(ty);
                try gen.addLocal(.local_set, new_local.local);
                return new_local;
            },
            else => return value,
        }
    }

    /// Marks a local as no longer being referenced and essentially allows
    /// us to re-use it somewhere else within the function.
    fn free(value: *WValue, cg: *CodeGen) void {
        if (value.* != .local) return;
        cg.releaseLocal(value.local);
        value.* = .dead;
    }
};

/// Hashmap to store generated `WValue` for each `Air.Inst.Ref`
const ValueTable = std.array_hash_map.Auto(Air.Inst.Ref, WValue);

const LocalPool = struct {
    const OptionalIndex = enum(u32) {
        none = math.maxInt(u32),
        _,

        fn init(index: u32) OptionalIndex {
            const result: OptionalIndex = @fromBackingInt(index);
            assert(result != .none);
            return result;
        }

        fn unwrap(index: OptionalIndex) ?u32 {
            return if (index == .none) null else @backingInt(index);
        }
    };

    const Local = union {
        ref_count: u32,
        next_free: OptionalIndex,
    };

    locals: std.ArrayList(Local) = .empty,
    free_i32: OptionalIndex = .none,
    free_i64: OptionalIndex = .none,
    free_f32: OptionalIndex = .none,
    free_f64: OptionalIndex = .none,
    free_v128: OptionalIndex = .none,

    fn deinit(pool: *LocalPool, gpa: Allocator) void {
        pool.locals.deinit(gpa);
        pool.* = undefined;
    }

    fn clone(pool: *LocalPool, gpa: Allocator) Allocator.Error!LocalPool {
        return .{
            .locals = try pool.locals.clone(gpa),
            .free_i32 = pool.free_i32,
            .free_i64 = pool.free_i64,
            .free_f32 = pool.free_f32,
            .free_f64 = pool.free_f64,
            .free_v128 = pool.free_v128,
        };
    }

    fn freeList(pool: *LocalPool, valtype: std.wasm.Valtype) *OptionalIndex {
        return switch (valtype) {
            .i32 => &pool.free_i32,
            .i64 => &pool.free_i64,
            .f32 => &pool.free_f32,
            .f64 => &pool.free_f64,
            .v128 => &pool.free_v128,
        };
    }

    fn restore(snapshot: *LocalPool, cg: *CodeGen) void {
        const local_pool = &cg.local_pool;
        const old_local_count = snapshot.locals.items.len;
        assert(local_pool.locals.items.len >= old_local_count);
        @memcpy(local_pool.locals.items[0..old_local_count], snapshot.locals.items);
        local_pool.free_i32 = snapshot.free_i32;
        local_pool.free_i64 = snapshot.free_i64;
        local_pool.free_f32 = snapshot.free_f32;
        local_pool.free_f64 = snapshot.free_f64;
        local_pool.free_v128 = snapshot.free_v128;

        for (old_local_count..local_pool.locals.items.len) |index| {
            cg.appendFreeLocal(cg.wasm_param_count + @as(u32, @intCast(index)));
        }
    }
};

const bookkeeping_init = if (std.debug.runtime_safety) @as(usize, 0) else {};

const InnerError = Error || error{
    /// An error occurred when trying to lower AIR to MIR.
    AlreadyReported,
    /// Compiler implementation could not handle a large integer.
    Overflow,
};

pub fn deinit(cg: *CodeGen) void {
    const gpa = cg.gpa;
    for (cg.branches.items) |*branch| branch.deinit(gpa);
    cg.branches.deinit(gpa);
    cg.values.deinit(gpa);
    cg.blocks.deinit(gpa);
    cg.loops.deinit(gpa);
    cg.simd_immediates.deinit(gpa);
    cg.local_pool.deinit(gpa);
    cg.promoted_slots.deinit(gpa);
    cg.promoted_fields.deinit(gpa);
    cg.promoted_insts.deinit(gpa);
    cg.cmp_vector_reduce_only.deinit(gpa);
    cg.bitcast_load_aligns.deinit(gpa);
    cg.readonly_alloc_aliases.deinit(gpa);
    cg.elided_init_stores.deinit(gpa);
    cg.elided_readonly_loads.deinit(gpa);
    cg.call_copy_args.deinit(gpa);
    cg.deferred_union_inits.deinit(gpa);
    cg.mir_instructions.deinit(gpa);
    cg.mir_extra.deinit(gpa);
    cg.mir_locals.deinit(gpa);
    cg.mir_uavs.deinit(gpa);
    cg.mir_indirect_function_set.deinit(gpa);
    cg.mir_func_tys.deinit(gpa);
    cg.* = undefined;
}

pub fn fail(cg: *CodeGen, comptime fmt: []const u8, args: anytype) Error {
    const zcu = cg.pt.zcu;
    const func = zcu.funcInfo(cg.func_index);
    return zcu.codegenFail(func.owner_nav, fmt, args);
}

/// Resolves the `WValue` for the given instruction `inst`
/// When the given instruction has a `Value`, it returns a constant instead
fn resolveInst(cg: *CodeGen, ref: Air.Inst.Ref) InnerError!WValue {
    if (cg.values.get(ref)) |value| return value;

    // when we did not find an existing instruction, it
    // means we must generate it from a constant.
    const gop = try cg.values.getOrPut(cg.gpa, ref);
    assert(!gop.found_existing);

    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty = cg.typeOf(ref);
    if (!ty.hasRuntimeBits(zcu) and !ty.isInt(zcu) and !ty.isError(zcu)) {
        gop.value_ptr.* = .none;
        return .none;
    }
    const val: Value = .fromInterned(ref.toInterned().?);

    // When we need to pass the value by reference (such as a struct), we will
    // leverage `generateSymbol` to lower the constant to bytes and emit it
    // to the 'rodata' section. We then return the index into the section as `WValue`.
    //
    // In the other cases, we will simply lower the constant to a value that fits
    // into a single local (such as a pointer, integer, bool, etc).
    const result: WValue = if (isByRef(ty, zcu, cg.target))
        .{ .uav_ref = .{ .ip_index = val.toIntern() } }
    else
        try cg.lowerConstant(val);

    if (result == .local) {
        _ = cg.values.orderedRemove(ref);
    } else {
        gop.value_ptr.* = result;
    }
    return result;
}

fn resolveValue(cg: *CodeGen, val: Value) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const ty = val.typeOf(zcu);

    return if (isByRef(ty, zcu, cg.target))
        .{ .uav_ref = .{ .ip_index = val.toIntern() } }
    else
        try cg.lowerConstant(val);
}

/// NOTE: if result == .stack, it will be stored in .local
fn finishAir(cg: *CodeGen, inst: Air.Inst.Index, result: WValue, operands: []const Air.Inst.Ref) InnerError!void {
    return cg.finishAirWithBranchDeaths(inst, result, operands, &.{});
}

/// Takes `branch_deaths` from continuing branch and calls `processDeath` after result retaining logic.
fn finishAirWithBranchDeaths(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    result: WValue,
    operands: []const Air.Inst.Ref,
    branch_deaths: []const Air.Inst.Index,
) InnerError!void {
    assert(operands.len <= Air.Liveness.bpi - 1);

    if (result == .local) aliased: {
        for (operands) |operand| {
            if (operand.toIndex() == null) continue;
            const resolved_operand = cg.values.getPtr(operand) orelse unreachable;
            if (resolved_operand.* != .local or resolved_operand.local != result.local) continue;

            if (result.local >= cg.wasm_param_count) {
                const local = &cg.local_pool.locals.items[result.local - cg.wasm_param_count];
                assert(local.ref_count > 0);
                local.ref_count += 1;
            }
            break :aliased;
        }
    }

    var tomb_bits = cg.liveness.getTombBits(inst);
    for (operands) |operand| {
        const dies = @as(u1, @truncate(tomb_bits)) != 0;
        tomb_bits >>= 1;
        if (!dies) continue;
        processDeath(cg, operand);
    }
    for (branch_deaths) |death| cg.processDeath(death.toRef());
    try cg.finishAirResult(inst, result);
}

fn finishAirResult(cg: *CodeGen, inst: Air.Inst.Index, result: WValue) InnerError!void {
    // results of `none` can never be referenced.
    if (result != .none) {
        if (cg.liveness.isUnused(inst)) {
            if (result == .stack) {
                try cg.addTag(.drop);
            } else {
                var unused_result = result;
                unused_result.free(cg);
            }
        } else {
            const trackable_result = if (result != .stack)
                result
            else
                try result.toLocal(cg, cg.typeOfIndex(inst));
            try cg.values.putNoClobber(cg.gpa, inst.toRef(), trackable_result);
        }
    }

    if (std.debug.runtime_safety) {
        cg.air_bookkeeping += 1;
    }
}

fn pushBranch(cg: *CodeGen) InnerError!void {
    var snapshot = try cg.local_pool.clone(cg.gpa);
    errdefer snapshot.deinit(cg.gpa);
    try cg.branches.append(cg.gpa, snapshot);
}

fn popBranch(cg: *CodeGen) void {
    var snapshot = cg.branches.pop().?;
    defer snapshot.deinit(cg.gpa);
    snapshot.restore(cg);
}

fn canReclaimBranchStack(cg: *const CodeGen) bool {
    for (cg.blocks.values()) |b| {
        if (b.value == .stack) return false;
    }
    return true;
}

fn feed(cg: *CodeGen, bt: *Air.Liveness.BigTomb, operand: Air.Inst.Ref) void {
    if (bt.feed()) {
        cg.processDeath(operand);
    }
}

fn processDeath(cg: *CodeGen, ref: Air.Inst.Ref) void {
    const idx = ref.toIndex() orelse return;
    const value = cg.values.getPtr(ref) orelse {
        assert(cg.readonly_alloc_aliases.contains(idx));
        return;
    };
    if (value.* != .local) return;
    cg.releaseLocal(value.local);
}

fn verifyLocalPool(cg: *CodeGen) void {
    if (true) return; // TODO: test more
    if (!std.debug.runtime_safety) return;

    var free_count: usize = 0;
    for ([_]std.wasm.Valtype{ .i32, .i64, .f32, .f64, .v128 }) |valtype| {
        var next = cg.local_pool.freeList(valtype).*;
        while (next.unwrap()) |index| {
            assert(index >= cg.wasm_param_count);
            const pool_index = index - cg.wasm_param_count;
            assert(pool_index < cg.local_pool.locals.items.len);
            assert(index != cg.initial_stack_value.local);
            assert(index != cg.bottom_stack_value.local);
            assert(cg.mir_locals.items[pool_index] == valtype);
            free_count += 1;
            next = cg.local_pool.locals.items[pool_index].next_free;
        }
    }
    assert(free_count + 2 == cg.local_pool.locals.items.len);
}

pub fn addInst(cg: *CodeGen, inst: Mir.Inst) error{OutOfMemory}!void {
    try cg.mir_instructions.append(cg.gpa, inst);
}

pub fn addTag(cg: *CodeGen, tag: Mir.Inst.Tag) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = tag, .data = .{ .tag = {} } });
}

pub fn addExtended(cg: *CodeGen, opcode: std.wasm.MiscOpcode) error{OutOfMemory}!void {
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    try cg.mir_extra.append(cg.gpa, @backingInt(opcode));
    try cg.addInst(.{ .tag = .misc_prefix, .data = .{ .payload = extra_index } });
}

pub fn addSimd(cg: *CodeGen, opcode: std.wasm.SimdOpcode) error{OutOfMemory}!void {
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    try cg.mir_extra.append(cg.gpa, @backingInt(opcode));
    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
}

pub fn addSimdLane(cg: *CodeGen, opcode: std.wasm.SimdOpcode, lane: u8) error{OutOfMemory}!void {
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    try cg.mir_extra.appendSlice(cg.gpa, &.{ @backingInt(opcode), lane });
    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
}

pub fn addSimdShuffle(cg: *CodeGen, lanes: [16]u8) error{OutOfMemory}!void {
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    try cg.mir_extra.appendSlice(cg.gpa, &.{
        @backingInt(std.wasm.SimdOpcode.i8x16_shuffle),
        @bitCast(lanes[0..4].*),
        @bitCast(lanes[4..8].*),
        @bitCast(lanes[8..12].*),
        @bitCast(lanes[12..16].*),
    });
    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
}

pub fn addLabel(cg: *CodeGen, tag: Mir.Inst.Tag, label: u32) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = tag, .data = .{ .label = label } });
}

pub fn addIndexPair(cg: *CodeGen, tag: Mir.Inst.Tag, pair: Mir.IndexPair) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(pair);
    try cg.addInst(.{ .tag = tag, .data = .{ .payload = extra_index } });
}

pub fn addLocal(cg: *CodeGen, tag: Mir.Inst.Tag, local: u32) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = tag, .data = .{ .local = local } });
}

/// Accepts an unsigned 32bit integer rather than a signed integer to
/// prevent us from having to bitcast multiple times as most values
/// within codegen are represented as unsigned rather than signed.
pub fn addImm32(cg: *CodeGen, imm: u32) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = .i32_const, .data = .{ .imm32 = @bitCast(imm) } });
}

/// Accepts an unsigned 64bit integer rather than a signed integer to
/// prevent us from having to bitcast multiple times as most values
/// within codegen are represented as unsigned rather than signed.
pub fn addImm64(cg: *CodeGen, imm: u64) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(Mir.Imm64.init(imm));
    try cg.addInst(.{ .tag = .i64_const, .data = .{ .payload = extra_index } });
}

fn usizeImm(cg: *const CodeGen, val: u64) WValue {
    return switch (cg.ptr_size) {
        .wasm32 => .{ .imm32 = @intCast(val) },
        .wasm64 => .{ .imm64 = val },
    };
}

/// Accepts the index into the list of 128bit-immediates
pub fn addImm128(cg: *CodeGen, index: u32) error{OutOfMemory}!void {
    const simd_values = cg.simd_immediates.items[index];
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    // tag + 128bit value
    try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 5);
    cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_const));
    cg.mir_extra.appendSliceAssumeCapacity(@alignCast(mem.bytesAsSlice(u32, &simd_values)));
    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
}

pub fn addFloat32(cg: *CodeGen, float: f32) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = .f32_const, .data = .{ .float32 = float } });
}

pub fn addFloat64(cg: *CodeGen, float: f64) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(Mir.Float64.init(float));
    try cg.addInst(.{ .tag = .f64_const, .data = .{ .payload = extra_index } });
}

/// Inserts an instruction to load/store from/to wasm's linear memory dependent on the given `tag`.
pub fn addMemArg(cg: *CodeGen, tag: Mir.Inst.Tag, mem_arg: Mir.MemArg) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(mem_arg);
    try cg.addInst(.{ .tag = tag, .data = .{ .payload = extra_index } });
}

/// Inserts a SIMD instruction (`0xfd` prefix) that accesses wasm's linear memory with a `MemArg`.
pub fn addSimdMemArg(cg: *CodeGen, opcode: std.wasm.SimdOpcode, mem_arg: Mir.MemArg) error{OutOfMemory}!void {
    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
    try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 4);
    cg.mir_extra.appendAssumeCapacity(@backingInt(opcode));
    _ = try cg.addExtraAssumeCapacity(mem_arg);
    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
}

/// Inserts an instruction from the 'atomics' feature which accesses wasm's linear memory dependent on the
/// given `tag`.
pub fn addAtomicMemArg(cg: *CodeGen, tag: std.wasm.AtomicsOpcode, mem_arg: Mir.MemArg) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(@as(struct { val: u32 }, .{ .val = @backingInt(tag) }));
    _ = try cg.addExtra(mem_arg);
    try cg.addInst(.{ .tag = .atomics_prefix, .data = .{ .payload = extra_index } });
}

/// Helper function to emit atomic mir opcodes.
pub fn addAtomicTag(cg: *CodeGen, tag: std.wasm.AtomicsOpcode) error{OutOfMemory}!void {
    const extra_index = try cg.addExtra(@as(struct { val: u32 }, .{ .val = @backingInt(tag) }));
    try cg.addInst(.{ .tag = .atomics_prefix, .data = .{ .payload = extra_index } });
}

fn addCallIntrinsic(cg: *CodeGen, intrinsic: Mir.Intrinsic) error{OutOfMemory}!void {
    try cg.addInst(.{ .tag = .call_intrinsic, .data = .{ .intrinsic = intrinsic } });
}

/// Appends entries to `mir_extra` based on the type of `extra`.
/// Returns the index into `mir_extra`
fn addExtra(cg: *CodeGen, extra: anytype) error{OutOfMemory}!u32 {
    const field_count = @typeInfo(@TypeOf(extra)).@"struct".field_names.len;
    try cg.mir_extra.ensureUnusedCapacity(cg.gpa, field_count * 2);
    return cg.addExtraAssumeCapacity(extra);
}

/// Appends entries to `mir_extra` based on the type of `extra`.
/// Returns the index into `mir_extra`
fn addExtraAssumeCapacity(cg: *CodeGen, extra: anytype) error{OutOfMemory}!u32 {
    const info = @typeInfo(@TypeOf(extra)).@"struct";
    const result: u32 = @intCast(cg.mir_extra.items.len);
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        switch (field_type) {
            u64 => {
                const value = @field(extra, field_name);
                cg.mir_extra.appendAssumeCapacity(@truncate(value));
                cg.mir_extra.appendAssumeCapacity(@truncate(value >> 32));
            },
            else => cg.mir_extra.appendAssumeCapacity(switch (field_type) {
                u32 => @field(extra, field_name),
                i32 => @bitCast(@field(extra, field_name)),
                InternPool.Index,
                InternPool.Nav.Index,
                Alignment,
                => @backingInt(@field(extra, field_name)),
                else => @compileError("Unsupported field type " ++ @typeName(field_type)),
            }),
        }
    }
    return result;
}

/// For `std.lang.CallingConvention.auto`.
pub fn typeToValtype(ty: Type, zcu: *const Zcu, target: *const std.Target) std.wasm.Valtype {
    const ptr_valtype: std.wasm.Valtype = switch (target.cpu.arch) {
        .wasm32 => .i32,
        .wasm64 => .i64,
        else => unreachable,
    };
    return switch (ty.zigTypeTag(zcu)) {
        .float => switch (ty.floatBits(target)) {
            16 => .i32, // stored/loaded as u16
            32 => .f32,
            64 => .f64,
            80, 128 => ptr_valtype,
            else => unreachable,
        },
        .int, .@"enum" => switch (ty.intInfo(zcu).bits) {
            0...32 => .i32,
            33...64 => .i64,
            else => ptr_valtype,
        },
        .vector => switch (CodeGen.determineSimdStoreStrategy(ty, zcu, target)) {
            .direct => .v128,
            .unrolled => ptr_valtype,
        },
        .@"union", .@"struct" => switch (ty.containerLayout(zcu)) {
            .@"packed" => typeToValtype(ty.backingIntType(zcu), zcu, target),
            .auto, .@"extern" => ptr_valtype,
        },
        .bool, .error_set => .i32,
        .error_union => if (ty.errorUnionPayload(zcu).hasRuntimeBits(zcu)) ptr_valtype else .i32,
        .optional => blk: {
            if (ty.isPtrLikeOptional(zcu)) break :blk ptr_valtype;
            const pl_type = ty.optionalChild(zcu);
            if (pl_type.zigTypeTag(zcu) == .error_set or !pl_type.hasRuntimeBits(zcu)) {
                break :blk .i32;
            }
            break :blk ptr_valtype;
        },
        else => ptr_valtype, // all represented as reference/immediate
    };
}

/// Using a given `Type`, returns the corresponding wasm value type
/// Differently from `typeToValtype` this also allows `void` to create a block
/// with no return type
fn genBlockType(ty: Type, zcu: *const Zcu, target: *const std.Target) std.wasm.BlockType {
    if (!ty.hasRuntimeBits(zcu)) return .empty;
    return .fromValtype(typeToValtype(ty, zcu, target));
}

/// Returns `ptr` with `offset` applied.
fn offsetPointer(cg: *CodeGen, ptr: WValue, offset: u64) InnerError!WValue {
    if (ptr == .promoted) {
        return .{ .promoted = .{
            .slot = ptr.promoted.slot,
            .offset = ptr.promoted.offset + @as(u32, @intCast(offset)),
        } };
    }
    if (offset == 0) return ptr;
    return switch (ptr) {
        .stack_offset => |stack_offset| .{ .stack_offset = .{
            .value = stack_offset.value + offset,
        } },
        else => result: {
            try cg.emitWValue(ptr);
            switch (cg.ptr_size) {
                .wasm32 => {
                    try cg.addImm32(@intCast(offset));
                    try cg.addTag(.i32_add);
                },
                .wasm64 => {
                    try cg.addImm64(offset);
                    try cg.addTag(.i64_add);
                },
            }
            break :result .stack;
        },
    };
}

const PointerOffsetOp = enum { add, sub };

/// The offset may only be known at runtime. Base pointer must be already on the stack. Result is left on it also.
fn emitScaledPointerOffset(cg: *CodeGen, offset: WValue, scale: u64, op: PointerOffsetOp) InnerError!void {
    if (scale == 0 or switch (offset) {
        .imm32 => |imm| imm == 0,
        .imm64 => |imm| imm == 0,
        else => false,
    }) return;

    try cg.emitWValue(offset);
    switch (cg.ptr_size) {
        .wasm32 => {
            if (scale != 1) {
                try cg.addImm32(@intCast(scale));
                try cg.addTag(.i32_mul);
            }
            try cg.addTag(switch (op) {
                .add => .i32_add,
                .sub => .i32_sub,
            });
        },
        .wasm64 => {
            if (scale != 1) {
                try cg.addImm64(scale);
                try cg.addTag(.i64_mul);
            }
            try cg.addTag(switch (op) {
                .add => .i64_add,
                .sub => .i64_sub,
            });
        },
    }
}

/// Writes the bytecode depending on the given `WValue` in `val`
fn emitWValue(cg: *CodeGen, value: WValue) InnerError!void {
    switch (value) {
        .dead, .promoted => unreachable,
        .none, .stack => {}, // no-op
        .local => |idx| try cg.addLocal(.local_get, idx),
        .imm32 => |val| try cg.addImm32(val),
        .imm64 => |val| try cg.addImm64(val),
        .imm128 => |val| try cg.addImm128(val),
        .float32 => |val| try cg.addFloat32(val),
        .float64 => |val| try cg.addFloat64(val),
        .nav_ref => |nav_ref| {
            const zcu = cg.pt.zcu;
            const ip = &zcu.intern_pool;
            if (ip.zigTypeTag(ip.getNav(nav_ref.nav_index).resolved.?.type) == .@"fn") {
                assert(nav_ref.offset == 0);
                try cg.mir_indirect_function_set.put(cg.gpa, nav_ref.nav_index, {});
                try cg.addInst(.{ .tag = .func_ref, .data = .{ .nav_index = nav_ref.nav_index } });
            } else if (nav_ref.offset == 0) {
                try cg.addInst(.{ .tag = .nav_ref, .data = .{ .nav_index = nav_ref.nav_index } });
            } else {
                try cg.addInst(.{
                    .tag = .nav_ref_off,
                    .data = .{
                        .payload = try cg.addExtra(Mir.NavRefOff{
                            .nav_index = nav_ref.nav_index,
                            .offset = nav_ref.offset,
                        }),
                    },
                });
            }
        },
        .uav_ref => |uav| {
            const zcu = cg.pt.zcu;
            const ip = &zcu.intern_pool;
            assert(!ip.isFunctionType(ip.typeOf(uav.ip_index)));
            const gop = try cg.mir_uavs.getOrPut(cg.gpa, uav.ip_index);
            const this_align: Alignment = a: {
                if (uav.orig_ptr_ty == .none) break :a .none;
                const ptr_type = ip.indexToKey(uav.orig_ptr_ty).ptr_type;
                const this_align = ptr_type.flags.alignment;
                if (this_align == .none) break :a .none;
                const abi_align = Type.fromInterned(ptr_type.child).abiAlignment(zcu);
                if (this_align.compare(.lte, abi_align)) break :a .none;
                break :a this_align;
            };
            if (!gop.found_existing or
                gop.value_ptr.* == .none or
                (this_align != .none and this_align.compare(.gt, gop.value_ptr.*)))
            {
                gop.value_ptr.* = this_align;
            }
            if (uav.offset == 0) {
                try cg.addInst(.{
                    .tag = .uav_ref,
                    .data = .{ .ip_index = uav.ip_index },
                });
            } else {
                try cg.addInst(.{
                    .tag = .uav_ref_off,
                    .data = .{ .payload = try cg.addExtra(@as(Mir.UavRefOff, .{
                        .value = uav.ip_index,
                        .offset = uav.offset,
                    })) },
                });
            }
        },
        .stack_offset => |stack_offset| {
            try cg.emitWValue(cg.bottom_stack_value);
            _ = try cg.offsetPointer(.stack, stack_offset.value);
        },
    }
}

/// Emits the base address for a memory instruction.
fn emitMemBase(cg: *CodeGen, ptr: WValue) InnerError!void {
    switch (ptr) {
        .stack_offset => try cg.addLocal(.local_get, cg.bottom_stack_value.local),
        .promoted => {},
        else => try cg.emitWValue(ptr),
    }
}

fn storeAfterMemBase(cg: *CodeGen, dst: WValue, rhs: WValue, ty: Type, offset: u64) InnerError!void {
    if (dst == .promoted) {
        return cg.store(dst, rhs, ty, .{ .offset = offset });
    }
    return cg.store(.stack, rhs, ty, .{ .offset = dst.memOffset() + offset });
}

fn optimizeMode(cg: *const CodeGen) std.builtin.OptimizeMode {
    const zcu = cg.pt.zcu;
    return zcu.navFileScope(cg.owner_nav).mod.?.optimize_mode;
}

fn wantSafety(cg: *const CodeGen) bool {
    return switch (cg.optimizeMode()) {
        .Debug, .ReleaseSafe => true,
        .ReleaseFast, .ReleaseSmall => false,
    };
}

fn appendFreeLocal(cg: *CodeGen, index: u32) void {
    assert(index >= cg.wasm_param_count);
    const mir_index = index - cg.wasm_param_count;
    const valtype = cg.mir_locals.items[mir_index];
    const free_list = cg.local_pool.freeList(valtype);
    cg.local_pool.locals.items[mir_index] = .{ .next_free = free_list.* };
    free_list.* = .init(index);
    log.debug("freed local ({d}) of type {}", .{ index, valtype });
}

fn releaseLocal(cg: *CodeGen, index: u32) void {
    if (index < cg.wasm_param_count) return;
    const local = &cg.local_pool.locals.items[index - cg.wasm_param_count];
    assert(local.ref_count > 0);
    local.ref_count -= 1;
    if (local.ref_count > 0) return;
    cg.appendFreeLocal(index);
}

/// Creates one locals for a given `Type`.
/// Returns a corresponding `Wvalue` with `local` as active tag
fn allocLocal(cg: *CodeGen, ty: Type) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const valtype = typeToValtype(ty, zcu, cg.target);
    const free_list = cg.local_pool.freeList(valtype);
    if (free_list.unwrap()) |index| {
        const local = &cg.local_pool.locals.items[index - cg.wasm_param_count];
        free_list.* = local.next_free;
        local.* = .{ .ref_count = 1 };
        log.debug("reusing local ({d}) of type {}", .{ index, valtype });
        return .{ .local = index };
    }
    log.debug("new local of type {}", .{valtype});
    return cg.ensureAllocLocal(ty);
}

/// Ensures a new local will be created. This is useful when it's useful
/// to use a zero-initialized local.
fn ensureAllocLocal(cg: *CodeGen, ty: Type) InnerError!WValue {
    const zcu = cg.pt.zcu;
    try cg.mir_locals.ensureUnusedCapacity(cg.gpa, 1);
    try cg.local_pool.locals.ensureUnusedCapacity(cg.gpa, 1);
    assert(cg.mir_locals.items.len == cg.local_pool.locals.items.len);
    const initial_index = cg.wasm_param_count + @as(u32, @intCast(cg.local_pool.locals.items.len));
    cg.mir_locals.appendAssumeCapacity(typeToValtype(ty, zcu, cg.target));
    cg.local_pool.locals.appendAssumeCapacity(.{ .ref_count = 1 });
    return .{ .local = initial_index };
}

pub const Error = codegen.Error;

pub fn generate(
    bin_file: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) Error!Mir {
    _ = bin_file;
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const cg = zcu.funcInfo(func_index);
    const target = &zcu.common_target;
    const fn_ty = zcu.navValue(cg.owner_nav).typeOf(zcu);
    const fn_info = zcu.typeToFunc(fn_ty).?;
    const ret_ty: Type = .fromInterned(fn_info.return_type);
    const any_returns = !firstParamSRet(fn_info.cc, ret_ty, zcu, target) and ret_ty.hasRuntimeBits(zcu);

    var cc_result = try resolveCallingConventionValues(zcu, fn_ty, target);
    defer cc_result.deinit(gpa);

    var code_gen: CodeGen = .{
        .gpa = gpa,
        .pt = pt,
        .air = air.*,
        .liveness = liveness.*.?,
        .owner_nav = cg.owner_nav,
        .target = target,
        .ptr_size = switch (target.cpu.arch) {
            .wasm32 => .wasm32,
            .wasm64 => .wasm64,
            else => unreachable,
        },
        .func_index = func_index,
        .args = cc_result.args,
        .return_value = cc_result.return_value,
        .varargs = cc_result.varargs,
        .mir_instructions = .empty,
        .mir_extra = .empty,
        .mir_locals = .empty,
        .mir_uavs = .empty,
        .mir_indirect_function_set = .empty,
        .mir_func_tys = .empty,
        .error_name_table_ref_count = 0,
    };
    defer code_gen.deinit();

    try code_gen.mir_func_tys.putNoClobber(gpa, fn_ty.toIntern(), {});

    return generateInner(&code_gen, any_returns) catch |err| switch (err) {
        error.AlreadyReported,
        error.OutOfMemory,
        => |e| return e,
        else => |e| return code_gen.fail("failed to generate function: {s}", .{@errorName(e)}),
    };
}

fn generateInner(cg: *CodeGen, any_returns: bool) InnerError!Mir {
    const zcu = cg.pt.zcu;
    cg.wasm_param_count = @intCast(cg.args.len + @intFromBool(cg.return_value != .none) + @intFromBool(cg.varargs != .none));
    cg.bottom_stack_value = try cg.ensureAllocLocal(Type.usize);
    cg.initial_stack_value = try cg.ensureAllocLocal(Type.usize);
    defer assert(cg.branches.items.len == 0);
    try cg.analyzeSroa(cg.air.getMainBody());
    // Reserve a disjoint shadow-stack scratch region at offset 0 for `call_copy_args`
    // temporaries so dead-after-call read-only argument copies never share frame offsets
    // with user allocas (or unwritten union padding) across disjoint switch arms.
    if (cg.call_copy_args.count() > 0) {
        var max_region: u32 = 0;
        var max_align: Alignment = .@"1";
        var it = cg.call_copy_args.iterator();
        while (it.next()) |entry| {
            const call = cg.air.unwrapCall(entry.key_ptr.*);
            const mask = entry.value_ptr.*;
            var cursor: u32 = 0;
            for (call.args, 0..) |arg, arg_i| {
                if (arg_i >= 32 or (mask & (@as(u32, 1) << @intCast(arg_i))) == 0) continue;
                const arg_ty = cg.typeOf(arg);
                if (!arg_ty.hasRuntimeBits(zcu)) continue;
                const a_align = arg_ty.abiAlignment(zcu);
                const a_size = std.math.cast(u32, arg_ty.abiSize(zcu)) orelse {
                    return cg.fail("Type {f} with ABI size of {d} exceeds stack frame size", .{
                        arg_ty.fmt(zcu), arg_ty.abiSize(zcu),
                    });
                };
                max_align = max_align.max(a_align);
                cursor = @intCast(a_align.forward(cursor));
                cursor += a_size;
            }
            max_region = @max(max_region, cursor);
        }
        if (max_region > 0) {
            _ = try cg.allocStackBytes(max_region, max_align);
        }
    }
    // Generate MIR for function body
    try cg.genBody(cg.air.getMainBody());

    // In case we have a return value, but the last instruction is a noreturn (such as a while loop)
    // we emit an unreachable instruction to tell the stack validator that part will never be reached.
    if (any_returns and cg.air.instructions.len > 0) {
        const main_body = cg.air.getMainBody();
        const inst: Air.Inst.Index = main_body[main_body.len - 1];
        const last_inst_ty = cg.typeOfIndex(inst);
        if (!last_inst_ty.hasRuntimeBits(zcu)) {
            try cg.addTag(.@"unreachable");
        }
    }
    // End of function body
    try cg.addTag(.end);
    try cg.addTag(.dbg_epilogue_begin);

    try Mir.Optimize.optimize(
        cg.gpa,
        &cg.mir_instructions,
        &cg.mir_extra,
        &cg.error_name_table_ref_count,
    );

    if (cg.mir_indirect_function_set.count() > 0) {
        cg.mir_indirect_function_set.clearRetainingCapacity();
        for (
            cg.mir_instructions.items(.tag),
            cg.mir_instructions.items(.data),
        ) |tag, data| {
            if (tag == .func_ref) {
                cg.mir_indirect_function_set.putAssumeCapacity(data.nav_index, {});
            }
        }
    }

    if (cg.mir_uavs.count() > 0) {
        var prev_uavs = cg.mir_uavs.move();
        defer prev_uavs.deinit(cg.gpa);
        try cg.mir_uavs.ensureTotalCapacity(cg.gpa, prev_uavs.count());
        for (
            cg.mir_instructions.items(.tag),
            cg.mir_instructions.items(.data),
        ) |tag, data| {
            const uav_index: InternPool.Index = switch (tag) {
                .uav_ref => data.ip_index,
                .uav_ref_off => @fromBackingInt(cg.mir_extra.items[data.payload]),
                else => continue,
            };
            if (prev_uavs.get(uav_index)) |uav_align| {
                cg.mir_uavs.putAssumeCapacity(uav_index, uav_align);
            }
        }
    }

    const cc = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?.cc;
    var bottom_stack_local = cg.bottom_stack_value.local;
    var sp_local = cg.initial_stack_value.local;

    var uses_bottom_stack = cg.stack_size > 0;
    var has_calls = false;
    var has_custom_sp_local_access = false;
    var has_sp_global_access = false;
    if (cc != .naked) {
        const tags = cg.mir_instructions.items(.tag);
        const datas = cg.mir_instructions.items(.data);
        for (tags, datas, 0..) |tag, data, idx| {
            switch (tag) {
                .local_get, .local_set, .local_tee => {
                    if (data.local == bottom_stack_local) {
                        uses_bottom_stack = true;
                    } else if (data.local == sp_local) {
                        if (tag != .local_get or idx + 1 >= tags.len or tags[idx + 1] != .global_set_sp) {
                            has_custom_sp_local_access = true;
                        }
                    }
                },
                .global_set_sp => {
                    if (idx == 0 or tags[idx - 1] != .local_get or datas[idx - 1].local != sp_local) {
                        has_custom_sp_local_access = true;
                    }
                },
                .global_get, .global_set => {
                    if (std.mem.eql(u8, data.str.toSlice(&zcu.intern_pool), "__stack_pointer")) {
                        has_sp_global_access = true;
                    }
                },
                .call_nav,
                .call_indirect,
                .return_call_nav,
                .return_call_indirect,
                .call_tag_index,
                .call_intrinsic,
                .@"suspend",
                .@"resume",
                .resume_throw,
                .resume_throw_ref,
                .@"switch",
                => {
                    has_calls = true;
                },
                else => {},
            }
        }
    }
    const needs_stack_prologue = cc != .naked and (uses_bottom_stack or has_custom_sp_local_access);
    const needs_sp_save = needs_stack_prologue and (has_calls or has_custom_sp_local_access or has_sp_global_access);

    if (!needs_sp_save) {
        const tags = cg.mir_instructions.items(.tag);
        const datas = cg.mir_instructions.items(.data);
        var write_idx: usize = 0;
        var read_idx: usize = 0;
        while (read_idx < tags.len) {
            if (read_idx + 1 < tags.len and
                tags[read_idx] == .local_get and
                datas[read_idx].local == sp_local and
                tags[read_idx + 1] == .global_set_sp)
            {
                read_idx += 2;
                continue;
            }
            if (write_idx != read_idx) {
                tags[write_idx] = tags[read_idx];
                datas[write_idx] = datas[read_idx];
            }
            write_idx += 1;
            read_idx += 1;
        }
        cg.mir_instructions.len = write_idx;
    }

    try Mir.Optimize.compactLocals(
        cg.gpa,
        &cg.mir_instructions,
        &cg.mir_locals,
        cg.wasm_param_count,
        if (needs_stack_prologue) &bottom_stack_local else null,
        if (needs_sp_save) &sp_local else null,
    );

    const prologue: Mir.Prologue = if (!needs_stack_prologue)
        .none
    else
        .{
            .sp_local = if (needs_sp_save) sp_local else 0,
            .flags = .{
                .stack_alignment = cg.stack_alignment,
                .is_leaf = !needs_sp_save,
            },
            .stack_size = cg.stack_size,
            .bottom_stack_local = bottom_stack_local,
        };

    try cg.mir_extra.shrinkToLen(cg.gpa);
    try cg.mir_locals.shrinkToLen(cg.gpa);

    return .{
        .instructions = cg.mir_instructions.toOwnedSlice(),
        .extra = cg.mir_extra.toOwnedSliceAssert(),
        .locals = cg.mir_locals.toOwnedSliceAssert(),
        .prologue = prologue,
        .uavs = cg.mir_uavs.move(),
        .indirect_function_set = cg.mir_indirect_function_set.move(),
        .func_tys = cg.mir_func_tys.move(),
        .error_name_table_ref_count = cg.error_name_table_ref_count,
    };
}

const CallWValues = struct {
    args: []WValue,
    return_value: WValue,
    varargs: WValue,
    local_index: u32,

    fn deinit(values: *CallWValues, gpa: Allocator) void {
        gpa.free(values.args);
        values.* = undefined;
    }
};

fn resolveCallingConventionValues(
    zcu: *const Zcu,
    fn_ty: Type,
    target: *const std.Target,
) Allocator.Error!CallWValues {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const fn_info = zcu.typeToFunc(fn_ty).?;
    const cc = fn_info.cc;

    var result: CallWValues = .{
        .args = &.{},
        .return_value = .none,
        .varargs = .none,
        .local_index = 0,
    };

    var args = std.array_list.Managed(WValue).init(gpa);
    defer args.deinit();

    // Check if we store the result as a pointer to the stack rather than
    // by value
    if (firstParamSRet(fn_info.cc, Type.fromInterned(fn_info.return_type), zcu, target)) {
        // the sret arg will be passed as first argument, therefore we
        // set the `return_value` before allocating locals for regular args.
        result.return_value = .{ .local = result.local_index };
        result.local_index += 1;
    }

    switch (cc) {
        .auto => {
            for (fn_info.param_types.get(ip)) |ty| {
                const param_ty: Type = .fromInterned(ty);
                if (!param_ty.hasRuntimeBits(zcu)) {
                    continue;
                }

                if (isByRef(param_ty, zcu, target)) {
                    switch (classifyAutoParam(param_ty, zcu, target)) {
                        .scalars => |sc| {
                            for (0..sc.len) |_| {
                                try args.append(.{ .local = result.local_index });
                                result.local_index += 1;
                            }
                            continue;
                        },
                        .by_ref => {},
                    }
                }

                try args.append(.{ .local = result.local_index });
                result.local_index += 1;
            }
        },
        .naked => {
            for (fn_info.param_types.get(ip)) |ty| {
                if (!Type.fromInterned(ty).hasRuntimeBits(zcu)) {
                    continue;
                }

                try args.append(.{ .local = result.local_index });
                result.local_index += 1;
            }
        },
        .wasm_mvp => {
            for (fn_info.param_types.get(ip)) |ty| {
                const param_ty: Type = .fromInterned(ty);
                if (!param_ty.hasRuntimeBits(zcu)) {
                    continue;
                }

                switch (abi.classifyType(param_ty, zcu, target)) {
                    .direct, .indirect, .small_vector, .bool_vector => {
                        try args.append(.{ .local = result.local_index });
                        result.local_index += 1;
                    },
                    .double_i64 => {
                        try args.append(.{ .local = result.local_index });
                        try args.append(.{ .local = result.local_index + 1 });
                        result.local_index += 2;
                    },
                    .unrolled => |vector| {
                        for (0..vector.len) |_| {
                            try args.append(.{ .local = result.local_index });
                            result.local_index += 1;
                        }
                    },
                }
            }
        },
        .wasm_multivalue => {
            for (fn_info.param_types.get(ip)) |ty| {
                const param_ty: Type = .fromInterned(ty);
                if (!param_ty.hasRuntimeBits(zcu)) {
                    continue;
                }

                switch (abi.classifyParamMultiValue(param_ty, zcu, target)) {
                    .direct, .indirect, .small_vector, .bool_vector => {
                        try args.append(.{ .local = result.local_index });
                        result.local_index += 1;
                    },
                    .double_i64 => {
                        try args.append(.{ .local = result.local_index });
                        try args.append(.{ .local = result.local_index + 1 });
                        result.local_index += 2;
                    },
                    .fields => |fields| {
                        for (0..fields.len) |_| {
                            try args.append(.{ .local = result.local_index });
                            result.local_index += 1;
                        }
                    },
                    .unrolled => |vector| {
                        for (0..vector.len) |_| {
                            try args.append(.{ .local = result.local_index });
                            result.local_index += 1;
                        }
                    },
                }
            }
        },
        else => unreachable, // Frontend is responsible for emitting an error earlier.
    }

    if (fn_info.is_var_args) {
        result.varargs = .{ .local = result.local_index };
        result.local_index += 1;
    }

    result.args = try args.toOwnedSlice();
    return result;
}

pub const AutoReturnField = struct {
    offset: u32,
    ty: Type,
};

pub const AutoReturn = union(enum) {
    scalar,
    one_field: AutoReturnField,
    two_fields: [2]AutoReturnField,
    three_fields: [3]AutoReturnField,
    four_fields: [4]AutoReturnField,
    sret,

    pub fn multiFields(self: *const AutoReturn) []const AutoReturnField {
        return switch (self.*) {
            .two_fields => |*f| f,
            .three_fields => |*f| f,
            .four_fields => |*f| f,
            else => unreachable,
        };
    }
};

pub const max_auto_param_fields = 4;

pub const AutoParamClass = union(enum) {
    by_ref,
    scalars: struct {
        len: u8,
        fields: [max_auto_param_fields]AutoReturnField,
    },
};

fn collectAutoScalarFields(
    comptime max_fields: usize,
    comptime allow_vectors: bool,
    ty: Type,
    base_offset: u32,
    zcu: *const Zcu,
    target: *const std.Target,
    fields: *[max_fields]AutoReturnField,
    count: *usize,
) bool {
    if (!ty.hasRuntimeBits(zcu)) return true;
    if (!isByRef(ty, zcu, target)) {
        const leaf_ty = canonicalScalarLeafTypeForTarget(ty, zcu, target) orelse return false;
        if (!allow_vectors and leaf_ty.zigTypeTag(zcu) == .vector) return false;
        const sz = leaf_ty.abiSize(zcu);
        const max_leaf_size: u64 = if (allow_vectors) 16 else 8;
        if (sz == 0 or sz > max_leaf_size) return false;
        if (count.* >= max_fields) return false;
        fields[count.*] = .{
            .offset = base_offset,
            .ty = leaf_ty,
        };
        count.* += 1;
        return true;
    }
    if (ty.isSlice(zcu)) {
        if (count.* + 2 > max_fields) return false;
        const ptr_bytes: u32 = @divExact(target.ptrBitWidth(), 8);
        fields[count.*] = .{
            .offset = base_offset,
            .ty = .usize,
        };
        fields[count.* + 1] = .{
            .offset = base_offset + ptr_bytes,
            .ty = .usize,
        };
        count.* += 2;
        return true;
    }
    switch (ty.zigTypeTag(zcu)) {
        .@"struct" => {
            const layout = ty.containerLayout(zcu);
            if (layout != .auto and layout != .@"extern") return false;
            const field_count = ty.structFieldCount(zcu);
            for (0..field_count) |field_idx| {
                if (ty.structFieldIsComptime(field_idx, zcu)) continue;
                const field_ty = ty.fieldType(field_idx, zcu);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                const field_off: u32 = @intCast(ty.structFieldOffset(field_idx, zcu));
                if (!collectAutoScalarFields(max_fields, allow_vectors, field_ty, base_offset + field_off, zcu, target, fields, count)) {
                    return false;
                }
            }
            return true;
        },
        .array => {
            const elem_ty = ty.childType(zcu);
            if (!elem_ty.hasRuntimeBits(zcu)) return true;
            const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
            const len = ty.arrayLenIncludingSentinel(zcu);
            if (len > max_fields) return false;
            for (0..@as(usize, @intCast(len))) |idx| {
                const elem_off = base_offset + @as(u32, @intCast(idx)) * elem_size;
                if (!collectAutoScalarFields(max_fields, allow_vectors, elem_ty, elem_off, zcu, target, fields, count)) {
                    return false;
                }
            }
            return true;
        },
        .optional => {
            const pl_ty = ty.optionalChild(zcu);
            if (ty.optionalReprIsPayload(zcu)) {
                return collectAutoScalarFields(max_fields, allow_vectors, pl_ty, base_offset, zcu, target, fields, count);
            }
            if (pl_ty.hasRuntimeBits(zcu)) {
                if (!collectAutoScalarFields(max_fields, allow_vectors, pl_ty, base_offset, zcu, target, fields, count)) {
                    return false;
                }
            }
            if (count.* >= max_fields) return false;
            fields[count.*] = .{
                .offset = base_offset + @as(u32, @intCast(pl_ty.abiSize(zcu))),
                .ty = .u8,
            };
            count.* += 1;
            return true;
        },
        .error_union => {
            const pl_ty = ty.errorUnionPayload(zcu);
            const err_off: u32 = @intCast(errUnionErrorOffset(pl_ty, @constCast(zcu)));
            const pl_off: u32 = @intCast(errUnionPayloadOffset(pl_ty, @constCast(zcu)));
            if (err_off <= pl_off or !pl_ty.hasRuntimeBits(zcu)) {
                if (count.* >= max_fields) return false;
                fields[count.*] = .{
                    .offset = base_offset + err_off,
                    .ty = .anyerror,
                };
                count.* += 1;
                if (pl_ty.hasRuntimeBits(zcu)) {
                    if (!collectAutoScalarFields(max_fields, allow_vectors, pl_ty, base_offset + pl_off, zcu, target, fields, count)) {
                        return false;
                    }
                }
            } else {
                if (!collectAutoScalarFields(max_fields, allow_vectors, pl_ty, base_offset + pl_off, zcu, target, fields, count)) {
                    return false;
                }
                if (count.* >= max_fields) return false;
                fields[count.*] = .{
                    .offset = base_offset + err_off,
                    .ty = .anyerror,
                };
                count.* += 1;
            }
            return true;
        },
        else => return false,
    }
}

fn collectAutoReturnFields(
    ty: Type,
    base_offset: u32,
    zcu: *const Zcu,
    target: *const std.Target,
    fields: *[4]AutoReturnField,
    count: *usize,
) bool {
    return collectAutoScalarFields(4, false, ty, base_offset, zcu, target, fields, count);
}

pub fn classifyAutoParam(
    param_ty: Type,
    zcu: *const Zcu,
    target: *const std.Target,
) AutoParamClass {
    if (!param_ty.hasRuntimeBits(zcu) or !isByRef(param_ty, zcu, target)) return .by_ref;
    const param_size = param_ty.abiSize(zcu);
    if (param_size == 0 or param_size > 32) return .by_ref;

    var fields: [max_auto_param_fields]AutoReturnField = undefined;
    var count: usize = 0;
    if (!collectAutoScalarFields(max_auto_param_fields, true, param_ty, 0, zcu, target, &fields, &count)) return .by_ref;
    if (count == 0 or count > max_auto_param_fields) return .by_ref;

    std.mem.sort(AutoReturnField, fields[0..count], {}, struct {
        fn lessThan(_: void, a: AutoReturnField, b: AutoReturnField) bool {
            return a.offset < b.offset;
        }
    }.lessThan);

    const param_align = param_ty.abiAlignment(zcu);
    for (fields[0..count], 0..) |f, i| {
        const f_align = f.ty.abiAlignment(zcu);
        if (f_align.compareStrict(.gt, param_align)) return .by_ref;
        const align_bytes: u32 = @intCast(f_align.toByteUnits() orelse 1);
        if (f.offset % align_bytes != 0) return .by_ref;
        const f_size: u32 = @intCast(f.ty.abiSize(zcu));
        if (f.offset + f_size > @as(u32, @intCast(param_size))) return .by_ref;
        if (i > 0) {
            const prev = fields[i - 1];
            const prev_size: u32 = @intCast(prev.ty.abiSize(zcu));
            if (prev.offset + prev_size > f.offset) return .by_ref;
        }
    }

    return .{
        .scalars = .{
            .len = @intCast(count),
            .fields = fields,
        },
    };
}

pub fn classifyAutoReturn(
    ret_ty: Type,
    zcu: *const Zcu,
    target: *const std.Target,
) AutoReturn {
    if (!ret_ty.hasRuntimeBits(zcu) or !isByRef(ret_ty, zcu, target)) return .scalar;
    const ret_size = ret_ty.abiSize(zcu);
    if (ret_size > 16) return .sret;

    var fields: [4]AutoReturnField = undefined;
    var count: usize = 0;
    if (!collectAutoReturnFields(ret_ty, 0, zcu, target, &fields, &count)) return .sret;
    if (count == 0 or count > 4) return .sret;
    if (count > 1 and !target.cpu.has(.wasm, .multivalue)) return .sret;

    std.mem.sort(AutoReturnField, fields[0..count], {}, struct {
        fn lessThan(_: void, a: AutoReturnField, b: AutoReturnField) bool {
            return a.offset < b.offset;
        }
    }.lessThan);

    const ret_align = ret_ty.abiAlignment(zcu);
    for (fields[0..count], 0..) |f, i| {
        const f_align = f.ty.abiAlignment(zcu);
        if (f_align.compareStrict(.gt, ret_align)) return .sret;
        const align_bytes: u32 = @intCast(f_align.toByteUnits() orelse 1);
        if (f.offset % align_bytes != 0) return .sret;
        const f_size: u32 = @intCast(f.ty.abiSize(zcu));
        if (f.offset + f_size > @as(u32, @intCast(ret_size))) return .sret;
        if (i > 0) {
            const prev = fields[i - 1];
            const prev_size: u32 = @intCast(prev.ty.abiSize(zcu));
            if (prev.offset + prev_size > f.offset) return .sret;
        }
    }

    return switch (count) {
        1 => .{ .one_field = fields[0] },
        2 => .{ .two_fields = fields[0..2].* },
        3 => .{ .three_fields = fields[0..3].* },
        4 => .{ .four_fields = fields[0..4].* },
        else => unreachable,
    };
}

pub fn firstParamSRet(
    cc: std.lang.CallingConvention,
    return_type: Type,
    zcu: *const Zcu,
    target: *const std.Target,
) bool {
    if (!return_type.hasRuntimeBits(zcu)) return false;
    switch (cc) {
        .@"inline" => unreachable,
        .auto => return classifyAutoReturn(return_type, zcu, target) == .sret,
        .wasm_mvp => switch (abi.classifyType(return_type, zcu, target)) {
            .direct, .small_vector, .bool_vector => return false,
            .double_i64, .indirect => return true,
            .unrolled => |vector| return vector.len > 1,
        },
        .wasm_multivalue => switch (abi.classifyReturnMultiValue(return_type, zcu, target)) {
            .direct, .fields, .small_vector, .bool_vector, .unrolled => return false,
            .indirect => return true,
        },
        else => return false,
    }
}

/// Whether the first parameter points to a result that has one bit for each `bool`.
fn firstParamIsPackedSRet(
    cc: std.lang.CallingConvention,
    return_type: Type,
    zcu: *const Zcu,
    target: *const std.Target,
) bool {
    return cc == .wasm_mvp and abi.isBoolVector(return_type, zcu) and firstParamSRet(cc, return_type, zcu, target);
}

/// Lowers a Zig type and its value based on a given calling convention to ensure
/// it matches the ABI.
fn lowerArg(cg: *CodeGen, cc: std.lang.CallingConvention, ty: Type, value: WValue) !void {
    const zcu = cg.pt.zcu;

    if (cc == .auto) {
        if (isByRef(ty, zcu, cg.target)) {
            switch (classifyAutoParam(ty, zcu, cg.target)) {
                .scalars => |sc| {
                    for (sc.fields[0..sc.len]) |f| {
                        _ = try cg.load(value, f.ty, .{ .offset = f.offset });
                    }
                    return;
                },
                .by_ref => {},
            }
        }
        return cg.emitWValue(value);
    }

    if (cc == .wasm_multivalue) {
        switch (abi.classifyParamMultiValue(ty, zcu, cg.target)) {
            .direct => |scalar_ty| {
                if (!isByRef(ty, zcu, cg.target)) {
                    return cg.emitWValue(value);
                } else {
                    _ = try cg.load(value, scalar_ty, .{});
                }
            },
            .double_i64 => {
                assert(ty.abiSize(zcu) == 16);
                const base_offset = value.memOffset();
                try cg.emitMemBase(value);
                try cg.addMemArg(.i64_load, .{ .offset = base_offset, .alignment = .@"8" });
                try cg.emitMemBase(value);
                try cg.addMemArg(.i64_load, .{ .offset = base_offset + 8, .alignment = .@"8" });
            },
            .fields => |fields| {
                for (fields.items[0..fields.len]) |f| {
                    _ = try cg.load(value, f.ty, .{ .offset = f.offset });
                }
            },
            .indirect => {
                const stack_copy = try cg.allocStack(ty);
                try cg.store(stack_copy, value, ty, .{});
                return cg.emitWValue(stack_copy);
            },
            .small_vector => try cg.loadSmallVector(value, ty),
            .bool_vector => try cg.loadBoolVector(value, ty),
            .unrolled => |vector| try cg.loadUnrolledVector(value, ty, vector.elem_type, vector.len),
        }
        return;
    }

    if (cc != .wasm_mvp) {
        return cg.emitWValue(value);
    }

    switch (abi.classifyType(ty, zcu, cg.target)) {
        .direct => |scalar_ty| {
            if (!isByRef(ty, zcu, cg.target)) {
                return cg.emitWValue(value);
            } else {
                _ = try cg.load(value, scalar_ty, .{});
            }
        },
        .double_i64 => {
            assert(ty.abiSize(zcu) == 16);
            // in this case we have an integer or float that must be lowered as 2 i64's.
            const base_offset = value.memOffset();
            try cg.emitMemBase(value);
            try cg.addMemArg(.i64_load, .{ .offset = base_offset, .alignment = .@"8" });
            try cg.emitMemBase(value);
            try cg.addMemArg(.i64_load, .{ .offset = base_offset + 8, .alignment = .@"8" });
        },
        .indirect => {
            const stack_copy = try cg.allocStack(ty);
            try cg.store(stack_copy, value, ty, .{});
            return cg.emitWValue(stack_copy);
        },
        .small_vector => try cg.loadSmallVector(value, ty),
        .bool_vector => try cg.loadBoolVector(value, ty),
        .unrolled => |vector| try cg.loadUnrolledVector(value, ty, vector.elem_type, vector.len),
    }
}

/// Leaves the parts of a vector on the stack.
fn loadUnrolledVector(cg: *CodeGen, value: WValue, ty: Type, part_ty: Type, len: u32) InnerError!void {
    const zcu = cg.pt.zcu;
    const is_by_ref = isByRef(ty, zcu, cg.target);
    for (0..len) |index| {
        _ = if (is_by_ref)
            try cg.load(value, part_ty, .{ .offset = index * part_ty.abiSize(zcu) })
        else
            try cg.extractSimdLane(value, ty, @intCast(index));
    }
}

/// Stores a part of a vector that comes from a C function.
fn storeVectorPart(cg: *CodeGen, ptr: WValue, value: WValue, part_ty: Type, offset: u64) InnerError!void {
    if (part_ty.toIntern() != .bool_type) return cg.store(ptr, value, part_ty, .{ .offset = offset });
    try cg.emitMemBase(ptr);
    try cg.emitWValue(value);
    // Clang leaves the other bits undefined.
    try cg.addImm32(1);
    try cg.addTag(.i32_and);
    try cg.storeAfterMemBase(ptr, .stack, part_ty, offset);
}

/// Pops the parts of a vector from the stack. Returns a pointer to the vector.
fn storeUnrolledVector(cg: *CodeGen, ty: Type, part_ty: Type, len: u32) InnerError!WValue {
    const result = try cg.allocStack(ty);
    var part = try cg.allocLocal(part_ty);
    defer part.free(cg);
    var index = len;
    while (index > 0) {
        index -= 1;
        try cg.addLocal(.local_set, part.local);
        try cg.storeVectorPart(result, part, part_ty, index * part_ty.abiSize(cg.pt.zcu));
    }
    return result;
}

/// Leaves a `v128` with one lane for each element of a vector of 2, 4, 8 or 16 `bool` on the stack.
fn loadBoolVector(cg: *CodeGen, value: WValue, ty: Type) InnerError!void {
    const len = ty.vectorLen(cg.pt.zcu);
    if (len == 16) {
        _ = try cg.load(value, .vector_16_u8, .{});
        return;
    }
    try cg.loadSmallVector(value, ty);
    try cg.addSimd(.i16x8_extend_low_i8x16_u);
    if (len <= 4) try cg.addSimd(.i32x4_extend_low_i16x8_u);
    if (len <= 2) try cg.addSimd(.i64x2_extend_low_i32x4_u);
}

/// Returns a pointer to the vector of 2, 4, 8 or 16 `bool` that has one lane of the `v128` in `local` for each element.
fn storeBoolVector(cg: *CodeGen, local: WValue, ty: Type) InnerError!WValue {
    const len = ty.vectorLen(cg.pt.zcu);
    // This stores 16 elements, so it needs more memory than the vector.
    const result = try cg.allocStackBytes(16, .@"16");
    try cg.emitMemBase(result);
    try cg.emitWValue(local);
    if (len != 16) {
        const lane_size: u8 = @intCast(16 / len);
        var lanes: [16]u8 = undefined;
        for (&lanes, 0..) |*lane, i| lane.* = @intCast(i % len * lane_size);
        try cg.emitWValue(local);
        try cg.addSimdShuffle(lanes);
    }
    // Clang leaves the other bits undefined.
    try cg.addImm32(1);
    try cg.addSimd(.i8x16_splat);
    try cg.addSimd(.v128_and);
    try cg.storeAfterMemBase(result, .stack, .vector_16_u8, 0);
    return result;
}

/// Allocates memory for a vector of `bool` as C stores it.
fn allocPackedBools(cg: *CodeGen, ty: Type) InnerError!WValue {
    const size = std.math.ceilPowerOfTwoAssert(u32, @divCeil(ty.vectorLen(cg.pt.zcu), 8));
    return cg.allocStackBytes(size, .fromByteUnits(size));
}

/// Stores a vector of `bool` with one bit for each element. LLVM expects that the unused bits are zero.
fn storePackedBools(cg: *CodeGen, ptr: WValue, value: WValue, ty: Type) InnerError!void {
    const len = ty.vectorLen(cg.pt.zcu);
    var start: u32 = 0;
    while (start < len) : (start += 8) {
        try cg.emitMemBase(ptr);
        for (start..@min(start + 8, len), 0..) |index, bit| {
            _ = try cg.load(value, .bool, .{ .offset = index });
            // An undefined element can have other bits, which would change the elements after it.
            try cg.addImm32(1);
            try cg.addTag(.i32_and);
            if (bit == 0) continue;
            try cg.addImm32(@intCast(bit));
            try cg.addTag(.i32_shl);
            try cg.addTag(.i32_or);
        }
        try cg.storeAfterMemBase(ptr, .stack, .u8, start / 8);
    }
}

/// Returns a pointer to the vector of `bool` that is at `ptr` with one bit for each element.
fn loadPackedBools(cg: *CodeGen, ptr: WValue, ty: Type) InnerError!WValue {
    const result = try cg.allocStack(ty);
    for (0..ty.vectorLen(cg.pt.zcu)) |index| {
        try cg.emitMemBase(result);
        _ = try cg.load(ptr, .u8, .{ .offset = index / 8 });
        try cg.addImm32(@intCast(index % 8));
        try cg.addTag(.i32_shr_u);
        try cg.addImm32(1);
        try cg.addTag(.i32_and);
        try cg.storeAfterMemBase(result, .stack, .bool, index);
    }
    return result;
}

/// Leaves a `v128` with a vector of less than 16 bytes in its low lanes on the stack. The other lanes are undefined.
fn loadSmallVector(cg: *CodeGen, value: WValue, ty: Type) InnerError!void {
    const zcu = cg.pt.zcu;
    const opcode: std.wasm.SimdOpcode = switch (ty.abiSize(zcu)) {
        1 => .v128_load8_splat,
        2 => .v128_load16_splat,
        4 => .v128_load32_splat,
        8 => .v128_load64_splat,
        else => |size| {
            const copy = try cg.allocStackBytes(16, .@"16");
            try cg.memcpy(copy, value, cg.usizeImm(size));
            _ = try cg.load(copy, .vector_16_u8, .{});
            return;
        },
    };
    try cg.emitMemBase(value);
    try cg.addSimdMemArg(opcode, .{ .offset = value.memOffset(), .alignment = ty.abiAlignment(zcu) });
}

/// Returns a pointer to the vector in the low lanes of the `v128` in `local`.
fn storeSmallVector(cg: *CodeGen, local: WValue) InnerError!WValue {
    // This stores all lanes, so it needs more memory than the vector.
    const result = try cg.allocStackBytes(16, .@"16");
    try cg.store(result, local, .vector_16_u8, .{});
    return result;
}

/// Reads the stack pointer from `Context.initial_stack_value` and writes it
/// to the global stack pointer variable
fn restoreStackPointer(cg: *CodeGen) !void {
    // Get the original stack pointer's value
    try cg.emitWValue(cg.initial_stack_value);

    try cg.addTag(.global_set_sp);
}

/// From a given type, will create space on the virtual stack to store the value of such type.
/// This returns a `WValue` with its active tag set to `local`, containing the index to the local
/// that points to the position on the virtual stack. This function should be used instead of
/// moveStack unless a local was already created to store the pointer.
///
fn claimPromotedSlot(cg: *CodeGen, inst: Air.Inst.Index, ty: Type) InnerError!?WValue {
    const zcu = cg.pt.zcu;
    const slot_idx = cg.promoted_insts.get(inst) orelse return null;
    const slot = &cg.promoted_slots.items[slot_idx];
    if (slot.claimed) return null;
    const type_ok = slot.ty.toIntern() == ty.toIntern() or
        (slot.ty.isAbiInt(zcu) and ty.isAbiInt(zcu) and slot.ty.abiSize(zcu) == ty.abiSize(zcu));
    if (!type_ok) return null;
    if (slot.size != @as(u32, @intCast(ty.abiSize(zcu)))) return null;
    slot.claimed = true;
    const fields_start = slot.fields_start;
    const fields_len = slot.fields_len;
    for (cg.promoted_fields.items[fields_start..][0..fields_len]) |*f| {
        if (f.is_read) {
            f.local = (try cg.allocLocal(f.ty)).local;
        }
    }
    return .{ .promoted = .{ .slot = slot_idx, .offset = 0 } };
}

fn promotedSlotFields(cg: *const CodeGen, slot_idx: u32) []const PromotedField {
    const slot = cg.promoted_slots.items[slot_idx];
    return cg.promoted_fields.items[slot.fields_start..][0..slot.fields_len];
}

fn promotedSlotFieldsInRange(cg: *const CodeGen, slot_idx: u32, start_offset: u32, byte_len: u32) []const PromotedField {
    const fields = cg.promotedSlotFields(slot_idx);
    const end_offset = start_offset + byte_len;
    var first: usize = fields.len;
    var last: usize = fields.len;
    for (fields, 0..) |f, i| {
        if (f.offset >= start_offset and f.offset < end_offset) {
            assert(f.offset + f.size <= end_offset);
            if (first == fields.len) first = i;
            last = i + 1;
        } else {
            assert(f.offset + f.size <= start_offset or f.offset >= end_offset);
        }
    }
    if (first == fields.len) return &.{};
    return fields[first..last];
}

fn findPromotedField(cg: *const CodeGen, slot_idx: u32, offset: u32, size: u32) PromotedField {
    for (cg.promotedSlotFields(slot_idx)) |f| {
        if (f.offset == offset) {
            assert(f.size == size);
            return f;
        }
    }
    unreachable;
}

fn findPromotedFieldContaining(cg: *const CodeGen, slot_idx: u32, offset: u32, size: u32) PromotedField {
    for (cg.promotedSlotFields(slot_idx)) |f| {
        if (offset >= f.offset and offset + size <= f.offset + f.size) {
            return f;
        }
    }
    unreachable;
}

/// Asserts Type has codegenbits
fn allocStack(cg: *CodeGen, ty: Type) !WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    assert(ty.hasRuntimeBits(zcu));

    if (cg.current_air_inst) |inst| {
        if (try cg.claimPromotedSlot(inst, ty)) |promoted| return promoted;
    }

    const abi_size = std.math.cast(u32, ty.abiSize(zcu)) orelse {
        return cg.fail("Type {f} with ABI size of {d} exceeds stack frame size", .{
            ty.fmt(zcu), ty.abiSize(zcu),
        });
    };
    const abi_align = ty.abiAlignment(zcu);

    return cg.allocStackBytes(abi_size, abi_align);
}

fn allocInt(cg: *CodeGen, int_ty: IntType) !WValue {
    if (int_ty.bits == 128) {
        if (cg.current_air_inst) |inst| {
            if (try cg.claimPromotedSlot(inst, .u128)) |promoted| return promoted;
        }
    }
    const abi_size = std.math.cast(u32, std.zig.target.intByteSize(cg.target, int_ty.bits)) orelse {
        return cg.fail("Integer ABI size exceeds max stack size", .{});
    };
    const abi_align: Alignment = .fromByteUnits(std.zig.target.intAlignment(cg.target, int_ty.bits));

    return cg.allocStackBytes(abi_size, abi_align);
}

fn allocStackBytes(cg: *CodeGen, size: u32, alignment: Alignment) !WValue {
    assert(size > 0);

    cg.stack_alignment = cg.stack_alignment.max(alignment);

    const offset: u32 = @intCast(alignment.forward(cg.stack_size));
    defer cg.stack_size = offset + size;

    return .{ .stack_offset = .{ .value = offset } };
}

/// From a given AIR instruction generates a pointer to the stack where
/// the value of its type will live.
/// This is different from allocStack where this will use the pointer's alignment
/// if it is set, to ensure the stack alignment will be set correctly.
fn allocStackPtr(cg: *CodeGen, inst: Air.Inst.Index) !WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ptr_ty = cg.typeOfIndex(inst);
    const pointee_ty = ptr_ty.childType(zcu);

    if (try cg.claimPromotedSlot(inst, pointee_ty)) |promoted| return promoted;

    const abi_alignment = ptr_ty.ptrAlignment(zcu);
    const abi_size = std.math.cast(u32, pointee_ty.abiSize(zcu)) orelse {
        return cg.fail("Type {f} with ABI size of {d} exceeds stack frame size", .{
            pointee_ty.fmt(zcu), pointee_ty.abiSize(zcu),
        });
    };
    cg.stack_alignment = cg.stack_alignment.max(abi_alignment);

    const offset: u32 = @intCast(abi_alignment.forward(cg.stack_size));
    defer cg.stack_size = offset + abi_size;

    return .{ .stack_offset = .{ .value = offset } };
}

fn emitMemoryCopy(cg: *CodeGen, dst: WValue, src: WValue, raw_len: WValue) !void {
    const len: WValue = if (cg.ptr_size == .wasm64 and raw_len == .imm32)
        .{ .imm64 = raw_len.imm32 }
    else
        raw_len;
    const len_known_neq_0 = switch (len) {
        .imm32 => |val| if (val != 0) true else return,
        .imm64 => |val| if (val != 0) true else return,
        else => false,
    };
    const len0_ok = cg.target.cpu.has(.wasm, .nontrapping_bulk_memory_len0);
    const emit_check = !(len0_ok or len_known_neq_0);

    if (emit_check) {
        try cg.startBlock(.block, .empty);

        // Even if `len` is zero, the spec requires an implementation to trap if `src + len` or
        // `dst + len` are out of memory bounds. This can easily happen in Zig in a case such
        // as:
        //
        // const dst: [*]u8 = undefined;
        // const src: [*]u8 = undefined;
        // var len: usize = runtime_zero();
        // @memcpy(dst[0..len], src[0..len]);
        //
        // So explicitly avoid using `memory.copy` in the `len == 0` case. Lovely design.
        try cg.emitWValue(len);
        try cg.addTag(switch (cg.ptr_size) {
            .wasm32 => .i32_eqz,
            .wasm64 => .i64_eqz,
        });
        try cg.addLabel(.br_if, 0);
    }

    try cg.emitWValue(dst);
    try cg.emitWValue(src);
    try cg.emitWValue(len);
    try cg.addExtended(.memory_copy);

    if (emit_check) {
        try cg.endBlock();
    }
}

fn isAllZeroConstant(val_ip: InternPool.Index, zcu: *const Zcu) bool {
    const ip = &zcu.intern_pool;
    const val = Value.fromInterned(val_ip);
    if (val.isUndef(zcu)) return false;
    const ty = val.typeOf(zcu);
    if (!ty.hasRuntimeBits(zcu)) return true;
    return switch (ip.indexToKey(val_ip)) {
        .int => |int| switch (int.storage) {
            .u64 => |x| x == 0,
            .i64 => |x| x == 0,
            .big_int => |x| x.eqlZero(),
        },
        .float => |float| switch (float.storage) {
            .f16 => |v| @as(u16, @bitCast(v)) == 0,
            .f32 => |v| @as(u32, @bitCast(v)) == 0,
            .f64 => |v| @as(u64, @bitCast(v)) == 0,
            .f80 => |v| @as(u80, @bitCast(v)) == 0,
            .f128 => |v| @as(u128, @bitCast(v)) == 0,
        },
        .simple_value => |sv| sv == .false,
        .aggregate => |agg| {
            if (ty.zigTypeTag(zcu) == .array) {
                if (ty.sentinel(zcu)) |s| {
                    if (!isAllZeroConstant(s.toIntern(), zcu)) return false;
                }
            }
            if (ty.zigTypeTag(zcu) == .@"struct") {
                const layout = ty.containerLayout(zcu);
                if (layout != .auto and layout != .@"extern") return false;
            }
            return switch (agg.storage) {
                .bytes => |b| {
                    for (b.toSlice(ty.arrayLenIncludingSentinel(zcu), ip)) |byte| {
                        if (byte != 0) return false;
                    }
                    return true;
                },
                .elems => |elems| {
                    for (elems) |elem_ip| {
                        if (!isAllZeroConstant(elem_ip, zcu)) return false;
                    }
                    return true;
                },
                .repeated_elem => |elem_ip| isAllZeroConstant(elem_ip, zcu),
            };
        },
        else => false,
    };
}

fn memcpy(cg: *CodeGen, dst: WValue, src: WValue, raw_len: WValue) InnerError!void {
    if (dst == .promoted or src == .promoted) {
        const copy_len: u32 = switch (raw_len) {
            .imm32 => |v| v,
            .imm64 => |v| @intCast(v),
            else => unreachable,
        };
        if (copy_len == 0) return;

        if (dst == .promoted and src == .promoted) {
            const dst_fields = cg.promotedSlotFieldsInRange(dst.promoted.slot, dst.promoted.offset, copy_len);
            const src_fields = cg.promotedSlotFieldsInRange(src.promoted.slot, src.promoted.offset, copy_len);
            assert(dst_fields.len == src_fields.len);
            for (dst_fields, src_fields) |dst_f, src_f| {
                assert(dst_f.offset - dst.promoted.offset == src_f.offset - src.promoted.offset);
                assert(dst_f.size == src_f.size);
                if (!dst_f.is_read) continue;
                assert(src_f.is_read);
                if (src_f.local == dst_f.local) continue;
                try cg.addLocal(.local_get, src_f.local);
                try cg.addLocal(.local_set, dst_f.local);
            }
            return;
        }

        if (dst == .promoted and src == .uav_ref and src.uav_ref.orig_ptr_ty == .none) {
            const dst_fields = cg.promotedSlotFieldsInRange(dst.promoted.slot, dst.promoted.offset, copy_len);
            var leaf_wvals: [max_sroa_leaves]WValue = undefined;
            const root_val = Value.fromInterned(src.uav_ref.ip_index);
            const base_src_off: u32 = @intCast(src.uav_ref.offset);
            var all_ok = true;
            for (dst_fields, 0..) |dst_f, i| {
                if (!dst_f.is_read) continue;
                const target_off = base_src_off + (dst_f.offset - dst.promoted.offset);
                if (try cg.extractComptimeLeafWValue(root_val, target_off, dst_f.ty)) |wval| {
                    leaf_wvals[i] = wval;
                } else {
                    all_ok = false;
                    break;
                }
            }
            if (all_ok) {
                for (dst_fields, 0..) |dst_f, i| {
                    if (!dst_f.is_read) continue;
                    try cg.emitWValue(leaf_wvals[i]);
                    try cg.addLocal(.local_set, dst_f.local);
                }
                return;
            }
        }

        if (dst == .promoted) {
            const dst_fields = cg.promotedSlotFieldsInRange(dst.promoted.slot, dst.promoted.offset, copy_len);
            var any_read = false;
            for (dst_fields) |dst_f| {
                if (dst_f.is_read) {
                    any_read = true;
                    break;
                }
            }
            if (!any_read) {
                if (src == .stack) try cg.addTag(.drop);
                return;
            }
            const owns_src = src == .stack;
            var src_base = if (owns_src) try src.toLocal(cg, .usize) else src;
            defer if (owns_src) src_base.free(cg);
            for (dst_fields) |dst_f| {
                if (!dst_f.is_read) continue;
                const rel_off = dst_f.offset - dst.promoted.offset;
                _ = try cg.load(src_base, dst_f.ty, .{ .offset = rel_off, .alignment = .@"1" });
                try cg.addLocal(.local_set, dst_f.local);
            }
            return;
        }

        if (src == .promoted) {
            const src_fields = cg.promotedSlotFieldsInRange(src.promoted.slot, src.promoted.offset, copy_len);
            if (src_fields.len == 0) return;
            const owns_dst = dst == .stack;
            var dst_base = if (owns_dst) try dst.toLocal(cg, .usize) else dst;
            defer if (owns_dst) dst_base.free(cg);
            for (src_fields) |src_f| {
                assert(src_f.is_read);
                const rel_off = src_f.offset - src.promoted.offset;
                try cg.store(dst_base, .{ .local = src_f.local }, src_f.ty, .{ .offset = rel_off, .alignment = .@"1" });
            }
            return;
        }
    }

    const const_len_opt: ?u64 = switch (raw_len) {
        .imm32 => |v| v,
        .imm64 => |v| v,
        else => null,
    };
    if (const_len_opt) |const_len| {
        if (const_len == 0) {
            if (src == .stack) try cg.addTag(.drop);
            if (dst == .stack) try cg.addTag(.drop);
            return;
        }
        const max_inline_len: u64 = if (cg.hasSimd()) 128 else 32;
        if (src == .uav_ref and src.uav_ref.orig_ptr_ty == .none and src.uav_ref.offset == 0 and
            isAllZeroConstant(src.uav_ref.ip_index, cg.pt.zcu))
        {
            if (cg.optimizeMode() != .small and const_len <= max_inline_len) {
                const owns_dst = dst == .stack;
                var dst_base = if (owns_dst) try dst.toLocal(cg, .usize) else dst;
                defer if (owns_dst) dst_base.free(cg);
                const dst_offset = dst_base.memOffset();
                var off: u64 = 0;
                while (cg.hasSimd() and const_len - off >= 16) : (off += 16) {
                    try cg.emitMemBase(dst_base);
                    const extra_index: u32 = @intCast(cg.mir_extra.items.len);
                    try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 5);
                    cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_const));
                    cg.mir_extra.appendSliceAssumeCapacity(&.{ 0, 0, 0, 0 });
                    try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
                    try cg.addSimdMemArg(.v128_store, .{ .offset = dst_offset + off, .alignment = .@"1" });
                }
                while (const_len - off >= 8) : (off += 8) {
                    try cg.emitMemBase(dst_base);
                    try cg.addImm64(0);
                    try cg.addMemArg(.i64_store, .{ .offset = dst_offset + off, .alignment = .@"1" });
                }
                if (const_len - off >= 4) {
                    try cg.emitMemBase(dst_base);
                    try cg.addImm32(0);
                    try cg.addMemArg(.i32_store, .{ .offset = dst_offset + off, .alignment = .@"1" });
                    off += 4;
                }
                if (const_len - off >= 2) {
                    try cg.emitMemBase(dst_base);
                    try cg.addImm32(0);
                    try cg.addMemArg(.i32_store16, .{ .offset = dst_offset + off, .alignment = .@"1" });
                    off += 2;
                }
                if (const_len - off >= 1) {
                    try cg.emitMemBase(dst_base);
                    try cg.addImm32(0);
                    try cg.addMemArg(.i32_store8, .{ .offset = dst_offset + off, .alignment = .@"1" });
                    off += 1;
                }
                return;
            }
            if (cg.target.cpu.has(.wasm, .bulk_memory_opt)) {
                return cg.memset(.u8, dst, raw_len, .{ .imm32 = 0 });
            }
        }
        if (cg.optimizeMode() != .small and const_len <= max_inline_len) {
            const owns_src = src == .stack;
            var src_base = if (owns_src) try src.toLocal(cg, .usize) else src;
            defer if (owns_src) src_base.free(cg);
            const owns_dst = dst == .stack;
            var dst_base = if (owns_dst) try dst.toLocal(cg, .usize) else dst;
            defer if (owns_dst) dst_base.free(cg);

            const dst_offset = dst_base.memOffset();
            const src_offset = src_base.memOffset();
            const ChunkKind = enum { v128, i64, i32, i16, i8 };
            const Chunk = struct { kind: ChunkKind, off: u64 };
            var chunks: [12]Chunk = undefined;
            var chunk_count: usize = 0;
            var off: u64 = 0;
            while (cg.hasSimd() and const_len - off >= 16) : (off += 16) {
                chunks[chunk_count] = .{ .kind = .v128, .off = off };
                chunk_count += 1;
            }
            while (const_len - off >= 8) : (off += 8) {
                chunks[chunk_count] = .{ .kind = .i64, .off = off };
                chunk_count += 1;
            }
            if (const_len - off >= 4) {
                chunks[chunk_count] = .{ .kind = .i32, .off = off };
                chunk_count += 1;
                off += 4;
            }
            if (const_len - off >= 2) {
                chunks[chunk_count] = .{ .kind = .i16, .off = off };
                chunk_count += 1;
                off += 2;
            }
            if (const_len - off >= 1) {
                chunks[chunk_count] = .{ .kind = .i8, .off = off };
                chunk_count += 1;
                off += 1;
            }
            for (chunks[0..chunk_count]) |chunk| {
                try cg.emitMemBase(dst_base);
                try cg.emitMemBase(src_base);
                switch (chunk.kind) {
                    .v128 => {
                        try cg.addSimdMemArg(.v128_load, .{ .offset = src_offset + chunk.off, .alignment = .@"1" });
                        try cg.addSimdMemArg(.v128_store, .{ .offset = dst_offset + chunk.off, .alignment = .@"1" });
                    },
                    .i64 => {
                        try cg.addMemArg(.i64_load, .{ .offset = src_offset + chunk.off, .alignment = .@"1" });
                        try cg.addMemArg(.i64_store, .{ .offset = dst_offset + chunk.off, .alignment = .@"1" });
                    },
                    .i32 => {
                        try cg.addMemArg(.i32_load, .{ .offset = src_offset + chunk.off, .alignment = .@"1" });
                        try cg.addMemArg(.i32_store, .{ .offset = dst_offset + chunk.off, .alignment = .@"1" });
                    },
                    .i16 => {
                        try cg.addMemArg(.i32_load16_u, .{ .offset = src_offset + chunk.off, .alignment = .@"1" });
                        try cg.addMemArg(.i32_store16, .{ .offset = dst_offset + chunk.off, .alignment = .@"1" });
                    },
                    .i8 => {
                        try cg.addMemArg(.i32_load8_u, .{ .offset = src_offset + chunk.off, .alignment = .@"1" });
                        try cg.addMemArg(.i32_store8, .{ .offset = dst_offset + chunk.off, .alignment = .@"1" });
                    },
                }
            }
            return;
        }
    }

    const len: WValue = if (cg.ptr_size == .wasm64 and raw_len == .imm32)
        .{ .imm64 = raw_len.imm32 }
    else
        raw_len;
    if (cg.target.cpu.has(.wasm, .bulk_memory_opt)) {
        try cg.emitMemoryCopy(dst, src, len);
        return;
    }

    try cg.emitWValue(dst);
    try cg.emitWValue(src);
    try cg.emitWValue(len);
    try cg.addCallIntrinsic(.memcpy);
    try cg.addTag(.drop);
}

fn memmove(cg: *CodeGen, dst: WValue, src: WValue, raw_len: WValue) !void {
    const len: WValue = if (cg.ptr_size == .wasm64 and raw_len == .imm32)
        .{ .imm64 = raw_len.imm32 }
    else
        raw_len;
    if (cg.target.cpu.has(.wasm, .bulk_memory_opt)) {
        try cg.emitMemoryCopy(dst, src, len);
        return;
    }

    try cg.emitWValue(dst);
    try cg.emitWValue(src);
    try cg.emitWValue(len);
    try cg.addCallIntrinsic(.memmove);
    try cg.addTag(.drop);
}

fn ptrSize(cg: *const CodeGen) u16 {
    return @divExact(cg.target.ptrBitWidth(), 8);
}

/// For a given `Type`, will return true when the type will be passed
/// by reference, rather than by value
fn isByRef(ty: Type, zcu: *const Zcu, target: *const std.Target) bool {
    switch (ty.zigTypeTag(zcu)) {
        .type,
        .comptime_int,
        .comptime_float,
        .enum_literal,
        .undefined,
        .null,
        .@"opaque",
        .spirv,
        => unreachable,

        .noreturn,
        .void,
        .bool,
        .error_set,
        .@"fn",
        .@"anyframe",
        => return false,

        .array,
        .frame,
        => return ty.hasRuntimeBits(zcu),
        .@"struct", .@"union" => switch (ty.containerLayout(zcu)) {
            .@"packed" => return isByRef(ty.backingIntType(zcu), zcu, target),
            .@"extern", .auto => return ty.hasRuntimeBits(zcu),
        },
        .vector => return determineSimdStoreStrategy(ty, zcu, target) == .unrolled,
        .int => return ty.intInfo(zcu).bits > 64,
        .@"enum" => return ty.intInfo(zcu).bits > 64,
        .float => return ty.floatBits(target) > 64,
        .error_union => {
            const pl_ty = ty.errorUnionPayload(zcu);
            if (!pl_ty.hasRuntimeBits(zcu)) {
                return false;
            }
            return true;
        },
        .optional => {
            if (ty.isPtrLikeOptional(zcu)) return false;
            const pl_type = ty.optionalChild(zcu);
            if (pl_type.zigTypeTag(zcu) == .error_set) return false;
            return pl_type.hasRuntimeBits(zcu);
        },
        .pointer => {
            // Slices act like struct and will be passed by reference
            if (ty.isSlice(zcu)) return true;
            return false;
        },
    }
}

const SimdStoreStrategy = enum {
    direct,
    unrolled,
};

fn hasSimd(cg: *const CodeGen) bool {
    return cg.target.cpu.has(.wasm, .relaxed_simd) or cg.target.cpu.has(.wasm, .simd128);
}

/// For a given vector type, returns the `SimdStoreStrategy`.
/// This means when a given type is 128 bits and either the simd128 or relaxed-simd
/// features are enabled, the function will return `.direct`. This would allow to store
/// it using a instruction, rather than an unrolled version.
pub fn determineSimdStoreStrategy(ty: Type, zcu: *const Zcu, target: *const std.Target) SimdStoreStrategy {
    assert(ty.zigTypeTag(zcu) == .vector);
    if (ty.bitSize(zcu) != 128 or ty.abiSize(zcu) != 16) return .unrolled;
    switch (ty.childType(zcu).bitSize(zcu)) {
        8, 16, 32, 64 => {},
        else => return .unrolled,
    }
    if (target.cpu.has(.wasm, .relaxed_simd) or target.cpu.has(.wasm, .simd128)) {
        return .direct;
    }
    return .unrolled;
}

fn genInst(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    cg.current_air_inst = inst;
    const zcu = cg.pt.zcu;
    const air_tags = cg.air.instructions.items(.tag);
    return switch (air_tags[@backingInt(inst)]) {
        // No soft float legalizations are enabled.
        .legalize_compiler_rt_call => unreachable,

        .inferred_alloc, .inferred_alloc_comptime => unreachable,

        .legalize_vec_elem_val => cg.airArrayElemVal(inst),
        .legalize_vec_store_elem => {
            const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
            const bin_op = cg.air.extraData(Air.Bin, pl_op.payload).data;
            const vec_ptr = try cg.resolveInst(pl_op.operand);
            const elem_idx = try cg.resolveInst(bin_op.lhs);
            const elem_val = try cg.resolveInst(bin_op.rhs);

            const elem_ty = cg.typeOf(bin_op.rhs);
            const elem_size = elem_ty.abiSize(zcu);

            try cg.emitWValue(vec_ptr);
            try cg.emitScaledPointerOffset(elem_idx, elem_size, .add);
            var ptr = try WValue.toLocal(.stack, cg, Type.usize);
            defer ptr.free(cg);

            try cg.store(ptr, elem_val, elem_ty, .{});

            return cg.finishAir(inst, .none, &.{ pl_op.operand, bin_op.lhs, bin_op.rhs });
        },

        .add,
        .add_optimized,
        .sub,
        .sub_optimized,
        .mul,
        .mul_optimized,
        .rem,
        .rem_optimized,
        .mod,
        .mod_optimized,
        .max,
        .min,
        .div_exact,
        .div_exact_optimized,
        .div_trunc,
        .div_trunc_optimized,
        .div_floor,
        .div_floor_optimized,
        .div_ceil,
        .div_ceil_optimized,
        => |tag| {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);

            const ty = cg.typeOfIndex(inst);
            const type_tag = ty.zigTypeTag(zcu);

            if (type_tag == .vector) {
                const result = try cg.vecBinOp(tag, ty, bin_op.lhs, bin_op.rhs, lhs, rhs);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            }

            if (type_tag == .float) {
                const float_ty: FloatType = .fromType(cg, ty);

                const result = switch (tag) {
                    .add, .add_optimized => try cg.floatAdd(float_ty, lhs, rhs),
                    .sub, .sub_optimized => try cg.floatSub(float_ty, lhs, rhs),
                    .mul, .mul_optimized => try cg.floatMul(float_ty, lhs, rhs),
                    .rem, .rem_optimized => try cg.floatRem(float_ty, lhs, rhs),
                    .mod, .mod_optimized => unreachable, // legalize .expand_float_mod
                    .max => try cg.floatMax(float_ty, lhs, rhs, cg.isKnownNonNanFloat(bin_op.lhs), cg.isKnownNonNanFloat(bin_op.rhs)),
                    .min => try cg.floatMin(float_ty, lhs, rhs, cg.isKnownNonNanFloat(bin_op.lhs), cg.isKnownNonNanFloat(bin_op.rhs)),
                    .div_exact, .div_exact_optimized => try cg.floatDiv(float_ty, lhs, rhs),
                    .div_trunc, .div_trunc_optimized => try cg.floatDivTrunc(float_ty, lhs, rhs),
                    .div_floor, .div_floor_optimized => try cg.floatDivFloor(float_ty, lhs, rhs),
                    .div_ceil, .div_ceil_optimized => try cg.floatDivCeil(float_ty, lhs, rhs),
                    else => unreachable,
                };

                try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            } else if (type_tag == .int) {
                const int_ty: IntType = .fromType(cg, ty);

                const result = switch (tag) {
                    .add, .add_optimized => try cg.intAdd(int_ty, lhs, rhs),
                    .sub, .sub_optimized => try cg.intSub(int_ty, lhs, rhs),
                    .mul, .mul_optimized => if (int_ty.bits >= 65 and int_ty.bits <= 128)
                        try cg.intMul128(
                            lhs,
                            rhs,
                            cg.isInt128HighZero(bin_op.lhs),
                            cg.isInt128HighZero(bin_op.rhs),
                            cg.isInt128SignExtended(bin_op.lhs) and cg.isInt128SignExtended(bin_op.rhs),
                        )
                    else
                        try cg.intMul(int_ty, lhs, rhs),
                    .rem, .rem_optimized => try cg.intRem(int_ty, lhs, rhs),
                    .mod, .mod_optimized => try cg.intMod(int_ty, lhs, rhs),
                    .max => try cg.intMax(int_ty, lhs, rhs),
                    .min => try cg.intMin(int_ty, lhs, rhs),
                    .div_exact, .div_exact_optimized => try cg.intDiv(int_ty, lhs, rhs),
                    .div_trunc, .div_trunc_optimized => try cg.intDiv(int_ty, lhs, rhs),
                    .div_floor, .div_floor_optimized => try cg.intDivFloor(int_ty, lhs, rhs),
                    .div_ceil, .div_ceil_optimized => try cg.intDivCeil(int_ty, lhs, rhs),
                    else => unreachable,
                };

                try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            } else {
                unreachable;
            }
        },
        .div_float, .div_float_optimized => |tag| {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(zcu) == .vector) {
                const result = try cg.vecBinOp(tag, ty, bin_op.lhs, bin_op.rhs, lhs, rhs);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            }

            const result = try cg.floatDiv(.fromType(cg, ty), lhs, rhs);
            try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        },
        .abs => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const operand = try cg.resolveInst(ty_op.operand);

            const ty = cg.typeOf(ty_op.operand);
            const type_tag = ty.zigTypeTag(zcu);

            if (type_tag == .vector) {
                const result = try cg.vecUnOp(.abs, ty, operand);
                return cg.finishAir(inst, result, &.{ty_op.operand});
            }

            if (type_tag == .float) {
                const result = try cg.floatAbs(.fromType(cg, ty), operand);
                return cg.finishAir(inst, result, &.{ty_op.operand});
            } else if (type_tag == .int) {
                const result = try cg.intAbs(.fromType(cg, ty), operand);
                return cg.finishAir(inst, result, &.{ty_op.operand});
            } else {
                unreachable;
            }
        },
        .mul_add => {
            const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
            const bin_op = cg.air.extraData(Air.Bin, pl_op.payload).data;
            const addend = try cg.resolveInst(pl_op.operand);
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(cg.pt.zcu) == .vector) {
                const result = try cg.vecMulAdd(ty, lhs, rhs, addend);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs, pl_op.operand });
            }

            const result = try cg.floatMulAdd(.fromType(cg, ty), lhs, rhs, addend);
            return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs, pl_op.operand });
        },

        .add_sat,
        .sub_sat,
        .mul_sat,
        .shl_sat,
        => |tag| {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(cg.pt.zcu) == .vector) {
                const result = try cg.vecBinOp(tag, ty, bin_op.lhs, bin_op.rhs, lhs, rhs);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            }

            const int_ty: IntType = .fromType(cg, ty);
            const result = switch (tag) {
                .add_sat => try cg.intAddSat(int_ty, lhs, rhs),
                .sub_sat => try cg.intSubSat(int_ty, lhs, rhs),
                .mul_sat => try cg.intMulSat(int_ty, lhs, rhs),
                .shl_sat => try cg.intShlSat(int_ty, lhs, cg.typeOf(bin_op.rhs), rhs),
                else => unreachable,
            };

            try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        },

        .add_with_overflow,
        .sub_with_overflow,
        .mul_with_overflow,
        .shl_with_overflow,
        => |tag| {
            const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
            const extra = cg.air.extraData(Air.Bin, ty_pl.payload).data;

            const lhs = try cg.resolveInst(extra.lhs);
            const rhs = try cg.resolveInst(extra.rhs);

            const ty = cg.typeOf(extra.lhs);
            const int_ty: IntType = .fromType(cg, ty);

            const out = switch (tag) {
                .add_with_overflow => try cg.intAddOverflow(int_ty, lhs, rhs),
                .sub_with_overflow => try cg.intSubOverflow(int_ty, lhs, rhs),
                .mul_with_overflow => try cg.intMulOverflow(int_ty, lhs, rhs),
                .shl_with_overflow => try cg.intShlOverflow(int_ty, lhs, rhs),
                else => unreachable,
            };

            var ov_tmp = try out.ov.toLocal(cg, Type.u1);
            defer ov_tmp.free(cg);

            var res_tmp = try out.result.toLocal(cg, ty);
            defer res_tmp.free(cg);

            const result = try cg.allocStack(cg.typeOfIndex(inst));
            const offset: u32 = @intCast(ty.abiSize(cg.pt.zcu));

            try cg.store(result, res_tmp, ty, .{});
            try cg.store(result, ov_tmp, .u1, .{ .offset = offset });

            try cg.finishAir(inst, result, &.{ extra.lhs, extra.rhs });
        },

        .add_wrap, .sub_wrap, .mul_wrap, .shl => |tag| {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(zcu) == .vector) {
                const result = try cg.vecBinOp(tag, ty, bin_op.lhs, bin_op.rhs, lhs, rhs);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            }

            const int_ty: IntType = .fromType(cg, ty);
            const raw_result = switch (tag) {
                .add_wrap => try cg.intAdd(int_ty, lhs, rhs),
                .sub_wrap => try cg.intSub(int_ty, lhs, rhs),
                .mul_wrap => if (int_ty.bits >= 65 and int_ty.bits <= 128)
                    try cg.intMul128(
                        lhs,
                        rhs,
                        cg.isInt128HighZero(bin_op.lhs),
                        cg.isInt128HighZero(bin_op.rhs),
                        cg.isInt128SignExtended(bin_op.lhs) and cg.isInt128SignExtended(bin_op.rhs),
                    )
                else
                    try cg.intMul(int_ty, lhs, rhs),
                .shl => try cg.intShl(int_ty, lhs, rhs),
                else => unreachable,
            };
            const result = try cg.intWrap(int_ty, raw_result);

            try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        },

        .bit_and, .bit_or, .xor, .shl_exact, .shr, .shr_exact => |tag| {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
            const lhs = try cg.resolveInst(bin_op.lhs);
            const rhs = try cg.resolveInst(bin_op.rhs);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(zcu) == .vector) {
                const result = try cg.vecBinOp(tag, ty, bin_op.lhs, bin_op.rhs, lhs, rhs);
                return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
            }

            const int_ty: IntType = .fromType(cg, ty);
            const result = switch (tag) {
                .bit_and => try cg.intAnd(int_ty, lhs, rhs),
                .bit_or => try cg.intOr(int_ty, lhs, rhs),
                .xor => try cg.intXor(int_ty, lhs, rhs),
                .shl_exact => try cg.intShl(int_ty, lhs, rhs),
                .shr, .shr_exact => try cg.intShr(int_ty, lhs, rhs),
                else => unreachable,
            };

            try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        },

        .not => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const operand = try cg.resolveInst(ty_op.operand);
            const ty = cg.typeOf(ty_op.operand);

            if (ty.zigTypeTag(zcu) == .vector) {
                const result = try cg.vecUnOp(.not, ty, operand);
                return cg.finishAir(inst, result, &.{ty_op.operand});
            }

            const result = try cg.intNot(.fromType(cg, ty), operand);
            try cg.finishAir(inst, result, &.{ty_op.operand});
        },

        .ptr_cast => cg.airNopCast(inst),
        .error_cast => cg.airNopCast(inst),
        .error_from_int => cg.airNopCast(inst),
        .int_from_error => cg.airNopCast(inst),
        .ptr_from_int => cg.airNopCast(inst),
        .int_from_ptr => cg.airIntFromPtr(inst),

        .bit_cast => cg.airBitcast(inst),
        .union_from_enum => cg.airUnionFromEnum(inst),

        .int_cast => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

            const dest_ty = ty_op.ty;
            const operand = try cg.resolveInst(ty_op.operand);
            const src_ty = cg.typeOf(ty_op.operand);

            if (dest_ty.zigTypeTag(zcu) == .vector) {
                return cg.fail("TODO: implement AIR op: int_cast for vectors", .{});
            }

            const src_int_ty: IntType = .fromType(cg, src_ty);
            const dest_int_ty: IntType = .fromType(cg, dest_ty);

            const result = try cg.intCast(dest_int_ty, src_int_ty, operand);

            try cg.finishAir(inst, result, &.{ty_op.operand});
        },
        .trunc => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

            const operand = try cg.resolveInst(ty_op.operand);
            const dest_ty = ty_op.ty;
            const src_ty = cg.typeOf(ty_op.operand);

            if (dest_ty.zigTypeTag(zcu) == .vector or src_ty.zigTypeTag(zcu) == .vector) {
                return cg.fail("TODO: implement AIR op: trunc for vectors", .{});
            }

            const src_int_ty: IntType = .fromType(cg, src_ty);
            const dest_int_ty: IntType = .fromType(cg, dest_ty);
            const result = try cg.intTrunc(dest_int_ty, src_int_ty, operand);

            try cg.finishAir(inst, result, &.{ty_op.operand});
        },

        .fptrunc, .fpext => |tag| {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

            const operand = try cg.resolveInst(ty_op.operand);
            const src_ty = cg.typeOf(ty_op.operand);
            const dest_ty = cg.typeOfIndex(inst);

            if (dest_ty.zigTypeTag(cg.pt.zcu) == .vector) {
                return cg.fail("TODO: implement AIR op: {s} for vectors", .{@tagName(tag)});
            }

            const src_float_ty: FloatType = .fromType(cg, src_ty);
            const dest_float_ty: FloatType = .fromType(cg, dest_ty);

            const result = switch (tag) {
                .fptrunc => try cg.floatTruncCast(dest_float_ty, src_float_ty, operand),
                .fpext => try cg.floatExtendCast(dest_float_ty, src_float_ty, operand),
                else => unreachable,
            };

            try cg.finishAir(inst, result, &.{ty_op.operand});
        },

        .int_from_float, .int_from_float_optimized => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const operand = try cg.resolveInst(ty_op.operand);
            const src_ty = cg.typeOf(ty_op.operand);
            const dest_ty = cg.typeOfIndex(inst);

            if (src_ty.zigTypeTag(zcu) == .vector) {
                return cg.fail("TODO: implement AIR op: int_from_float for vectors", .{});
            }

            const result = try cg.intFromFloat(.fromType(cg, dest_ty), .fromType(cg, src_ty), operand);
            try cg.finishAir(inst, result, &.{ty_op.operand});
        },
        .float_from_int => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const operand = try cg.resolveInst(ty_op.operand);
            const src_ty = cg.typeOf(ty_op.operand);
            const dest_ty = cg.typeOfIndex(inst);

            if (src_ty.zigTypeTag(zcu) == .vector) {
                return cg.fail("TODO: implement AIR op: float_from_int for vectors", .{});
            }

            const result = try cg.floatFromInt(.fromType(cg, dest_ty), .fromType(cg, src_ty), operand);
            try cg.finishAir(inst, result, &.{ty_op.operand});
        },

        .clz, .ctz, .popcount, .byte_swap, .bit_reverse => |tag| {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const operand = try cg.resolveInst(ty_op.operand);

            const ty = cg.typeOf(ty_op.operand);

            if (ty.zigTypeTag(zcu) == .vector) {
                if (tag == .popcount) {
                    const result = try cg.vecPopCount(cg.typeOfIndex(inst), ty, operand);
                    return cg.finishAir(inst, result, &.{ty_op.operand});
                }
                return cg.fail("TODO: implement AIR op: {s} for vectors", .{@tagName(tag)});
            }

            const int_ty: IntType = .fromType(cg, ty);
            const result = switch (tag) {
                .clz => try cg.intClz(int_ty, operand),
                .ctz => try cg.intCtz(int_ty, operand),
                .popcount => try cg.intPopCount(int_ty, operand),
                .byte_swap => try cg.intByteSwap(int_ty, operand),
                .bit_reverse => try cg.intBitReverse(int_ty, operand),
                else => unreachable,
            };
            try cg.finishAir(inst, result, &.{ty_op.operand});
        },

        .sqrt, .sin, .cos, .tan, .exp, .exp2, .log, .log2, .log10, .floor, .ceil, .round, .trunc_float, .neg, .neg_optimized => |tag| {
            const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
            const operand = try cg.resolveInst(un_op);
            const ty = cg.typeOfIndex(inst);

            if (ty.zigTypeTag(zcu) == .vector) {
                const result = try cg.vecUnOp(tag, ty, operand);
                return cg.finishAir(inst, result, &.{un_op});
            }

            const float_ty: FloatType = .fromType(cg, ty);
            const result = switch (tag) {
                .sqrt => try cg.floatSqrt(float_ty, operand),
                .sin => try cg.floatSin(float_ty, operand),
                .cos => try cg.floatCos(float_ty, operand),
                .tan => try cg.floatTan(float_ty, operand),
                .exp => try cg.floatExp(float_ty, operand),
                .exp2 => try cg.floatExp2(float_ty, operand),
                .log => try cg.floatLog(float_ty, operand),
                .log2 => try cg.floatLog2(float_ty, operand),
                .log10 => try cg.floatLog10(float_ty, operand),
                .floor => try cg.floatFloor(float_ty, operand),
                .ceil => try cg.floatCeil(float_ty, operand),
                .round => try cg.floatRound(float_ty, operand),
                .trunc_float => try cg.floatTrunc(float_ty, operand),
                .neg, .neg_optimized => try cg.floatNeg(float_ty, operand),
                else => unreachable,
            };

            try cg.finishAir(inst, result, &.{un_op});
        },

        .cmp_eq, .cmp_eq_optimized => cg.airCmp(inst, .eq),
        .cmp_gte, .cmp_gte_optimized => cg.airCmp(inst, .gte),
        .cmp_gt, .cmp_gt_optimized => cg.airCmp(inst, .gt),
        .cmp_lte, .cmp_lte_optimized => cg.airCmp(inst, .lte),
        .cmp_lt, .cmp_lt_optimized => cg.airCmp(inst, .lt),
        .cmp_neq, .cmp_neq_optimized => cg.airCmp(inst, .neq),

        .cmp_vector, .cmp_vector_optimized => cg.airCmpVector(inst),
        .cmp_lte_errors_len => cg.airCmpLteErrorsLen(inst),

        .array_elem_val => cg.airArrayElemVal(inst),
        .array_to_slice => cg.airArrayToSlice(inst),
        .array_to_vector => unreachable, // legalize .expand_array_to_vector
        .alloc => cg.airAlloc(inst),
        .arg => cg.airArg(inst),
        .block => cg.airBlock(inst),
        .trap => cg.airTrap(inst),
        .unreach => cg.airUnreachable(inst),
        .breakpoint => cg.airBreakpoint(inst),
        .br => cg.airBr(inst),
        .repeat => cg.airRepeat(inst),
        .switch_dispatch => cg.airSwitchDispatch(inst),
        .cond_br => cg.airCondBr(inst),

        .@"try" => cg.airTry(inst),
        .try_cold => cg.airTry(inst),
        .try_ptr => cg.airTryPtr(inst),
        .try_ptr_cold => cg.airTryPtr(inst),

        .dbg_stmt => cg.airDbgStmt(inst),
        .dbg_empty_stmt => try cg.finishAir(inst, .none, &.{}),
        .dbg_inline_block => cg.airDbgInlineBlock(inst),
        .dbg_var_ptr => cg.airDbgVar(inst, .local_var, true),
        .dbg_var_val => cg.airDbgVar(inst, .local_var, false),
        .dbg_arg_inline => cg.airDbgVar(inst, .arg, false),

        .call => cg.airCall(inst, .auto),
        .call_always_tail => cg.airCall(inst, .always_tail),
        .call_never_tail => cg.airCall(inst, .never_tail),
        .call_never_inline => cg.airCall(inst, .never_inline),

        .is_err => cg.airIsErr(inst, .i32_ne, .value),
        .is_non_err => cg.airIsErr(inst, .i32_eq, .value),
        .is_err_ptr => cg.airIsErr(inst, .i32_ne, .ptr),
        .is_non_err_ptr => cg.airIsErr(inst, .i32_eq, .ptr),

        .is_null => cg.airIsNull(inst, .i32_eq, .value),
        .is_non_null => cg.airIsNull(inst, .i32_ne, .value),
        .is_null_ptr => cg.airIsNull(inst, .i32_eq, .ptr),
        .is_non_null_ptr => cg.airIsNull(inst, .i32_ne, .ptr),

        .load => cg.airLoad(inst),
        .loop => cg.airLoop(inst),
        .memset => cg.airMemset(inst, false),
        .memset_safe => cg.airMemset(inst, true),
        .optional_payload => cg.airOptionalPayload(inst),
        .optional_payload_ptr => cg.airOptionalPayloadPtr(inst),
        .optional_payload_ptr_set => cg.airOptionalPayloadPtrSet(inst),
        .ptr_add => cg.airPtrBinOp(inst, .add),
        .ptr_sub => cg.airPtrBinOp(inst, .sub),
        .ptr_elem_ptr => cg.airPtrElemPtr(inst),
        .ptr_elem_val => cg.airPtrElemVal(inst),
        .ret => cg.airRet(inst, false),
        .ret_safe => cg.airRet(inst, true),
        .ret_ptr => cg.airRetPtr(inst),
        .ret_load => cg.airRetLoad(inst),
        .splat => cg.airSplat(inst),
        .select => cg.airSelect(inst),
        .shuffle_one => cg.airShuffleOne(inst),
        .shuffle_two => cg.airShuffleTwo(inst),
        .reduce, .reduce_optimized => cg.airReduce(inst),
        .aggregate_init => cg.airAggregateInit(inst),
        .union_init => cg.airUnionInit(inst),
        .prefetch => cg.airPrefetch(inst),

        .slice => cg.airSlice(inst),
        .slice_len => cg.airSliceLen(inst),
        .slice_elem_val => cg.airSliceElemVal(inst),
        .slice_elem_ptr => cg.airSliceElemPtr(inst),
        .slice_ptr => cg.airSlicePtr(inst),
        .ptr_slice_len_ptr => cg.airPtrSliceFieldPtr(inst, cg.ptrSize()),
        .ptr_slice_ptr_ptr => cg.airPtrSliceFieldPtr(inst, 0),
        .store => cg.airStore(inst, false),
        .store_safe => cg.airStore(inst, true),

        .set_union_tag => cg.airSetUnionTag(inst),
        .get_union_tag => cg.airGetUnionTag(inst),
        .struct_field_ptr => cg.airStructFieldPtr(inst),
        .struct_field_ptr_index_0 => cg.airStructFieldPtrIndex(inst, 0),
        .struct_field_ptr_index_1 => cg.airStructFieldPtrIndex(inst, 1),
        .struct_field_ptr_index_2 => cg.airStructFieldPtrIndex(inst, 2),
        .struct_field_ptr_index_3 => cg.airStructFieldPtrIndex(inst, 3),
        .agg_field_val => cg.airAggFieldVal(inst),
        .field_parent_ptr => cg.airFieldParentPtr(inst),

        .switch_br => cg.airSwitchBr(inst, false),
        .loop_switch_br => cg.airSwitchBr(inst, true),

        .wrap_optional => cg.airWrapOptional(inst),
        .unwrap_errunion_payload => cg.airUnwrapErrUnionPayload(inst, false),
        .unwrap_errunion_payload_ptr => cg.airUnwrapErrUnionPayload(inst, true),
        .unwrap_errunion_err => cg.airUnwrapErrUnionError(inst, false),
        .unwrap_errunion_err_ptr => cg.airUnwrapErrUnionError(inst, true),
        .wrap_errunion_payload => cg.airWrapErrUnionPayload(inst),
        .wrap_errunion_err => cg.airWrapErrUnionErr(inst),
        .errunion_payload_ptr_set => cg.airErrUnionPayloadPtrSet(inst),
        .error_name => cg.airErrorName(inst),

        .wasm_memory_size => cg.airWasmMemorySize(inst),
        .wasm_memory_grow => cg.airWasmMemoryGrow(inst),

        .memcpy => cg.airMemcpy(inst),
        .memmove => cg.airMemmove(inst),

        .ret_addr => cg.airRetAddr(inst),
        .tag_name => cg.airTagName(inst),

        .error_set_has_value => cg.airErrorSetHasValue(inst),
        .frame_addr => cg.airFrameAddress(inst),

        .runtime_nav_ptr => cg.airRuntimeNavPtr(inst),

        .assembly => cg.airAsm(inst),

        .c_va_arg => try cg.airVaArg(inst),
        .c_va_copy => try cg.airVaCopy(inst),
        .c_va_end => try cg.airVaEnd(inst),
        .c_va_start => try cg.airVaStart(inst),

        .is_named_enum_value => try cg.airIsNamedEnumValue(inst),

        .err_return_trace,
        .set_err_return_trace,
        .save_err_return_trace_index,
        .addrspace_cast,
        => |tag| return cg.fail("TODO: Implement wasm inst: {s}", .{@tagName(tag)}),

        .atomic_load => cg.airAtomicLoad(inst),
        .atomic_store_unordered,
        .atomic_store_monotonic,
        .atomic_store_release,
        .atomic_store_seq_cst,
        // in WebAssembly, all atomic instructions are sequentially ordered.
        => cg.airAtomicStore(inst),
        .atomic_rmw => cg.airAtomicRmw(inst),
        .cmpxchg_weak => cg.airCmpxchg(inst),
        .cmpxchg_strong => cg.airCmpxchg(inst),

        .add_safe,
        .sub_safe,
        .mul_safe,
        .bit_cast_safe,
        .int_cast_safe,
        .int_from_float_safe,
        .int_from_float_optimized_safe,
        => return cg.fail("TODO implement safety_checked_instructions", .{}),

        .work_item_id,
        .work_group_size,
        .work_group_id,
        .spirv_runtime_array_len,
        => unreachable,
    };
}

fn genBody(cg: *CodeGen, body: []const Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ip = &zcu.intern_pool;

    for (body) |inst| {
        if (cg.liveness.isUnused(inst) and !cg.air.mustLower(inst, ip)) {
            continue;
        }
        const old_bookkeeping_value = cg.air_bookkeeping;
        try cg.genInst(inst);

        if (std.debug.runtime_safety and cg.air_bookkeeping < old_bookkeeping_value + 1) {
            std.debug.panic("Missing call to `finishAir` in AIR instruction %{d} ('{t}')", .{
                inst,
                cg.air.instructions.items(.tag)[@backingInt(inst)],
            });
        }
    }
}

fn airRet(cg: *CodeGen, inst: Air.Inst.Index, safety: bool) InnerError!void {
    const zcu = cg.pt.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = operand: {
        // The mode can be without safety while the function has it.
        const ty = cg.typeOf(un_op);
        const is_undef = if (un_op.toInterned()) |val| Value.fromInterned(val).isUndef(zcu) else false;
        if (!safety or !is_undef or cg.wantSafety() or !ty.hasRuntimeBits(zcu))
            break :operand try cg.resolveInst(un_op);
        if (!isByRef(ty, zcu, cg.target)) break :operand try cg.emitBytePatternForLeaf(ty, 0xaa);
        const bytes = try cg.allocStack(ty);
        try cg.memset(.u8, bytes, cg.usizeImm(ty.abiSize(zcu)), .{ .imm32 = 0xaa });
        break :operand bytes;
    };
    if (cg.mir_instructions.len > 0) {
        switch (cg.mir_instructions.items(.tag)[cg.mir_instructions.len - 1]) {
            .return_call_nav, .return_call_indirect => {
                try cg.finishAir(inst, .none, &.{un_op});
                cg.verifyLocalPool();
                return;
            },
            else => {},
        }
    }
    const fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
    const ret_ty = Type.fromInterned(fn_info.return_type);

    // result must be stored in the stack and we return a pointer
    // to the stack instead
    if (cg.return_value != .none) {
        if (firstParamIsPackedSRet(fn_info.cc, ret_ty, zcu, cg.target)) {
            try cg.storePackedBools(cg.return_value, operand, ret_ty);
        } else {
            try cg.store(cg.return_value, operand, ret_ty, .{});
        }
    } else if (fn_info.cc == .wasm_mvp and ret_ty.hasRuntimeBits(zcu)) {
        switch (abi.classifyType(ret_ty, zcu, cg.target)) {
            .direct => |scalar_type| {
                if (!isByRef(ret_ty, zcu, cg.target)) {
                    try cg.emitWValue(operand);
                } else {
                    _ = try cg.load(operand, scalar_type, .{});
                }
            },
            .double_i64, .indirect => unreachable,
            .small_vector => try cg.loadSmallVector(operand, ret_ty),
            .bool_vector => try cg.loadBoolVector(operand, ret_ty),
            .unrolled => |vector| {
                assert(vector.len == 1);
                _ = try cg.load(operand, vector.elem_type, .{});
            },
        }
    } else if (fn_info.cc == .wasm_multivalue and ret_ty.hasRuntimeBits(zcu)) {
        switch (abi.classifyReturnMultiValue(ret_ty, zcu, cg.target)) {
            .direct => |scalar_type| {
                if (!isByRef(ret_ty, zcu, cg.target)) {
                    try cg.emitWValue(operand);
                } else {
                    _ = try cg.load(operand, scalar_type, .{});
                }
            },
            .fields => |fields| {
                for (fields.items[0..fields.len]) |f| {
                    _ = try cg.load(operand, f.ty, .{ .offset = f.offset });
                }
            },
            .indirect => unreachable,
            .small_vector => try cg.loadSmallVector(operand, ret_ty),
            .bool_vector => try cg.loadBoolVector(operand, ret_ty),
            .unrolled => |vector| try cg.loadUnrolledVector(operand, ret_ty, vector.elem_type, vector.len),
        }
    } else if (fn_info.cc == .auto and ret_ty.hasRuntimeBits(zcu)) {
        switch (classifyAutoReturn(ret_ty, zcu, cg.target)) {
            .scalar => try cg.emitWValue(operand),
            .one_field => |f| _ = try cg.load(operand, f.ty, .{ .offset = f.offset }),
            inline .two_fields, .three_fields, .four_fields => |fs| {
                for (fs) |f| {
                    _ = try cg.load(operand, f.ty, .{ .offset = f.offset });
                }
            },
            .sret => unreachable,
        }
    } else {
        if (!ret_ty.hasRuntimeBits(zcu) and ret_ty.isError(zcu)) {
            try cg.addImm32(0);
        } else {
            try cg.emitWValue(operand);
        }
    }
    try cg.restoreStackPointer();
    try cg.addTag(.@"return");

    try cg.finishAir(inst, .none, &.{un_op});
    cg.verifyLocalPool();
}

fn airRetPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const child_type = cg.typeOfIndex(inst).childType(zcu);

    const result = result: {
        if (!child_type.hasRuntimeBits(zcu)) {
            break :result try cg.allocStack(Type.usize); // create pointer to void
        }

        const fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
        const ret_ty: Type = .fromInterned(fn_info.return_type);
        if (firstParamSRet(fn_info.cc, ret_ty, zcu, cg.target) and
            !firstParamIsPackedSRet(fn_info.cc, ret_ty, zcu, cg.target))
        {
            break :result cg.return_value;
        }

        break :result try cg.allocStackPtr(inst);
    };

    return cg.finishAir(inst, result, &.{});
}

fn airRetLoad(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);
    const ret_ty = cg.typeOf(un_op).childType(zcu);

    const fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
    if (!ret_ty.hasRuntimeBits(zcu)) {
        if (ret_ty.isError(zcu)) {
            try cg.addImm32(0);
        }
    } else if (!firstParamSRet(fn_info.cc, Type.fromInterned(fn_info.return_type), zcu, cg.target)) {
        if (fn_info.cc == .wasm_mvp) {
            switch (abi.classifyType(ret_ty, zcu, cg.target)) {
                .direct => |scalar_type| _ = try cg.load(operand, scalar_type, .{}),
                .double_i64, .indirect => unreachable,
                .small_vector => try cg.loadSmallVector(operand, ret_ty),
                .bool_vector => try cg.loadBoolVector(operand, ret_ty),
                .unrolled => |vector| {
                    assert(vector.len == 1);
                    _ = try cg.load(operand, vector.elem_type, .{});
                },
            }
        } else if (fn_info.cc == .wasm_multivalue) {
            switch (abi.classifyReturnMultiValue(ret_ty, zcu, cg.target)) {
                .direct => |scalar_type| _ = try cg.load(operand, scalar_type, .{}),
                .fields => |fields| {
                    for (fields.items[0..fields.len]) |f| {
                        _ = try cg.load(operand, f.ty, .{ .offset = f.offset });
                    }
                },
                .indirect => unreachable,
                .small_vector => try cg.loadSmallVector(operand, ret_ty),
                .bool_vector => try cg.loadBoolVector(operand, ret_ty),
                .unrolled => |vector| for (0..vector.len) |index| {
                    _ = try cg.load(operand, vector.elem_type, .{ .offset = index * vector.elem_type.abiSize(zcu) });
                },
            }
        } else if (fn_info.cc == .auto) {
            switch (classifyAutoReturn(ret_ty, zcu, cg.target)) {
                .scalar => _ = try cg.load(operand, ret_ty, .{}),
                .one_field => |f| _ = try cg.load(operand, f.ty, .{ .offset = f.offset }),
                inline .two_fields, .three_fields, .four_fields => |fs| {
                    for (fs) |f| {
                        _ = try cg.load(operand, f.ty, .{ .offset = f.offset });
                    }
                },
                .sret => unreachable,
            }
        } else {
            _ = try cg.load(operand, ret_ty, .{});
        }
    } else if (firstParamIsPackedSRet(fn_info.cc, ret_ty, zcu, cg.target)) {
        try cg.storePackedBools(cg.return_value, operand, ret_ty);
    }

    try cg.restoreStackPointer();
    try cg.addTag(.@"return");
    try cg.finishAir(inst, .none, &.{un_op});
    cg.verifyLocalPool();
}

fn ptrToNav(ip: *const InternPool, val: Value) ?InternPool.Nav.Index {
    return switch (ip.indexToKey(val.toIntern())) {
        .ptr => |ptr| switch (ptr.base_addr) {
            .nav => |nav| if (ptr.byte_offset == 0) nav else null,
            else => null,
        },
        else => null,
    };
}

fn airCall(cg: *CodeGen, inst: Air.Inst.Index, modifier: std.lang.CallModifier) InnerError!void {
    const call = cg.air.unwrapCall(inst);
    const args = call.args;
    const ty = cg.typeOf(call.callee);

    const pt = cg.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;

    const fn_ty = switch (ty.zigTypeTag(zcu)) {
        .@"fn" => ty,
        .pointer => ty.childType(zcu),
        else => unreachable,
    };
    const ret_ty = fn_ty.fnReturnType(zcu);
    const fn_info = zcu.typeToFunc(fn_ty).?;
    const fixed_arg_count = fn_info.param_types.len;
    if (modifier == .always_tail and fn_info.is_var_args) {
        return cg.fail("TODO implement variadic tail calls for wasm", .{});
    }
    var is_return_call = modifier == .always_tail and cg.target.cpu.has(.wasm, .tail_call);
    if (is_return_call and cg.call_copy_args.contains(inst)) {
        is_return_call = false;
    }
    const first_param_sret = firstParamSRet(fn_info.cc, Type.fromInterned(fn_info.return_type), zcu, cg.target);
    if (is_return_call) {
        const caller_fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
        const caller_ret_ty = Type.fromInterned(caller_fn_info.return_type);
        const caller_sret = firstParamSRet(caller_fn_info.cc, caller_ret_ty, zcu, cg.target);
        if (caller_sret != first_param_sret) {
            is_return_call = false;
        } else if (first_param_sret) {
            if (cg.return_value == .none or
                ret_ty.abiSize(zcu) > caller_ret_ty.abiSize(zcu) or
                ret_ty.abiAlignment(zcu).compareStrict(.gt, caller_ret_ty.abiAlignment(zcu)))
            {
                is_return_call = false;
            }
        } else if (ret_ty.toIntern() != caller_ret_ty.toIntern()) {
            is_return_call = false;
        }
    }
    if (is_return_call) {
        var indirect_idx: usize = 0;
        for (args, 0..) |arg, arg_i| {
            if (fn_info.is_var_args and arg_i >= fixed_arg_count) break;
            const arg_ty = cg.typeOf(arg);
            if (!arg_ty.hasRuntimeBits(zcu)) continue;
            const is_c_indirect = switch (fn_info.cc) {
                .wasm_mvp => abi.classifyType(arg_ty, zcu, cg.target) == .indirect,
                .wasm_multivalue => abi.classifyParamMultiValue(arg_ty, zcu, cg.target) == .indirect,
                else => false,
            };
            if (is_c_indirect) {
                if (cg.callerIndirectSlotForArg(indirect_idx, arg_ty) == null) {
                    is_return_call = false;
                    break;
                }
                indirect_idx += 1;
            } else {
                const is_other_byref = switch (fn_info.cc) {
                    .wasm_mvp, .wasm_multivalue => false,
                    .auto => isByRef(arg_ty, zcu, cg.target) and classifyAutoParam(arg_ty, zcu, cg.target) == .by_ref,
                    else => isByRef(arg_ty, zcu, cg.target),
                };
                if (is_other_byref) {
                    const arg_val = try cg.resolveInst(arg);
                    if (arg_val == .stack_offset or cg.argMayPointToCallerStack(arg, arg_ty)) {
                        is_return_call = false;
                        break;
                    }
                }
            }
            if (cg.argMayPointToCallerStack(arg, arg_ty)) {
                is_return_call = false;
                break;
            }
        }
    }

    const callee: ?InternPool.Nav.Index = blk: {
        const func_val: Value = .fromInterned(call.callee.toInterned() orelse break :blk null);

        // A direct call needs the type of the function. An indirect call checks it at run time.
        if (ptrToNav(ip, func_val)) |nav| if (ip.getNav(nav).resolved.?.type != fn_ty.toIntern()) break :blk null;

        switch (ip.indexToKey(func_val.toIntern())) {
            inline .func, .@"extern" => |x| break :blk x.owner_nav,
            .ptr => |ptr| if (ptr.byte_offset == 0) switch (ptr.base_addr) {
                .nav => |nav| break :blk nav,
                else => {},
            },
            else => {},
        }
        return cg.fail("unable to lower callee to a function index", .{});
    };

    const packed_sret = firstParamIsPackedSRet(fn_info.cc, ret_ty, zcu, cg.target);
    const sret: WValue = if (!first_param_sret)
        .none
    else if (is_return_call)
        cg.return_value
    else if (packed_sret)
        try cg.allocPackedBools(ret_ty)
    else
        try cg.allocStack(ret_ty);

    const varargs_buf: WValue = if (fn_info.is_var_args) buf: {
        var varargs_size: u32 = 0;
        var varargs_align: Alignment = .@"4";

        for (args[fixed_arg_count..]) |arg| {
            const arg_ty = cg.typeOf(arg);
            if (!arg_ty.hasRuntimeBits(zcu)) continue;

            const slot = try cg.variadicSlot(arg_ty);
            varargs_align = varargs_align.max(slot.alignment);
            varargs_size = @intCast(slot.alignment.forward(varargs_size));
            varargs_size += slot.size;
        }

        if (varargs_size == 0) varargs_size = 1;

        const buffer = try cg.allocStackBytes(varargs_size, varargs_align);

        var offset: u32 = 0;
        for (args[fixed_arg_count..]) |arg| {
            const arg_ty = cg.typeOf(arg);
            if (!arg_ty.hasRuntimeBits(zcu)) continue;

            const arg_val = try cg.resolveInst(arg);
            const slot = try cg.variadicSlot(arg_ty);
            const slot_val = if (slot.ty.toIntern() == arg_ty.toIntern()) arg_val else copy: {
                // The callee owns the memory.
                const arg_size = std.math.cast(u32, arg_ty.abiSize(zcu)) orelse {
                    return cg.fail("argument type {f} too large for wasm varargs buffer", .{arg_ty.fmt(zcu)});
                };
                const copy = try cg.allocStackBytes(arg_size, arg_ty.abiAlignment(zcu));
                try cg.store(copy, arg_val, arg_ty, .{});
                break :copy copy;
            };

            offset = @intCast(slot.alignment.forward(offset));
            if (abi.isBoolVector(slot.ty, zcu)) {
                try cg.storePackedBools(try cg.offsetPointer(buffer, offset), slot_val, slot.ty);
            } else {
                try cg.store(buffer, slot_val, slot.ty, .{ .offset = offset });
            }
            offset += slot.size;
        }

        break :buf buffer;
    } else .none;

    const IndirectCopy = struct {
        dst: WValue,
        tmp: WValue,
        ty: Type,
    };
    var indirect_copies = std.ArrayList(IndirectCopy).empty;
    defer indirect_copies.deinit(cg.gpa);

    if (is_return_call and (fn_info.cc == .wasm_mvp or fn_info.cc == .wasm_multivalue)) {
        var indirect_idx: usize = 0;
        for (args, 0..) |arg, arg_i| {
            if (fn_info.is_var_args and arg_i >= fixed_arg_count) break;
            const arg_ty = cg.typeOf(arg);
            if (!arg_ty.hasRuntimeBits(zcu)) continue;
            const is_ind = if (fn_info.cc == .wasm_mvp)
                abi.classifyType(arg_ty, zcu, cg.target) == .indirect
            else
                abi.classifyParamMultiValue(arg_ty, zcu, cg.target) == .indirect;
            if (!is_ind) continue;
            const arg_val = try cg.resolveInst(arg);
            const dst = cg.callerIndirectSlotForArg(indirect_idx, arg_ty).?;
            indirect_idx += 1;
            if (!std.meta.eql(arg_val, dst)) {
                const tmp = try cg.allocStack(arg_ty);
                try cg.store(tmp, arg_val, arg_ty, .{});
                try indirect_copies.append(cg.gpa, .{ .dst = dst, .tmp = tmp, .ty = arg_ty });
            }
        }
    }

    if (first_param_sret) {
        try cg.emitWValue(sret);
    }

    const copy_arg_mask = cg.call_copy_args.get(inst) orelse 0;
    var copy_arg_cursor: u32 = 0;
    var tail_indirect_idx: usize = 0;
    for (args, 0..) |arg, arg_i| {
        if (fn_info.is_var_args and arg_i >= fixed_arg_count) break;

        const arg_ty = cg.typeOf(arg);
        if (!arg_ty.hasRuntimeBits(zcu)) continue;

        const arg_val = try cg.resolveInst(arg);
        if (arg_i < 32 and (copy_arg_mask & (@as(u32, 1) << @intCast(arg_i))) != 0) {
            const arg_align = arg_ty.abiAlignment(zcu);
            const arg_size = arg_ty.abiSize(zcu);
            const copy_off: u32 = @intCast(arg_align.forward(copy_arg_cursor));
            copy_arg_cursor = copy_off + @as(u32, @intCast(arg_size));
            const stack_copy: WValue = .{ .stack_offset = .{ .value = copy_off } };
            if (arg_size >= 16 and (cg.target.cpu.has(.wasm, .bulk_memory) or cg.target.cpu.has(.wasm, .bulk_memory_opt))) {
                try cg.emitWValue(stack_copy);
                try cg.emitWValue(arg_val);
                try cg.emitWValue(cg.usizeImm(arg_size));
                try cg.addExtended(.memory_copy);
            } else {
                try cg.store(stack_copy, arg_val, arg_ty, .{});
            }
            try cg.lowerArg(fn_info.cc, arg_ty, stack_copy);
            continue;
        }
        if (is_return_call and (fn_info.cc == .wasm_mvp or fn_info.cc == .wasm_multivalue)) {
            const is_ind = if (fn_info.cc == .wasm_mvp)
                abi.classifyType(arg_ty, zcu, cg.target) == .indirect
            else
                abi.classifyParamMultiValue(arg_ty, zcu, cg.target) == .indirect;
            if (is_ind) {
                const dst = cg.callerIndirectSlotForArg(tail_indirect_idx, arg_ty).?;
                tail_indirect_idx += 1;
                try cg.emitWValue(dst);
                continue;
            }
        }
        try cg.lowerArg(fn_info.cc, arg_ty, arg_val);
    }

    for (indirect_copies.items) |c| {
        try cg.store(c.dst, c.tmp, c.ty, .{});
    }

    if (fn_info.is_var_args) {
        try cg.emitWValue(varargs_buf);
    }

    if (callee) |nav_index| {
        if (is_return_call) {
            try cg.restoreStackPointer();
            try cg.addInst(.{ .tag = .return_call_nav, .data = .{ .nav_index = nav_index } });
        } else {
            try cg.addInst(.{ .tag = .call_nav, .data = .{ .nav_index = nav_index } });
        }
    } else {
        // in this case we call a function pointer
        // so load its value onto the stack
        assert(ty.zigTypeTag(zcu) == .pointer);
        const operand = try cg.resolveInst(call.callee);
        try cg.emitWValue(operand);

        try cg.mir_func_tys.put(cg.gpa, fn_ty.toIntern(), {});
        if (is_return_call) {
            try cg.restoreStackPointer();
            try cg.addInst(.{
                .tag = .return_call_indirect,
                .data = .{ .ip_index = fn_ty.toIntern() },
            });
        } else {
            try cg.addInst(.{
                .tag = .call_indirect,
                .data = .{ .ip_index = fn_ty.toIntern() },
            });
        }
    }

    const result_value = result_value: {
        if (is_return_call) {
            break :result_value .none;
        } else if (!ret_ty.hasRuntimeBits(zcu) and !ret_ty.isError(zcu)) {
            break :result_value .none;
        } else if (packed_sret) {
            break :result_value try cg.loadPackedBools(sret, ret_ty);
        } else if (first_param_sret) {
            if (isByRef(ret_ty, zcu, cg.target)) break :result_value sret;
            break :result_value try cg.load(sret, ret_ty, .{});
        } else if (zcu.typeToFunc(fn_ty).?.cc == .wasm_mvp) {
            switch (abi.classifyType(ret_ty, zcu, cg.target)) {
                .direct => |scalar_type| {
                    if (!isByRef(ret_ty, zcu, cg.target)) {
                        const result_local = try cg.allocLocal(ret_ty);
                        try cg.addLocal(.local_set, result_local.local);
                        break :result_value result_local;
                    } else {
                        var result_local = try cg.allocLocal(scalar_type);
                        defer result_local.free(cg);
                        try cg.addLocal(.local_set, result_local.local);
                        const result = try cg.allocStack(ret_ty);
                        try cg.store(result, result_local, scalar_type, .{});
                        break :result_value result;
                    }
                },
                .double_i64, .indirect => unreachable,
                .small_vector => {
                    var result_local = try cg.allocLocal(.vector_16_u8);
                    defer result_local.free(cg);
                    try cg.addLocal(.local_set, result_local.local);
                    break :result_value try cg.storeSmallVector(result_local);
                },
                .bool_vector => {
                    var result_local = try cg.allocLocal(.vector_16_u8);
                    defer result_local.free(cg);
                    try cg.addLocal(.local_set, result_local.local);
                    break :result_value try cg.storeBoolVector(result_local, ret_ty);
                },
                .unrolled => |vector| {
                    assert(vector.len == 1);
                    break :result_value try cg.storeUnrolledVector(ret_ty, vector.elem_type, vector.len);
                },
            }
        } else if (fn_info.cc == .wasm_multivalue) {
            switch (abi.classifyReturnMultiValue(ret_ty, zcu, cg.target)) {
                .direct => |scalar_type| {
                    if (!isByRef(ret_ty, zcu, cg.target)) {
                        const result_local = try cg.allocLocal(ret_ty);
                        try cg.addLocal(.local_set, result_local.local);
                        break :result_value result_local;
                    } else {
                        var result_local = try cg.allocLocal(scalar_type);
                        defer result_local.free(cg);
                        try cg.addLocal(.local_set, result_local.local);
                        const result = try cg.allocStack(ret_ty);
                        try cg.store(result, result_local, scalar_type, .{});
                        break :result_value result;
                    }
                },
                .fields => |fields| {
                    const fs = fields.items[0..fields.len];
                    if (cg.liveness.isUnused(inst)) {
                        for (fs) |_| {
                            try cg.addTag(.drop);
                        }
                        break :result_value .none;
                    }
                    var res_locals: [abi.max_multivalue_return_wasm_vals]WValue = undefined;
                    var i: usize = fs.len;
                    while (i > 0) {
                        i -= 1;
                        res_locals[i] = try cg.allocLocal(fs[i].ty);
                        try cg.addLocal(.local_set, res_locals[i].local);
                    }
                    defer for (res_locals[0..fs.len]) |*loc| loc.free(cg);
                    const result = try cg.allocStack(ret_ty);
                    for (fs, res_locals[0..fs.len]) |f, loc| {
                        try cg.store(result, loc, f.ty, .{ .offset = f.offset });
                    }
                    break :result_value result;
                },
                .indirect => unreachable,
                .small_vector => {
                    var result_local = try cg.allocLocal(.vector_16_u8);
                    defer result_local.free(cg);
                    try cg.addLocal(.local_set, result_local.local);
                    break :result_value try cg.storeSmallVector(result_local);
                },
                .bool_vector => {
                    var result_local = try cg.allocLocal(.vector_16_u8);
                    defer result_local.free(cg);
                    try cg.addLocal(.local_set, result_local.local);
                    break :result_value try cg.storeBoolVector(result_local, ret_ty);
                },
                .unrolled => |vector| {
                    const result = try cg.storeUnrolledVector(ret_ty, vector.elem_type, vector.len);
                    if (isByRef(ret_ty, zcu, cg.target)) break :result_value result;
                    break :result_value try cg.load(result, ret_ty, .{});
                },
            }
        } else if (fn_info.cc == .auto and ret_ty.hasRuntimeBits(zcu)) {
            switch (classifyAutoReturn(ret_ty, zcu, cg.target)) {
                .scalar => {
                    const result_local = try cg.allocLocal(ret_ty);
                    try cg.addLocal(.local_set, result_local.local);
                    break :result_value result_local;
                },
                .one_field => |f| {
                    if (cg.liveness.isUnused(inst)) {
                        try cg.addTag(.drop);
                        break :result_value .none;
                    }
                    const result = try cg.allocStack(ret_ty);
                    if (result == .promoted) {
                        const pf0 = cg.findPromotedField(result.promoted.slot, f.offset, @intCast(f.ty.abiSize(zcu)));
                        if (pf0.is_read) {
                            try cg.addLocal(.local_set, pf0.local);
                        } else {
                            try cg.addTag(.drop);
                        }
                    } else {
                        var local0 = try cg.allocLocal(f.ty);
                        defer local0.free(cg);
                        try cg.addLocal(.local_set, local0.local);
                        try cg.store(result, local0, f.ty, .{ .offset = f.offset });
                    }
                    break :result_value result;
                },
                inline .two_fields, .three_fields, .four_fields => |fs| {
                    if (cg.liveness.isUnused(inst)) {
                        for (fs) |_| {
                            try cg.addTag(.drop);
                        }
                        break :result_value .none;
                    }
                    const result = try cg.allocStack(ret_ty);
                    if (result == .promoted) {
                        var i: usize = fs.len;
                        while (i > 0) {
                            i -= 1;
                            const f = fs[i];
                            const pf = cg.findPromotedField(result.promoted.slot, f.offset, @intCast(f.ty.abiSize(zcu)));
                            if (pf.is_read) {
                                try cg.addLocal(.local_set, pf.local);
                            } else {
                                try cg.addTag(.drop);
                            }
                        }
                    } else {
                        var res_locals: [fs.len]WValue = undefined;
                        var i: usize = fs.len;
                        while (i > 0) {
                            i -= 1;
                            res_locals[i] = try cg.allocLocal(fs[i].ty);
                            try cg.addLocal(.local_set, res_locals[i].local);
                        }
                        defer for (&res_locals) |*loc| loc.free(cg);
                        for (fs, res_locals) |f, loc| {
                            try cg.store(result, loc, f.ty, .{ .offset = f.offset });
                        }
                    }
                    break :result_value result;
                },
                .sret => unreachable,
            }
        } else {
            const result_local = try cg.allocLocal(ret_ty);
            try cg.addLocal(.local_set, result_local.local);
            break :result_value result_local;
        }
    };

    var bt = cg.liveness.iterateBigTomb(inst);
    cg.feed(&bt, call.callee);
    for (args) |arg| cg.feed(&bt, arg);
    if (result_value == .none and !cg.liveness.isUnused(inst)) {
        try cg.values.putNoClobber(cg.gpa, inst.toRef(), .none);
    }
    return cg.finishAirResult(inst, result_value);
}

fn callerIndirectSlotForArg(cg: *const CodeGen, target_indirect_idx: usize, arg_ty: Type) ?WValue {
    const zcu = cg.pt.zcu;
    const caller_fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
    if (caller_fn_info.cc != .wasm_mvp and caller_fn_info.cc != .wasm_multivalue) return null;

    var slot: usize = 0;
    var indirect_idx: usize = 0;
    for (caller_fn_info.param_types.get(&zcu.intern_pool)) |param_ip| {
        const param_ty: Type = .fromInterned(param_ip);
        if (!param_ty.hasRuntimeBits(zcu)) continue;
        if (caller_fn_info.cc == .wasm_mvp) {
            switch (abi.classifyType(param_ty, zcu, cg.target)) {
                .direct, .small_vector, .bool_vector => slot += 1,
                .double_i64 => slot += 2,
                .unrolled => |vector| slot += vector.len,
                .indirect => {
                    if (indirect_idx == target_indirect_idx) {
                        if (slot < cg.args.len and
                            arg_ty.abiSize(zcu) <= param_ty.abiSize(zcu) and
                            !arg_ty.abiAlignment(zcu).compareStrict(.gt, param_ty.abiAlignment(zcu)))
                        {
                            return cg.args[slot];
                        }
                        return null;
                    }
                    indirect_idx += 1;
                    slot += 1;
                },
            }
        } else {
            switch (abi.classifyParamMultiValue(param_ty, zcu, cg.target)) {
                .direct, .small_vector, .bool_vector => slot += 1,
                .double_i64 => slot += 2,
                .fields => |fields| slot += fields.len,
                .unrolled => |vector| slot += vector.len,
                .indirect => {
                    if (indirect_idx == target_indirect_idx) {
                        if (slot < cg.args.len and
                            arg_ty.abiSize(zcu) <= param_ty.abiSize(zcu) and
                            !arg_ty.abiAlignment(zcu).compareStrict(.gt, param_ty.abiAlignment(zcu)))
                        {
                            return cg.args[slot];
                        }
                        return null;
                    }
                    indirect_idx += 1;
                    slot += 1;
                },
            }
        }
    }
    return null;
}

fn typeMayHoldStackAddress(ty: Type, zcu: *const Zcu, depth: u8) bool {
    if (depth > 8) return true;
    const ip = &zcu.intern_pool;
    return switch (ty.zigTypeTag(zcu)) {
        .pointer => true,
        .optional => typeMayHoldStackAddress(ty.optionalChild(zcu), zcu, depth + 1),
        .error_union => typeMayHoldStackAddress(ty.errorUnionPayload(zcu), zcu, depth + 1),
        .array => typeMayHoldStackAddress(ty.childType(zcu), zcu, depth + 1),
        .vector => typeMayHoldStackAddress(ty.childType(zcu), zcu, depth + 1),
        .@"struct" => blk: {
            if (zcu.typeToPackedStruct(ty) != null) break :blk true;
            const struct_type = zcu.typeToStruct(ty).?;
            for (struct_type.field_types.get(ip)) |field_ip| {
                const field_ty: Type = .fromInterned(field_ip);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                if (typeMayHoldStackAddress(field_ty, zcu, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => blk: {
            const union_type = zcu.typeToUnion(ty).?;
            if (union_type.layout == .@"packed") break :blk true;
            for (union_type.field_types.get(ip)) |field_ip| {
                const field_ty: Type = .fromInterned(field_ip);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                if (typeMayHoldStackAddress(field_ty, zcu, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn hasEscapedStackAllocToMemory(cg: *const CodeGen) bool {
    const air_tags = cg.air.instructions.items(.tag);
    const air_data = cg.air.instructions.items(.data);
    for (air_tags, 0..) |tag, idx| {
        switch (tag) {
            .store, .store_safe => {
                const bin = air_data[idx].bin_op;
                if (cg.refDerivedFromStackAllocInner(bin.rhs, 0, false)) return true;
            },
            .call, .call_never_tail, .call_never_inline => {
                const pl_op = air_data[idx].pl_op;
                const extra = cg.air.extraData(Air.Call, pl_op.payload);
                const args: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |arg| {
                    if (cg.refDerivedFromStackAllocInner(arg, 0, false)) return true;
                }
            },
            else => {},
        }
    }
    return false;
}

fn refDerivedFromStackAlloc(cg: *const CodeGen, ref: Air.Inst.Ref, depth: u8) bool {
    return cg.refDerivedFromStackAllocInner(ref, depth, true);
}

fn refDerivedFromStackAllocInner(cg: *const CodeGen, ref: Air.Inst.Ref, depth: u8, check_loads: bool) bool {
    if (depth > 16) return true;
    const inst = ref.toIndex() orelse return false;
    const zcu = cg.pt.zcu;
    const ref_ty = cg.typeOf(ref);
    if (!isByRef(ref_ty, zcu, cg.target)) {
        if (cg.values.get(ref)) |wval| {
            if (wval == .stack_offset) return true;
        }
    }
    const air_tags = cg.air.instructions.items(.tag);
    const air_data = cg.air.instructions.items(.data);
    return switch (air_tags[@backingInt(inst)]) {
        .alloc => !cg.promoted_insts.contains(inst) and !cg.readonly_alloc_aliases.contains(inst),
        .ret_addr, .frame_addr => true,
        .bit_cast,
        .ptr_cast,
        .int_from_ptr,
        .ptr_from_int,
        .int_cast,
        .trunc,
        .not,
        .clz,
        .ctz,
        .popcount,
        .byte_swap,
        .bit_reverse,
        .abs,
        .array_to_slice,
        .optional_payload,
        .optional_payload_ptr,
        .wrap_optional,
        .unwrap_errunion_payload,
        .unwrap_errunion_payload_ptr,
        .wrap_errunion_payload,
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        .slice_ptr,
        => cg.refDerivedFromStackAllocInner(air_data[@backingInt(inst)].ty_op.operand, depth + 1, check_loads),
        .struct_field_ptr, .agg_field_val => blk: {
            const extra = cg.air.extraData(Air.StructField, air_data[@backingInt(inst)].ty_pl.payload).data;
            break :blk cg.refDerivedFromStackAllocInner(extra.struct_operand, depth + 1, check_loads);
        },
        .ptr_add, .ptr_sub, .ptr_elem_ptr, .slice_elem_ptr, .slice => blk: {
            const bin = cg.air.extraData(Air.Bin, air_data[@backingInt(inst)].ty_pl.payload).data;
            break :blk cg.refDerivedFromStackAllocInner(bin.lhs, depth + 1, check_loads);
        },
        .add, .add_wrap, .sub, .sub_wrap, .bit_and, .bit_or, .xor => blk: {
            const bin = air_data[@backingInt(inst)].bin_op;
            break :blk cg.refDerivedFromStackAllocInner(bin.lhs, depth + 1, check_loads) or
                cg.refDerivedFromStackAllocInner(bin.rhs, depth + 1, check_loads);
        },
        .aggregate_init => blk: {
            const ty_pl = air_data[@backingInt(inst)].ty_pl;
            const len: usize = @intCast(ref_ty.arrayLen(zcu));
            const elements: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[ty_pl.payload..][0..len]);
            for (elements) |elem| {
                if (cg.refDerivedFromStackAllocInner(elem, depth + 1, check_loads)) break :blk true;
            }
            break :blk false;
        },
        .union_init => blk: {
            const ty_pl = air_data[@backingInt(inst)].ty_pl;
            const extra = cg.air.extraData(Air.UnionInit, ty_pl.payload).data;
            break :blk cg.refDerivedFromStackAllocInner(extra.init, depth + 1, check_loads);
        },
        .load => check_loads and typeMayHoldStackAddress(ref_ty, zcu, 0) and cg.hasEscapedStackAllocToMemory(),
        else => false,
    };
}

fn argMayPointToCallerStack(cg: *const CodeGen, arg: Air.Inst.Ref, arg_ty: Type) bool {
    _ = arg_ty;
    return cg.refDerivedFromStackAlloc(arg, 0);
}

fn airVaStart(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    try cg.emitWValue(cg.varargs);
    return cg.finishAir(inst, .stack, &.{});
}

fn airVaEnd(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    return cg.finishAir(inst, .none, &.{un_op});
}

fn airVaCopy(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);

    const result = try cg.load(operand, .usize, .{});

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

/// The part of the buffer for one variadic argument.
const VariadicSlot = struct {
    /// C has a pointer in the buffer for most structs and unions.
    ty: Type,
    size: u32,
    alignment: Alignment,
};

fn variadicSlot(cg: *CodeGen, arg_ty: Type) InnerError!VariadicSlot {
    const zcu = cg.pt.zcu;
    const ty: Type = switch (abi.classifyTypeForLlvm(arg_ty, zcu)) {
        .direct => arg_ty,
        .indirect => .usize,
    };
    const size_in_c = if (abi.isBoolVector(ty, zcu)) @divCeil(ty.vectorLen(zcu), 8) else ty.abiSize(zcu);
    var size = std.math.cast(u32, size_in_c) orelse
        return cg.fail("argument type {f} too large for wasm varargs buffer", .{ty.fmt(zcu)});
    var alignment = ty.abiAlignment(zcu);
    if (ty.zigTypeTag(zcu) == .vector) {
        // In C, the size of a vector is a power of two, and the alignment is the same.
        size = std.math.ceilPowerOfTwo(u32, size) catch
            return cg.fail("argument type {f} too large for wasm varargs buffer", .{ty.fmt(zcu)});
        alignment = .fromByteUnits(size);
    }
    return .{ .ty = ty, .size = std.mem.alignForward(u32, size, 4), .alignment = alignment };
}

fn airVaArg(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);

    const ty = cg.typeOfIndex(inst);

    if (!ty.hasRuntimeBits(zcu)) {
        return cg.finishAir(inst, .none, &.{ty_op.operand});
    }

    const is_f32_va_arg = ty.toIntern() == .f32_type;
    const slot = try cg.variadicSlot(if (is_f32_va_arg) .f64 else ty);
    const abi_align: u32 = @intCast(slot.alignment.toByteUnits().?);

    var arg_ptr = try cg.allocLocal(.usize);
    defer arg_ptr.free(cg);
    _ = try cg.load(operand, .usize, .{});

    if (abi_align > 1) {
        switch (cg.ptr_size) {
            .wasm32 => {
                try cg.addImm32(abi_align - 1);
                try cg.addTag(.i32_add);
                try cg.addImm32(~(abi_align - 1));
                try cg.addTag(.i32_and);
            },
            .wasm64 => {
                try cg.addImm64(abi_align - 1);
                try cg.addTag(.i64_add);
                try cg.addImm64(~@as(u64, abi_align - 1));
                try cg.addTag(.i64_and);
            },
        }
    }

    try cg.addLocal(.local_set, arg_ptr.local);

    try cg.emitWValue(operand);
    try cg.emitWValue(arg_ptr);
    switch (cg.ptr_size) {
        .wasm32 => {
            try cg.addImm32(slot.size);
            try cg.addTag(.i32_add);
        },
        .wasm64 => {
            try cg.addImm64(slot.size);
            try cg.addTag(.i64_add);
        },
    }
    try cg.store(.stack, .stack, .usize, .{});

    const result = if (is_f32_va_arg) result: {
        const promoted = try cg.load(arg_ptr, .f64, .{});
        try cg.emitWValue(promoted);
        try cg.addTag(.f32_demote_f64);

        const result_local = try cg.allocLocal(Type.f32);
        try cg.addLocal(.local_set, result_local.local);
        break :result result_local;
    } else if (slot.ty.toIntern() != ty.toIntern()) result: {
        _ = try cg.load(arg_ptr, .usize, .{});
        try cg.addLocal(.local_set, arg_ptr.local);
        break :result try cg.load(arg_ptr, ty, .{});
    } else if (abi.isBoolVector(ty, zcu))
        try cg.loadPackedBools(arg_ptr, ty)
    else
        try cg.load(arg_ptr, ty, .{});

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airAlloc(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    if (cg.readonly_alloc_aliases.get(inst)) |src_ref| {
        if (cg.values.get(src_ref)) |value| {
            if (value == .local and value.local >= cg.wasm_param_count) {
                const local = &cg.local_pool.locals.items[value.local - cg.wasm_param_count];
                assert(local.ref_count > 0);
                local.ref_count += 1;
            }
            return cg.finishAir(inst, value, &.{});
        }
        return cg.finishAir(inst, .none, &.{});
    }
    const value = try cg.allocStackPtr(inst);
    return cg.finishAir(inst, value, &.{});
}

fn airStore(cg: *CodeGen, inst: Air.Inst.Index, safety: bool) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    if (cg.elided_init_stores.contains(inst)) {
        if (!cg.values.contains(bin_op.lhs)) {
            const value = try cg.resolveInst(bin_op.rhs);
            if (value == .local and value.local >= cg.wasm_param_count) {
                const local = &cg.local_pool.locals.items[value.local - cg.wasm_param_count];
                assert(local.ref_count > 0);
                local.ref_count += 1;
            }
            try cg.values.putNoClobber(cg.gpa, bin_op.lhs, value);
        }
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    const lhs = try cg.resolveInst(bin_op.lhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const elem_ty = ptr_ty.childType(zcu);
    const rhs_is_undef = if (bin_op.rhs.toInterned()) |i| Value.fromInterned(i).isUndef(zcu) else false;

    if (!safety and rhs_is_undef) {
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    const offset: u64 = switch (ptr_info.flags.vector_index) {
        .none => offset: {
            assert(ptr_info.packed_offset.host_size == 0); // legalize .expand_packed_store
            break :offset 0;
        },
        else => |index| @backingInt(index) * elem_ty.abiSize(zcu),
    };

    if (safety and rhs_is_undef and isByRef(elem_ty, zcu, cg.target)) {
        const dst = try cg.offsetPointer(lhs, offset);
        try cg.memset(.u8, dst, cg.usizeImm(elem_ty.abiSize(zcu)), .{ .imm32 = 0xaa });
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    if (bin_op.rhs.toIndex()) |rhs_idx| {
        if (cg.deferred_union_inits.get(rhs_idx)) |info| {
            const effective_align = elem_ty.abiAlignment(zcu).minStrict(ptr_ty.ptrAlignment(zcu));
            if (info.field_ty.hasRuntimeBits(zcu) and !info.payload_is_undef) {
                const payload = try cg.resolveInst(bin_op.rhs);
                try cg.store(lhs, payload, info.field_ty, .{
                    .offset = offset + info.payload_offset,
                    .alignment = effective_align,
                });
            }
            if (info.tag_size > 0) {
                try cg.store(lhs, info.tag_int, info.tag_ty, .{
                    .offset = offset + info.tag_offset,
                    .alignment = effective_align,
                });
            }
            return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
        }
    }

    const rhs = try cg.resolveInst(bin_op.rhs);

    try cg.store(lhs, rhs, elem_ty, .{
        .offset = offset,
        .alignment = ptr_ty.ptrAlignment(zcu),
    });
    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

const MemArg = struct {
    offset: u64 = 0,
    alignment: Alignment = .none,
};

fn store(cg: *CodeGen, lhs: WValue, rhs: WValue, ty: Type, memarg: MemArg) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const abi_size = ty.abiSize(zcu);

    if (!ty.hasRuntimeBits(zcu)) return;

    const natural_alignment = ty.abiAlignment(zcu);
    // wasm memory instruction alignment is <= access width
    const alignment = if (memarg.alignment == .none)
        natural_alignment
    else
        natural_alignment.minStrict(memarg.alignment);

    if (isByRef(ty, zcu, cg.target)) {
        assert(!(lhs != .stack and rhs == .stack));
        const ip = &zcu.intern_pool;
        if (!cg.wantSafety() and lhs != .promoted and lhs != .stack and
            rhs == .uav_ref and rhs.uav_ref.offset == 0 and
            ip.typeOf(rhs.uav_ref.ip_index) == ty.toIntern())
        {
            switch (ip.indexToKey(rhs.uav_ref.ip_index)) {
                .un => |un| if (un.tag != .none and ty.containerLayout(zcu) == .auto) {
                    const union_obj = zcu.typeToUnion(ty).?;
                    const field_index = zcu.unionTagFieldIndex(union_obj, Value.fromInterned(un.tag)).?;
                    const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[field_index]);
                    const layout = ty.unionGetLayout(zcu);
                    if (field_ty.abiSize(zcu) + layout.tag_size < abi_size and !isByRef(field_ty, zcu, cg.target)) {
                        const tag_first = layout.tag_align.compare(.gte, layout.payload_align);
                        const payload_offset: u64 = if (tag_first) layout.tag_size else 0;
                        const tag_offset: u64 = if (tag_first) 0 else layout.payload_size;
                        const payload_val = Value.fromInterned(un.val);
                        if (field_ty.hasRuntimeBits(zcu) and !payload_val.isUndef(zcu)) {
                            const payload_wval = try cg.lowerConstant(payload_val);
                            try cg.store(lhs, payload_wval, field_ty, .{
                                .offset = memarg.offset + payload_offset,
                                .alignment = alignment,
                            });
                        }
                        if (layout.tag_size > 0) {
                            const tag_ty: Type = .fromInterned(union_obj.enum_tag_type);
                            const tag_wval = try cg.lowerConstant(Value.fromInterned(un.tag));
                            try cg.store(lhs, tag_wval, tag_ty, .{
                                .offset = memarg.offset + tag_offset,
                                .alignment = alignment,
                            });
                        }
                        return;
                    }
                },
                .opt => |opt| if (!ty.optionalReprIsPayload(zcu) and !ty.isPtrAtRuntime(zcu)) {
                    const payload_ty = ty.optionalChild(zcu);
                    if (opt.val == .none) {
                        const tag_offset = memarg.offset + payload_ty.abiSize(zcu);
                        return cg.store(lhs, .{ .imm32 = 0 }, Type.u8, .{
                            .offset = tag_offset,
                            .alignment = .@"1",
                        });
                    }
                },
                else => {},
            }
        }
        const offset_ptr = try cg.offsetPointer(lhs, memarg.offset);
        return cg.memcpy(offset_ptr, rhs, cg.usizeImm(abi_size));
    }

    if (lhs == .promoted) {
        const target_offset = lhs.promoted.offset + @as(u32, @intCast(memarg.offset));
        const size: u32 = @intCast(abi_size);
        const f = cg.findPromotedFieldContaining(lhs.promoted.slot, target_offset, size);
        if (!f.is_read) {
            if (rhs == .stack) try cg.addTag(.drop);
            return;
        }
        if (f.size != size) {
            assert(f.ty.zigTypeTag(zcu) == .vector);
            const lane: u8 = @intCast((target_offset - f.offset) / size);
            const updated = try cg.replaceSimdLane(.{ .local = f.local }, rhs, f.ty, lane);
            try cg.emitWValue(updated);
            try cg.addLocal(.local_set, f.local);
            return;
        }
        try cg.emitWValue(rhs);
        try cg.addLocal(.local_set, f.local);
        return;
    }

    assert(!(lhs != .stack and rhs == .stack));

    const base_offset = lhs.memOffset();
    try cg.emitMemBase(lhs);

    if (ty.zigTypeTag(zcu) == .vector) {
        try cg.emitWValue(rhs);
        // TODO: Add helper functions for simd opcodes
        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
        // stores as := opcode, offset, alignment (opcode::memarg)
        try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 4);
        cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_store));
        _ = try cg.addExtraAssumeCapacity(Mir.MemArg{
            .offset = base_offset + memarg.offset,
            .alignment = alignment,
        });
        return cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
    }

    const store_opcode: Mir.Inst.Tag = opcode: {
        if (ty.isAnyFloat()) {
            break :opcode switch (abi_size) {
                2 => .i32_store16,
                4 => .f32_store,
                8 => .f64_store,
                else => unreachable,
            };
        } else {
            break :opcode switch (abi_size) {
                1 => .i32_store8,
                2 => .i32_store16,
                4 => .i32_store,
                8 => .i64_store,
                else => unreachable,
            };
        }
    };

    try cg.emitWValue(rhs);

    try cg.addMemArg(
        store_opcode,
        .{
            .offset = base_offset + memarg.offset,
            .alignment = alignment,
        },
    );
}

fn airLoad(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    const elem_ty = ty_op.ty;
    const ptr_ty = cg.typeOf(ty_op.operand);
    const ptr_info = ptr_ty.ptrInfo(zcu);

    assert(elem_ty.hasRuntimeBits(zcu));

    const offset: u64 = switch (ptr_info.flags.vector_index) {
        .none => offset: {
            assert(ptr_info.packed_offset.host_size == 0); // legalize .expand_packed_load
            break :offset 0;
        },
        else => |index| @backingInt(index) * elem_ty.abiSize(zcu),
    };
    if (operand != .promoted and !loadNeedsWrap(elem_ty, zcu) and
        (cg.bitcast_load_aligns.contains(inst) or cg.elided_readonly_loads.contains(inst)))
    {
        const result = try cg.offsetPointer(operand, offset);
        return cg.finishAir(inst, result, &.{ty_op.operand});
    }
    const result = try cg.load(operand, elem_ty, .{
        .offset = offset,
        .alignment = ptr_ty.ptrAlignment(zcu),
    });
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

/// Only 10 of the 16 bytes of an `f80` are defined. An integer at the same address, such as another field of a
/// packed union, can have any bits after them.
fn loadNeedsWrap(ty: Type, zcu: *const Zcu) bool {
    return ty.isAbiInt(zcu) and ty.intInfo(zcu).bits == 80;
}

/// Returns a value with a by-ref type that is a part of `operand`.
fn byRefPart(cg: *CodeGen, operand: WValue, offset: u64, ty: Type) InnerError!WValue {
    if (operand != .promoted and loadNeedsWrap(ty, cg.pt.zcu)) return cg.load(operand, ty, .{ .offset = offset });
    return cg.offsetPointer(operand, offset);
}

/// Loads an operand from the linear memory section.
/// NOTE: Leaves the value on the stack, if isByRef == false.
fn load(cg: *CodeGen, operand: WValue, ty: Type, memarg: MemArg) InnerError!WValue {
    const zcu = cg.pt.zcu;

    const natural_alignment = ty.abiAlignment(zcu);
    // wasm memory instruction alignment is <= access width
    const alignment = if (memarg.alignment == .none)
        natural_alignment
    else
        natural_alignment.minStrict(memarg.alignment);

    if (isByRef(ty, zcu, cg.target)) {
        var src_ptr = try cg.offsetPointer(operand, memarg.offset);
        const owns_src_ptr = src_ptr == .stack;
        if (owns_src_ptr) src_ptr = try src_ptr.toLocal(cg, .usize);
        defer if (owns_src_ptr) src_ptr.free(cg);

        if (loadNeedsWrap(ty, zcu)) return cg.intWrap(.fromType(cg, ty), src_ptr);
        const new_ptr = try cg.allocStack(ty);
        try cg.memcpy(new_ptr, src_ptr, cg.usizeImm(ty.abiSize(zcu)));
        return new_ptr;
    }

    if (operand == .promoted) {
        const target_offset = operand.promoted.offset + @as(u32, @intCast(memarg.offset));
        const size: u32 = @intCast(ty.abiSize(zcu));
        const f = cg.findPromotedFieldContaining(operand.promoted.slot, target_offset, size);
        assert(f.is_read);
        if (f.size != size) {
            assert(f.ty.zigTypeTag(zcu) == .vector);
            const lane: u8 = @intCast((target_offset - f.offset) / size);
            return cg.extractSimdLane(.{ .local = f.local }, f.ty, lane);
        }
        try cg.addLocal(.local_get, f.local);
        return .stack;
    }

    if (operand == .uav_ref and operand.uav_ref.orig_ptr_ty == .none and ty.zigTypeTag(zcu) != .vector) {
        const root_val: Value = .fromInterned(operand.uav_ref.ip_index);
        if (isByRef(root_val.typeOf(zcu), zcu, cg.target)) {
            if (std.math.cast(u32, operand.uav_ref.offset + memarg.offset)) |target_off| {
                if (try cg.extractComptimeLeafWValue(root_val, target_off, ty)) |wval| {
                    try cg.emitWValue(wval);
                    return .stack;
                }
            }
        }
    }

    const base_offset = operand.memOffset();
    try cg.emitMemBase(operand);

    if (ty.zigTypeTag(zcu) == .vector) {
        // TODO: Add helper functions for simd opcodes
        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
        // stores as := opcode, offset, alignment (opcode::memarg)
        try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 4);
        cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_load));
        _ = try cg.addExtraAssumeCapacity(Mir.MemArg{
            .offset = base_offset + memarg.offset,
            .alignment = alignment,
        });
        try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
        return .stack;
    }

    const abi_size = ty.abiSize(zcu);
    const load_opcode: Mir.Inst.Tag = opcode: {
        if (ty.isAnyFloat()) {
            break :opcode switch (abi_size) {
                2 => .i32_load16_u,
                4 => .f32_load,
                8 => .f64_load,
                else => unreachable,
            };
        } else {
            const is_signed = if (ty.isAbiInt(zcu)) ty.intInfo(zcu).signedness == .signed else false;
            break :opcode switch (abi_size) {
                1 => if (is_signed) .i32_load8_s else .i32_load8_u,
                2 => if (is_signed) .i32_load16_s else .i32_load16_u,
                4 => .i32_load,
                8 => .i64_load,
                else => unreachable,
            };
        }
    };

    try cg.addMemArg(
        load_opcode,
        .{
            .offset = base_offset + memarg.offset,
            .alignment = alignment,
        },
    );

    if (ty.isAbiInt(zcu)) {
        const int_info: IntType = .fromType(cg, ty);
        switch (int_info.bits) {
            8, 16, 32, 64 => {},
            else => _ = try cg.intWrap(int_info, .stack),
        }
    }

    return .stack;
}

fn airArg(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const arg_index = cg.arg_index;
    const arg = cg.args[arg_index];
    const cc = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?.cc;
    const arg_ty = cg.typeOfIndex(inst);
    if (cc == .wasm_mvp) {
        switch (abi.classifyType(arg_ty, zcu, cg.target)) {
            .direct => |scalar_type| {
                cg.arg_index += 1;
                if (isByRef(arg_ty, zcu, cg.target)) {
                    const result = try cg.allocStack(arg_ty);
                    try cg.store(result, arg, scalar_type, .{});
                    return cg.finishAir(inst, result, &.{});
                }
            },
            .indirect => cg.arg_index += 1,
            .double_i64 => {
                cg.arg_index += 2;
                const result = try cg.allocStack(arg_ty);
                try cg.store(result, arg, .u64, .{});
                try cg.store(result, cg.args[arg_index + 1], .u64, .{ .offset = 8 });
                return cg.finishAir(inst, result, &.{});
            },
            .small_vector => {
                cg.arg_index += 1;
                return cg.finishAir(inst, try cg.storeSmallVector(arg), &.{});
            },
            .bool_vector => {
                cg.arg_index += 1;
                return cg.finishAir(inst, try cg.storeBoolVector(arg, arg_ty), &.{});
            },
            .unrolled => |vector| {
                const result = try cg.allocStack(arg_ty);
                const elem_size = vector.elem_type.abiSize(zcu);
                for (0..vector.len) |index| {
                    try cg.storeVectorPart(result, cg.args[cg.arg_index], vector.elem_type, index * elem_size);
                    cg.arg_index += 1;
                }
                if (isByRef(arg_ty, zcu, cg.target)) return cg.finishAir(inst, result, &.{});
                return cg.finishAir(inst, try cg.load(result, arg_ty, .{}), &.{});
            },
        }
    } else if (cc == .wasm_multivalue) {
        switch (abi.classifyParamMultiValue(arg_ty, zcu, cg.target)) {
            .direct => |scalar_type| {
                cg.arg_index += 1;
                if (isByRef(arg_ty, zcu, cg.target)) {
                    const result = try cg.allocStack(arg_ty);
                    try cg.store(result, arg, scalar_type, .{});
                    return cg.finishAir(inst, result, &.{});
                }
            },
            .indirect => cg.arg_index += 1,
            .double_i64 => {
                cg.arg_index += 2;
                const result = try cg.allocStack(arg_ty);
                try cg.store(result, arg, .u64, .{});
                try cg.store(result, cg.args[arg_index + 1], .u64, .{ .offset = 8 });
                return cg.finishAir(inst, result, &.{});
            },
            .fields => |fields| {
                const result = try cg.allocStack(arg_ty);
                for (fields.items[0..fields.len]) |f| {
                    try cg.store(result, cg.args[cg.arg_index], f.ty, .{ .offset = f.offset });
                    cg.arg_index += 1;
                }
                return cg.finishAir(inst, result, &.{});
            },
            .small_vector => {
                cg.arg_index += 1;
                return cg.finishAir(inst, try cg.storeSmallVector(arg), &.{});
            },
            .bool_vector => {
                cg.arg_index += 1;
                return cg.finishAir(inst, try cg.storeBoolVector(arg, arg_ty), &.{});
            },
            .unrolled => |vector| {
                const result = try cg.allocStack(arg_ty);
                const elem_size = vector.elem_type.abiSize(zcu);
                for (0..vector.len) |index| {
                    try cg.storeVectorPart(result, cg.args[cg.arg_index], vector.elem_type, index * elem_size);
                    cg.arg_index += 1;
                }
                if (isByRef(arg_ty, zcu, cg.target)) return cg.finishAir(inst, result, &.{});
                return cg.finishAir(inst, try cg.load(result, arg_ty, .{}), &.{});
            },
        }
    } else if (cc == .auto and isByRef(arg_ty, zcu, cg.target)) {
        switch (classifyAutoParam(arg_ty, zcu, cg.target)) {
            .scalars => |sc| {
                if (cg.liveness.isUnused(inst)) {
                    cg.arg_index += sc.len;
                    return cg.finishAir(inst, .none, &.{});
                }
                const result = try cg.allocStack(arg_ty);
                for (sc.fields[0..sc.len]) |f| {
                    try cg.store(result, cg.args[cg.arg_index], f.ty, .{ .offset = f.offset });
                    cg.arg_index += 1;
                }
                return cg.finishAir(inst, result, &.{});
            },
            .by_ref => cg.arg_index += 1,
        }
    } else {
        cg.arg_index += 1;
    }

    return cg.finishAir(inst, arg, &.{});
}

const IntType = struct {
    is_signed: bool,
    bits: u16,

    const @"i32": IntType = .{ .is_signed = true, .bits = 32 };
    const @"i64": IntType = .{ .is_signed = true, .bits = 64 };
    const @"u32": IntType = .{ .is_signed = false, .bits = 32 };
    const @"u64": IntType = .{ .is_signed = false, .bits = 64 };

    // Adapted from x86_64 backend
    // Differ from Type.intInfo as it treats pointers/booleans/packed/enums/errors as integer
    fn fromType(cg: *const CodeGen, ty: Type) IntType {
        const zcu = cg.pt.zcu;
        const ip = &zcu.intern_pool;
        var ty_index = ty.ip_index;
        while (true) switch (ip.indexToKey(ty_index)) {
            .int_type => |int_type| return .{ .is_signed = int_type.signedness == .signed, .bits = int_type.bits },
            .ptr_type => |ptr_type| return switch (ptr_type.flags.size) {
                .one, .many, .c => .{ .is_signed = false, .bits = cg.target.ptrBitWidth() },
                .slice => unreachable,
            },
            .opt_type => |opt_child| {
                if (!Type.fromInterned(opt_child).hasRuntimeBits(zcu))
                    return .{ .is_signed = false, .bits = 1 };
                assert(Type.fromInterned(ty_index).optionalReprIsPayload(zcu));
                ty_index = opt_child;
            },
            .error_union_type => |error_union_type| return if (!Type.fromInterned(error_union_type.payload_type)
                .hasRuntimeBits(zcu)) .{ .is_signed = false, .bits = zcu.errorSetBits() } else unreachable,
            .simple_type => |simple_type| return switch (simple_type) {
                .bool => .{ .is_signed = false, .bits = 1 },
                .anyerror, .adhoc_inferred_error_set => .{ .is_signed = false, .bits = zcu.errorSetBits() },
                .isize => .{ .is_signed = true, .bits = cg.target.ptrBitWidth() },
                .usize => .{ .is_signed = false, .bits = cg.target.ptrBitWidth() },
                .c_char => .{ .is_signed = cg.target.cCharSignedness().? == .signed, .bits = cg.target.cTypeBitSize(.char).? },
                .c_short => .{ .is_signed = true, .bits = cg.target.cTypeBitSize(.short).? },
                .c_ushort => .{ .is_signed = false, .bits = cg.target.cTypeBitSize(.short).? },
                .c_int => .{ .is_signed = true, .bits = cg.target.cTypeBitSize(.int).? },
                .c_uint => .{ .is_signed = false, .bits = cg.target.cTypeBitSize(.int).? },
                .c_long => .{ .is_signed = true, .bits = cg.target.cTypeBitSize(.long).? },
                .c_ulong => .{ .is_signed = false, .bits = cg.target.cTypeBitSize(.long).? },
                .c_longlong => .{ .is_signed = true, .bits = cg.target.cTypeBitSize(.longlong).? },
                .c_ulonglong => .{ .is_signed = false, .bits = cg.target.cTypeBitSize(.longlong).? },
                .f16, .f32, .f64, .f80, .f128, .c_longdouble => unreachable,
                .anyopaque, .void, .type, .comptime_int, .comptime_float, .noreturn, .null, .undefined, .enum_literal, .generic_poison => unreachable,
            },
            .enum_type,
            .struct_type,
            .union_type,
            => ty_index = Type.fromInterned(ty_index).backingIntType(zcu).toIntern(),
            .error_set_type, .inferred_error_set_type => return .{ .is_signed = false, .bits = zcu.errorSetBits() },
            else => unreachable,
        };
    }
};

fn intBackingBits(cg: *CodeGen, bits: u16) u16 {
    return switch (bits) {
        0 => unreachable,
        1...32 => 32,
        33...64 => 64,
        else => std.zig.target.intByteSize(cg.target, bits) * 8,
    };
}

fn intAdd(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_add);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_add);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);
            if (cg.target.cpu.has(.wasm, .wide_arithmetic)) {
                _ = try cg.load(lhs, .u64, .{});
                _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                _ = try cg.load(rhs, .u64, .{});
                _ = try cg.load(rhs, .u64, .{ .offset = 8 });
                try cg.addExtended(.i64_add128);
                var res_hi = try cg.allocLocal(Type.u64);
                defer res_hi.free(cg);
                try cg.addLocal(.local_set, res_hi.local);
                var res_lo = try cg.allocLocal(Type.u64);
                defer res_lo.free(cg);
                try cg.addLocal(.local_set, res_lo.local);
                try cg.store(result, res_lo, .u64, .{});
                try cg.store(result, res_hi, .u64, .{ .offset = 8 });
                return result;
            }

            var lhs_lsb = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
            defer lhs_lsb.free(cg);
            var rhs_lsb = try (try cg.load(rhs, .u64, .{})).toLocal(cg, Type.u64);
            defer rhs_lsb.free(cg);
            var op_lsb = try (try cg.intAdd(.u64, lhs_lsb, rhs_lsb)).toLocal(cg, Type.u64);
            defer op_lsb.free(cg);

            const lhs_msb = try cg.load(lhs, .u64, .{ .offset = 8 });
            const rhs_msb = try cg.load(rhs, .u64, .{ .offset = 8 });
            const op_msb = try cg.intAdd(.u64, lhs_msb, rhs_msb);

            const lt = try cg.intCmp(.u64, .lt, op_lsb, rhs_lsb);
            const tmp = try cg.intCast(.u64, .u32, lt);
            var tmp_op = try (try cg.intAdd(.u64, op_msb, tmp)).toLocal(cg, Type.u64);
            defer tmp_op.free(cg);

            try cg.store(result, op_lsb, .u64, .{});
            try cg.store(result, tmp_op, .u64, .{ .offset = 8 });
            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__addo_limb64);
            try cg.addTag(.drop);
            return result;
        },
    }
}

fn intSub(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_sub);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_sub);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);
            if (cg.target.cpu.has(.wasm, .wide_arithmetic)) {
                _ = try cg.load(lhs, .u64, .{});
                _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                _ = try cg.load(rhs, .u64, .{});
                _ = try cg.load(rhs, .u64, .{ .offset = 8 });
                try cg.addExtended(.i64_sub128);
                var res_hi = try cg.allocLocal(Type.u64);
                defer res_hi.free(cg);
                try cg.addLocal(.local_set, res_hi.local);
                var res_lo = try cg.allocLocal(Type.u64);
                defer res_lo.free(cg);
                try cg.addLocal(.local_set, res_lo.local);
                try cg.store(result, res_lo, .u64, .{});
                try cg.store(result, res_hi, .u64, .{ .offset = 8 });
                return result;
            }

            var lhs_lsb = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
            defer lhs_lsb.free(cg);
            var rhs_lsb = try (try cg.load(rhs, .u64, .{})).toLocal(cg, Type.u64);
            defer rhs_lsb.free(cg);
            var op_lsb = try (try cg.intSub(.u64, lhs_lsb, rhs_lsb)).toLocal(cg, Type.u64);
            defer op_lsb.free(cg);

            const lhs_msb = try cg.load(lhs, .u64, .{ .offset = 8 });
            const rhs_msb = try cg.load(rhs, .u64, .{ .offset = 8 });
            const op_msb = try cg.intSub(.u64, lhs_msb, rhs_msb);

            const lt = try cg.intCmp(.u64, .lt, lhs_lsb, rhs_lsb);
            const tmp = try cg.intCast(.u64, .u32, lt);
            var tmp_op = try (try cg.intSub(.u64, op_msb, tmp)).toLocal(cg, Type.u64);
            defer tmp_op.free(cg);

            try cg.store(result, op_lsb, .u64, .{});
            try cg.store(result, tmp_op, .u64, .{ .offset = 8 });
            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__subo_limb64);
            try cg.addTag(.drop);

            return result;
        },
    }
}

fn isInt128HighZero(cg: *CodeGen, ref: Air.Inst.Ref) bool {
    return cg.isInt128HighZeroDepth(ref, 4);
}

fn isInt128HighZeroDepth(cg: *CodeGen, ref: Air.Inst.Ref, depth: u8) bool {
    const zcu = cg.pt.zcu;
    if (ref.toInterned()) |ip_index| {
        const val: Value = .fromInterned(ip_index);
        if (val.isUndef(zcu)) return false;
        return val.getUnsignedInt(zcu) != null;
    }
    if (depth == 0) return false;
    const inst_idx = ref.toIndex().?;
    return switch (cg.air.instructions.items(.tag)[@backingInt(inst_idx)]) {
        .int_cast => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst_idx)].ty_op;
            const src_int_ty: IntType = .fromType(cg, cg.typeOf(ty_op.operand));
            return !src_int_ty.is_signed and src_int_ty.bits <= 64;
        },
        .bit_and => {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst_idx)].bin_op;
            return cg.isInt128HighZeroDepth(bin_op.lhs, depth - 1) or
                cg.isInt128HighZeroDepth(bin_op.rhs, depth - 1);
        },
        .shr, .shr_exact => {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst_idx)].bin_op;
            const int_ty: IntType = .fromType(cg, cg.typeOfIndex(inst_idx));
            if (int_ty.is_signed) return false;
            if (bin_op.rhs.toInterned()) |rhs_ip| {
                const rhs_val: Value = .fromInterned(rhs_ip);
                if (!rhs_val.isUndef(zcu)) {
                    if (rhs_val.getUnsignedInt(zcu)) |shift_amt| {
                        if (shift_amt >= int_ty.bits -| 64) return true;
                    }
                }
            }
            return cg.isInt128HighZeroDepth(bin_op.lhs, depth - 1);
        },
        else => false,
    };
}

fn isInt128SignExtended(cg: *CodeGen, ref: Air.Inst.Ref) bool {
    return cg.isInt128SignExtendedDepth(ref, 4);
}

fn isInt128SignExtendedDepth(cg: *CodeGen, ref: Air.Inst.Ref, depth: u8) bool {
    const zcu = cg.pt.zcu;
    if (ref.toInterned()) |ip_index| {
        const val: Value = .fromInterned(ip_index);
        if (val.isUndef(zcu)) return false;
        const int_ty: IntType = .fromType(cg, cg.typeOf(ref));
        if (int_ty.is_signed) {
            const s = val.toSignedInt(zcu);
            return s >= std.math.minInt(i64) and s <= std.math.maxInt(i64);
        } else {
            if (val.getUnsignedInt(zcu)) |u| return u <= std.math.maxInt(i64);
            return false;
        }
    }
    if (depth == 0) return false;
    const inst_idx = ref.toIndex().?;
    return switch (cg.air.instructions.items(.tag)[@backingInt(inst_idx)]) {
        .int_cast => {
            const ty_op = cg.air.instructions.items(.data)[@backingInt(inst_idx)].ty_op;
            const src_int_ty: IntType = .fromType(cg, cg.typeOf(ty_op.operand));
            return (src_int_ty.is_signed and src_int_ty.bits <= 64) or
                (!src_int_ty.is_signed and src_int_ty.bits <= 63);
        },
        .shr, .shr_exact => {
            const bin_op = cg.air.instructions.items(.data)[@backingInt(inst_idx)].bin_op;
            const int_ty: IntType = .fromType(cg, cg.typeOfIndex(inst_idx));
            if (!int_ty.is_signed) return false;
            if (bin_op.rhs.toInterned()) |rhs_ip| {
                const rhs_val: Value = .fromInterned(rhs_ip);
                if (!rhs_val.isUndef(zcu)) {
                    if (rhs_val.getUnsignedInt(zcu)) |shift_amt| {
                        if (shift_amt >= int_ty.bits -| 64) return true;
                    }
                }
            }
            return cg.isInt128SignExtendedDepth(bin_op.lhs, depth - 1);
        },
        else => false,
    };
}

fn intMul128(
    cg: *CodeGen,
    lhs: WValue,
    rhs: WValue,
    lhs_hi_zero: bool,
    rhs_hi_zero: bool,
    both_sign_ext_64: bool,
) InnerError!WValue {
    const result = try cg.allocStack(Type.u128);

    if (cg.target.cpu.has(.wasm, .wide_arithmetic)) {
        if ((lhs_hi_zero and rhs_hi_zero) or both_sign_ext_64) {
            _ = try cg.load(lhs, .u64, .{});
            _ = try cg.load(rhs, .u64, .{});
            try cg.addExtended(if (both_sign_ext_64 and !(lhs_hi_zero and rhs_hi_zero)) .i64_mul_wide_s else .i64_mul_wide_u);
            var res_hi = try cg.allocLocal(Type.u64);
            defer res_hi.free(cg);
            try cg.addLocal(.local_set, res_hi.local);
            var res_lo = try cg.allocLocal(Type.u64);
            defer res_lo.free(cg);
            try cg.addLocal(.local_set, res_lo.local);
            try cg.store(result, res_lo, .u64, .{});
            try cg.store(result, res_hi, .u64, .{ .offset = 8 });
            return result;
        }

        var lhs_lo = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
        defer lhs_lo.free(cg);
        var rhs_lo = try (try cg.load(rhs, .u64, .{})).toLocal(cg, Type.u64);
        defer rhs_lo.free(cg);

        try cg.emitWValue(lhs_lo);
        try cg.emitWValue(rhs_lo);
        try cg.addExtended(.i64_mul_wide_u);
        var res_hi = try cg.allocLocal(Type.u64);
        defer res_hi.free(cg);
        try cg.addLocal(.local_set, res_hi.local);
        var res_lo = try cg.allocLocal(Type.u64);
        defer res_lo.free(cg);
        try cg.addLocal(.local_set, res_lo.local);

        try cg.store(result, res_lo, .u64, .{});

        try cg.emitMemBase(result);
        try cg.emitWValue(res_hi);
        if (!lhs_hi_zero) {
            _ = try cg.load(lhs, .u64, .{ .offset = 8 });
            try cg.emitWValue(rhs_lo);
            try cg.addTag(.i64_mul);
            try cg.addTag(.i64_add);
        }
        if (!rhs_hi_zero) {
            _ = try cg.load(rhs, .u64, .{ .offset = 8 });
            try cg.emitWValue(lhs_lo);
            try cg.addTag(.i64_mul);
            try cg.addTag(.i64_add);
        }
        try cg.storeAfterMemBase(result, .stack, .u64, 8);
        return result;
    }

    var lhs_lo = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
    defer lhs_lo.free(cg);
    var rhs_lo = try (try cg.load(rhs, .u64, .{})).toLocal(cg, Type.u64);
    defer rhs_lo.free(cg);

    try cg.emitMemBase(result);
    try cg.emitWValue(lhs_lo);
    try cg.emitWValue(rhs_lo);
    try cg.addTag(.i64_mul);
    try cg.storeAfterMemBase(result, .stack, .u64, 0);

    var u_lo = try cg.allocLocal(Type.u64);
    defer u_lo.free(cg);
    var v_lo_or_t = try cg.allocLocal(Type.u64);
    defer v_lo_or_t.free(cg);
    var u_hi = try cg.allocLocal(Type.u64);
    defer u_hi.free(cg);
    var v_hi = try cg.allocLocal(Type.u64);
    defer v_hi.free(cg);

    try cg.emitMemBase(result);

    // u_lo = lhs_lo & 0xffffffff
    try cg.emitWValue(lhs_lo);
    try cg.addImm64(0xffffffff);
    try cg.addTag(.i64_and);
    try cg.addLocal(.local_tee, u_lo.local);

    // v_lo = rhs_lo & 0xffffffff
    try cg.emitWValue(rhs_lo);
    try cg.addImm64(0xffffffff);
    try cg.addTag(.i64_and);
    try cg.addLocal(.local_tee, v_lo_or_t.local);

    // w0 >> 32 = (u_lo * v_lo) >>_u 32
    try cg.addTag(.i64_mul);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);

    // u_hi = lhs_lo >>_u 32
    try cg.emitWValue(lhs_lo);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);
    try cg.addLocal(.local_tee, u_hi.local);

    // t = (w0 >> 32) + (u_hi * v_lo)
    try cg.addLocal(.local_get, v_lo_or_t.local);
    try cg.addTag(.i64_mul);
    try cg.addTag(.i64_add);
    try cg.addLocal(.local_tee, v_lo_or_t.local);

    // t & 0xffffffff
    try cg.addImm64(0xffffffff);
    try cg.addTag(.i64_and);

    // v_hi = rhs_lo >>_u 32
    try cg.emitWValue(rhs_lo);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);
    try cg.addLocal(.local_tee, v_hi.local);

    // w1 >> 32 = ((t & 0xffffffff) + (v_hi * u_lo)) >>_u 32
    try cg.addLocal(.local_get, u_lo.local);
    try cg.addTag(.i64_mul);
    try cg.addTag(.i64_add);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);

    // + (u_hi * v_hi)
    try cg.addLocal(.local_get, u_hi.local);
    try cg.addLocal(.local_get, v_hi.local);
    try cg.addTag(.i64_mul);
    try cg.addTag(.i64_add);

    // + (t >>_u 32)
    try cg.addLocal(.local_get, v_lo_or_t.local);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);
    try cg.addTag(.i64_add);

    if (!lhs_hi_zero) {
        _ = try cg.load(lhs, .u64, .{ .offset = 8 });
        try cg.emitWValue(rhs_lo);
        try cg.addTag(.i64_mul);
        try cg.addTag(.i64_add);
    }

    if (!rhs_hi_zero) {
        _ = try cg.load(rhs, .u64, .{ .offset = 8 });
        try cg.emitWValue(lhs_lo);
        try cg.addTag(.i64_mul);
        try cg.addTag(.i64_add);
    }

    try cg.storeAfterMemBase(result, .stack, .u64, 8);
    return result;
}

fn intMul(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_mul);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_mul);
            return .stack;
        },
        65...128 => return cg.intMul128(lhs, rhs, false, false, false),
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__mulo_limb64);
            try cg.addTag(.drop);

            return result;
        },
    }
}

fn intDiv(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(if (ty.is_signed) .i32_div_s else .i32_div_u);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(if (ty.is_signed) .i64_div_s else .i64_div_u);
            return .stack;
        },
        65...128 => {
            if (ty.is_signed) {
                return cg.callIntrinsic(.__divti3, &.{ .i128_type, .i128_type }, Type.i128, &.{ lhs, rhs });
            } else {
                return cg.callIntrinsic(.__udivti3, &.{ .i128_type, .i128_type }, Type.i128, &.{ lhs, rhs });
            }
        },
        else => {
            const result = try cg.allocInt(ty);
            const bits = cg.intBackingBits(ty.bits);
            var tmp = try cg.allocInt(.{ .is_signed = false, .bits = bits * 2 });
            if (ty.is_signed) {
                _ = try cg.callIntrinsic(
                    .__divei5,
                    &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type },
                    .void,
                    &.{ result, lhs, rhs, tmp, cg.usizeImm(ty.bits) },
                );
            } else {
                _ = try cg.callIntrinsic(
                    .__udivei5,
                    &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type },
                    .void,
                    &.{ result, lhs, rhs, tmp, cg.usizeImm(ty.bits) },
                );
            }
            tmp.free(cg);
            return result;
        },
    }
}

fn intDivFloor(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    if (!ty.is_signed) {
        return cg.intDiv(ty, lhs, rhs);
    }

    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            var q = try (try cg.intDiv(ty, lhs, rhs)).toLocal(cg, Type.i32);
            defer q.free(cg);

            const zero: WValue = .{ .imm32 = 0 };

            const r = try cg.intRem(ty, lhs, rhs);
            var r_nonzero = try (try cg.intCmp(ty, .neq, r, zero)).toLocal(cg, Type.i32);
            defer r_nonzero.free(cg);

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            var sign_diff = try (try cg.intCmp(ty, .lt, sign_xor, zero)).toLocal(cg, Type.i32);
            defer sign_diff.free(cg);

            try cg.emitWValue(q);
            const need_adjust = try cg.intAnd(.u32, r_nonzero, sign_diff);
            try cg.emitWValue(need_adjust);
            try cg.addTag(.i32_sub);
            return .stack;
        },
        33...64 => {
            var q = try (try cg.intDiv(ty, lhs, rhs)).toLocal(cg, Type.i64);
            defer q.free(cg);

            const zero: WValue = .{ .imm64 = 0 };

            const r = try cg.intRem(ty, lhs, rhs);
            var r_nonzero = try (try cg.intCmp(ty, .neq, r, zero)).toLocal(cg, Type.i32);
            defer r_nonzero.free(cg);

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            var sign_diff = try (try cg.intCmp(ty, .lt, sign_xor, zero)).toLocal(cg, Type.i32);
            defer sign_diff.free(cg);

            try cg.emitWValue(q);
            const need_adjust = try cg.intAnd(.u32, r_nonzero, sign_diff);
            try cg.emitWValue(need_adjust);
            try cg.addTag(.i64_extend_i32_u);
            try cg.addTag(.i64_sub);
            return .stack;
        },
        else => {
            const q = try cg.intDiv(ty, lhs, rhs);

            const zero = try cg.intZeroValue(ty);

            const r = try cg.intRem(ty, lhs, rhs);
            _ = try cg.intCmp(ty, .neq, r, zero);

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            _ = try cg.intCmp(ty, .lt, sign_xor, zero);
            var adjust = try (try cg.intAnd(.u32, .stack, .stack)).toLocal(cg, Type.u32);

            const adjust_bigint = try cg.intCast(ty, .u32, adjust);
            adjust.free(cg);
            return try cg.intSub(ty, q, adjust_bigint);
        },
    }
}

fn intDivCeil(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            var q = try (try cg.intDiv(ty, lhs, rhs)).toLocal(cg, Type.i32);
            defer q.free(cg);

            const zero: WValue = .{ .imm32 = 0 };

            const r = try cg.intRem(ty, lhs, rhs);
            var r_nonzero = try (try cg.intCmp(ty, .neq, r, zero)).toLocal(cg, Type.i32);
            defer r_nonzero.free(cg);

            if (!ty.is_signed) {
                try cg.emitWValue(q);
                try cg.emitWValue(r_nonzero);
                try cg.addTag(.i32_add);
                return .stack;
            }

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            var same_sign = try (try cg.intCmp(ty, .gte, sign_xor, zero)).toLocal(cg, Type.i32);
            defer same_sign.free(cg);

            try cg.emitWValue(q);
            const need_adjust = try cg.intAnd(.u32, r_nonzero, same_sign);
            try cg.emitWValue(need_adjust);
            try cg.addTag(.i32_add);
            return .stack;
        },
        33...64 => {
            var q = try (try cg.intDiv(ty, lhs, rhs)).toLocal(cg, Type.i64);
            defer q.free(cg);

            const zero: WValue = .{ .imm64 = 0 };

            const r = try cg.intRem(ty, lhs, rhs);
            var r_nonzero = try (try cg.intCmp(ty, .neq, r, zero)).toLocal(cg, Type.i32);
            defer r_nonzero.free(cg);

            if (!ty.is_signed) {
                try cg.emitWValue(q);
                try cg.emitWValue(r_nonzero);
                try cg.addTag(.i64_extend_i32_u);
                try cg.addTag(.i64_add);
                return .stack;
            }

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            var same_sign = try (try cg.intCmp(ty, .gte, sign_xor, zero)).toLocal(cg, Type.i32);
            defer same_sign.free(cg);

            try cg.emitWValue(q);
            const need_adjust = try cg.intAnd(.u32, r_nonzero, same_sign);
            try cg.emitWValue(need_adjust);
            try cg.addTag(.i64_extend_i32_u);
            try cg.addTag(.i64_add);
            return .stack;
        },
        else => {
            var q = try (try cg.intDiv(ty, lhs, rhs)).toLocal(cg, Type.usize);
            defer q.free(cg);

            const zero = try cg.intZeroValue(ty);

            const r = try cg.intRem(ty, lhs, rhs);
            var r_nonzero = try (try cg.intCmp(ty, .neq, r, zero)).toLocal(cg, Type.u32);
            defer r_nonzero.free(cg);

            if (!ty.is_signed) {
                var adjust_bigint = try (try cg.intCast(ty, .u32, r_nonzero)).toLocal(cg, Type.usize);
                defer adjust_bigint.free(cg);

                return try cg.intAdd(ty, q, adjust_bigint);
            }

            const sign_xor = try cg.intXor(ty, lhs, rhs);
            var same_sign = try (try cg.intCmp(ty, .gte, sign_xor, zero)).toLocal(cg, Type.u32);
            defer same_sign.free(cg);

            var adjust = try (try cg.intAnd(.u32, r_nonzero, same_sign)).toLocal(cg, Type.u32);
            defer adjust.free(cg);

            var adjust_bigint = try (try cg.intCast(ty, .u32, adjust)).toLocal(cg, Type.usize);
            defer adjust_bigint.free(cg);

            return try cg.intAdd(ty, q, adjust_bigint);
        },
    }
}

fn intRem(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(if (ty.is_signed) .i32_rem_s else .i32_rem_u);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(if (ty.is_signed) .i64_rem_s else .i64_rem_u);
            return .stack;
        },
        65...128 => {
            if (ty.is_signed) {
                return cg.callIntrinsic(.__modti3, &.{ .i128_type, .i128_type }, Type.i128, &.{ lhs, rhs });
            } else {
                return cg.callIntrinsic(.__umodti3, &.{ .i128_type, .i128_type }, Type.i128, &.{ lhs, rhs });
            }
        },
        else => {
            const result = try cg.allocInt(ty);
            const bits = cg.intBackingBits(ty.bits);
            var tmp = try cg.allocInt(.{ .is_signed = false, .bits = bits * 2 });
            if (ty.is_signed) {
                _ = try cg.callIntrinsic(
                    .__modei5,
                    &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type },
                    .void,
                    &.{ result, lhs, rhs, tmp, cg.usizeImm(ty.bits) },
                );
            } else {
                _ = try cg.callIntrinsic(
                    .__umodei5,
                    &.{ .usize_type, .usize_type, .usize_type, .usize_type, .usize_type },
                    .void,
                    &.{ result, lhs, rhs, tmp, cg.usizeImm(ty.bits) },
                );
            }
            tmp.free(cg);
            return result;
        },
    }
}

fn intMod(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    if (!ty.is_signed) {
        return cg.intRem(ty, lhs, rhs);
    }

    // mod_s(a, b) = rem_s(rem_s(a, b) + b, b)
    const rem = try cg.intRem(ty, lhs, rhs);
    const sum = try cg.intAdd(ty, rem, rhs);
    return cg.intRem(ty, sum, rhs);
}

fn intAnd(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_and);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_and);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);

            const lhs_lsb = try cg.load(lhs, .u64, .{});
            const rhs_lsb = try cg.load(rhs, .u64, .{});
            var and_lsb = try (try cg.intAnd(.u64, lhs_lsb, rhs_lsb)).toLocal(cg, Type.u64);
            defer and_lsb.free(cg);
            try cg.store(result, and_lsb, .u64, .{});

            const lhs_msb = try cg.load(lhs, .u64, .{ .offset = 8 });
            const rhs_msb = try cg.load(rhs, .u64, .{ .offset = 8 });
            var and_msb = try (try cg.intAnd(.u64, lhs_msb, rhs_msb)).toLocal(cg, Type.u64);
            defer and_msb.free(cg);
            try cg.store(result, and_msb, .u64, .{ .offset = 8 });

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__and_limb64);

            return result;
        },
    }
}

fn intOr(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_or);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_or);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);

            const lhs_lsb = try cg.load(lhs, .u64, .{});
            const rhs_lsb = try cg.load(rhs, .u64, .{});
            var or_lsb = try (try cg.intOr(.u64, lhs_lsb, rhs_lsb)).toLocal(cg, Type.u64);
            defer or_lsb.free(cg);
            try cg.store(result, or_lsb, .u64, .{});

            const lhs_msb = try cg.load(lhs, .u64, .{ .offset = 8 });
            const rhs_msb = try cg.load(rhs, .u64, .{ .offset = 8 });
            var or_msb = try (try cg.intOr(.u64, lhs_msb, rhs_msb)).toLocal(cg, Type.u64);
            defer or_msb.free(cg);
            try cg.store(result, or_msb, .u64, .{ .offset = 8 });

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__or_limb64);

            return result;
        },
    }
}

fn intXor(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_xor);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_xor);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);

            const lhs_lsb = try cg.load(lhs, .u64, .{});
            const rhs_lsb = try cg.load(rhs, .u64, .{});
            var xor_lsb = try (try cg.intXor(.u64, lhs_lsb, rhs_lsb)).toLocal(cg, Type.u64);
            defer xor_lsb.free(cg);
            try cg.store(result, xor_lsb, .u64, .{});

            const lhs_msb = try cg.load(lhs, .u64, .{ .offset = 8 });
            const rhs_msb = try cg.load(rhs, .u64, .{ .offset = 8 });
            var xor_msb = try (try cg.intXor(.u64, lhs_msb, rhs_msb)).toLocal(cg, Type.u64);
            defer xor_msb.free(cg);
            try cg.store(result, xor_msb, .u64, .{ .offset = 8 });

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__xor_limb64);

            return result;
        },
    }
}

fn intNot(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1 => {
            try cg.emitWValue(operand);
            if (ty.is_signed) {
                try cg.addImm32(~@as(u32, 0));
                try cg.addTag(.i32_xor);
            } else {
                try cg.addTag(.i32_eqz);
            }
            return .stack;
        },
        2...32 => {
            const mask: u32 = if (ty.is_signed)
                ~@as(u32, 0)
            else
                ~@as(u32, 0) >> @intCast(32 - ty.bits);
            try cg.emitWValue(operand);
            try cg.addImm32(mask);
            try cg.addTag(.i32_xor);
            return .stack;
        },
        33...64 => {
            const mask: u64 = if (ty.is_signed)
                ~@as(u64, 0)
            else
                ~@as(u64, 0) >> @intCast(64 - ty.bits);
            try cg.emitWValue(operand);
            try cg.addImm64(mask);
            try cg.addTag(.i64_xor);
            return .stack;
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);

            try cg.emitMemBase(result);
            _ = try cg.load(operand, .u64, .{});
            try cg.addImm64(~@as(u64, 0));
            try cg.addTag(.i64_xor);
            try cg.storeAfterMemBase(result, .stack, .u64, 0);

            try cg.emitMemBase(result);
            _ = try cg.load(operand, .u64, .{ .offset = 8 });
            const high_mask: u64 = if (ty.is_signed)
                ~@as(u64, 0)
            else
                ~@as(u64, 0) >> @intCast(128 - ty.bits);
            try cg.addImm64(high_mask);
            try cg.addTag(.i64_xor);
            try cg.storeAfterMemBase(result, .stack, .u64, 8);

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(operand);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__not_limb64);

            return result;
        },
    }
}

// rhs is a shift count, pointing to i32 value
// does not perform wrapping, padding bits does not satisfy invariant
fn intShl(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i32_shl);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_extend_i32_u);
            try cg.addTag(.i64_shl);
            return .stack;
        },
        65...128 => {
            if (rhs == .imm32) {
                const shift_amt: u32 = rhs.imm32;
                const result = try cg.allocStack(Type.u128);
                if (shift_amt == 0) {
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{});
                    try cg.storeAfterMemBase(result, .stack, .u64, 0);
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else if (shift_amt < 64) {
                    var lhs_lo = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
                    defer lhs_lo.free(cg);

                    try cg.emitMemBase(result);
                    try cg.emitWValue(lhs_lo);
                    try cg.addImm64(shift_amt);
                    try cg.addTag(.i64_shl);
                    try cg.storeAfterMemBase(result, .stack, .u64, 0);

                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                    try cg.addImm64(shift_amt);
                    try cg.addTag(.i64_shl);
                    try cg.emitWValue(lhs_lo);
                    try cg.addImm64(64 - shift_amt);
                    try cg.addTag(.i64_shr_u);
                    try cg.addTag(.i64_or);
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else if (shift_amt == 64) {
                    try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{});
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else if (shift_amt < 128) {
                    try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{});
                    try cg.addImm64(shift_amt - 64);
                    try cg.addTag(.i64_shl);
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else {
                    try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
                    try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
                }
                return result;
            }

            const result = try cg.allocStack(Type.u128);

            const owns_s_i32 = rhs == .stack;
            var s_i32 = try rhs.toLocal(cg, Type.u32);
            defer if (owns_s_i32) s_i32.free(cg);

            try cg.emitWValue(s_i32);
            try cg.addTag(.i64_extend_i32_u);
            var s_i64 = try (@as(WValue, .stack)).toLocal(cg, Type.u64);
            defer s_i64.free(cg);

            var lhs_lo = try (try cg.load(lhs, .u64, .{})).toLocal(cg, Type.u64);
            defer lhs_lo.free(cg);

            try cg.emitWValue(lhs_lo);
            try cg.emitWValue(s_i64);
            try cg.addTag(.i64_shl);
            var shl_lo = try (@as(WValue, .stack)).toLocal(cg, Type.u64);
            defer shl_lo.free(cg);

            try cg.emitWValue(s_i32);
            try cg.addImm32(64);
            try cg.addTag(.i32_ge_u);
            var ge_64 = try (@as(WValue, .stack)).toLocal(cg, Type.u32);
            defer ge_64.free(cg);

            try cg.emitMemBase(result);
            try cg.addImm64(0);
            try cg.emitWValue(shl_lo);
            try cg.emitWValue(ge_64);
            try cg.addTag(.select);
            try cg.storeAfterMemBase(result, .stack, .u64, 0);

            try cg.emitMemBase(result);
            try cg.emitWValue(shl_lo);
            _ = try cg.load(lhs, .u64, .{ .offset = 8 });
            try cg.emitWValue(s_i64);
            try cg.addTag(.i64_shl);
            try cg.emitWValue(lhs_lo);
            try cg.addImm64(1);
            try cg.addTag(.i64_shr_u);
            try cg.addImm64(63);
            try cg.emitWValue(s_i64);
            try cg.addTag(.i64_sub);
            try cg.addTag(.i64_shr_u);
            try cg.addTag(.i64_or);
            try cg.emitWValue(ge_64);
            try cg.addTag(.select);
            try cg.storeAfterMemBase(result, .stack, .u64, 8);

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__shlo_limb64);
            try cg.addTag(.drop);

            return result;
        },
    }
}

// rhs is a shift count, pointing to i32 value
fn intShr(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(if (ty.is_signed) .i32_shr_s else .i32_shr_u);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.i64_extend_i32_u);
            try cg.addTag(if (ty.is_signed) .i64_shr_s else .i64_shr_u);
            return .stack;
        },
        65...128 => {
            const hi_shr_tag: Mir.Inst.Tag = if (ty.is_signed) .i64_shr_s else .i64_shr_u;
            if (rhs == .imm32) {
                const shift_amt: u32 = rhs.imm32;
                const result = try cg.allocStack(Type.u128);
                if (shift_amt == 0) {
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{});
                    try cg.storeAfterMemBase(result, .stack, .u64, 0);
                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else if (shift_amt < 64) {
                    var lhs_hi = try (try cg.load(lhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
                    defer lhs_hi.free(cg);

                    try cg.emitMemBase(result);
                    _ = try cg.load(lhs, .u64, .{});
                    try cg.addImm64(shift_amt);
                    try cg.addTag(.i64_shr_u);
                    try cg.emitWValue(lhs_hi);
                    try cg.addImm64(64 - shift_amt);
                    try cg.addTag(.i64_shl);
                    try cg.addTag(.i64_or);
                    try cg.storeAfterMemBase(result, .stack, .u64, 0);

                    try cg.emitMemBase(result);
                    try cg.emitWValue(lhs_hi);
                    try cg.addImm64(shift_amt);
                    try cg.addTag(hi_shr_tag);
                    try cg.storeAfterMemBase(result, .stack, .u64, 8);
                } else if (shift_amt == 64) {
                    if (ty.is_signed) {
                        var lhs_hi = try (try cg.load(lhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
                        defer lhs_hi.free(cg);

                        try cg.store(result, lhs_hi, .u64, .{});

                        try cg.emitMemBase(result);
                        try cg.emitWValue(lhs_hi);
                        try cg.addImm64(63);
                        try cg.addTag(.i64_shr_s);
                        try cg.storeAfterMemBase(result, .stack, .u64, 8);
                    } else {
                        try cg.emitMemBase(result);
                        _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                        try cg.storeAfterMemBase(result, .stack, .u64, 0);
                        try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
                    }
                } else if (shift_amt < 128) {
                    if (ty.is_signed) {
                        var lhs_hi = try (try cg.load(lhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
                        defer lhs_hi.free(cg);

                        try cg.emitMemBase(result);
                        try cg.emitWValue(lhs_hi);
                        try cg.addImm64(shift_amt - 64);
                        try cg.addTag(.i64_shr_s);
                        try cg.storeAfterMemBase(result, .stack, .u64, 0);

                        try cg.emitMemBase(result);
                        try cg.emitWValue(lhs_hi);
                        try cg.addImm64(63);
                        try cg.addTag(.i64_shr_s);
                        try cg.storeAfterMemBase(result, .stack, .u64, 8);
                    } else {
                        try cg.emitMemBase(result);
                        _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                        try cg.addImm64(shift_amt - 64);
                        try cg.addTag(.i64_shr_u);
                        try cg.storeAfterMemBase(result, .stack, .u64, 0);
                        try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
                    }
                } else {
                    if (ty.is_signed) {
                        _ = try cg.load(lhs, .u64, .{ .offset = 8 });
                        try cg.addImm64(63);
                        try cg.addTag(.i64_shr_s);
                        var sign_fill = try (@as(WValue, .stack)).toLocal(cg, Type.u64);
                        defer sign_fill.free(cg);

                        try cg.store(result, sign_fill, .u64, .{});
                        try cg.store(result, sign_fill, .u64, .{ .offset = 8 });
                    } else {
                        try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
                        try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
                    }
                }
                return result;
            }

            const result = try cg.allocStack(Type.u128);

            const owns_s_i32 = rhs == .stack;
            var s_i32 = try rhs.toLocal(cg, Type.u32);
            defer if (owns_s_i32) s_i32.free(cg);

            try cg.emitWValue(s_i32);
            try cg.addTag(.i64_extend_i32_u);
            var s_i64 = try (@as(WValue, .stack)).toLocal(cg, Type.u64);
            defer s_i64.free(cg);

            var lhs_hi = try (try cg.load(lhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
            defer lhs_hi.free(cg);

            try cg.emitWValue(lhs_hi);
            try cg.emitWValue(s_i64);
            try cg.addTag(hi_shr_tag);
            var shr_hi = try (@as(WValue, .stack)).toLocal(cg, Type.u64);
            defer shr_hi.free(cg);

            try cg.emitWValue(s_i32);
            try cg.addImm32(64);
            try cg.addTag(.i32_ge_u);
            var ge_64 = try (@as(WValue, .stack)).toLocal(cg, Type.u32);
            defer ge_64.free(cg);

            try cg.emitMemBase(result);
            try cg.emitWValue(shr_hi);
            _ = try cg.load(lhs, .u64, .{});
            try cg.emitWValue(s_i64);
            try cg.addTag(.i64_shr_u);
            try cg.emitWValue(lhs_hi);
            try cg.addImm64(1);
            try cg.addTag(.i64_shl);
            try cg.addImm64(63);
            try cg.emitWValue(s_i64);
            try cg.addTag(.i64_sub);
            try cg.addTag(.i64_shl);
            try cg.addTag(.i64_or);
            try cg.emitWValue(ge_64);
            try cg.addTag(.select);
            try cg.storeAfterMemBase(result, .stack, .u64, 0);

            try cg.emitMemBase(result);
            if (ty.is_signed) {
                try cg.emitWValue(lhs_hi);
                try cg.addImm64(63);
                try cg.addTag(.i64_shr_s);
            } else {
                try cg.addImm64(0);
            }
            try cg.emitWValue(shr_hi);
            try cg.emitWValue(ge_64);
            try cg.addTag(.select);
            try cg.storeAfterMemBase(result, .stack, .u64, 8);

            return result;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__shr_limb64);

            return result;
        },
    }
}

fn intAbs(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    if (!ty.is_signed) return operand;
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(operand);
            try cg.addImm32(31);
            try cg.addTag(.i32_shr_s);

            var mask = try cg.allocLocal(Type.i32);
            defer mask.free(cg);
            try cg.addLocal(.local_tee, mask.local);

            try cg.emitWValue(operand);
            try cg.addTag(.i32_xor);
            try cg.emitWValue(mask);
            try cg.addTag(.i32_sub);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(operand);
            try cg.addImm64(63);
            try cg.addTag(.i64_shr_s);

            var mask = try cg.allocLocal(Type.i64);
            defer mask.free(cg);
            try cg.addLocal(.local_tee, mask.local);

            try cg.emitWValue(operand);
            try cg.addTag(.i64_xor);
            try cg.emitWValue(mask);
            try cg.addTag(.i64_sub);
            return .stack;
        },
        65...128 => {
            const u128_ty: IntType = .{ .is_signed = false, .bits = 128 };

            const mask = try cg.allocStack(Type.u128);
            const mask_offset = mask.memOffset();
            try cg.emitMemBase(mask);
            try cg.emitMemBase(mask);

            _ = try cg.load(operand, .u64, .{ .offset = 8 });
            try cg.addImm64(63);
            try cg.addTag(.i64_shr_s);

            var tmp = try cg.allocLocal(Type.u64);
            defer tmp.free(cg);
            try cg.addLocal(.local_tee, tmp.local);
            try cg.store(.stack, .stack, .u64, .{ .offset = mask_offset });
            try cg.emitWValue(tmp);
            try cg.store(.stack, .stack, .u64, .{ .offset = mask_offset + 8 });

            const a = try cg.intXor(u128_ty, operand, mask);
            const b = try cg.intSub(u128_ty, a, mask);
            return b;
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(operand);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__abs_limb64);

            return result;
        },
    }
}

fn intMax(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    try cg.emitWValue(lhs);
    try cg.emitWValue(rhs);
    _ = try cg.intCmp(ty, .gt, lhs, rhs);
    try cg.addTag(.select);
    return .stack;
}

fn intMin(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    try cg.emitWValue(lhs);
    try cg.emitWValue(rhs);
    _ = try cg.intCmp(ty, .lt, lhs, rhs);
    try cg.addTag(.select);
    return .stack;
}

fn intClz(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            if (ty.is_signed and ty.bits < 32) {
                const mask: u32 = ~@as(u32, 0) >> @intCast(32 - ty.bits);
                _ = try cg.intAnd(.u32, operand, .{ .imm32 = mask });
            } else {
                try cg.emitWValue(operand);
            }
            try cg.addTag(.i32_clz);
            if (ty.bits < 32) {
                try cg.addImm32(32 - ty.bits);
                try cg.addTag(.i32_sub);
            }
            return .stack;
        },
        33...64 => {
            if (ty.is_signed and ty.bits < 64) {
                const mask: u64 = ~@as(u64, 0) >> @intCast(64 - ty.bits);
                _ = try cg.intAnd(.u64, operand, .{ .imm64 = mask });
            } else {
                try cg.emitWValue(operand);
            }
            try cg.addTag(.i64_clz);
            try cg.addTag(.i32_wrap_i64);
            if (ty.bits < 64) {
                try cg.addImm32(64 - ty.bits);
                try cg.addTag(.i32_sub);
            }
            return .stack;
        },
        65...128 => {
            var msb = try (try cg.load(operand, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
            defer msb.free(cg);

            if (ty.is_signed and ty.bits < 128) {
                const mask: u64 = ~@as(u64, 0) >> @intCast(128 - ty.bits);
                _ = try cg.intAnd(.u64, msb, .{ .imm64 = mask });
            } else {
                try cg.emitWValue(msb);
            }

            try cg.addTag(.i64_clz);
            _ = try cg.load(operand, .u64, .{});
            try cg.addTag(.i64_clz);
            try cg.emitWValue(.{ .imm64 = 64 });
            try cg.addTag(.i64_add);
            _ = try cg.intCmp(.u64, .neq, msb, .{ .imm64 = 0 });
            try cg.addTag(.select);
            try cg.addTag(.i32_wrap_i64);

            if (ty.bits < 128) {
                try cg.addImm32(128 - ty.bits);
                try cg.addTag(.i32_sub);
            }

            return .stack;
        },
        else => {
            try cg.emitWValue(operand);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__clz_limb64);

            return .stack;
        },
    }
}

fn intCtz(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            if (ty.bits < 32) {
                _ = try cg.intOr(.u32, operand, .{ .imm32 = @as(u32, 1) << @intCast(ty.bits) });
            } else {
                try cg.emitWValue(operand);
            }
            try cg.addTag(.i32_ctz);
            return .stack;
        },
        33...64 => {
            if (ty.bits < 64) {
                _ = try cg.intOr(.u64, operand, .{ .imm64 = @as(u64, 1) << @intCast(ty.bits) });
            } else {
                try cg.emitWValue(operand);
            }
            try cg.addTag(.i64_ctz);
            try cg.addTag(.i32_wrap_i64);
            return .stack;
        },
        65...128 => {
            var lsb = try (try cg.load(operand, .u64, .{})).toLocal(cg, Type.u64);
            defer lsb.free(cg);

            try cg.emitWValue(lsb);
            try cg.addTag(.i64_ctz);

            _ = try cg.load(operand, .u64, .{ .offset = 8 });
            if (ty.bits < 128) {
                try cg.addImm64(@as(u64, 1) << @intCast(ty.bits - 64));
                try cg.addTag(.i64_or);
            }
            try cg.addTag(.i64_ctz);
            try cg.addImm64(64);
            try cg.addTag(.i64_add);
            _ = try cg.intCmp(.u64, .neq, lsb, .{ .imm64 = 0 });
            try cg.addTag(.select);
            try cg.addTag(.i32_wrap_i64);
            return .stack;
        },
        else => {
            try cg.emitWValue(operand);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__ctz_limb64);

            return .stack;
        },
    }
}

fn intPopCount(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            try cg.emitWValue(operand);
            if (ty.is_signed and ty.bits < 32) {
                try cg.addImm32(32 - ty.bits);
                try cg.addTag(.i32_shl);
            }
            try cg.addTag(.i32_popcnt);
            return .stack;
        },
        33...64 => {
            try cg.emitWValue(operand);
            if (ty.is_signed and ty.bits < 64) {
                try cg.addImm64(64 - ty.bits);
                try cg.addTag(.i64_shl);
            }
            try cg.addTag(.i64_popcnt);
            try cg.addTag(.i32_wrap_i64);
            return .stack;
        },
        65...128 => {
            _ = try cg.load(operand, .u64, .{});
            try cg.addTag(.i64_popcnt);
            _ = try cg.load(operand, .u64, .{ .offset = 8 });
            if (ty.is_signed and ty.bits < 128) {
                try cg.addImm64(128 - ty.bits);
                try cg.addTag(.i64_shl);
            }
            try cg.addTag(.i64_popcnt);

            try cg.addTag(.i64_add);
            try cg.addTag(.i32_wrap_i64);
            return .stack;
        },
        else => {
            try cg.emitWValue(operand);
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__popcount_limb64);

            return .stack;
        },
    }
}

fn intBitReverse(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            const intrin_ret = try cg.callIntrinsic(
                .__bitreversesi2,
                &.{.u32_type},
                Type.u32,
                &.{operand},
            );
            if (ty.bits == 32) return intrin_ret;
            return cg.intShr(ty, intrin_ret, .{ .imm32 = 32 - ty.bits });
        },
        33...64 => {
            const intrin_ret = try cg.callIntrinsic(
                .__bitreversedi2,
                &.{.u64_type},
                Type.u64,
                &.{operand},
            );
            if (ty.bits == 64) return intrin_ret;
            return cg.intShr(ty, intrin_ret, .{ .imm32 = 64 - ty.bits });
        },
        65...128 => {
            const tmp = try cg.allocStack(Type.u128);

            const tmp_offset = tmp.memOffset();
            try cg.emitMemBase(tmp);
            const hi = try cg.load(operand, .u64, .{ .offset = 8 });
            const hi_rev = try cg.callIntrinsic(
                .__bitreversedi2,
                &.{.u64_type},
                Type.u64,
                &.{hi},
            );
            try cg.emitWValue(hi_rev);
            try cg.store(.stack, .stack, .u64, .{ .offset = tmp_offset });

            try cg.emitMemBase(tmp);
            const lo = try cg.load(operand, .u64, .{});
            const lo_rev = try cg.callIntrinsic(
                .__bitreversedi2,
                &.{.u64_type},
                Type.u64,
                &.{lo},
            );
            try cg.emitWValue(lo_rev);
            try cg.store(.stack, .stack, .u64, .{ .offset = tmp_offset + 8 });

            if (ty.bits < 128) {
                const shift_ty: IntType = .{ .is_signed = ty.is_signed, .bits = 128 };
                return cg.intShr(shift_ty, tmp, .{ .imm32 = 128 - ty.bits });
            } else {
                return tmp;
            }
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(operand);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__bitreverse_limb64);

            return result;
        },
    }
}

fn emitByteSwap32(cg: *CodeGen, operand: WValue) InnerError!WValue {
    var x = if (operand == .stack) try operand.toLocal(cg, Type.u32) else operand;
    defer if (operand == .stack) x.free(cg);

    try cg.emitWValue(x);
    try cg.addImm32(0x00FF00FF);
    try cg.addTag(.i32_and);
    try cg.addImm32(24);
    try cg.addTag(.i32_rotl);

    try cg.emitWValue(x);
    try cg.addImm32(@bitCast(@as(u32, 0xFF00FF00)));
    try cg.addTag(.i32_and);
    try cg.addImm32(8);
    try cg.addTag(.i32_rotl);

    try cg.addTag(.i32_or);
    return .stack;
}

fn emitByteSwap64(cg: *CodeGen, operand: WValue) InnerError!WValue {
    var x = if (operand == .stack) try operand.toLocal(cg, Type.u64) else operand;
    defer if (operand == .stack) x.free(cg);

    try cg.emitWValue(x);
    try cg.addTag(.i32_wrap_i64);
    _ = try cg.emitByteSwap32(.stack);
    try cg.addTag(.i64_extend_i32_u);
    try cg.addImm64(32);
    try cg.addTag(.i64_shl);

    try cg.emitWValue(x);
    try cg.addImm64(32);
    try cg.addTag(.i64_shr_u);
    try cg.addTag(.i32_wrap_i64);
    _ = try cg.emitByteSwap32(.stack);
    try cg.addTag(.i64_extend_i32_u);

    try cg.addTag(.i64_or);
    return .stack;
}

fn intByteSwap(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            if (ty.bits == 8) return operand;
            if (ty.bits == 16 and !ty.is_signed) {
                var x = if (operand == .stack) try operand.toLocal(cg, Type.u32) else operand;
                defer if (operand == .stack) x.free(cg);

                try cg.emitWValue(x);
                try cg.addImm32(0xFF);
                try cg.addTag(.i32_and);
                try cg.addImm32(8);
                try cg.addTag(.i32_shl);

                try cg.emitWValue(x);
                try cg.addImm32(8);
                try cg.addTag(.i32_shr_u);
                try cg.addImm32(0xFF);
                try cg.addTag(.i32_and);

                try cg.addTag(.i32_or);
                return .stack;
            }
            const swapped = try cg.emitByteSwap32(operand);
            if (ty.bits == 32) return swapped;
            return cg.intShr(ty, swapped, .{ .imm32 = 32 - ty.bits });
        },
        33...64 => {
            const swapped = try cg.emitByteSwap64(operand);
            if (ty.bits == 64) return swapped;
            return cg.intShr(ty, swapped, .{ .imm32 = 64 - ty.bits });
        },
        65...128 => {
            const result = try cg.allocStack(Type.u128);
            const result_offset = result.memOffset();

            const low = try cg.load(operand, .u64, .{});
            const swap_low = try cg.emitByteSwap64(low);
            var swap_low_loc = try swap_low.toLocal(cg, Type.u64);
            defer swap_low_loc.free(cg);
            try cg.emitMemBase(result);
            try cg.store(.stack, swap_low_loc, .u64, .{ .offset = result_offset + 8 });

            const high = try cg.load(operand, .u64, .{ .offset = 8 });
            const swap_high = try cg.emitByteSwap64(high);
            var swap_high_loc = try swap_high.toLocal(cg, Type.u64);
            defer swap_high_loc.free(cg);
            try cg.emitMemBase(result);
            try cg.store(.stack, swap_high_loc, .u64, .{ .offset = result_offset });

            if (ty.bits < 128) {
                const shift_ty: IntType = .{ .is_signed = ty.is_signed, .bits = 128 };
                return cg.intShr(shift_ty, result, .{ .imm32 = 128 - ty.bits });
            } else {
                return result;
            }
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(operand);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__byteswap_limb64);

            return result;
        },
    }
}

fn intWrap(cg: *CodeGen, ty: IntType, operand: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...31 => {
            try cg.emitWValue(operand);
            if (ty.is_signed) {
                try cg.addImm32(32 - ty.bits);
                try cg.addTag(.i32_shl);
                try cg.addImm32(32 - ty.bits);
                try cg.addTag(.i32_shr_s);
            } else {
                try cg.addImm32(~@as(u32, 0) >> @intCast(32 - ty.bits));
                try cg.addTag(.i32_and);
            }
            return .stack;
        },
        32 => return operand,
        33...63 => {
            try cg.emitWValue(operand);
            if (ty.is_signed) {
                try cg.addImm64(64 - ty.bits);
                try cg.addTag(.i64_shl);
                try cg.addImm64(64 - ty.bits);
                try cg.addTag(.i64_shr_s);
            } else {
                try cg.addImm64(~@as(u64, 0) >> @intCast(64 - ty.bits));
                try cg.addTag(.i64_and);
            }
            return .stack;
        },
        64 => return operand,
        65...127 => {
            const result = try cg.allocStack(Type.u128);

            try cg.emitMemBase(result);
            _ = try cg.load(operand, .u64, .{});
            try cg.storeAfterMemBase(result, .stack, .u64, 0);

            try cg.emitMemBase(result);
            _ = try cg.load(operand, .u64, .{ .offset = 8 });
            if (ty.is_signed) {
                try cg.addImm64(128 - ty.bits);
                try cg.addTag(.i64_shl);
                try cg.addImm64(128 - ty.bits);
                try cg.addTag(.i64_shr_s);
            } else {
                try cg.addImm64(~@as(u64, 0) >> @intCast(128 - ty.bits));
                try cg.addTag(.i64_and);
            }
            try cg.storeAfterMemBase(result, .stack, .u64, 8);

            return result;
        },
        128 => return operand,
        else => {
            const bits = cg.intBackingBits(ty.bits);
            if (ty.bits == bits) return operand;

            const result = try cg.allocInt(ty);

            const used_len = @divCeil(ty.bits, 64) * 8;

            if (ty.bits % 64 != 0) {
                try cg.memcpy(result, operand, cg.usizeImm(used_len - 8));
                const pad = 64 - ty.bits % 64;

                try cg.emitMemBase(result);
                _ = try cg.load(operand, .u64, .{ .offset = used_len - 8 });
                if (ty.is_signed) {
                    try cg.addImm64(pad);
                    try cg.addTag(.i64_shl);
                    try cg.addImm64(pad);
                    try cg.addTag(.i64_shr_s);
                } else {
                    try cg.addImm64(~@as(u64, 0) >> @intCast(pad));
                    try cg.addTag(.i64_and);
                }
                try cg.store(.stack, .stack, .u64, .{ .offset = result.memOffset() + used_len - 8 });
            } else {
                try cg.memcpy(result, operand, cg.usizeImm(used_len));
            }

            const full_len = @divExact(bits, 8);
            if (used_len + 8 == full_len) { // last limb needs sign extended
                try cg.emitMemBase(result);
                if (ty.is_signed) {
                    _ = try cg.load(result, .u64, .{ .offset = used_len - 8 });
                    try cg.addImm64(63);
                    try cg.addTag(.i64_shr_s);
                } else {
                    try cg.addImm64(0);
                }
                try cg.store(.stack, .stack, .u64, .{ .offset = result.memOffset() + used_len });
            }

            return result;
        },
    }
}

fn intMaxValue(cg: *CodeGen, int_ty: IntType) InnerError!WValue {
    if (int_ty.bits <= 32) {
        if (int_ty.is_signed) {
            return .{ .imm32 = (~@as(u32, 0) >> @intCast(32 - int_ty.bits)) >> 1 };
        } else {
            return .{ .imm32 = ~@as(u32, 0) >> @intCast(32 - int_ty.bits) };
        }
    } else if (int_ty.bits <= 64) {
        if (int_ty.is_signed) {
            return .{ .imm64 = (~@as(u64, 0) >> @intCast(64 - int_ty.bits)) >> 1 };
        } else {
            return .{ .imm64 = ~@as(u64, 0) >> @intCast(64 - int_ty.bits) };
        }
    } else if (int_ty.bits <= 128) {
        const result = try cg.allocInt(int_ty);
        try cg.store(result, .{ .imm64 = ~@as(u64, 0) }, .u64, .{});

        if (int_ty.is_signed) {
            try cg.store(result, .{ .imm64 = (~@as(u64, 0) >> @intCast(128 - int_ty.bits)) >> 1 }, .u64, .{ .offset = 8 });
        } else {
            try cg.store(result, .{ .imm64 = ~@as(u64, 0) >> @intCast(128 - int_ty.bits) }, .u64, .{ .offset = 8 });
        }
        return result;
    } else {
        const result = try cg.allocInt(int_ty);
        const full_len = @divExact(cg.intBackingBits(int_ty.bits), 8);
        const used_len = @divCeil(int_ty.bits, 64) * 8;

        try cg.memset(Type.u8, result, .{ .imm32 = used_len - 8 }, .{ .imm32 = 0xFF });

        if (int_ty.is_signed) {
            try cg.store(result, .{ .imm64 = (~@as(u64, 0) >> @intCast(used_len * 8 - int_ty.bits)) >> 1 }, .u64, .{ .offset = used_len - 8 });
        } else {
            try cg.store(result, .{ .imm64 = ~@as(u64, 0) >> @intCast(used_len * 8 - int_ty.bits) }, .u64, .{ .offset = used_len - 8 });
        }

        if (used_len + 8 == full_len) {
            try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = full_len - 8 });
        }

        return result;
    }
}

fn intMinValue(cg: *CodeGen, int_ty: IntType) InnerError!WValue {
    if (!int_ty.is_signed) {
        return cg.intZeroValue(int_ty);
    }
    if (int_ty.bits <= 32) {
        return .{ .imm32 = ~@as(u32, 0) << @intCast(int_ty.bits - 1) };
    } else if (int_ty.bits <= 64) {
        return .{ .imm64 = ~@as(u64, 0) << @intCast(int_ty.bits - 1) };
    } else if (int_ty.bits <= 128) {
        const result = try cg.allocInt(int_ty);
        try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
        try cg.store(result, .{ .imm64 = ~@as(u64, 0) << @intCast(int_ty.bits - 65) }, .u64, .{ .offset = 8 });
        return result;
    } else {
        const result = try cg.allocInt(int_ty);
        const full_len = @divExact(cg.intBackingBits(int_ty.bits), 8);
        const used_len = @divCeil(int_ty.bits, 64) * 8;

        try cg.memset(Type.u8, result, .{ .imm32 = used_len - 8 }, .{ .imm32 = 0 });
        try cg.store(result, .{ .imm64 = ~@as(u64, 0) << @intCast(int_ty.bits - (used_len - 8) * 8 - 1) }, .u64, .{ .offset = used_len - 8 });

        if (used_len + 8 == full_len) {
            try cg.store(result, .{ .imm64 = ~@as(u64, 0) }, .u64, .{ .offset = full_len - 8 });
        }

        return result;
    }
}

fn intAddSat(cg: *CodeGen, int_ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const raw_val = try cg.intAdd(int_ty, lhs, rhs);
    var op_val = try cg.toLocalInt(try cg.intWrap(int_ty, raw_val), int_ty);
    defer op_val.free(cg);

    const max_val = try cg.intMaxValue(int_ty);

    if (int_ty.is_signed) {
        const zero = try cg.intZeroValue(int_ty);
        var rhs_is_neg = try cg.toLocalInt(try cg.intCmp(int_ty, .lt, rhs, zero), .u32);
        defer rhs_is_neg.free(cg);
        const min_val = try cg.intMinValue(int_ty);

        try cg.emitWValue(min_val);
        try cg.emitWValue(max_val);
        try cg.emitWValue(rhs_is_neg);
        try cg.addTag(.select);

        try cg.emitWValue(op_val);
        const overflow_cmp = try cg.intCmp(int_ty, .lt, op_val, lhs);
        const is_overflow = try cg.intCmp(.u32, .neq, rhs_is_neg, overflow_cmp);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    } else {
        try cg.emitWValue(max_val);
        try cg.emitWValue(op_val);

        const is_overflow = try cg.intCmp(int_ty, .lt, op_val, lhs);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    }
}

fn intSubSat(cg: *CodeGen, int_ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const raw_val = try cg.intSub(int_ty, lhs, rhs);
    var op_val = try cg.toLocalInt(try cg.intWrap(int_ty, raw_val), int_ty);
    defer op_val.free(cg);

    if (int_ty.is_signed) {
        const zero = try cg.intZeroValue(int_ty);
        var rhs_is_neg = try cg.toLocalInt(try cg.intCmp(int_ty, .lt, rhs, zero), .u32);
        defer rhs_is_neg.free(cg);
        const max_val = try cg.intMaxValue(int_ty);
        const min_val = try cg.intMinValue(int_ty);

        try cg.emitWValue(max_val);
        try cg.emitWValue(min_val);
        try cg.emitWValue(rhs_is_neg);
        try cg.addTag(.select);

        try cg.emitWValue(op_val);
        const overflow_cmp = try cg.intCmp(int_ty, .gt, op_val, lhs);
        const is_overflow = try cg.intCmp(.u32, .neq, rhs_is_neg, overflow_cmp);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    } else {
        const zero = try cg.intZeroValue(int_ty);

        try cg.emitWValue(zero);
        try cg.emitWValue(op_val);
        const is_overflow = try cg.intCmp(int_ty, .lt, lhs, rhs);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    }
}

fn intMulSat(cg: *CodeGen, int_ty: IntType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const ext_ty: IntType = .{ .is_signed = int_ty.is_signed, .bits = int_ty.bits * 2 };

    const lhs_ext = try cg.intCast(ext_ty, int_ty, lhs);
    const rhs_ext = try cg.intCast(ext_ty, int_ty, rhs);

    var mul_ext = try cg.toLocalInt(try cg.intMul(ext_ty, lhs_ext, rhs_ext), ext_ty);
    defer mul_ext.free(cg);

    var op_val = try cg.toLocalInt(try cg.intTrunc(int_ty, ext_ty, mul_ext), int_ty);
    defer op_val.free(cg);
    const max_val = try cg.intMaxValue(int_ty);

    if (int_ty.is_signed) {
        const min_val = try cg.intMinValue(int_ty);

        try cg.emitWValue(min_val);

        try cg.emitWValue(max_val);
        try cg.emitWValue(op_val);
        const max_ext = try cg.intCast(ext_ty, int_ty, max_val);
        const ov_pos = try cg.intCmp(ext_ty, .lt, max_ext, mul_ext);
        try cg.emitWValue(ov_pos);
        try cg.addTag(.select);

        const min_ext = try cg.intCast(ext_ty, int_ty, min_val);
        const ov_neg = try cg.intCmp(ext_ty, .gt, min_ext, mul_ext);
        try cg.emitWValue(ov_neg);
        try cg.addTag(.select);
        return .stack;
    } else {
        try cg.emitWValue(max_val);
        try cg.emitWValue(op_val);
        const max_ext = try cg.intCast(ext_ty, int_ty, max_val);
        const is_overflow = try cg.intCmp(ext_ty, .lt, max_ext, mul_ext);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    }
}

/// The amount can have any unsigned type, and it can be larger than the number of bits.
fn intShlSat(cg: *CodeGen, int_ty: IntType, lhs: WValue, rhs_ty: Type, rhs: WValue) InnerError!WValue {
    const amount_ty: IntType = .fromType(cg, rhs_ty);
    const fits = amount_ty.bits < 16 and @as(u32, 1) << @intCast(amount_ty.bits) <= int_ty.bits;

    // Larger amounts do the same as the number of bits. The instructions ignore the upper bits of
    // an amount, so shifting by all bits of an integer takes two steps.
    var steps: [2]WValue = .{ rhs, .none };
    defer if (steps[1] == .local) for (&steps) |*step| step.free(cg);
    if (rhs == .imm32) {
        if (rhs.imm32 >= int_ty.bits) steps = .{ .{ .imm32 = int_ty.bits - 1 }, .{ .imm32 = 1 } };
    } else if (!fits) {
        try cg.emitWValue(try cg.intCast(.u32, amount_ty, rhs));
        try cg.addImm32(int_ty.bits);
        const limit = try cg.resolveValue(try cg.pt.intValue(rhs_ty, int_ty.bits));
        _ = try cg.intCmp(amount_ty, .lt, rhs, limit);
        try cg.addTag(.select);
        steps[0] = try (@as(WValue, .stack)).toLocal(cg, .u32);
        // One step does everything except for the last bit.
        try cg.emitWValue(steps[0]);
        try cg.addImm32(0);
        try cg.addTag(.i32_ne);
        steps[1] = try (@as(WValue, .stack)).toLocal(cg, .u32);
        try cg.emitWValue(steps[0]);
        try cg.emitWValue(steps[1]);
        try cg.addTag(.i32_sub);
        try cg.addLocal(.local_set, steps[0].local);
    }

    var raw_val = try cg.intShl(int_ty, lhs, steps[0]);
    if (steps[1] != .none) raw_val = try cg.intShl(int_ty, raw_val, steps[1]);
    var op_val = try cg.toLocalInt(try cg.intWrap(int_ty, raw_val), int_ty);
    defer op_val.free(cg);

    var shifted_back = try cg.intShr(int_ty, op_val, steps[0]);
    if (steps[1] != .none) shifted_back = try cg.intShr(int_ty, shifted_back, steps[1]);
    var check_val = try cg.toLocalInt(shifted_back, int_ty);
    defer check_val.free(cg);

    const max_val = try cg.intMaxValue(int_ty);

    if (int_ty.is_signed) {
        const zero = try cg.intZeroValue(int_ty);
        const min_val = try cg.intMinValue(int_ty);

        try cg.emitWValue(min_val);
        try cg.emitWValue(max_val);
        const lhs_is_neg = try cg.intCmp(int_ty, .lt, lhs, zero);
        try cg.emitWValue(lhs_is_neg);
        try cg.addTag(.select);

        try cg.emitWValue(op_val);
        const is_overflow = try cg.intCmp(int_ty, .neq, check_val, lhs);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    } else {
        try cg.emitWValue(max_val);
        try cg.emitWValue(op_val);
        const is_overflow = try cg.intCmp(int_ty, .neq, check_val, lhs);
        try cg.emitWValue(is_overflow);
        try cg.addTag(.select);
        return .stack;
    }
}

fn intZeroValue(cg: *CodeGen, int_ty: IntType) InnerError!WValue {
    switch (int_ty.bits) {
        0 => unreachable,
        1...32 => return .{ .imm32 = 0 },
        33...64 => return .{ .imm64 = 0 },
        65...128 => {
            const result = try cg.allocInt(int_ty);
            try cg.store(result, .{ .imm64 = 0 }, .u64, .{});
            try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
            return result;
        },
        else => {
            const result = try cg.allocInt(int_ty);
            const full_len = @divExact(cg.intBackingBits(int_ty.bits), 8);
            try cg.memset(Type.u8, result, .{ .imm32 = full_len }, .{ .imm32 = 0 });
            return result;
        },
    }
}

fn toLocalInt(cg: *CodeGen, value: WValue, int_ty: IntType) InnerError!WValue {
    switch (value) {
        .stack => {
            const ty: Type = switch (int_ty.bits) {
                0 => unreachable,
                1...32 => .u32,
                33...64 => .u64,
                65...128 => .u128,
                else => return cg.fail("TODO: Support toLocalInt for integer bitsize: {d}", .{int_ty.bits}),
            };
            const new_local = try cg.allocLocal(ty);
            try cg.addLocal(.local_set, new_local.local);
            return new_local;
        },
        .local, .stack_offset, .promoted => return value,
        else => unreachable,
    }
}

const OverflowResult = struct {
    result: WValue,
    ov: WValue,
};

fn intAddOverflow(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!OverflowResult {
    switch (ty.bits) {
        0 => unreachable,
        1...128 => {
            const raw_result = try cg.intAdd(ty, lhs, rhs);
            const op_result = try cg.intWrap(ty, raw_result);
            const op_tmp = try cg.toLocalInt(op_result, ty);

            const overflow_bit = if (ty.is_signed) blk: {
                const zero = try cg.intZeroValue(ty);
                const rhs_is_neg = try cg.intCmp(ty, .lt, rhs, zero);
                const overflow_cmp = try cg.intCmp(ty, .lt, op_tmp, lhs);
                break :blk try cg.intCmp(.u32, .neq, rhs_is_neg, overflow_cmp);
            } else try cg.intCmp(ty, .lt, op_tmp, lhs);

            return .{ .result = op_tmp, .ov = overflow_bit };
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__addo_limb64);

            return .{ .result = result, .ov = .stack };
        },
    }
}

fn intSubOverflow(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!OverflowResult {
    switch (ty.bits) {
        0 => unreachable,
        1...128 => {
            const raw_result = try cg.intSub(ty, lhs, rhs);
            const op_result = try cg.intWrap(ty, raw_result);
            const op_tmp = try cg.toLocalInt(op_result, ty);

            const overflow_bit = if (ty.is_signed) blk: {
                const zero = try cg.intZeroValue(ty);
                const rhs_is_neg = try cg.intCmp(ty, .lt, rhs, zero);
                const overflow_cmp = try cg.intCmp(ty, .gt, op_tmp, lhs);
                break :blk try cg.intCmp(.u32, .neq, rhs_is_neg, overflow_cmp);
            } else try cg.intCmp(ty, .gt, op_tmp, lhs);

            return .{ .result = op_tmp, .ov = overflow_bit };
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__subo_limb64);
            return .{ .result = result, .ov = .stack };
        },
    }
}

fn intMulOverflow(cg: *CodeGen, int_ty: IntType, lhs: WValue, rhs: WValue) InnerError!OverflowResult {
    if (int_ty.bits > 64 and (int_ty.bits != 128 or !int_ty.is_signed)) {
        const result = try cg.allocInt(int_ty);

        try cg.emitWValue(result);
        try cg.emitWValue(lhs);
        try cg.emitWValue(rhs);
        try cg.addImm32(@intFromBool(int_ty.is_signed));
        try cg.addImm32(int_ty.bits);
        try cg.addCallIntrinsic(.__mulo_limb64);

        return .{ .result = result, .ov = .stack };
    }

    const overflow_bit = try cg.allocLocal(Type.u32);
    try cg.addImm32(0);
    try cg.addLocal(.local_set, overflow_bit.local);

    const result_val = if (int_ty.bits <= 32) blk: {
        const new_ty: IntType = .{ .is_signed = int_ty.is_signed, .bits = 64 };
        const lhs_upcast = try cg.intCast(new_ty, int_ty, lhs);
        const rhs_upcast = try cg.intCast(new_ty, int_ty, rhs);
        const mul_raw = try cg.intMul(new_ty, lhs_upcast, rhs_upcast);
        var bin_op = try cg.toLocalInt(mul_raw, new_ty);
        defer bin_op.free(cg);

        const res = try cg.intTrunc(int_ty, new_ty, bin_op);
        const res_tmp = try cg.toLocalInt(res, int_ty);

        const res_upcast = try cg.intCast(new_ty, int_ty, res_tmp);
        _ = try cg.intCmp(new_ty, .neq, res_upcast, bin_op);
        try cg.addLocal(.local_set, overflow_bit.local);
        break :blk res_tmp;
    } else if (int_ty.bits <= 64 and cg.target.cpu.has(.wasm, .wide_arithmetic)) blk: {
        try cg.emitWValue(lhs);
        try cg.emitWValue(rhs);
        try cg.addExtended(if (int_ty.is_signed) .i64_mul_wide_s else .i64_mul_wide_u);
        var hi_local = try cg.allocLocal(Type.u64);
        defer hi_local.free(cg);
        try cg.addLocal(.local_set, hi_local.local);
        var lo_local = try cg.allocLocal(Type.u64);
        defer if (int_ty.bits < 64) lo_local.free(cg);
        try cg.addLocal(.local_set, lo_local.local);

        const res_tmp = if (int_ty.bits == 64) lo_local else wrap_blk: {
            const wrapped = try cg.intWrap(int_ty, lo_local);
            break :wrap_blk try cg.toLocalInt(wrapped, int_ty);
        };

        try cg.emitWValue(hi_local);
        if (int_ty.is_signed) {
            try cg.emitWValue(res_tmp);
            try cg.addImm64(63);
            try cg.addTag(.i64_shr_s);
        } else {
            try cg.addImm64(0);
        }
        try cg.addTag(.i64_ne);
        if (int_ty.bits < 64) {
            try cg.emitWValue(lo_local);
            try cg.emitWValue(res_tmp);
            try cg.addTag(.i64_ne);
            try cg.addTag(.i32_or);
        }
        try cg.addLocal(.local_set, overflow_bit.local);
        break :blk res_tmp;
    } else if (int_ty.bits <= 64) blk: {
        const new_ty: IntType = .{ .is_signed = int_ty.is_signed, .bits = 128 };
        const lhs_upcast = try cg.intCast(new_ty, int_ty, lhs);
        const rhs_upcast = try cg.intCast(new_ty, int_ty, rhs);
        const mul_raw = try cg.intMul(new_ty, lhs_upcast, rhs_upcast);
        var bin_op = try cg.toLocalInt(mul_raw, new_ty);
        defer bin_op.free(cg);

        const res = try cg.intTrunc(int_ty, new_ty, bin_op);
        const res_tmp = try cg.toLocalInt(res, int_ty);

        const res_upcast = try cg.intCast(new_ty, int_ty, res_tmp);
        _ = try cg.intCmp(new_ty, .neq, res_upcast, bin_op);
        try cg.addLocal(.local_set, overflow_bit.local);
        break :blk res_tmp;
    } else blk: {
        assert(int_ty.bits == 128 and int_ty.is_signed);
        const overflow_ret = try cg.allocStack(Type.i32);
        const res = try cg.callIntrinsic(
            .__muloti4,
            &[_]InternPool.Index{ .i128_type, .i128_type, .usize_type },
            Type.i128,
            &.{ lhs, rhs, overflow_ret },
        );
        _ = try cg.load(overflow_ret, .i32, .{});
        try cg.addLocal(.local_set, overflow_bit.local);
        break :blk res;
    };

    return .{ .result = result_val, .ov = .{ .local = overflow_bit.local } };
}

fn intShlOverflow(cg: *CodeGen, ty: IntType, lhs: WValue, rhs: WValue) InnerError!OverflowResult {
    switch (ty.bits) {
        0 => unreachable,
        1...128 => {
            const raw_shl = try cg.intShl(ty, lhs, rhs);
            const wrapped_shl = try cg.intWrap(ty, raw_shl);
            const shl_tmp = try cg.toLocalInt(wrapped_shl, ty);

            const shr = try cg.intShr(ty, shl_tmp, rhs);
            const overflow_bit = try cg.intCmp(ty, .neq, shr, lhs);

            return .{ .result = shl_tmp, .ov = overflow_bit };
        },
        else => {
            const result = try cg.allocInt(ty);

            try cg.emitWValue(result);
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__shlo_limb64);

            return .{ .result = result, .ov = .stack };
        },
    }
}

fn intCast(cg: *CodeGen, dest_ty: IntType, src_ty: IntType, operand: WValue) InnerError!WValue {
    const src_bits: u16 = cg.intBackingBits(src_ty.bits);
    const dest_bits: u16 = cg.intBackingBits(dest_ty.bits);

    if (src_bits == dest_bits) {
        return operand;
    }

    if (src_bits == 64 and dest_bits == 32) {
        try cg.emitWValue(operand);
        try cg.addTag(.i32_wrap_i64);
        return .stack;
    } else if (src_bits == 32 and dest_bits == 64) {
        try cg.emitWValue(operand);
        try cg.addTag(if (src_ty.is_signed) .i64_extend_i32_s else .i64_extend_i32_u);
        return .stack;
    } else if (dest_bits >= 128) {
        const result = try cg.allocInt(dest_ty);

        const dest_len = dest_bits / 8;

        if (dest_bits <= src_bits) {
            assert(src_bits >= 128);
            try cg.memcpy(result, operand, cg.usizeImm(dest_len));
        } else {
            var src_len: u32 = undefined;
            if (src_bits == 32) {
                try cg.emitMemBase(result);
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .i64_extend_i32_s else .i64_extend_i32_u);
                try cg.storeAfterMemBase(result, .stack, .u64, 0);
                src_len = 8;
            } else if (src_bits == 64) {
                try cg.emitMemBase(result);
                try cg.emitWValue(operand);
                try cg.storeAfterMemBase(result, .stack, .u64, 0);
                src_len = 8;
            } else {
                src_len = src_bits / 8;
                try cg.memcpy(result, operand, cg.usizeImm(src_len));
            }

            if (dest_bits == 128) {
                if (src_ty.is_signed) {
                    try cg.emitMemBase(result);
                    if (src_bits == 32) {
                        try cg.emitWValue(operand);
                        try cg.addTag(if (dest_ty.is_signed) .i64_extend_i32_s else .i64_extend_i32_u);
                    } else if (src_bits == 64) {
                        try cg.emitWValue(operand);
                    } else unreachable;
                    const shr = try cg.intShr(IntType.i64, .stack, .{ .imm32 = 63 });
                    try cg.storeAfterMemBase(result, shr, .u64, 8);
                } else {
                    try cg.store(result, .{ .imm64 = 0 }, .u64, .{ .offset = 8 });
                }
            } else {
                var pad = result;
                pad.stack_offset.value += src_len;
                const memset_len = dest_len - src_len;
                if (src_ty.is_signed) {
                    if (src_bits == 32) {
                        try cg.emitWValue(operand);
                        _ = try cg.intShr(IntType.i32, .stack, .{ .imm32 = 31 });
                    } else if (src_bits == 64) {
                        try cg.emitWValue(operand);
                        _ = try cg.intShr(IntType.i64, .stack, .{ .imm32 = 63 });
                        try cg.addTag(.i32_wrap_i64);
                    } else {
                        _ = try cg.load(operand, .u64, .{ .offset = src_len - 8 });
                        _ = try cg.intShr(IntType.i64, .stack, .{ .imm32 = 63 });
                        try cg.addTag(.i32_wrap_i64);
                    }
                    var sign_byte = try @as(WValue, .stack).toLocal(cg, Type.u32);
                    try cg.memset(Type.u8, pad, .{ .imm32 = memset_len }, sign_byte);
                    sign_byte.free(cg);
                } else {
                    try cg.memset(Type.u8, pad, .{ .imm32 = memset_len }, .{ .imm32 = 0 });
                }
            }
        }

        return result;
    } else {
        assert(dest_bits <= 64);
        assert(src_bits >= 128);
        if (operand == .promoted and dest_bits == 32) {
            const lo = try cg.load(operand, .u64, .{});
            try cg.emitWValue(lo);
            try cg.addTag(.i32_wrap_i64);
            return .stack;
        }
        const load_ty = if (dest_bits == 32) Type.u32 else Type.u64;
        return cg.load(operand, load_ty, .{});
    }
}

fn intTrunc(cg: *CodeGen, dest_ty: IntType, src_ty: IntType, operand: WValue) InnerError!WValue {
    assert(src_ty.bits > dest_ty.bits);
    var result = try cg.intCast(dest_ty, src_ty, operand);

    const dest_wasm_bits = cg.intBackingBits(dest_ty.bits);

    if (dest_wasm_bits != dest_ty.bits) {
        result = try cg.intWrap(dest_ty, result);
    }

    return result;
}

const FloatType = enum {
    f16,
    f32,
    f64,
    f80,
    f128,

    fn fromType(cg: *CodeGen, ty: Type) FloatType {
        assert(ty.isRuntimeFloat());
        return switch (ty.floatBits(cg.target)) {
            16 => .f16,
            32 => .f32,
            64 => .f64,
            80 => .f80,
            128 => .f128,
            else => unreachable,
        };
    }
};

fn floatAdd(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            _ = try cg.floatExtendCast(.f32, .f16, lhs);
            _ = try cg.floatExtendCast(.f32, .f16, rhs_val);
            try cg.addTag(.f32_add);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f32_add);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f64_add);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__addxf3, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.__addtf3, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

fn floatSub(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            _ = try cg.floatExtendCast(.f32, .f16, lhs);
            _ = try cg.floatExtendCast(.f32, .f16, rhs_val);
            try cg.addTag(.f32_sub);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f32_sub);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f64_sub);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__subxf3, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.__subtf3, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

fn floatMul(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            _ = try cg.floatExtendCast(.f32, .f16, lhs);
            _ = try cg.floatExtendCast(.f32, .f16, rhs_val);
            try cg.addTag(.f32_mul);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f32_mul);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f64_mul);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__mulxf3, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.__multf3, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

fn floatMulAdd(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue, addend: WValue) InnerError!WValue {
    if (ty == .f16) {
        var addend_val = addend;
        if (addend == .stack) addend_val = try addend.toLocal(cg, .f16);
        defer if (addend == .stack) addend_val.free(cg);
        var rhs_val = rhs;
        if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
        defer if (rhs == .stack) rhs_val.free(cg);
        _ = try cg.floatExtendCast(.f32, .f16, lhs);
        _ = try cg.floatExtendCast(.f32, .f16, rhs_val);
        try cg.addTag(.f32_mul);
        _ = try cg.floatExtendCast(.f32, .f16, addend_val);
        try cg.addTag(.f32_add);
        return cg.floatTruncCast(.f16, .f32, .stack);
    }
    const mul_result = try cg.floatMul(ty, lhs, rhs);
    return cg.floatAdd(ty, mul_result, addend);
}

fn floatDiv(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            _ = try cg.floatExtendCast(.f32, .f16, lhs);
            _ = try cg.floatExtendCast(.f32, .f16, rhs_val);
            try cg.addTag(.f32_div);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f32_div);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(.f64_div);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__divxf3, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.__divtf3, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

fn floatRem(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__fmodh, &.{ .f16_type, .f16_type }, Type.f16, &.{ lhs, rhs }),
        .f32 => return cg.callIntrinsic(.fmodf, &.{ .f32_type, .f32_type }, Type.f32, &.{ lhs, rhs }),
        .f64 => return cg.callIntrinsic(.fmod, &.{ .f64_type, .f64_type }, Type.f64, &.{ lhs, rhs }),
        .f80 => return cg.callIntrinsic(.__fmodx, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.fmodf128, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

// div_trunc(a, b) = trunc(a / b)
fn floatDivTrunc(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const div_result = try cg.floatDiv(ty, lhs, rhs);
    return cg.floatTrunc(ty, div_result);
}

// div_floor(a, b) = floor(a / b)
fn floatDivFloor(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const div_result = try cg.floatDiv(ty, lhs, rhs);
    return cg.floatFloor(ty, div_result);
}

// div_ceil(a, b) = ceil(a / b)
fn floatDivCeil(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue) InnerError!WValue {
    const div_result = try cg.floatDiv(ty, lhs, rhs);
    return cg.floatCeil(ty, div_result);
}

fn isKnownNonNanFloat(cg: *const CodeGen, ref: Air.Inst.Ref) bool {
    return cg.isKnownNonNanFloatDepth(ref, 4);
}

fn isKnownNonNanFloatDepth(cg: *const CodeGen, ref: Air.Inst.Ref, depth: u8) bool {
    const pt = cg.pt;
    const zcu = pt.zcu;
    if (ref.toInterned()) |ip_idx| {
        const val: Value = .fromInterned(ip_idx);
        if (val.isUndef(zcu)) return false;
        const ty = val.typeOf(zcu);
        if (ty.zigTypeTag(zcu) == .vector) {
            const len: usize = @intCast(ty.vectorLen(zcu));
            for (0..len) |i| {
                const elem = val.elemValue(pt, i) catch return false;
                if (elem.isUndef(zcu) or elem.isNan(zcu)) return false;
            }
            return true;
        }
        return !val.isNan(zcu);
    }
    if (depth == 0) return false;
    const inst_idx = ref.toIndex() orelse return false;
    const tag = cg.air.instructions.items(.tag)[@backingInt(inst_idx)];
    const data = cg.air.instructions.items(.data)[@backingInt(inst_idx)];
    return switch (tag) {
        .min, .max => cg.isKnownNonNanFloatDepth(data.bin_op.lhs, depth - 1) or
            cg.isKnownNonNanFloatDepth(data.bin_op.rhs, depth - 1),
        .splat,
        .float_from_int,
        .abs,
        .fpext,
        .fptrunc,
        => cg.isKnownNonNanFloatDepth(data.ty_op.operand, depth - 1),
        .neg,
        .neg_optimized,
        .floor,
        .ceil,
        .round,
        .trunc_float,
        => cg.isKnownNonNanFloatDepth(data.un_op, depth - 1),
        .add_optimized,
        .sub_optimized,
        .mul_optimized,
        .div_float_optimized,
        .div_trunc_optimized,
        .div_floor_optimized,
        .div_ceil_optimized,
        .div_exact_optimized,
        .rem_optimized,
        .mod_optimized,
        .reduce_optimized,
        => true,
        .aggregate_init => {
            const res_ty = cg.typeOfIndex(inst_idx);
            if (res_ty.zigTypeTag(zcu) != .vector) return false;
            const len: usize = @intCast(res_ty.vectorLen(zcu));
            const elements: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..len]);
            for (elements) |elem| {
                if (!cg.isKnownNonNanFloatDepth(elem, depth - 1)) return false;
            }
            return true;
        },
        else => false,
    };
}

// wasm fN_max NaN semantics differ with Zig
fn floatMax(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue, lhs_known_non_nan: bool, rhs_known_non_nan: bool) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            var lhs_f32 = try (try cg.floatExtendCast(.f32, .f16, lhs)).toLocal(cg, .f32);
            defer lhs_f32.free(cg);
            const rhs_f32 = try cg.floatExtendCast(.f32, .f16, rhs_val);
            const res_f32 = try cg.floatMax(.f32, lhs_f32, rhs_f32, lhs_known_non_nan, rhs_known_non_nan);
            return cg.floatTruncCast(.f16, .f32, res_f32);
        },
        .f32, .f64 => {
            const elem_ty: Type = switch (ty) {
                .f32 => .f32,
                .f64 => .f64,
                else => unreachable,
            };
            var lhs_val = try lhs.toLocal(cg, elem_ty);
            defer if (lhs == .stack) lhs_val.free(cg);
            var rhs_val = try rhs.toLocal(cg, elem_ty);
            defer if (rhs == .stack) rhs_val.free(cg);

            const lhs_non_nan = lhs_known_non_nan or switch (lhs_val) {
                .float32 => |v| !std.math.isNan(v),
                .float64 => |v| !std.math.isNan(v),
                else => false,
            };
            const rhs_non_nan = rhs_known_non_nan or switch (rhs_val) {
                .float32 => |v| !std.math.isNan(v),
                .float64 => |v| !std.math.isNan(v),
                else => false,
            };

            if (rhs_non_nan) {
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_gt else .f64_gt);
                try cg.addTag(.select);
            } else if (lhs_non_nan) {
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.addTag(if (ty == .f32) .f32_ge else .f64_ge);
                try cg.addTag(.select);
            } else {
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_gt else .f64_gt);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_ne else .f64_ne);
                try cg.addTag(.i32_or);
                try cg.addTag(.select);
            }
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__fmaxx, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.fmaxf128, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

// wasm fN_min NaN semantics differ with Zig
fn floatMin(cg: *CodeGen, ty: FloatType, lhs: WValue, rhs: WValue, lhs_known_non_nan: bool, rhs_known_non_nan: bool) InnerError!WValue {
    switch (ty) {
        .f16 => {
            var rhs_val = rhs;
            if (rhs == .stack) rhs_val = try rhs.toLocal(cg, .f16);
            defer if (rhs == .stack) rhs_val.free(cg);
            var lhs_f32 = try (try cg.floatExtendCast(.f32, .f16, lhs)).toLocal(cg, .f32);
            defer lhs_f32.free(cg);
            const rhs_f32 = try cg.floatExtendCast(.f32, .f16, rhs_val);
            const res_f32 = try cg.floatMin(.f32, lhs_f32, rhs_f32, lhs_known_non_nan, rhs_known_non_nan);
            return cg.floatTruncCast(.f16, .f32, res_f32);
        },
        .f32, .f64 => {
            const elem_ty: Type = switch (ty) {
                .f32 => .f32,
                .f64 => .f64,
                else => unreachable,
            };
            var lhs_val = try lhs.toLocal(cg, elem_ty);
            defer if (lhs == .stack) lhs_val.free(cg);
            var rhs_val = try rhs.toLocal(cg, elem_ty);
            defer if (rhs == .stack) rhs_val.free(cg);

            const lhs_non_nan = lhs_known_non_nan or switch (lhs_val) {
                .float32 => |v| !std.math.isNan(v),
                .float64 => |v| !std.math.isNan(v),
                else => false,
            };
            const rhs_non_nan = rhs_known_non_nan or switch (rhs_val) {
                .float32 => |v| !std.math.isNan(v),
                .float64 => |v| !std.math.isNan(v),
                else => false,
            };

            if (rhs_non_nan) {
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_lt else .f64_lt);
                try cg.addTag(.select);
            } else if (lhs_non_nan) {
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.addTag(if (ty == .f32) .f32_le else .f64_le);
                try cg.addTag(.select);
            } else {
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(lhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_lt else .f64_lt);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(rhs_val);
                try cg.addTag(if (ty == .f32) .f32_ne else .f64_ne);
                try cg.addTag(.i32_or);
                try cg.addTag(.select);
            }
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__fminx, &.{ .f80_type, .f80_type }, Type.f80, &.{ lhs, rhs }),
        .f128 => return cg.callIntrinsic(.fminf128, &.{ .f128_type, .f128_type }, Type.f128, &.{ lhs, rhs }),
    }
}

fn floatSqrt(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            _ = try cg.floatExtendCast(.f32, .f16, arg);
            try cg.addTag(.f32_sqrt);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_sqrt);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_sqrt);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__sqrtx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.sqrtf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatSin(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__sinh, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.sinf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.sin, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__sinx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.sinf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatCos(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__cosh, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.cosf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.cos, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__cosx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.cosf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatTan(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__tanh, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.tanf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.tan, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__tanx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.tanf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatExp(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__exph, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.expf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.exp, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__expx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.expf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatExp2(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__exp2h, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.exp2f, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.exp2, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__exp2x, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.exp2f128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatLog(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__logh, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.logf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.log, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__logx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.logf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatLog2(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__log2h, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.log2f, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.log2, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__log2x, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.log2f128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatLog10(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => return cg.callIntrinsic(.__log10h, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.log10f, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.log10, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__log10x, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.log10f128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatFloor(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            _ = try cg.floatExtendCast(.f32, .f16, arg);
            try cg.addTag(.f32_floor);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_floor);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_floor);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__floorx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.floorf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatCeil(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            _ = try cg.floatExtendCast(.f32, .f16, arg);
            try cg.addTag(.f32_ceil);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_ceil);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_ceil);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__ceilx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.ceilf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatRound(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        // The instruction `nearest` rounds ties to even, but `@round` away from zero.
        .f16 => return cg.callIntrinsic(.__roundh, &.{.f16_type}, Type.f16, &.{arg}),
        .f32 => return cg.callIntrinsic(.roundf, &.{.f32_type}, Type.f32, &.{arg}),
        .f64 => return cg.callIntrinsic(.round, &.{.f64_type}, Type.f64, &.{arg}),
        .f80 => return cg.callIntrinsic(.__roundx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.roundf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatTrunc(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            _ = try cg.floatExtendCast(.f32, .f16, arg);
            try cg.addTag(.f32_trunc);
            return cg.floatTruncCast(.f16, .f32, .stack);
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_trunc);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_trunc);
            return .stack;
        },
        .f80 => return cg.callIntrinsic(.__truncx, &.{.f80_type}, Type.f80, &.{arg}),
        .f128 => return cg.callIntrinsic(.truncf128, &.{.f128_type}, Type.f128, &.{arg}),
    }
}

fn floatNeg(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            try cg.emitWValue(arg);
            try cg.addImm32(0x8000);
            try cg.addTag(.i32_xor);
            return .stack;
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_neg);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_neg);
            return .stack;
        },
        .f80, .f128 => {
            const result = try cg.allocStack(Type.f128);
            const result_offset = result.memOffset();
            const arg_offset = arg.memOffset();
            try cg.emitMemBase(result);
            try cg.emitMemBase(arg);
            try cg.addMemArg(.i64_load, .{ .offset = arg_offset, .alignment = .@"2" });
            try cg.addMemArg(.i64_store, .{ .offset = result_offset, .alignment = .@"2" });
            try cg.emitMemBase(result);
            try cg.emitMemBase(arg);
            try cg.addMemArg(.i64_load, .{ .offset = arg_offset + 8, .alignment = .@"2" });
            if (ty == .f80) {
                try cg.addImm64(0x8000);
            } else {
                try cg.addImm64(0x8000000000000000);
            }
            try cg.addTag(.i64_xor);
            try cg.addMemArg(.i64_store, .{ .offset = result_offset + 8, .alignment = .@"2" });
            return result;
        },
    }
}

fn floatAbs(cg: *CodeGen, ty: FloatType, arg: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            try cg.emitWValue(arg);
            try cg.addImm32(0x7FFF);
            try cg.addTag(.i32_and);
            return .stack;
        },
        .f32 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f32_abs);
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(arg);
            try cg.addTag(.f64_abs);
            return .stack;
        },
        .f80, .f128 => {
            const result = try cg.allocStack(Type.f128);
            const result_offset = result.memOffset();
            const arg_offset = arg.memOffset();
            try cg.emitMemBase(result);
            try cg.emitMemBase(arg);
            try cg.addMemArg(.i64_load, .{ .offset = arg_offset, .alignment = .@"2" });
            try cg.addMemArg(.i64_store, .{ .offset = result_offset, .alignment = .@"2" });
            try cg.emitMemBase(result);
            try cg.emitMemBase(arg);
            try cg.addMemArg(.i64_load, .{ .offset = arg_offset + 8, .alignment = .@"2" });
            if (ty == .f80) {
                try cg.addImm64(0x7FFF);
            } else {
                try cg.addImm64(0x7FFFFFFFFFFFFFFF);
            }
            try cg.addTag(.i64_and);
            try cg.addMemArg(.i64_store, .{ .offset = result_offset + 8, .alignment = .@"2" });
            return result;
        },
    }
}

fn floatExtendCast(cg: *CodeGen, dest_ty: FloatType, src_ty: FloatType, operand: WValue) InnerError!WValue {
    switch (dest_ty) {
        .f16 => unreachable,
        .f32 => switch (src_ty) {
            .f16 => {
                _ = try cg.callIntrinsic(.__extendhfsf2, &.{.f16_type}, Type.f32, &.{operand});
                return .stack;
            },
            else => unreachable,
        },
        .f64 => switch (src_ty) {
            .f16 => {
                _ = try cg.callIntrinsic(.__extendhfsf2, &.{.f16_type}, Type.f32, &.{operand});
                try cg.addTag(.f64_promote_f32);
                return .stack;
            },
            .f32 => {
                try cg.emitWValue(operand);
                try cg.addTag(.f64_promote_f32);
                return .stack;
            },
            else => unreachable,
        },
        .f80 => switch (src_ty) {
            .f16 => return cg.callIntrinsic(.__extendhfxf2, &.{.f16_type}, Type.f80, &.{operand}),
            .f32 => return cg.callIntrinsic(.__extendsfxf2, &.{.f32_type}, Type.f80, &.{operand}),
            .f64 => return cg.callIntrinsic(.__extenddfxf2, &.{.f64_type}, Type.f80, &.{operand}),
            else => unreachable,
        },
        .f128 => switch (src_ty) {
            .f16 => return cg.callIntrinsic(.__extendhftf2, &.{.f16_type}, Type.f128, &.{operand}),
            .f32 => return cg.callIntrinsic(.__extendsftf2, &.{.f32_type}, Type.f128, &.{operand}),
            .f64 => return cg.callIntrinsic(.__extenddftf2, &.{.f64_type}, Type.f128, &.{operand}),
            .f80 => return cg.callIntrinsic(.__extendxftf2, &.{.f80_type}, Type.f128, &.{operand}),
            else => unreachable,
        },
    }
}

fn floatTruncCast(cg: *CodeGen, dest_ty: FloatType, src_ty: FloatType, operand: WValue) InnerError!WValue {
    switch (dest_ty) {
        .f16 => switch (src_ty) {
            .f32 => return cg.callIntrinsic(.__truncsfhf2, &.{.f32_type}, Type.f16, &.{operand}),
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(.f32_demote_f64);
                return cg.callIntrinsic(.__truncsfhf2, &.{.f32_type}, Type.f16, &.{.stack});
            },
            .f80 => return cg.callIntrinsic(.__truncxfhf2, &.{.f80_type}, Type.f16, &.{operand}),
            .f128 => return cg.callIntrinsic(.__trunctfhf2, &.{.f128_type}, Type.f16, &.{operand}),
            else => unreachable,
        },
        .f32 => switch (src_ty) {
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(.f32_demote_f64);
                return .stack;
            },
            .f80 => return cg.callIntrinsic(.__truncxfsf2, &.{.f80_type}, Type.f32, &.{operand}),
            .f128 => return cg.callIntrinsic(.__trunctfsf2, &.{.f128_type}, Type.f32, &.{operand}),
            else => unreachable,
        },
        .f64 => switch (src_ty) {
            .f80 => return cg.callIntrinsic(.__truncxfdf2, &.{.f80_type}, Type.f64, &.{operand}),
            .f128 => return cg.callIntrinsic(.__trunctfdf2, &.{.f128_type}, Type.f64, &.{operand}),
            else => unreachable,
        },
        .f80 => switch (src_ty) {
            .f128 => return cg.callIntrinsic(.__trunctfxf2, &.{.f128_type}, Type.f80, &.{operand}),
            else => unreachable,
        },
        .f128 => unreachable,
    }
}

fn intFromFloat(cg: *CodeGen, dest_ty: IntType, src_ty: FloatType, operand: WValue) InnerError!WValue {
    switch (dest_ty.bits) {
        0 => unreachable,
        1...32 => switch (src_ty) {
            .f16 => {
                _ = try cg.floatExtendCast(.f32, .f16, operand);
                try cg.addTag(if (dest_ty.is_signed) .i32_trunc_f32_s else .i32_trunc_f32_u);
                return .stack;
            },
            .f32 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (dest_ty.is_signed) .i32_trunc_f32_s else .i32_trunc_f32_u);
                return .stack;
            },
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (dest_ty.is_signed) .i32_trunc_f64_s else .i32_trunc_f64_u);
                return .stack;
            },
            .f80 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixxfsi else .__fixunsxfsi;
                return cg.callIntrinsic(intrinsic, &.{.f80_type}, Type.u32, &.{operand});
            },
            .f128 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixtfsi else .__fixunstfsi;
                return cg.callIntrinsic(intrinsic, &.{.f128_type}, Type.u32, &.{operand});
            },
        },
        33...64 => switch (src_ty) {
            .f16 => {
                _ = try cg.floatExtendCast(.f32, .f16, operand);
                try cg.addTag(if (dest_ty.is_signed) .i64_trunc_f32_s else .i64_trunc_f32_u);
                return .stack;
            },
            .f32 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (dest_ty.is_signed) .i64_trunc_f32_s else .i64_trunc_f32_u);
                return .stack;
            },
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (dest_ty.is_signed) .i64_trunc_f64_s else .i64_trunc_f64_u);
                return .stack;
            },
            .f80 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixxfdi else .__fixunsxfdi;
                return cg.callIntrinsic(intrinsic, &.{.f80_type}, Type.u64, &.{operand});
            },
            .f128 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixtfdi else .__fixunstfdi;
                return cg.callIntrinsic(intrinsic, &.{.f128_type}, Type.u64, &.{operand});
            },
        },
        65...128 => switch (src_ty) {
            .f16 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixhfti else .__fixunshfti;
                return cg.callIntrinsic(intrinsic, &.{.f16_type}, Type.u128, &.{operand});
            },
            .f32 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixsfti else .__fixunssfti;
                return cg.callIntrinsic(intrinsic, &.{.f32_type}, Type.u128, &.{operand});
            },
            .f64 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixdfti else .__fixunsdfti;
                return cg.callIntrinsic(intrinsic, &.{.f64_type}, Type.u128, &.{operand});
            },
            .f80 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixxfti else .__fixunsxfti;
                return cg.callIntrinsic(intrinsic, &.{.f80_type}, Type.u128, &.{operand});
            },
            .f128 => {
                const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixtfti else .__fixunstfti;
                return cg.callIntrinsic(intrinsic, &.{.f128_type}, Type.u128, &.{operand});
            },
        },
        else => {
            const result = try cg.allocInt(dest_ty);

            switch (src_ty) {
                .f16 => {
                    const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixhfei else .__fixunshfei;
                    _ = try cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type, .f16_type }, .void, &.{ result, cg.usizeImm(dest_ty.bits), operand });
                },
                .f32 => {
                    const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixsfei else .__fixunssfei;
                    _ = try cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type, .f32_type }, .void, &.{ result, cg.usizeImm(dest_ty.bits), operand });
                },
                .f64 => {
                    const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixdfei else .__fixunsdfei;
                    _ = try cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type, .f64_type }, .void, &.{ result, cg.usizeImm(dest_ty.bits), operand });
                },
                .f80 => {
                    const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixxfei else .__fixunsxfei;
                    _ = try cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type, .f80_type }, .void, &.{ result, cg.usizeImm(dest_ty.bits), operand });
                },
                .f128 => {
                    const intrinsic: Mir.Intrinsic = if (dest_ty.is_signed) .__fixtfei else .__fixunstfei;
                    _ = try cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type, .f128_type }, .void, &.{ result, cg.usizeImm(dest_ty.bits), operand });
                },
            }

            return result;
        },
    }
}

fn floatFromInt(cg: *CodeGen, dest_ty: FloatType, src_ty: IntType, operand: WValue) InnerError!WValue {
    switch (dest_ty) {
        .f16 => switch (src_ty.bits) {
            0 => unreachable,
            1...16 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .f32_convert_i32_s else .f32_convert_i32_u);
                return cg.floatTruncCast(.f16, .f32, .stack);
            },
            17...32 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatsihf else .__floatunsihf;
                return cg.callIntrinsic(intrinsic, &.{.i32_type}, Type.f16, &.{operand});
            },
            33...64 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatdihf else .__floatundihf;
                return cg.callIntrinsic(intrinsic, &.{.i64_type}, Type.f16, &.{operand});
            },
            65...128 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floattihf else .__floatuntihf;
                return cg.callIntrinsic(intrinsic, &.{.i128_type}, Type.f16, &.{operand});
            },
            else => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floateihf else .__floatuneihf;
                return cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type }, Type.f16, &.{ operand, cg.usizeImm(src_ty.bits) });
            },
        },
        .f32 => switch (src_ty.bits) {
            0 => unreachable,
            1...32 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .f32_convert_i32_s else .f32_convert_i32_u);
                return .stack;
            },
            33...64 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .f32_convert_i64_s else .f32_convert_i64_u);
                return .stack;
            },
            65...128 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floattisf else .__floatuntisf;
                return cg.callIntrinsic(intrinsic, &.{.i128_type}, Type.f32, &.{operand});
            },
            else => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floateisf else .__floatuneisf;
                return cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type }, Type.f32, &.{ operand, cg.usizeImm(src_ty.bits) });
            },
        },
        .f64 => switch (src_ty.bits) {
            0 => unreachable,
            1...32 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .f64_convert_i32_s else .f64_convert_i32_u);
                return .stack;
            },
            33...64 => {
                try cg.emitWValue(operand);
                try cg.addTag(if (src_ty.is_signed) .f64_convert_i64_s else .f64_convert_i64_u);
                return .stack;
            },
            65...128 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floattidf else .__floatuntidf;
                return cg.callIntrinsic(intrinsic, &.{.i128_type}, Type.f64, &.{operand});
            },
            else => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floateidf else .__floatuneidf;
                return cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type }, Type.f64, &.{ operand, cg.usizeImm(src_ty.bits) });
            },
        },
        .f80 => switch (src_ty.bits) {
            0 => unreachable,
            1...32 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatsixf else .__floatunsixf;
                return cg.callIntrinsic(intrinsic, &.{.i32_type}, Type.f80, &.{operand});
            },
            33...64 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatdixf else .__floatundixf;
                return cg.callIntrinsic(intrinsic, &.{.i64_type}, Type.f80, &.{operand});
            },
            65...128 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floattixf else .__floatuntixf;
                return cg.callIntrinsic(intrinsic, &.{.i128_type}, Type.f80, &.{operand});
            },
            else => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floateixf else .__floatuneixf;
                return cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type }, Type.f80, &.{ operand, cg.usizeImm(src_ty.bits) });
            },
        },
        .f128 => switch (src_ty.bits) {
            0 => unreachable,
            1...32 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatsitf else .__floatunsitf;
                return cg.callIntrinsic(intrinsic, &.{.i32_type}, Type.f128, &.{operand});
            },
            33...64 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floatditf else .__floatunditf;
                return cg.callIntrinsic(intrinsic, &.{.i64_type}, Type.f128, &.{operand});
            },
            65...128 => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floattitf else .__floatuntitf;
                return cg.callIntrinsic(intrinsic, &.{.i128_type}, Type.f128, &.{operand});
            },
            else => {
                const intrinsic: Mir.Intrinsic = if (src_ty.is_signed) .__floateitf else .__floatuneitf;
                return cg.callIntrinsic(intrinsic, &.{ .usize_type, .usize_type }, Type.f128, &.{ operand, cg.usizeImm(src_ty.bits) });
            },
        },
    }
}

fn lowerPtr(cg: *CodeGen, ptr_val: InternPool.Index, prev_offset: u64) InnerError!WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const ptr = zcu.intern_pool.indexToKey(ptr_val).ptr;
    const offset: u64 = prev_offset + ptr.byte_offset;
    return switch (ptr.base_addr) {
        .nav => |nav| return if (ip.getNav(nav).getExtern(ip) != null or
            Type.fromInterned(ip.getNav(nav).resolved.?.type).isRuntimeFnOrHasRuntimeBits(zcu))
            .{ .nav_ref = .{ .nav_index = nav, .offset = offset } }
        else
            cg.usizeImm(zcu.navAlignment(nav).forward(@as(u64, switch (cg.ptr_size) {
                .wasm32 => 0xaaaaaaaa,
                .wasm64 => 0xaaaaaaaaaaaaaaaa,
            }))),
        .uav => |uav| return if (Type.fromInterned(ip.typeOf(uav.val)).isRuntimeFnOrHasRuntimeBits(zcu))
            .{ .uav_ref = .{ .ip_index = uav.val, .offset = offset, .orig_ptr_ty = uav.orig_ty } }
        else
            cg.usizeImm(Type.fromInterned(uav.orig_ty).ptrAlignment(zcu).forward(@as(u64, switch (cg.ptr_size) {
                .wasm32 => 0xaaaaaaaa,
                .wasm64 => 0xaaaaaaaaaaaaaaaa,
            }))),
        .int => return cg.lowerConstant(try pt.intValue(.usize, offset)),
        .eu_payload => |eu_ptr| try cg.lowerPtr(
            eu_ptr,
            offset + codegen.errUnionPayloadOffset(
                Value.fromInterned(eu_ptr).typeOf(zcu).childType(zcu).errorUnionPayload(zcu),
                zcu,
            ),
        ),
        .opt_payload => |opt_ptr| return cg.lowerPtr(opt_ptr, offset),
        .field => |field| {
            const base_ptr = Value.fromInterned(field.base);
            const base_ty = base_ptr.typeOf(zcu).childType(zcu);
            const field_off: u64 = switch (base_ty.zigTypeTag(zcu)) {
                .pointer => off: {
                    assert(base_ty.isSlice(zcu));
                    break :off switch (field.index) {
                        Value.slice_ptr_index => 0,
                        Value.slice_len_index => @divExact(cg.target.ptrBitWidth(), 8),
                        else => unreachable,
                    };
                },
                .@"struct" => switch (base_ty.containerLayout(zcu)) {
                    .auto => base_ty.structFieldOffset(@intCast(field.index), zcu),
                    .@"extern", .@"packed" => unreachable,
                },
                .@"union" => switch (base_ty.containerLayout(zcu)) {
                    .auto => base_ty.structFieldOffset(@intCast(field.index), zcu),
                    .@"extern", .@"packed" => unreachable,
                },
                else => unreachable,
            };
            return cg.lowerPtr(field.base, offset + field_off);
        },
        .arr_elem => |arr_elem| {
            const base_ptr_ty = Value.fromInterned(arr_elem.base).typeOf(zcu);
            assert(base_ptr_ty.ptrSize(zcu) == .many);
            const elem_size = base_ptr_ty.childType(zcu).abiSize(zcu);
            return cg.lowerPtr(arr_elem.base, offset + elem_size * arr_elem.index);
        },
        .comptime_field, .comptime_alloc => unreachable,
    };
}

/// Asserts that `isByRef` returns `false` for `val.typeOf(zcu)`.
fn lowerConstant(cg: *CodeGen, val: Value) InnerError!WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty = val.typeOf(zcu);
    assert(!isByRef(ty, zcu, cg.target));
    const ip = &zcu.intern_pool;
    if (val.isUndef(zcu)) return cg.emitUndefined(ty);

    switch (ip.indexToKey(val.ip_index)) {
        .int_type,
        .ptr_type,
        .array_type,
        .vector_type,
        .opt_type,
        .anyframe_type,
        .error_union_type,
        .simple_type,
        .struct_type,
        .tuple_type,
        .union_type,
        .opaque_type,
        .spirv_type,
        .enum_type,
        .func_type,
        .error_set_type,
        .inferred_error_set_type,
        => unreachable, // types, not values

        .undef => unreachable, // handled above
        .simple_value => |simple_value| switch (simple_value) {
            .void,
            .null,
            .@"unreachable",
            => unreachable, // non-runtime values
            .false, .true => return .{ .imm32 = switch (simple_value) {
                .false => 0,
                .true => 1,
                else => unreachable,
            } },
        },
        .@"extern",
        .func,
        .enum_literal,
        => unreachable, // non-runtime values
        .int => {
            const int_info = ty.intInfo(zcu);
            switch (int_info.signedness) {
                .signed => switch (int_info.bits) {
                    0...32 => return .{ .imm32 = @bitCast(@as(i32, @intCast(val.toSignedInt(zcu)))) },
                    33...64 => return .{ .imm64 = @bitCast(val.toSignedInt(zcu)) },
                    else => unreachable,
                },
                .unsigned => switch (int_info.bits) {
                    0...32 => return .{ .imm32 = @intCast(val.toUnsignedInt(zcu)) },
                    33...64 => return .{ .imm64 = val.toUnsignedInt(zcu) },
                    else => unreachable,
                },
            }
        },
        .err => |err| {
            const int = try pt.getErrorValue(err.name);
            return .{ .imm32 = int };
        },
        .error_union => |error_union| {
            const err_int_ty = try pt.errorIntType();
            const err_val: Value = switch (error_union.val) {
                .err_name => |err_name| .fromInterned(try pt.intern(.{ .err = .{
                    .ty = ty.errorUnionSet(zcu).toIntern(),
                    .name = err_name,
                } })),
                .payload => try pt.intValue(err_int_ty, 0),
            };
            const payload_type = ty.errorUnionPayload(zcu);
            if (!payload_type.hasRuntimeBits(zcu)) {
                // We use the error type directly as the type.
                return cg.lowerConstant(err_val);
            }

            return cg.fail("Wasm TODO: lowerConstant error union with non-zero-bit payload type", .{});
        },
        .enum_tag => |enum_tag| return cg.lowerConstant(.fromInterned(enum_tag.int)),
        .float => |float| switch (float.storage) {
            .f16 => |f16_val| return .{ .imm32 = @as(u16, @bitCast(f16_val)) },
            .f32 => |f32_val| return .{ .float32 = f32_val },
            .f64 => |f64_val| return .{ .float64 = f64_val },
            else => unreachable,
        },
        .slice => unreachable, // isByRef == true
        .ptr => return cg.lowerPtr(val.toIntern(), 0),
        .opt => if (ty.optionalReprIsPayload(zcu)) {
            if (val.optionalValue(zcu)) |payload| {
                return cg.lowerConstant(payload);
            } else {
                return if (ty.optionalChild(zcu).zigTypeTag(zcu) == .error_set)
                    .{ .imm32 = 0 }
                else
                    cg.usizeImm(0);
            }
        } else {
            return .{ .imm32 = @intFromBool(!val.isNull(zcu)) };
        },
        .aggregate => switch (ip.indexToKey(ty.ip_index)) {
            .array_type => return cg.fail("Wasm TODO: LowerConstant for {f}", .{ty.fmt(zcu)}),
            .vector_type => {
                assert(determineSimdStoreStrategy(ty, zcu, cg.target) == .direct);
                var buf: [16]u8 = undefined;
                const elem_ty = ty.childType(zcu);
                const elem_size: usize = @intCast(elem_ty.abiSize(zcu));
                const vec_len: usize = @intCast(ty.vectorLen(zcu));
                for (0..vec_len) |idx| {
                    const elem_val = try val.elemValue(pt, idx);
                    elem_val.writeToMemory(zcu, buf[idx * elem_size ..][0..elem_size]) catch |err| switch (err) {
                        error.ReinterpretDeclRef => {
                            const loaded = try cg.load(.{ .uav_ref = .{ .ip_index = val.toIntern() } }, ty, .{});
                            return loaded.toLocal(cg, ty);
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                        error.IllDefinedMemoryLayout => unreachable,
                    };
                }
                return cg.storeSimdImmd(buf);
            },
            .struct_type => unreachable, // packed structs use `bitpack`
            else => unreachable,
        },
        .un => unreachable, // packed unions use `bitpack`
        .bitpack => |bitpack| return cg.lowerConstant(.fromInterned(bitpack.backing_int_val)),
        .memoized_call => unreachable,
    }
}

/// Stores the value as a 128bit-immediate value by storing it inside
/// the list and returning the index into this list as `WValue`.
fn storeSimdImmd(cg: *CodeGen, value: [16]u8) !WValue {
    const index = @as(u32, @intCast(cg.simd_immediates.items.len));
    try cg.simd_immediates.append(cg.gpa, value);
    return .{ .imm128 = index };
}

fn emitUndefined(cg: *CodeGen, ty: Type) InnerError!WValue {
    return cg.emitBytePatternForLeaf(ty, if (cg.wantSafety()) 0xaa else 0);
}

fn emitBytePatternForLeaf(cg: *CodeGen, ty: Type, byte_val: u8) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const pattern32: u32 = @as(u32, byte_val) * 0x01010101;
    const pattern64: u64 = @as(u64, byte_val) * 0x0101010101010101;
    switch (ty.zigTypeTag(zcu)) {
        .bool => return .{ .imm32 = byte_val & 1 },
        .error_set => return .{ .imm32 = pattern32 >> @intCast(32 - 8 * ty.abiSize(zcu)) },
        .int, .@"enum" => {
            const int_info = ty.intInfo(zcu);
            switch (int_info.bits) {
                0 => return .{ .imm32 = 0 },
                1...32 => {
                    const normalized: u32 = if (int_info.bits == 32)
                        pattern32
                    else if (int_info.signedness == .signed) blk: {
                        const shift: u5 = @intCast(32 - int_info.bits);
                        break :blk @bitCast((@as(i32, @bitCast(pattern32)) << shift) >> shift);
                    } else blk: {
                        const mask = (@as(u32, 1) << @intCast(int_info.bits)) - 1;
                        break :blk pattern32 & mask;
                    };
                    return .{ .imm32 = normalized };
                },
                33...64 => {
                    const normalized: u64 = if (int_info.bits == 64)
                        pattern64
                    else if (int_info.signedness == .signed) blk: {
                        const shift: u6 = @intCast(64 - int_info.bits);
                        break :blk @bitCast((@as(i64, @bitCast(pattern64)) << shift) >> shift);
                    } else blk: {
                        const mask = (@as(u64, 1) << @intCast(int_info.bits)) - 1;
                        break :blk pattern64 & mask;
                    };
                    return .{ .imm64 = normalized };
                },
                else => unreachable,
            }
        },
        .float => switch (ty.floatBits(cg.target)) {
            16 => return .{ .imm32 = pattern32 & 0xffff },
            32 => return .{ .float32 = @as(f32, @bitCast(pattern32)) },
            64 => return .{ .float64 = @as(f64, @bitCast(pattern64)) },
            else => unreachable,
        },
        .pointer, .@"fn" => switch (cg.ptr_size) {
            .wasm32 => return .{ .imm32 = pattern32 },
            .wasm64 => return .{ .imm64 = pattern64 },
        },
        .optional => {
            const pl_ty = ty.optionalChild(zcu);
            if (ty.optionalReprIsPayload(zcu)) {
                return cg.emitBytePatternForLeaf(pl_ty, byte_val);
            }
            return .{ .imm32 = byte_val & 1 };
        },
        .error_union => return cg.emitBytePatternForLeaf(.anyerror, byte_val),
        .@"struct", .@"union" => {
            const backing_int_ty = ty.backingIntType(zcu);
            return cg.emitBytePatternForLeaf(backing_int_ty, byte_val);
        },
        .vector => {
            return cg.storeSimdImmd(@splat(byte_val));
        },
        else => return cg.fail("Wasm TODO: emitUndefined for type: {t}\n", .{ty.zigTypeTag(zcu)}),
    }
}

fn extractComptimeLeafWValue(
    cg: *CodeGen,
    root_val: Value,
    target_byte_offset: u32,
    leaf_ty: Type,
) InnerError!?WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;

    if (root_val.isUndef(zcu)) {
        return try cg.emitUndefined(leaf_ty);
    }

    const root_ty = root_val.typeOf(zcu);
    if (!isByRef(root_ty, zcu, cg.target)) {
        if (target_byte_offset == 0 and cg.scalarLeafTypesCompatible(leaf_ty, root_ty)) {
            if (root_ty.zigTypeTag(zcu) == .vector and root_ty.childType(zcu).isPtrAtRuntime(zcu)) return null;
            return try cg.lowerConstant(root_val);
        }
        if (root_ty.zigTypeTag(zcu) != .vector) return null;
    }

    switch (ip.indexToKey(root_val.toIntern())) {
        .slice => |slice| {
            const ptr_bytes = cg.ptrSize();
            if (target_byte_offset == 0 and leaf_ty.abiSize(zcu) == ptr_bytes) {
                return try cg.lowerConstant(.fromInterned(slice.ptr));
            }
            if (target_byte_offset == ptr_bytes and leaf_ty.abiSize(zcu) == ptr_bytes) {
                return try cg.lowerConstant(.fromInterned(slice.len));
            }
            return null;
        },
        .opt => |opt| {
            const pl_ty = root_ty.optionalChild(zcu);
            if (root_ty.optionalReprIsPayload(zcu)) {
                if (opt.val == .none) {
                    if (pl_ty.isSlice(zcu) and (target_byte_offset == 0 or target_byte_offset == cg.ptrSize()) and
                        leaf_ty.abiSize(zcu) == cg.ptrSize())
                    {
                        return cg.usizeImm(0);
                    }
                    return null;
                }
                return cg.extractComptimeLeafWValue(.fromInterned(opt.val), target_byte_offset, leaf_ty);
            }
            const pl_size: u32 = @intCast(pl_ty.abiSize(zcu));
            if (target_byte_offset == pl_size and leaf_ty.abiSize(zcu) == 1) {
                return .{ .imm32 = @intFromBool(opt.val != .none) };
            }
            if (target_byte_offset < pl_size) {
                if (opt.val == .none) {
                    return try cg.emitUndefined(leaf_ty);
                }
                return cg.extractComptimeLeafWValue(.fromInterned(opt.val), target_byte_offset, leaf_ty);
            }
            return null;
        },
        .error_union => |eu| {
            const pl_ty = root_ty.errorUnionPayload(zcu);
            const err_off: u32 = @intCast(errUnionErrorOffset(pl_ty, zcu));
            const pl_off: u32 = @intCast(errUnionPayloadOffset(pl_ty, zcu));
            if (target_byte_offset == err_off and leaf_ty.abiSize(zcu) == Type.anyerror.abiSize(zcu)) {
                switch (eu.val) {
                    .err_name => |err_name| {
                        const int = try pt.getErrorValue(err_name);
                        return .{ .imm32 = int };
                    },
                    .payload => return .{ .imm32 = 0 },
                }
            }
            const pl_size: u32 = @intCast(pl_ty.abiSize(zcu));
            if (target_byte_offset >= pl_off and target_byte_offset < pl_off + pl_size) {
                switch (eu.val) {
                    .err_name => return try cg.emitUndefined(leaf_ty),
                    .payload => |pl_ip| return cg.extractComptimeLeafWValue(.fromInterned(pl_ip), target_byte_offset - pl_off, leaf_ty),
                }
            }
            return null;
        },
        .aggregate => switch (root_ty.zigTypeTag(zcu)) {
            .@"struct" => {
                const layout = root_ty.containerLayout(zcu);
                if (layout != .auto and layout != .@"extern") return null;
                const field_count = root_ty.structFieldCount(zcu);
                for (0..field_count) |field_idx| {
                    if ((try root_ty.structFieldValueComptime(pt, field_idx)) != null) continue;
                    const field_ty = root_ty.fieldType(field_idx, zcu);
                    if (!field_ty.hasRuntimeBits(zcu)) continue;
                    const field_off: u32 = @intCast(root_ty.structFieldOffset(field_idx, zcu));
                    const field_size: u32 = @intCast(field_ty.abiSize(zcu));
                    if (target_byte_offset >= field_off and target_byte_offset < field_off + field_size) {
                        const field_val = try root_val.fieldValue(pt, field_idx);
                        return cg.extractComptimeLeafWValue(field_val, target_byte_offset - field_off, leaf_ty);
                    }
                }
                return null;
            },
            .array, .vector => |tag| {
                const elem_ty = root_ty.childType(zcu);
                const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
                if (elem_size == 0) return null;
                const elem_idx = target_byte_offset / elem_size;
                const rem_off = target_byte_offset % elem_size;
                const total_len = switch (tag) {
                    .array => root_ty.arrayLenIncludingSentinel(zcu),
                    .vector => root_ty.vectorLen(zcu),
                    else => unreachable,
                };
                if (elem_idx >= total_len) return null;
                const elem_val = try root_val.elemValue(pt, elem_idx);
                return cg.extractComptimeLeafWValue(elem_val, rem_off, leaf_ty);
            },
            else => return null,
        },
        else => return null,
    }
}

fn airBlock(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const block = cg.air.unwrapBlock(inst);
    try cg.lowerBlock(inst, block.ty, block.body);
}

fn isBodyTriviallyUnreachable(air: Air, body: []const Air.Inst.Index) bool {
    const tags = air.instructions.items(.tag);
    for (body, 0..) |inst, idx| {
        switch (tags[@backingInt(inst)]) {
            .dbg_stmt, .dbg_empty_stmt => continue,
            .unreach => return idx + 1 == body.len,
            else => return false,
        }
    }
    return false;
}

fn bodyHasBranchTargeting(cg: *const CodeGen, body: []const Air.Inst.Index, target_block: Air.Inst.Index) bool {
    for (body) |inst| {
        if (cg.hasBranchTargeting(inst, target_block)) return true;
    }
    return false;
}

fn hasBranchTargeting(cg: *const CodeGen, inst: Air.Inst.Index, target_block: Air.Inst.Index) bool {
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    return switch (tags[@backingInt(inst)]) {
        .br, .switch_dispatch => datas[@backingInt(inst)].br.block_inst == target_block,
        .block, .loop => cg.bodyHasBranchTargeting(cg.air.unwrapBlock(inst).body, target_block),
        .dbg_inline_block => cg.bodyHasBranchTargeting(cg.air.unwrapDbgBlock(inst).body, target_block),
        .cond_br => {
            const cond_br = cg.air.unwrapCondBr(inst);
            return cg.bodyHasBranchTargeting(cond_br.then_body, target_block) or
                cg.bodyHasBranchTargeting(cond_br.else_body, target_block);
        },
        .switch_br, .loop_switch_br => {
            const switch_br = cg.air.unwrapSwitch(inst);
            var it = switch_br.iterateCases();
            while (it.next()) |case| {
                if (cg.bodyHasBranchTargeting(case.body, target_block)) return true;
            }
            return cg.bodyHasBranchTargeting(it.elseBody(), target_block);
        },
        .@"try", .try_cold => cg.bodyHasBranchTargeting(cg.air.unwrapTry(inst).else_body, target_block),
        .try_ptr, .try_ptr_cold => cg.bodyHasBranchTargeting(cg.air.unwrapTryPtr(inst).else_body, target_block),
        else => false,
    };
}

fn canElideBlockWrapper(cg: *const CodeGen, block_inst: Air.Inst.Index, body: []const Air.Inst.Index) bool {
    if (body.len == 0) return false;
    const zcu = cg.pt.zcu;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);

    const last_inst = body[body.len - 1];
    const tail_matches = switch (tags[@backingInt(last_inst)]) {
        .br => datas[@backingInt(last_inst)].br.block_inst == block_inst,
        .cond_br => blk: {
            if (cg.wantSafety()) break :blk false;
            const cond_br = cg.air.unwrapCondBr(last_inst);
            const then_unreach = isBodyTriviallyUnreachable(cg.air, cond_br.then_body);
            const else_unreach = isBodyTriviallyUnreachable(cg.air, cond_br.else_body);
            if (then_unreach == else_unreach) break :blk false;
            const live_body = if (then_unreach) cond_br.else_body else cond_br.then_body;
            break :blk cg.canElideBlockWrapper(block_inst, live_body);
        },
        .switch_br => blk: {
            if (cg.wantSafety()) break :blk false;
            const switch_br = cg.air.unwrapSwitch(last_inst);
            if (switch_br.cases_len == 0) {
                var it = switch_br.iterateCases();
                break :blk cg.canElideBlockWrapper(block_inst, it.elseBody());
            }
            if (switch_br.cases_len == 1) {
                var it = switch_br.iterateCases();
                const only_case = it.next().?;
                const else_body = it.elseBody();
                if (switch_br.else_body_len == 0 or isBodyTriviallyUnreachable(cg.air, else_body)) {
                    break :blk cg.canElideBlockWrapper(block_inst, only_case.body);
                }
            }
            break :blk false;
        },
        else => false,
    };
    if (!tail_matches) return false;

    for (body[0 .. body.len - 1]) |sub_inst| {
        if (cg.typeOfIndex(sub_inst).isNoReturn(zcu)) return false;
        if (cg.hasBranchTargeting(sub_inst, block_inst)) return false;
    }
    return true;
}

fn lowerBlock(cg: *CodeGen, inst: Air.Inst.Index, block_ty: Type, body: []const Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;

    if (block_ty.isNoReturn(zcu)) {
        assert(cg.liveness.getBlock(inst).deaths.len == 0);
        try cg.genBody(body);
        return cg.finishAir(inst, .none, &.{});
    }

    const promoted_block = if (block_ty.hasRuntimeBits(zcu)) try cg.claimPromotedSlot(inst, block_ty) else null;
    const block_result: WValue = if (promoted_block) |p|
        p
    else if (block_ty.hasRuntimeBits(zcu))
        .stack
    else
        .none;

    const elide_block = cg.canElideBlockWrapper(inst, body);
    if (!elide_block) {
        try cg.startBlock(.block, if (promoted_block != null) .empty else genBlockType(block_ty, zcu, cg.target));
    }
    // Here we set the current block idx, so breaks know the depth to jump
    // to when breaking out.
    try cg.blocks.putNoClobber(cg.gpa, inst, .{
        .label = cg.block_depth,
        .value = block_result,
        .elided = elide_block,
    });
    defer assert(cg.blocks.swapRemove(inst));

    {
        try cg.pushBranch();
        defer cg.popBranch();
        try cg.genBody(body);
        if (!elide_block) {
            try cg.endBlock();
        }
    }

    for (cg.liveness.getBlock(inst).deaths) |death| cg.processDeath(death.toRef());

    return cg.finishAir(inst, block_result, &.{});
}

/// appends a new wasm block to the code section and increases the `block_depth` by 1
fn startBlock(cg: *CodeGen, block_tag: std.wasm.Opcode, block_type: std.wasm.BlockType) !void {
    cg.block_depth += 1;
    try cg.addInst(.{
        .tag = Mir.Inst.Tag.fromOpcode(block_tag),
        .data = .{ .block_type = block_type },
    });
}

/// Ends the current wasm block and decreases the `block_depth` by 1
fn endBlock(cg: *CodeGen) !void {
    try cg.addTag(.end);
    cg.block_depth -= 1;
}

fn airLoop(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const block = cg.air.unwrapBlock(inst);

    // result type of loop is always 'noreturn', meaning we can always
    // emit the wasm type 'block_empty'.
    try cg.startBlock(.loop, .empty);

    try cg.loops.putNoClobber(cg.gpa, inst, cg.block_depth);
    defer assert(cg.loops.remove(inst));

    try cg.genBody(block.body);
    try cg.endBlock();
    try cg.addTag(.@"unreachable");

    return cg.finishAir(inst, .none, &.{});
}

fn airCondBr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const cond_br = cg.air.unwrapCondBr(inst);
    const then_body = cond_br.then_body;
    const else_body = cond_br.else_body;
    const branch_liveness = cg.liveness.getCondBr(inst);

    if (!cg.wantSafety()) {
        const then_unreach = isBodyTriviallyUnreachable(cg.air, then_body);
        const else_unreach = isBodyTriviallyUnreachable(cg.air, else_body);
        if (then_unreach != else_unreach) {
            if (cg.liveness.operandDies(inst, 0)) cg.processDeath(cond_br.condition);
            const live_body = if (then_unreach) else_body else then_body;
            const live_deaths = if (then_unreach) branch_liveness.else_deaths else branch_liveness.then_deaths;
            {
                try cg.pushBranch();
                defer cg.popBranch();
                for (live_deaths) |death| cg.processDeath(death.toRef());
                try cg.genBody(live_body);
            }
            return cg.finishAir(inst, .none, &.{});
        }
    }

    const condition = try cg.resolveInst(cond_br.condition);

    // result type is always noreturn, so use `block_empty` as type.
    try cg.startBlock(.block, .empty);
    // emit the conditional value
    try cg.emitWValue(condition);

    // we inserted the block in front of the condition
    // so now check if condition matches. If not, break outside this block
    // and continue with the then codepath
    try cg.addLabel(.br_if, 0);

    if (cg.liveness.operandDies(inst, 0)) cg.processDeath(cond_br.condition);

    const reclaim_stack = cg.canReclaimBranchStack();
    const entry_stack_size = cg.stack_size;
    var max_stack_size = entry_stack_size;

    {
        try cg.pushBranch();
        defer cg.popBranch();
        for (branch_liveness.else_deaths) |death| cg.processDeath(death.toRef());
        try cg.genBody(else_body);
        try cg.endBlock();
    }
    if (reclaim_stack) {
        max_stack_size = @max(max_stack_size, cg.stack_size);
        cg.stack_size = entry_stack_size;
    }

    // Outer block that matches the condition
    {
        try cg.pushBranch();
        defer cg.popBranch();
        for (branch_liveness.then_deaths) |death| cg.processDeath(death.toRef());
        try cg.genBody(then_body);
    }
    if (reclaim_stack) {
        cg.stack_size = @max(max_stack_size, cg.stack_size);
    }

    return cg.finishAir(inst, .none, &.{});
}

fn airCmp(cg: *CodeGen, inst: Air.Inst.Index, op: std.math.CompareOperator) InnerError!void {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try cg.resolveInst(bin_op.lhs);
    const rhs = try cg.resolveInst(bin_op.rhs);
    const operand_ty = cg.typeOf(bin_op.lhs);
    const zcu = cg.pt.zcu;

    const type_tag = operand_ty.zigTypeTag(zcu);

    if (type_tag == .vector) {
        return cg.fail("TODO: implement AIR op: cmp for vectors", .{});
    }

    if (type_tag == .optional and !operand_ty.optionalReprIsPayload(zcu)) {
        const payload_ty = operand_ty.optionalChild(zcu);

        if (payload_ty.hasRuntimeBits(zcu)) {
            assert(op == .eq or op == .neq);

            var result = try cg.allocLocal(Type.i32);
            defer result.free(cg);

            var lhs_null = try cg.allocLocal(Type.i32);
            defer lhs_null.free(cg);

            try cg.startBlock(.block, .empty);

            try cg.addImm32(if (op == .eq) 0 else 1);
            try cg.addLocal(.local_set, result.local);

            _ = try cg.isNull(lhs, operand_ty, .i32_eq, .value);
            try cg.addLocal(.local_tee, lhs_null.local);
            _ = try cg.isNull(rhs, operand_ty, .i32_eq, .value);
            try cg.addTag(.i32_ne);
            try cg.addLabel(.br_if, 0);

            try cg.addImm32(if (op == .eq) 1 else 0);
            try cg.addLocal(.local_set, result.local);

            try cg.addLocal(.local_get, lhs_null.local);
            try cg.addLabel(.br_if, 0);

            if (isByRef(payload_ty, zcu, cg.target)) {
                // The payload is at the start of the optional.
                _ = try cg.valueCmp(payload_ty, op, lhs, rhs);
            } else if (payload_ty.toIntern() == .f16_type) {
                // Each operand is converted right before the comparison.
                var lhs_payload = try (try cg.load(lhs, payload_ty, .{})).toLocal(cg, payload_ty);
                defer lhs_payload.free(cg);
                var rhs_payload = try (try cg.load(rhs, payload_ty, .{})).toLocal(cg, payload_ty);
                defer rhs_payload.free(cg);
                _ = try cg.valueCmp(payload_ty, op, lhs_payload, rhs_payload);
            } else {
                _ = try cg.load(lhs, payload_ty, .{});
                _ = try cg.load(rhs, payload_ty, .{});
                _ = try cg.valueCmp(payload_ty, op, .stack, .stack);
            }

            try cg.addLocal(.local_set, result.local);
            try cg.endBlock();

            try cg.addLocal(.local_get, result.local);
            try cg.finishAir(inst, .stack, &.{ bin_op.lhs, bin_op.rhs });
        } else {
            const result = try cg.intCmp(.fromType(cg, operand_ty), op, lhs, rhs);
            try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        }
    } else {
        const result = try cg.valueCmp(operand_ty, op, lhs, rhs);
        try cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
    }
}

fn valueCmp(cg: *CodeGen, ty: Type, op: std.math.CompareOperator, lhs: WValue, rhs: WValue) InnerError!WValue {
    if (ty.isAnyFloat()) return cg.floatCmp(.fromType(cg, ty), op, lhs, rhs);
    return cg.intCmp(.fromType(cg, ty), op, try cg.clearPadding(ty, lhs), try cg.clearPadding(ty, rhs));
}

/// A packed type in memory can have padding bits that were never set. This clears them in a copy,
/// because `operand` can be constant, or have more uses.
fn clearPadding(cg: *CodeGen, ty: Type, operand: WValue) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (!isByRef(ty, zcu, cg.target)) return operand;
    return switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union" => cg.intWrap(.fromType(cg, ty), operand),
        else => operand,
    };
}

fn intCmp(cg: *CodeGen, ty: IntType, op: std.math.CompareOperator, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty.bits) {
        0 => unreachable,
        1...32 => {
            // lhs or rhs could be stack pointers
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            const opcode: Mir.Inst.Tag = switch (op) {
                .eq => .i32_eq,
                .neq => .i32_ne,
                .lt => if (ty.is_signed) .i32_lt_s else .i32_lt_u,
                .lte => if (ty.is_signed) .i32_le_s else .i32_le_u,
                .gte => if (ty.is_signed) .i32_ge_s else .i32_ge_u,
                .gt => if (ty.is_signed) .i32_gt_s else .i32_gt_u,
            };
            try cg.addTag(opcode);
            return .stack;
        },
        33...64 => {
            // lhs or rhs could be stack pointers
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            const opcode: Mir.Inst.Tag = switch (op) {
                .eq => .i64_eq,
                .neq => .i64_ne,
                .lt => if (ty.is_signed) .i64_lt_s else .i64_lt_u,
                .lte => if (ty.is_signed) .i64_le_s else .i64_le_u,
                .gte => if (ty.is_signed) .i64_ge_s else .i64_ge_u,
                .gt => if (ty.is_signed) .i64_gt_s else .i64_gt_u,
            };
            try cg.addTag(opcode);
            return .stack;
        },
        65...128 => {
            var lhs_msb = try (try cg.load(lhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
            defer lhs_msb.free(cg);
            var rhs_msb = try (try cg.load(rhs, .u64, .{ .offset = 8 })).toLocal(cg, Type.u64);
            defer rhs_msb.free(cg);

            switch (op) {
                .eq, .neq => {
                    const xor_high = try cg.intXor(.u64, lhs_msb, rhs_msb);
                    const lhs_lsb = try cg.load(lhs, .u64, .{});
                    const rhs_lsb = try cg.load(rhs, .u64, .{});
                    const xor_low = try cg.intXor(.u64, lhs_lsb, rhs_lsb);
                    const or_result = try cg.intOr(.u64, xor_high, xor_low);

                    switch (op) {
                        .eq => return cg.intCmp(.u64, .eq, or_result, .{ .imm64 = 0 }),
                        .neq => return cg.intCmp(.u64, .neq, or_result, .{ .imm64 = 0 }),
                        else => unreachable,
                    }
                },
                else => {
                    const word_int_ty: IntType = if (ty.is_signed) .i64 else .u64;

                    const lhs_lsb = try cg.load(lhs, .u64, .{});
                    const rhs_lsb = try cg.load(rhs, .u64, .{});

                    // leave values on stack for 'select'
                    _ = try cg.intCmp(.u64, op, lhs_lsb, rhs_lsb);
                    _ = try cg.intCmp(word_int_ty, op, lhs_msb, rhs_msb);
                    _ = try cg.intCmp(word_int_ty, .eq, lhs_msb, rhs_msb);
                    try cg.addTag(.select);
                },
            }

            return .stack;
        },
        else => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addImm32(@intFromBool(ty.is_signed));
            try cg.addImm32(ty.bits);
            try cg.addCallIntrinsic(.__cmp_limb64);
            try cg.addImm32(0);
            try cg.addTag(switch (op) {
                .eq => .i32_eq,
                .neq => .i32_ne,
                .lt => .i32_lt_s,
                .lte => .i32_le_s,
                .gte => .i32_ge_s,
                .gt => .i32_gt_s,
            });
            return .stack;
        },
    }
}

fn floatCmp(cg: *CodeGen, ty: FloatType, op: std.math.CompareOperator, lhs: WValue, rhs: WValue) InnerError!WValue {
    switch (ty) {
        .f16 => {
            _ = try cg.floatExtendCast(.f32, .f16, lhs);
            _ = try cg.floatExtendCast(.f32, .f16, rhs);
            try cg.addTag(switch (op) {
                .eq => .f32_eq,
                .neq => .f32_ne,
                .lt => .f32_lt,
                .lte => .f32_le,
                .gte => .f32_ge,
                .gt => .f32_gt,
            });
            return .stack;
        },
        .f32 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(switch (op) {
                .eq => .f32_eq,
                .neq => .f32_ne,
                .lt => .f32_lt,
                .lte => .f32_le,
                .gte => .f32_ge,
                .gt => .f32_gt,
            });
            return .stack;
        },
        .f64 => {
            try cg.emitWValue(lhs);
            try cg.emitWValue(rhs);
            try cg.addTag(switch (op) {
                .eq => .f64_eq,
                .neq => .f64_ne,
                .lt => .f64_lt,
                .lte => .f64_le,
                .gte => .f64_ge,
                .gt => .f64_gt,
            });
            return .stack;
        },
        .f80 => {
            const intrinsic: Mir.Intrinsic = switch (op) {
                .lt => .__ltxf2,
                .lte => .__lexf2,
                .eq => .__eqxf2,
                .neq => .__nexf2,
                .gte => .__gexf2,
                .gt => .__gtxf2,
            };
            const result = try cg.callIntrinsic(intrinsic, &.{ .f80_type, .f80_type }, Type.bool, &.{ lhs, rhs });
            return cg.intCmp(.i32, op, result, .{ .imm32 = 0 });
        },
        .f128 => {
            const intrinsic: Mir.Intrinsic = switch (op) {
                .lt => .__lttf2,
                .lte => .__letf2,
                .eq => .__eqtf2,
                .neq => .__netf2,
                .gte => .__getf2,
                .gt => .__gttf2,
            };
            const result = try cg.callIntrinsic(intrinsic, &.{ .f128_type, .f128_type }, Type.bool, &.{ lhs, rhs });
            return cg.intCmp(.i32, op, result, .{ .imm32 = 0 });
        },
    }
}

fn simdCmpOpcode(
    elem_ty: Type,
    op: std.math.CompareOperator,
    zcu: *const Zcu,
    target: *const std.Target,
) ?std.wasm.SimdOpcode {
    if (elem_ty.zigTypeTag(zcu) == .float) {
        return switch (elem_ty.floatBits(target)) {
            32 => switch (op) {
                .eq => .f32x4_eq,
                .neq => .f32x4_ne,
                .lt => .f32x4_lt,
                .gt => .f32x4_gt,
                .lte => .f32x4_le,
                .gte => .f32x4_ge,
            },
            64 => switch (op) {
                .eq => .f64x2_eq,
                .neq => .f64x2_ne,
                .lt => .f64x2_lt,
                .gt => .f64x2_gt,
                .lte => .f64x2_le,
                .gte => .f64x2_ge,
            },
            else => null,
        };
    }
    if (elem_ty.isAbiInt(zcu)) {
        const int_info = elem_ty.intInfo(zcu);
        const is_signed = int_info.signedness == .signed;
        return switch (int_info.bits) {
            8 => switch (op) {
                .eq => .i8x16_eq,
                .neq => .i8x16_ne,
                .lt => if (is_signed) .i8x16_lt_s else .i8x16_lt_u,
                .gt => if (is_signed) .i8x16_gt_s else .i8x16_gt_u,
                .lte => if (is_signed) .i8x16_le_s else .i8x16_le_u,
                .gte => if (is_signed) .i8x16_ge_s else .i8x16_ge_u,
            },
            16 => switch (op) {
                .eq => .i16x8_eq,
                .neq => .i16x8_ne,
                .lt => if (is_signed) .i16x8_lt_s else .i16x8_lt_u,
                .gt => if (is_signed) .i16x8_gt_s else .i16x8_gt_u,
                .lte => if (is_signed) .i16x8_le_s else .i16x8_le_u,
                .gte => if (is_signed) .i16x8_ge_s else .i16x8_ge_u,
            },
            32 => switch (op) {
                .eq => .i32x4_eq,
                .neq => .i32x4_ne,
                .lt => if (is_signed) .i32x4_lt_s else .i32x4_lt_u,
                .gt => if (is_signed) .i32x4_gt_s else .i32x4_gt_u,
                .lte => if (is_signed) .i32x4_le_s else .i32x4_le_u,
                .gte => if (is_signed) .i32x4_ge_s else .i32x4_ge_u,
            },
            64 => switch (op) {
                .eq => .i64x2_eq,
                .neq => .i64x2_ne,
                .lt => if (is_signed) .i64x2_lt_s else null,
                .gt => if (is_signed) .i64x2_gt_s else null,
                .lte => if (is_signed) .i64x2_le_s else null,
                .gte => if (is_signed) .i64x2_ge_s else null,
            },
            else => null,
        };
    }
    return null;
}

fn airCmpVector(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const payload = cg.air.extraData(Air.VectorCmp, ty_pl.payload).data;
    const lhs = try cg.resolveInst(payload.lhs);
    const rhs = try cg.resolveInst(payload.rhs);
    const op = payload.compareOperator();
    const operand_ty = cg.typeOf(payload.lhs);
    const elem_ty = operand_ty.childType(zcu);
    const res_ty = cg.typeOfIndex(inst);
    if (!res_ty.hasRuntimeBits(zcu)) return cg.finishAir(inst, .none, &.{ payload.lhs, payload.rhs });

    const vec_len: usize = @intCast(res_ty.vectorLen(zcu));

    if (determineSimdStoreStrategy(operand_ty, zcu, cg.target) == .direct) {
        if (simdCmpOpcode(elem_ty, op, zcu, cg.target)) |cmp_opcode| {
            if (cg.cmp_vector_reduce_only.contains(inst)) {
                const mask = try cg.emitBinSimd(operand_ty, lhs, rhs, cmp_opcode);
                const result = try mask.toLocal(cg, operand_ty);
                return cg.finishAir(inst, result, &.{ payload.lhs, payload.rhs });
            }
            const res_alloc = try cg.allocStack(res_ty);
            const mask = try cg.emitBinSimd(operand_ty, lhs, rhs, cmp_opcode);
            if (vec_len == 16 and res_alloc != .promoted) {
                const ones = try cg.storeSimdImmd(@splat(1));
                try cg.emitWValue(ones);
                try cg.addSimd(.v128_and);
                var bool_vec = try (WValue{ .stack = {} }).toLocal(cg, operand_ty);
                defer bool_vec.free(cg);
                try cg.store(res_alloc, bool_vec, operand_ty, .{ .alignment = .@"1" });
            } else if (vec_len == 8 and res_alloc != .promoted) {
                var mask_loc = try mask.toLocal(cg, operand_ty);
                defer mask_loc.free(cg);
                try cg.emitWValue(mask_loc);
                try cg.emitWValue(mask_loc);
                try cg.addSimd(.i8x16_narrow_i16x8_s);
                try cg.addImm32(1);
                try cg.addSimd(.i8x16_splat);
                try cg.addSimd(.v128_and);
                try cg.addSimdLane(.i64x2_extract_lane, 0);
                var bool_val = try (WValue{ .stack = {} }).toLocal(cg, .u64);
                defer bool_val.free(cg);
                try cg.store(res_alloc, bool_val, .u64, .{ .alignment = .@"1" });
            } else if (vec_len == 4 and res_alloc != .promoted) {
                var mask_loc = try mask.toLocal(cg, operand_ty);
                defer mask_loc.free(cg);
                try cg.emitWValue(mask_loc);
                try cg.emitWValue(mask_loc);
                try cg.addSimd(.i16x8_narrow_i32x4_s);
                var narrow16 = try (WValue{ .stack = {} }).toLocal(cg, operand_ty);
                defer narrow16.free(cg);
                try cg.emitWValue(narrow16);
                try cg.emitWValue(narrow16);
                try cg.addSimd(.i8x16_narrow_i16x8_s);
                try cg.addImm32(1);
                try cg.addSimd(.i8x16_splat);
                try cg.addSimd(.v128_and);
                try cg.addSimdLane(.i32x4_extract_lane, 0);
                var bool_val = try (WValue{ .stack = {} }).toLocal(cg, .u32);
                defer bool_val.free(cg);
                try cg.store(res_alloc, bool_val, .u32, .{ .alignment = .@"1" });
            } else {
                var mask_loc = try mask.toLocal(cg, operand_ty);
                defer mask_loc.free(cg);
                const stride = 16 / vec_len;
                for (0..vec_len) |lane| {
                    try cg.emitWValue(mask_loc);
                    try cg.addSimdLane(.i8x16_extract_lane_u, @intCast(lane * stride));
                    try cg.addImm32(1);
                    try cg.addTag(.i32_and);
                    var cmp_val = try (WValue{ .stack = {} }).toLocal(cg, .bool);
                    defer cmp_val.free(cg);
                    try cg.store(res_alloc, cmp_val, .bool, .{ .offset = lane });
                }
            }
            return cg.finishAir(inst, res_alloc, &.{ payload.lhs, payload.rhs });
        }
    }

    const res_alloc = try cg.allocStack(res_ty);

    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, operand_ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, operand_ty) else lhs;
    defer if (lhs == .stack) lhs_val.free(cg);

    for (0..vec_len) |lane| {
        const lhs_elem = try cg.loadVecElem(lhs_val, operand_ty, lane);
        var lhs_elem_val = if (lhs_elem == .stack) try lhs_elem.toLocal(cg, elem_ty) else lhs_elem;
        defer if (lhs_elem == .stack) lhs_elem_val.free(cg);

        const rhs_elem = try cg.loadVecElem(rhs_val, operand_ty, lane);
        var rhs_elem_val = if (rhs_elem == .stack) try rhs_elem.toLocal(cg, elem_ty) else rhs_elem;
        defer if (rhs_elem == .stack) rhs_elem_val.free(cg);

        const cmp_res = if (elem_ty.zigTypeTag(zcu) == .float)
            try cg.floatCmp(.fromType(cg, elem_ty), op, lhs_elem_val, rhs_elem_val)
        else
            try cg.intCmp(.fromType(cg, elem_ty), op, lhs_elem_val, rhs_elem_val);

        var cmp_val = if (cmp_res == .stack) try cmp_res.toLocal(cg, .bool) else cmp_res;
        defer if (cmp_res == .stack) cmp_val.free(cg);
        try cg.store(res_alloc, cmp_val, .bool, .{ .offset = lane });
    }
    return cg.finishAir(inst, res_alloc, &.{ payload.lhs, payload.rhs });
}

fn airCmpLteErrorsLen(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);

    try cg.emitWValue(operand);
    const pt = cg.pt;
    const err_int_ty = try pt.errorIntType();
    try cg.addTag(.errors_len);
    const result = try cg.intCmp(.fromType(cg, err_int_ty), .lt, .stack, .stack);

    return cg.finishAir(inst, result, &.{un_op});
}

fn airBr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const br = cg.air.instructions.items(.data)[@backingInt(inst)].br;
    const block = cg.blocks.get(br.block_inst).?;

    switch (block.value) {
        .none => {},
        .stack => {
            const operand = try cg.resolveInst(br.operand);
            try cg.emitWValue(operand);
        },
        .promoted => {
            const dst_slot = cg.promoted_slots.items[block.value.promoted.slot];
            if (dst_slot.is_split_eu) {
                const dst_fields = cg.promotedSlotFields(block.value.promoted.slot);
                const dst_ptr_f = dst_fields[0];
                const dst_err_f = dst_fields[1];
                const zcu = cg.pt.zcu;
                const ip = &zcu.intern_pool;
                if (br.operand.toInterned()) |ip_idx| {
                    const val = Value.fromInterned(ip_idx);
                    if (!val.isUndef(zcu)) {
                        const eu_key = ip.indexToKey(ip_idx).error_union;
                        switch (eu_key.val) {
                            .err_name => |err_name| {
                                if (dst_ptr_f.is_read) {
                                    try cg.emitWValue(cg.usizeImm(0));
                                    try cg.addLocal(.local_set, dst_ptr_f.local);
                                }
                                if (dst_err_f.is_read) {
                                    const err_int = try cg.pt.getErrorValue(err_name);
                                    try cg.addImm32(err_int);
                                    try cg.addLocal(.local_set, dst_err_f.local);
                                }
                            },
                            .payload => {
                                if (dst_ptr_f.is_read) {
                                    const operand = try cg.resolveInst(br.operand);
                                    const pl_ty = cg.typeOf(br.operand).errorUnionPayload(zcu);
                                    const pl_ptr = try cg.offsetPointer(operand, errUnionPayloadOffset(pl_ty, zcu));
                                    try cg.emitWValue(pl_ptr);
                                    try cg.addLocal(.local_set, dst_ptr_f.local);
                                }
                                if (dst_err_f.is_read) {
                                    try cg.addImm32(0);
                                    try cg.addLocal(.local_set, dst_err_f.local);
                                }
                            },
                        }
                    }
                } else {
                    const operand = try cg.resolveInst(br.operand);
                    if (operand == .promoted and cg.promoted_slots.items[operand.promoted.slot].is_split_eu) {
                        const src_fields = cg.promotedSlotFields(operand.promoted.slot);
                        if (dst_ptr_f.is_read) {
                            try cg.addLocal(.local_get, src_fields[0].local);
                            try cg.addLocal(.local_set, dst_ptr_f.local);
                        }
                        if (dst_err_f.is_read) {
                            try cg.addLocal(.local_get, src_fields[1].local);
                            try cg.addLocal(.local_set, dst_err_f.local);
                        }
                    } else {
                        const pl_ty = cg.typeOf(br.operand).errorUnionPayload(zcu);
                        if (dst_ptr_f.is_read) {
                            const pl_ptr = try cg.offsetPointer(operand, errUnionPayloadOffset(pl_ty, zcu));
                            try cg.emitWValue(pl_ptr);
                            try cg.addLocal(.local_set, dst_ptr_f.local);
                        }
                        if (dst_err_f.is_read) {
                            _ = try cg.load(operand, .anyerror, .{
                                .offset = errUnionErrorOffset(pl_ty, zcu),
                                .alignment = Type.anyerror.abiAlignment(zcu),
                            });
                            try cg.addLocal(.local_set, dst_err_f.local);
                        }
                    }
                }
            } else {
                const operand = try cg.resolveInst(br.operand);
                try cg.store(block.value, operand, cg.typeOf(br.operand), .{});
            }
        },
        else => unreachable,
    }

    if (!block.elided) {
        // We map every block to its block index.
        // We then determine how far we have to jump to it by subtracting it from current block depth
        const idx: u32 = cg.block_depth - block.label;
        try cg.addLabel(.br, idx);
    }

    return cg.finishAir(inst, .none, &.{br.operand});
}

fn airRepeat(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const repeat = cg.air.instructions.items(.data)[@backingInt(inst)].repeat;
    const loop_label = cg.loops.get(repeat.loop_inst).?;

    const idx: u32 = cg.block_depth - loop_label;
    try cg.addLabel(.br, idx);

    return cg.finishAir(inst, .none, &.{});
}

fn airTrap(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    try cg.addTag(.@"unreachable");
    try cg.finishAir(inst, .none, &.{});
    cg.verifyLocalPool();
}

fn airBreakpoint(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    // unsupported by wasm itfunc. Can be implemented once we support DWARF
    // for wasm
    try cg.addTag(.@"unreachable");
    return cg.finishAir(inst, .none, &.{});
}

fn airUnreachable(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    try cg.addTag(.@"unreachable");
    try cg.finishAir(inst, .none, &.{});
    cg.verifyLocalPool();
}

fn airNopCast(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand_ty = cg.typeOf(ty_op.operand);
    const dest_ty = cg.typeOfIndex(inst);
    assert(isByRef(operand_ty, zcu, cg.target) == isByRef(dest_ty, zcu, cg.target));
    assert(operand_ty.abiSize(zcu) == dest_ty.abiSize(zcu));
    assert(operand_ty.abiAlignment(zcu) == dest_ty.abiAlignment(zcu));

    const operand = try cg.resolveInst(ty_op.operand);
    return cg.finishAir(inst, operand, &.{ty_op.operand});
}

fn airIntFromPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand_ty = cg.typeOf(ty_op.operand);
    const dest_ty = cg.typeOfIndex(inst);
    assert(isByRef(operand_ty, zcu, cg.target) == isByRef(dest_ty, zcu, cg.target));
    assert(operand_ty.abiSize(zcu) == dest_ty.abiSize(zcu));
    assert(operand_ty.abiAlignment(zcu) == dest_ty.abiAlignment(zcu));

    const operand = try cg.resolveInst(ty_op.operand);
    if (operand == .stack_offset) {
        // materialize operand, we assume precomputed value is more efficient
        try cg.emitWValue(operand);
        return cg.finishAir(inst, .stack, &.{ty_op.operand});
    }
    return cg.finishAir(inst, operand, &.{ty_op.operand});
}

fn airUnionFromEnum(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const union_ty = cg.typeOfIndex(inst);
    const enum_ty = cg.typeOf(ty_op.operand);
    const layout = union_ty.unionGetLayout(zcu);

    const enum_value = try cg.resolveInst(ty_op.operand);
    const result = try cg.allocStack(union_ty);
    try cg.store(result, enum_value, enum_ty, .{ .offset = layout.tagOffset() });

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airBitcast(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    const dest_ty = cg.typeOfIndex(inst);
    const src_ty = cg.typeOf(ty_op.operand);
    const src_align = if (ty_op.operand.toIndex()) |src_inst|
        cg.bitcast_load_aligns.get(src_inst) orelse .none
    else
        .none;

    const result = try cg.bitcast(dest_ty, src_ty, operand, src_align);

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

const BitcastClass = union(enum) {
    int: IntType,
    float: FloatType,
    aggregate, // arrays and vectors.
};

fn bitcastClass(cg: *CodeGen, ty: Type) BitcastClass {
    const zcu = cg.pt.zcu;
    return switch (ty.zigTypeTag(zcu)) {
        .bool,
        .int,
        .@"enum",
        .error_set,
        .@"struct",
        .@"union",
        => .{ .int = .fromType(cg, ty) },
        .float => .{ .float = .fromType(cg, ty) },
        .array, .vector => .aggregate,
        else => unreachable,
    };
}

fn bitcastNeedsWrapping(cg: *CodeGen, dest_ty: Type, src_ty: Type) bool {
    if (dest_ty.eql(src_ty)) return false;
    const src_class = cg.bitcastClass(src_ty);
    const dest_class = cg.bitcastClass(dest_ty);
    // See `clearPadding`. A load clears the padding of a packed type which is not `isByRef`.
    const src_has_padding = switch (src_ty.zigTypeTag(cg.pt.zcu)) {
        .@"struct", .@"union" => isByRef(src_ty, cg.pt.zcu, cg.target),
        else => false,
    };
    return switch (dest_class) {
        .int => |dest_int| dest_int.bits != cg.intBackingBits(dest_int.bits) and
            switch (src_class) {
                .int => |src_int| src_int.is_signed != dest_int.is_signed or src_has_padding,
                .float, .aggregate => true,
            },
        .float, .aggregate => false,
    };
}

fn bitcast(cg: *CodeGen, dest_ty: Type, src_ty: Type, operand: WValue, src_align: Alignment) InnerError!WValue {
    if (dest_ty.eql(src_ty)) return operand;

    const zcu = cg.pt.zcu;
    const src_class = cg.bitcastClass(src_ty);
    const dest_class = cg.bitcastClass(dest_ty);
    const src_by_ref = isByRef(src_ty, zcu, cg.target);
    const dest_by_ref = isByRef(dest_ty, zcu, cg.target);
    const needs_wrapping = cg.bitcastNeedsWrapping(dest_ty, src_ty);

    if (src_by_ref and dest_by_ref) {
        if (needs_wrapping) return try cg.intWrap(dest_class.int, operand);
        return operand;
    }

    if (dest_by_ref) {
        const result = try cg.allocStack(src_ty);
        try cg.store(result, operand, src_ty, .{});
        return result;
    }

    if (src_by_ref) {
        return try cg.load(operand, dest_ty, .{ .alignment = src_align });
    }

    switch (src_class) {
        .float => |float_ty| switch (float_ty) {
            .f16 => return try cg.intWrap(dest_class.int, operand),
            .f32 => {
                try cg.emitWValue(operand);
                try cg.addTag(.i32_reinterpret_f32);
                return .stack;
            },
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(.i64_reinterpret_f64);
                return .stack;
            },
            .f80, .f128 => unreachable,
        },
        .int, .aggregate => {},
    }

    switch (dest_class) {
        .float => |float_ty| switch (float_ty) {
            .f16 => return operand,
            .f32 => {
                try cg.emitWValue(operand);
                try cg.addTag(.f32_reinterpret_i32);
                return .stack;
            },
            .f64 => {
                try cg.emitWValue(operand);
                try cg.addTag(.f64_reinterpret_i64);
                return .stack;
            },
            .f80, .f128 => unreachable,
        },
        .int, .aggregate => {},
    }

    if (needs_wrapping) {
        return try cg.intWrap(dest_class.int, operand);
    }

    return operand;
}

fn airStructFieldPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.StructField, ty_pl.payload);

    const struct_ptr = try cg.resolveInst(extra.data.struct_operand);
    const struct_ptr_ty = cg.typeOf(extra.data.struct_operand);
    const struct_ty = struct_ptr_ty.childType(zcu);
    const result = try cg.structFieldPtr(inst, struct_ptr, struct_ptr_ty, struct_ty, extra.data.field_index);
    return cg.finishAir(inst, result, &.{extra.data.struct_operand});
}

fn airStructFieldPtrIndex(cg: *CodeGen, inst: Air.Inst.Index, index: u32) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const struct_ptr = try cg.resolveInst(ty_op.operand);
    const struct_ptr_ty = cg.typeOf(ty_op.operand);
    const struct_ty = struct_ptr_ty.childType(zcu);

    const result = try cg.structFieldPtr(inst, struct_ptr, struct_ptr_ty, struct_ty, index);
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn structFieldPtr(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    struct_ptr: WValue,
    struct_ptr_ty: Type,
    struct_ty: Type,
    index: u32,
) InnerError!WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const result_ty = cg.typeOfIndex(inst);
    const struct_ptr_ty_info = struct_ptr_ty.ptrInfo(zcu);

    const offset = switch (struct_ty.containerLayout(zcu)) {
        .@"packed" => switch (struct_ty.zigTypeTag(zcu)) {
            .@"struct" => offset: {
                if (result_ty.ptrInfo(zcu).packed_offset.host_size != 0) {
                    break :offset @as(u32, 0);
                }
                const struct_type = zcu.typeToStruct(struct_ty).?;
                break :offset @divExact(zcu.structPackedFieldBitOffset(struct_type, index) + struct_ptr_ty_info.packed_offset.bit_offset, 8);
            },
            .@"union" => 0,
            else => unreachable,
        },
        else => struct_ty.structFieldOffset(index, zcu),
    };
    return cg.offsetPointer(struct_ptr, offset);
}

fn airAggFieldVal(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_field = cg.air.extraData(Air.StructField, ty_pl.payload).data;

    const struct_ty = cg.typeOf(struct_field.struct_operand);
    const operand = try cg.resolveInst(struct_field.struct_operand);
    const field_index = struct_field.field_index;
    const field_ty = struct_ty.fieldType(field_index, zcu);
    if (!field_ty.hasRuntimeBits(zcu)) return cg.finishAir(inst, .none, &.{struct_field.struct_operand});

    const result: WValue = switch (struct_ty.containerLayout(zcu)) {
        .@"packed" => unreachable, // legalize .expand_packed_agg_field_val
        else => result: {
            const offset = std.math.cast(u32, struct_ty.structFieldOffset(field_index, zcu)) orelse {
                return cg.fail("Field type '{f}' too big to fit into stack frame", .{field_ty.fmt(zcu)});
            };
            if (isByRef(field_ty, zcu, cg.target)) {
                break :result try cg.byRefPart(operand, offset, field_ty);
            }
            break :result try cg.load(operand, field_ty, .{ .offset = offset });
        },
    };

    return cg.finishAir(inst, result, &.{struct_field.struct_operand});
}

// Both `.switch_br` and `.loop_switch_br` are noreturn.
fn airSwitchBr(cg: *CodeGen, inst: Air.Inst.Index, is_dispatch_loop: bool) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;

    const switch_br = cg.air.unwrapSwitch(inst);
    const target_ty = cg.typeOf(switch_br.operand);
    const branch_liveness = try cg.liveness.getSwitchBr(cg.gpa, inst, switch_br.cases_len + 1);
    defer cg.gpa.free(branch_liveness.deaths);

    assert(target_ty.hasRuntimeBits(zcu));

    const operand_dies = cg.liveness.operandDies(inst, 0);
    var owned_target: WValue = .none;
    errdefer owned_target.free(cg);
    const operand = if (is_dispatch_loop) operand: {
        const initial_target = try cg.resolveInst(switch_br.operand);
        owned_target = try cg.allocLocal(target_ty);
        try cg.emitWValue(initial_target);
        try cg.addLocal(.local_set, owned_target.local);

        try cg.startBlock(.loop, .empty); // dispatch loop start
        try cg.blocks.putNoClobber(cg.gpa, inst, .{
            .label = cg.block_depth,
            .value = owned_target,
        });

        break :operand owned_target;
    } else try cg.resolveInst(switch_br.operand);
    defer if (is_dispatch_loop) assert(cg.blocks.swapRemove(inst));

    const has_else_body = switch_br.else_body_len != 0;
    const else_body = switch_br_else: {
        var it = switch_br.iterateCases();
        while (it.next()) |_| {}
        break :switch_br_else it.elseBody();
    };
    const elide_unreachable_else = !cg.wantSafety() and !is_dispatch_loop and
        (!has_else_body or isBodyTriviallyUnreachable(cg.air, else_body));
    try cg.branches.ensureUnusedCapacity(cg.gpa, switch_br.cases_len + @intFromBool(has_else_body));

    if (switch_br.cases_len == 0) {
        assert(has_else_body);

        if (operand_dies) cg.processDeath(switch_br.operand);
        owned_target.free(cg);

        {
            try cg.pushBranch();
            defer cg.popBranch();
            for (branch_liveness.deaths[0]) |death| cg.processDeath(death.toRef());
            try cg.genBody(else_body);
        }

        if (is_dispatch_loop) {
            try cg.endBlock(); // dispatch loop end
            try cg.addTag(.@"unreachable");
        }
        return cg.finishAir(inst, .none, &.{});
    }

    if (elide_unreachable_else and switch_br.cases_len == 1) {
        var it = switch_br.iterateCases();
        const only_case = it.next().?;

        if (operand_dies) cg.processDeath(switch_br.operand);
        owned_target.free(cg);

        {
            try cg.pushBranch();
            defer cg.popBranch();
            for (branch_liveness.deaths[0]) |death| cg.processDeath(death.toRef());
            try cg.genBody(only_case.body);
        }
        return cg.finishAir(inst, .none, &.{});
    }

    const branch_count = switch_br.cases_len + @intFromBool(!elide_unreachable_else); // if else branch is missing in safe modes, we trap when failing all conditions
    const explicit_case_count = switch_br.cases_len - @intFromBool(elide_unreachable_else);

    const has_address_items = switch_br.hasAddressItems(zcu);
    var min: ?Value = if (has_address_items) .zero_usize else null;
    var max: ?Value = min;
    var branching_size: u32 = 0; // single item +1, range +2

    if (!has_address_items) {
        var cases_it = switch_br.iterateCases();
        while (cases_it.next()) |case| {
            if (case.idx >= explicit_case_count) break;
            for (case.items) |item| {
                const val = Value.fromInterned(item.toInterned().?);
                if (min == null or val.compareHetero(.lt, min.?, zcu)) min = val;
                if (max == null or val.compareHetero(.gt, max.?, zcu)) max = val;
                branching_size += 1;
            }
            for (case.ranges) |range| {
                const low = Value.fromInterned(range[0].toInterned().?);
                if (min == null or low.compareHetero(.lt, min.?, zcu)) min = low;
                const high = Value.fromInterned(range[1].toInterned().?);
                if (max == null or high.compareHetero(.gt, max.?, zcu)) max = high;
                branching_size += 2;
            }
        }
    }

    var min_space: Value.BigIntSpace = undefined;
    const min_bigint = min.?.toBigInt(&min_space, zcu);
    var max_space: Value.BigIntSpace = undefined;
    const max_bigint = max.?.toBigInt(&max_space, zcu);
    const limbs = try cg.gpa.alloc(
        std.math.big.Limb,
        @max(min_bigint.limbs.len, max_bigint.limbs.len) + 1,
    );
    defer cg.gpa.free(limbs);

    const width_maybe: ?u32 = width: {
        if (has_address_items) break :width null;
        var width_bigint: std.math.big.int.Mutable = .{ .limbs = limbs, .positive = undefined, .len = undefined };
        width_bigint.sub(max_bigint, min_bigint);
        width_bigint.addScalar(width_bigint.toConst(), 1);
        break :width width_bigint.toConst().toInt(u32) catch null;
    };

    for (0..branch_count) |_| {
        try cg.startBlock(.block, .empty);
    }

    // Heuristic on deciding when to use .br_table instead of .br_if jump table
    // 1. Differences between lowest and highest values should fit into u32
    // 2. .br_table should be applied for "dense" switch, we test it by checking .br_if jumps will need more instructions
    // 3. Do not use .br_table for tiny switches
    const use_br_table = cond: {
        const width = width_maybe orelse break :cond false;
        if (width > 2 * branching_size) break :cond false;
        if (width < 2 or branch_count < 2) break :cond false;
        break :cond true;
    };

    const int_ty: IntType = .fromType(cg, target_ty);
    const target = try cg.clearPadding(target_ty, operand);

    if (use_br_table) {
        const width = width_maybe.?;

        if (int_ty.bits > 32) {
            _ = try cg.intCmp(int_ty, .lt, target, try cg.resolveValue(min.?));
            try cg.addLabel(.br_if, branch_count - 1);
            _ = try cg.intCmp(int_ty, .gt, target, try cg.resolveValue(max.?));
            try cg.addLabel(.br_if, branch_count - 1);
        }

        const br_value_original = try cg.intSub(int_ty, target, try cg.resolveValue(min.?));
        _ = try cg.intCast(.u32, int_ty, br_value_original);

        const jump_table: Mir.JumpTable = .{ .length = width + 1 };
        const table_extra_index = try cg.addExtra(jump_table);
        try cg.addInst(.{ .tag = .br_table, .data = .{ .payload = table_extra_index } });

        const branch_list = try cg.mir_extra.addManyAsSlice(cg.gpa, width + 1);
        @memset(branch_list, branch_count - 1);

        var cases_it = switch_br.iterateCases();
        while (cases_it.next()) |case| {
            if (case.idx >= explicit_case_count) break;
            for (case.items) |item| {
                const val = Value.fromInterned(item.toInterned().?);
                var val_space: Value.BigIntSpace = undefined;
                const val_bigint = val.toBigInt(&val_space, zcu);
                var index_bigint: std.math.big.int.Mutable = .{ .limbs = limbs, .positive = undefined, .len = undefined };
                index_bigint.sub(val_bigint, min_bigint);
                branch_list[index_bigint.toConst().toInt(u32) catch unreachable] = case.idx;
            }
            for (case.ranges) |range| {
                var low_space: Value.BigIntSpace = undefined;
                const low_bigint = Value.fromInterned(range[0].toInterned().?).toBigInt(&low_space, zcu);
                var high_space: Value.BigIntSpace = undefined;
                const high_bigint = Value.fromInterned(range[1].toInterned().?).toBigInt(&high_space, zcu);
                var index_bigint: std.math.big.int.Mutable = .{ .limbs = limbs, .positive = undefined, .len = undefined };
                index_bigint.sub(low_bigint, min_bigint);
                const start = index_bigint.toConst().toInt(u32) catch unreachable;
                index_bigint.sub(high_bigint, min_bigint);
                const end = (index_bigint.toConst().toInt(u32) catch unreachable) + 1;
                @memset(branch_list[start..end], case.idx);
            }
        }
    } else {
        var cases_it = switch_br.iterateCases();
        while (cases_it.next()) |case| {
            if (case.idx >= explicit_case_count) break;
            for (case.items) |ref| {
                const val = try cg.resolveInst(ref);
                _ = try cg.intCmp(int_ty, .eq, target, val);
                try cg.addLabel(.br_if, case.idx); // item match found
            }
            for (case.ranges) |range| {
                const low = try cg.resolveInst(range[0]);
                const high = try cg.resolveInst(range[1]);

                const gte = try cg.intCmp(int_ty, .gte, target, low);
                const lte = try cg.intCmp(int_ty, .lte, target, high);
                _ = try cg.intAnd(.u32, gte, lte);
                try cg.addLabel(.br_if, case.idx); // range match found
            }
        }
        try cg.addLabel(.br, branch_count - 1);
    }

    if (operand_dies) cg.processDeath(switch_br.operand);
    owned_target.free(cg);

    const reclaim_stack = cg.canReclaimBranchStack();
    const entry_stack_size = cg.stack_size;
    var max_stack_size = entry_stack_size;

    var cases_it = switch_br.iterateCases();
    while (cases_it.next()) |case| {
        try cg.endBlock();

        if (reclaim_stack) cg.stack_size = entry_stack_size;
        {
            try cg.pushBranch();
            defer cg.popBranch();
            for (branch_liveness.deaths[case.idx]) |death| cg.processDeath(death.toRef());
            try cg.genBody(case.body);
        }
        if (reclaim_stack) max_stack_size = @max(max_stack_size, cg.stack_size);
    }

    if (!elide_unreachable_else) {
        try cg.endBlock();
        if (has_else_body) {
            if (reclaim_stack) cg.stack_size = entry_stack_size;
            {
                try cg.pushBranch();
                defer cg.popBranch();
                for (branch_liveness.deaths[branch_liveness.deaths.len - 1]) |death| cg.processDeath(death.toRef());
                try cg.genBody(else_body);
            }
            if (reclaim_stack) max_stack_size = @max(max_stack_size, cg.stack_size);
        } else {
            try cg.addTag(.@"unreachable");
        }
    }
    if (reclaim_stack) cg.stack_size = max_stack_size;

    if (is_dispatch_loop) {
        try cg.endBlock(); // dispatch loop end
        try cg.addTag(.@"unreachable");
    }

    return cg.finishAir(inst, .none, &.{});
}

fn airSwitchDispatch(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const br = cg.air.instructions.items(.data)[@backingInt(inst)].br;
    const switch_loop = cg.blocks.get(br.block_inst).?;

    const operand = try cg.resolveInst(br.operand);
    try cg.emitWValue(operand);
    try cg.addLocal(.local_set, switch_loop.value.local);

    const idx: u32 = cg.block_depth - switch_loop.label;
    try cg.addLabel(.br, idx);

    return cg.finishAir(inst, .none, &.{br.operand});
}

fn airIsErr(cg: *CodeGen, inst: Air.Inst.Index, opcode: std.wasm.Opcode, op_kind: enum { value, ptr }) InnerError!void {
    const zcu = cg.pt.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);
    const err_union_ty = switch (op_kind) {
        .value => cg.typeOf(un_op),
        .ptr => cg.typeOf(un_op).childType(zcu),
    };
    const pl_ty = err_union_ty.errorUnionPayload(zcu);

    const result: WValue = result: {
        if (err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
            switch (opcode) {
                .i32_ne => break :result .{ .imm32 = 0 },
                .i32_eq => break :result .{ .imm32 = 1 },
                else => unreachable,
            }
        }

        if (op_kind == .value and operand == .promoted and cg.promoted_slots.items[operand.promoted.slot].is_split_eu) {
            const err_field = cg.promotedSlotFields(operand.promoted.slot)[1];
            try cg.addLocal(.local_get, err_field.local);
        } else if (op_kind == .ptr or pl_ty.hasRuntimeBits(zcu)) {
            _ = try cg.load(operand, .anyerror, .{
                .offset = errUnionErrorOffset(pl_ty, zcu),
                .alignment = Type.anyerror.abiAlignment(zcu),
            });
        } else {
            try cg.emitWValue(operand);
        }

        // Compare the error value with '0'
        try cg.addImm32(0);
        try cg.addTag(Mir.Inst.Tag.fromOpcode(opcode));
        break :result .stack;
    };
    return cg.finishAir(inst, result, &.{un_op});
}

/// E!T -> T op_is_ptr == false
/// *(E!T) -> *T op_is_prt == true
fn airUnwrapErrUnionPayload(cg: *CodeGen, inst: Air.Inst.Index, op_is_ptr: bool) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const op_ty = cg.typeOf(ty_op.operand);
    const eu_ty = if (op_is_ptr) op_ty.childType(zcu) else op_ty;
    const payload_ty = eu_ty.errorUnionPayload(zcu);

    const result: WValue = result: {
        if (!payload_ty.hasRuntimeBits(zcu)) {
            if (op_is_ptr) {
                break :result operand;
            } else {
                break :result .none;
            }
        }

        if (!op_is_ptr and operand == .promoted and cg.promoted_slots.items[operand.promoted.slot].is_split_eu) {
            const ptr_field = cg.promotedSlotFields(operand.promoted.slot)[0];
            try cg.addLocal(.local_get, ptr_field.local);
            break :result .stack;
        }

        const pl_offset = errUnionPayloadOffset(payload_ty, zcu);
        if (op_is_ptr) {
            break :result try cg.offsetPointer(operand, pl_offset);
        } else if (isByRef(payload_ty, zcu, cg.target)) {
            break :result try cg.byRefPart(operand, pl_offset, payload_ty);
        } else {
            assert(isByRef(eu_ty, zcu, cg.target));
            break :result try cg.load(operand, payload_ty, .{ .offset = pl_offset });
        }
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

/// E!T -> E op_is_ptr == false
/// *(E!T) -> E op_is_ptr == true
/// NOTE: op_is_ptr will not change return type
fn airUnwrapErrUnionError(cg: *CodeGen, inst: Air.Inst.Index, op_is_ptr: bool) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const op_ty = cg.typeOf(ty_op.operand);
    const eu_ty = if (op_is_ptr) op_ty.childType(zcu) else op_ty;
    const payload_ty = eu_ty.errorUnionPayload(zcu);

    const result: WValue = result: {
        if (eu_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
            break :result .{ .imm32 = 0 };
        }

        if (!op_is_ptr and operand == .promoted and cg.promoted_slots.items[operand.promoted.slot].is_split_eu) {
            const err_field = cg.promotedSlotFields(operand.promoted.slot)[1];
            try cg.addLocal(.local_get, err_field.local);
            break :result .stack;
        }

        const err_offset: u32 = @intCast(errUnionErrorOffset(payload_ty, zcu));
        if (op_is_ptr or isByRef(eu_ty, zcu, cg.target)) {
            break :result try cg.load(operand, .anyerror, .{ .offset = err_offset });
        } else {
            assert(!payload_ty.hasRuntimeBits(zcu));
            break :result operand;
        }
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airWrapErrUnionPayload(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const err_ty = cg.typeOfIndex(inst);

    const pl_ty = cg.typeOf(ty_op.operand);
    const result = result: {
        if (!pl_ty.hasRuntimeBits(zcu)) {
            break :result operand;
        }

        const pl_offset = errUnionPayloadOffset(pl_ty, zcu);
        const err_val_offset = errUnionErrorOffset(pl_ty, zcu);
        if (try cg.claimPromotedSlot(inst, err_ty)) |promoted| {
            if (cg.promoted_slots.items[promoted.promoted.slot].is_split_eu) {
                const fields = cg.promotedSlotFields(promoted.promoted.slot);
                if (fields[0].is_read) {
                    try cg.emitWValue(operand);
                    try cg.addLocal(.local_set, fields[0].local);
                }
                if (fields[1].is_read) {
                    try cg.addImm32(0);
                    try cg.addLocal(.local_set, fields[1].local);
                }
                break :result promoted;
            }
            try cg.store(promoted, operand, pl_ty, .{ .offset = pl_offset });
            try cg.store(promoted, .{ .imm32 = 0 }, .anyerror, .{
                .offset = err_val_offset,
                .alignment = Type.anyerror.abiAlignment(zcu),
            });
            break :result promoted;
        }
        if (!cg.promoted_insts.contains(inst) and
            isByRef(pl_ty, zcu, cg.target) and
            operand == .stack_offset and
            pl_offset == 0 and
            cg.liveness.operandDies(inst, 0) and
            cg.isOwnedRvalueStackSlot(ty_op.operand) and
            operand.stack_offset.value + pl_ty.abiSize(zcu) == cg.stack_size and
            err_ty.abiAlignment(zcu).check(operand.stack_offset.value))
        {
            const total_size: u32 = @intCast(err_ty.abiSize(zcu));
            cg.stack_alignment = cg.stack_alignment.max(err_ty.abiAlignment(zcu));
            cg.stack_size = @intCast(operand.stack_offset.value + total_size);
            try cg.store(operand, .{ .imm32 = 0 }, .anyerror, .{
                .offset = err_val_offset,
                .alignment = Type.anyerror.abiAlignment(zcu),
            });
            break :result operand;
        }

        const err_union = try cg.allocStack(err_ty);
        try cg.store(err_union, operand, pl_ty, .{ .offset = pl_offset });

        // ensure we also write '0' to the error part, so any present stack value gets overwritten by it.
        try cg.store(err_union, .{ .imm32 = 0 }, .anyerror, .{
            .offset = err_val_offset,
            .alignment = Type.anyerror.abiAlignment(zcu),
        });
        break :result err_union;
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airWrapErrUnionErr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const err_ty = ty_op.ty;
    const pl_ty = err_ty.errorUnionPayload(zcu);

    const result = result: {
        if (!pl_ty.hasRuntimeBits(zcu)) {
            break :result operand;
        }

        const err_union = try cg.allocStack(err_ty);
        if (err_union == .promoted and cg.promoted_slots.items[err_union.promoted.slot].is_split_eu) {
            const fields = cg.promotedSlotFields(err_union.promoted.slot);
            if (fields[0].is_read) {
                try cg.emitWValue(cg.usizeImm(0));
                try cg.addLocal(.local_set, fields[0].local);
            }
            if (fields[1].is_read) {
                try cg.emitWValue(operand);
                try cg.addLocal(.local_set, fields[1].local);
            }
            break :result err_union;
        }
        // store error value
        const err_off = errUnionErrorOffset(pl_ty, zcu);
        try cg.store(err_union, operand, .anyerror, .{ .offset = err_off });

        if (cg.wantSafety()) {
            // write 'undefined' to the payload
            const payload_ptr = try cg.offsetPointer(err_union, errUnionPayloadOffset(pl_ty, zcu));
            const len = @as(u32, @intCast(err_ty.errorUnionPayload(zcu).abiSize(zcu)));
            try cg.memset(Type.u8, payload_ptr, cg.usizeImm(len), .{ .imm32 = 0xaa });
        } else if (err_union == .promoted) {
            // Define read payload locals on the cold error path so reused locals do not
            // appear live-in to enclosing loops in Optimizer/Cranelift backward liveness.
            for (cg.promotedSlotFields(err_union.promoted.slot)) |f| {
                if (!f.is_read or f.offset == err_off) continue;
                try cg.emitWValue(try cg.emitBytePatternForLeaf(f.ty, 0));
                try cg.addLocal(.local_set, f.local);
            }
        }

        break :result err_union;
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

const OpKind = enum { value, ptr };

fn airIsNull(cg: *CodeGen, inst: Air.Inst.Index, opcode: std.wasm.Opcode, op_kind: OpKind) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);

    const op_ty = cg.typeOf(un_op);
    const result = try cg.isNull(operand, op_ty, opcode, op_kind);
    return cg.finishAir(inst, result, &.{un_op});
}

/// For a given type and operand, checks if it's considered `null`.
/// NOTE: Leaves the result on the stack
fn isNull(cg: *CodeGen, operand: WValue, op_ty: Type, opcode: std.wasm.Opcode, op_kind: OpKind) InnerError!WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const optional_ty = switch (op_kind) {
        .value => op_ty,
        .ptr => op_ty.childType(zcu),
    };
    const payload_ty = optional_ty.optionalChild(zcu);
    var is_ptr_width = false;
    if (!optional_ty.optionalReprIsPayload(zcu)) {
        // When payload is zero-bits, we can treat operand as a value, rather than
        // a pointer to the stack value
        if (op_kind == .ptr or payload_ty.hasRuntimeBits(zcu)) {
            const offset = std.math.cast(u32, payload_ty.abiSize(zcu)) orelse {
                return cg.fail("Optional type {f} too big to fit into stack frame", .{optional_ty.fmt(zcu)});
            };
            _ = try cg.load(operand, .u8, .{ .offset = offset, .alignment = .@"1" });
        } else {
            try cg.emitWValue(operand);
        }
    } else if (payload_ty.isSlice(zcu)) {
        is_ptr_width = true;
        _ = try cg.load(operand, .usize, .{});
    } else if (payload_ty.zigTypeTag(zcu) == .error_set) {
        if (op_kind == .ptr) {
            _ = try cg.load(operand, .anyerror, .{ .alignment = Type.anyerror.abiAlignment(zcu) });
        } else {
            try cg.emitWValue(operand);
        }
    } else {
        is_ptr_width = true;
        if (op_kind == .ptr) {
            _ = try cg.load(operand, .usize, .{});
        } else {
            try cg.emitWValue(operand);
        }
    }

    // Compare the null value with '0'
    if (is_ptr_width and cg.ptr_size == .wasm64) {
        try cg.addImm64(0);
        try cg.addTag(switch (opcode) {
            .i32_eq => .i64_eq,
            .i32_ne => .i64_ne,
            else => unreachable,
        });
    } else {
        try cg.addImm32(0);
        try cg.addTag(Mir.Inst.Tag.fromOpcode(opcode));
    }

    return .stack;
}

fn airOptionalPayload(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const opt_ty = cg.typeOf(ty_op.operand);
    const payload_ty = cg.typeOfIndex(inst);
    if (!payload_ty.hasRuntimeBits(zcu)) {
        return cg.finishAir(inst, .none, &.{ty_op.operand});
    }

    const result = result: {
        const operand = try cg.resolveInst(ty_op.operand);
        if (opt_ty.optionalReprIsPayload(zcu)) break :result operand;

        if (isByRef(payload_ty, zcu, cg.target)) {
            break :result try cg.byRefPart(operand, 0, payload_ty);
        }

        break :result try cg.load(operand, payload_ty, .{});
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airOptionalPayloadPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    const opt_ty = cg.typeOf(ty_op.operand).childType(zcu);

    const result = result: {
        const payload_ty = opt_ty.optionalChild(zcu);
        if (!payload_ty.hasRuntimeBits(zcu) or opt_ty.optionalReprIsPayload(zcu)) {
            break :result operand;
        }

        break :result operand;
    };
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airOptionalPayloadPtrSet(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    const opt_ty = cg.typeOf(ty_op.operand).childType(zcu);
    const payload_ty = opt_ty.optionalChild(zcu);

    if (opt_ty.optionalReprIsPayload(zcu)) {
        return cg.finishAir(inst, operand, &.{ty_op.operand});
    }

    const offset = std.math.cast(u32, payload_ty.abiSize(zcu)) orelse {
        return cg.fail("Optional type {f} too big to fit into stack frame", .{opt_ty.fmt(zcu)});
    };

    try cg.store(operand, .{ .imm32 = 1 }, .u8, .{ .offset = offset, .alignment = .@"1" });

    return cg.finishAir(inst, operand, &.{ty_op.operand});
}

fn isOwnedRvalueStackSlot(cg: *const CodeGen, ref: Air.Inst.Ref) bool {
    const idx = ref.toIndex() orelse return false;
    if (cg.promoted_insts.contains(idx)) return false;
    return switch (cg.air.instructions.items(.tag)[@backingInt(idx)]) {
        .aggregate_init,
        .call,
        .call_always_tail,
        .call_never_tail,
        .call_never_inline,
        => true,
        .load => !cg.elided_readonly_loads.contains(idx),
        .union_init => blk: {
            const ty_pl = cg.air.instructions.items(.data)[@backingInt(idx)].ty_pl;
            const extra = cg.air.extraData(Air.UnionInit, ty_pl.payload).data;
            if (cg.values.get(ref)) |union_wv| {
                if (cg.values.get(extra.init)) |init_wv| {
                    if (union_wv == .stack_offset and init_wv == .stack_offset and
                        union_wv.stack_offset.value == init_wv.stack_offset.value)
                    {
                        break :blk cg.isOwnedRvalueStackSlot(extra.init);
                    }
                }
            }
            break :blk true;
        },
        .wrap_optional, .wrap_errunion_payload => blk: {
            const operand = cg.air.instructions.items(.data)[@backingInt(idx)].ty_op.operand;
            if (cg.values.get(ref)) |wrap_wv| {
                if (cg.values.get(operand)) |op_wv| {
                    if (wrap_wv == .stack_offset and op_wv == .stack_offset and
                        wrap_wv.stack_offset.value == op_wv.stack_offset.value)
                    {
                        break :blk cg.isOwnedRvalueStackSlot(operand);
                    }
                }
            }
            break :blk true;
        },
        else => false,
    };
}

fn airWrapOptional(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const payload_ty = cg.typeOf(ty_op.operand);
    const pt = cg.pt;
    const zcu = pt.zcu;

    const result: WValue = result: {
        if (!payload_ty.hasRuntimeBits(zcu)) {
            break :result .{ .imm32 = 1 };
        }

        const operand = try cg.resolveInst(ty_op.operand);
        const op_ty = cg.typeOfIndex(inst);
        if (op_ty.optionalReprIsPayload(zcu)) {
            break :result operand;
        }
        const offset = std.math.cast(u32, payload_ty.abiSize(zcu)) orelse {
            return cg.fail("Optional type {f} too big to fit into stack frame", .{op_ty.fmt(zcu)});
        };

        if (!cg.promoted_insts.contains(inst) and isByRef(payload_ty, zcu, cg.target) and operand != .promoted) {
            if (ty_op.operand.toIndex()) |op_idx| {
                const tags = cg.air.instructions.items(.tag);
                const datas = cg.air.instructions.items(.data);
                if (tags[@backingInt(op_idx)] == .optional_payload) {
                    const src_opt_ref = datas[@backingInt(op_idx)].ty_op.operand;
                    const src_opt_ty = cg.typeOf(src_opt_ref);
                    if (!src_opt_ty.optionalReprIsPayload(zcu) and
                        src_opt_ty.abiSize(zcu) == op_ty.abiSize(zcu) and
                        src_opt_ty.abiAlignment(zcu).compare(.gte, op_ty.abiAlignment(zcu)))
                    {
                        const can_alias = if (src_opt_ref.toIndex()) |src_opt_idx|
                            cg.elided_readonly_loads.contains(src_opt_idx) or
                                (operand == .stack_offset and cg.liveness.operandDies(inst, 0) and
                                    cg.isOwnedRvalueStackSlot(src_opt_ref))
                        else
                            false;
                        if (can_alias) {
                            break :result operand;
                        }
                    }
                }
            }
            if (operand == .stack_offset and
                cg.liveness.operandDies(inst, 0) and
                cg.isOwnedRvalueStackSlot(ty_op.operand) and
                operand.stack_offset.value + offset == cg.stack_size and
                op_ty.abiAlignment(zcu).check(operand.stack_offset.value))
            {
                const total_size: u32 = @intCast(op_ty.abiSize(zcu));
                cg.stack_alignment = cg.stack_alignment.max(op_ty.abiAlignment(zcu));
                cg.stack_size = @intCast(operand.stack_offset.value + total_size);
                try cg.store(operand, .{ .imm32 = 1 }, .u8, .{ .offset = offset, .alignment = .@"1" });
                break :result operand;
            }
        }

        // Create optional type, set the non-null bit, and store the operand inside the optional type
        const result_ptr = try cg.allocStack(op_ty);
        try cg.store(result_ptr, .{ .imm32 = 1 }, .u8, .{ .offset = offset, .alignment = .@"1" });

        try cg.store(result_ptr, operand, payload_ty, .{});
        break :result result_ptr;
    };

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airSlice(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;

    const lhs = try cg.resolveInst(bin_op.lhs);
    const rhs = try cg.resolveInst(bin_op.rhs);
    const slice_ty = cg.typeOfIndex(inst);

    const slice = try cg.allocStack(slice_ty);
    try cg.store(slice, lhs, .usize, .{});
    try cg.store(slice, rhs, .usize, .{ .offset = cg.ptrSize() });

    return cg.finishAir(inst, slice, &.{ bin_op.lhs, bin_op.rhs });
}

fn airSliceLen(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    return cg.finishAir(inst, try cg.sliceLen(operand), &.{ty_op.operand});
}

fn airSliceElemVal(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const slice_ty = cg.typeOf(bin_op.lhs);
    const slice = try cg.resolveInst(bin_op.lhs);
    const index = try cg.resolveInst(bin_op.rhs);
    const elem_ty = slice_ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    // load pointer onto stack
    _ = try cg.load(slice, .usize, .{});

    // calculate index into slice
    try cg.emitScaledPointerOffset(index, elem_size, .add);

    const elem_result = if (cg.elided_readonly_loads.contains(inst) and !loadNeedsWrap(elem_ty, zcu))
        try WValue.toLocal(.stack, cg, .usize)
    else
        try cg.load(.stack, elem_ty, .{});

    return cg.finishAir(inst, elem_result, &.{ bin_op.lhs, bin_op.rhs });
}

fn airSliceElemPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;

    const elem_ty = ty_pl.ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    const slice = try cg.resolveInst(bin_op.lhs);
    const index = try cg.resolveInst(bin_op.rhs);

    _ = try cg.load(slice, .usize, .{});

    // calculate index into slice
    try cg.emitScaledPointerOffset(index, elem_size, .add);

    return cg.finishAir(inst, .stack, &.{ bin_op.lhs, bin_op.rhs });
}

fn airSlicePtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    return cg.finishAir(inst, try cg.slicePtr(operand), &.{ty_op.operand});
}

fn slicePtr(cg: *CodeGen, operand: WValue) InnerError!WValue {
    const ptr = try cg.load(operand, .usize, .{});
    return ptr.toLocal(cg, Type.usize);
}

fn sliceLen(cg: *CodeGen, operand: WValue) InnerError!WValue {
    const len = try cg.load(operand, .usize, .{ .offset = cg.ptrSize() });
    return len.toLocal(cg, Type.usize);
}

fn airArrayToSlice(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const array_ty = cg.typeOf(ty_op.operand).childType(zcu);
    const slice_ty = ty_op.ty;

    // create a slice on the stack
    const slice_local = try cg.allocStack(slice_ty);

    try cg.store(slice_local, operand, .usize, .{});

    // store the length of the array in the slice
    const array_len = array_ty.arrayLen(zcu);
    try cg.store(slice_local, cg.usizeImm(array_len), .usize, .{ .offset = cg.ptrSize() });

    return cg.finishAir(inst, slice_local, &.{ty_op.operand});
}

fn airPtrElemVal(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const ptr_ty = cg.typeOf(bin_op.lhs);
    const ptr = try cg.resolveInst(bin_op.lhs);
    const index = try cg.resolveInst(bin_op.rhs);
    const elem_ty = ptr_ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    if (!ptr_ty.isSlice(zcu) and ptr == .promoted) {
        const idx: u64 = switch (index) {
            .imm32 => |v| v,
            .imm64 => |v| v,
            else => unreachable,
        };
        const elem_result = try cg.load(ptr, elem_ty, .{ .offset = idx * elem_size });
        return cg.finishAir(inst, elem_result, &.{ bin_op.lhs, bin_op.rhs });
    }

    // load pointer onto the stack
    if (ptr_ty.isSlice(zcu)) {
        _ = try cg.load(ptr, .usize, .{});
    } else {
        try cg.emitWValue(ptr);
    }

    // calculate index into slice
    try cg.emitScaledPointerOffset(index, elem_size, .add);

    const elem_result = if (cg.elided_readonly_loads.contains(inst) and !loadNeedsWrap(elem_ty, zcu))
        try WValue.toLocal(.stack, cg, .usize)
    else
        try cg.load(.stack, elem_ty, .{});

    return cg.finishAir(inst, elem_result, &.{ bin_op.lhs, bin_op.rhs });
}

fn airPtrElemPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;

    const ptr_ty = cg.typeOf(bin_op.lhs);
    const elem_ty = ty_pl.ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    const ptr = try cg.resolveInst(bin_op.lhs);
    const index = try cg.resolveInst(bin_op.rhs);

    if (!ptr_ty.isSlice(zcu) and ptr == .promoted) {
        const idx: u64 = switch (index) {
            .imm32 => |v| v,
            .imm64 => |v| v,
            else => unreachable,
        };
        const elem_ptr = try cg.offsetPointer(ptr, idx * elem_size);
        return cg.finishAir(inst, elem_ptr, &.{ bin_op.lhs, bin_op.rhs });
    }

    // load pointer onto the stack
    if (ptr_ty.isSlice(zcu)) {
        _ = try cg.load(ptr, .usize, .{});
    } else {
        try cg.emitWValue(ptr);
    }

    // calculate index into ptr
    try cg.emitScaledPointerOffset(index, elem_size, .add);

    return cg.finishAir(inst, .stack, &.{ bin_op.lhs, bin_op.rhs });
}

fn airPtrBinOp(cg: *CodeGen, inst: Air.Inst.Index, op: PointerOffsetOp) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;

    const ptr = try cg.resolveInst(bin_op.lhs);
    const offset = try cg.resolveInst(bin_op.rhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const pointee_ty = switch (ptr_ty.ptrSize(zcu)) {
        .one => ptr_ty.childType(zcu).childType(zcu), // ptr to array, so get array element type
        else => ptr_ty.childType(zcu),
    };

    try cg.emitWValue(ptr);
    try cg.emitScaledPointerOffset(offset, pointee_ty.abiSize(zcu), op);

    return cg.finishAir(inst, .stack, &.{ bin_op.lhs, bin_op.rhs });
}

fn airMemset(cg: *CodeGen, inst: Air.Inst.Index, safety: bool) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const rhs_is_undef = bin_op.rhs == .undef or
        if (bin_op.rhs.toInterned()) |ip_index| Value.fromInterned(ip_index).isUndef(zcu) else false;

    if (!safety and rhs_is_undef) {
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    const ptr = try cg.resolveInst(bin_op.lhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);

    const elem_ty = if (ptr_ty.ptrSize(zcu) == .one)
        ptr_ty.childType(zcu).childType(zcu)
    else
        ptr_ty.childType(zcu);

    var dst_ptr = try cg.sliceOrArrayPtr(ptr, ptr_ty);
    defer if (ptr_ty.isSlice(zcu)) dst_ptr.free(cg);
    var len = switch (ptr_ty.ptrSize(zcu)) {
        .slice => try cg.sliceLen(ptr),
        .one => cg.usizeImm(ptr_ty.childType(zcu).arrayLen(zcu)),
        .c, .many => unreachable,
    };
    defer len.free(cg);

    if (safety and rhs_is_undef) {
        const abi_size = elem_ty.abiSize(zcu);
        if (abi_size == 0) {
            return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
        }
        var byte_len: WValue = if (abi_size == 1)
            len
        else switch (len) {
            .imm32 => |n| cg.usizeImm(n * abi_size),
            .imm64 => |n| cg.usizeImm(n * abi_size),
            else => try (try cg.intMul(.fromType(cg, .usize), len, cg.usizeImm(abi_size))).toLocal(cg, .usize),
        };
        defer if (abi_size != 1 and byte_len == .local) byte_len.free(cg);
        try cg.memset(.u8, dst_ptr, byte_len, .{ .imm32 = 0xaa });
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    const value = try cg.resolveInst(bin_op.rhs);
    try cg.memset(elem_ty, dst_ptr, len, value);

    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

/// Sets a region of memory at `ptr` to the value of `value`
/// When the user has enabled the bulk_memory_opt feature, we lower
/// this to wasm's memset instruction. When the feature is not present,
/// we implement it manually.
fn memset(cg: *CodeGen, elem_ty: Type, ptr: WValue, raw_len: WValue, value: WValue) InnerError!void {
    const len: WValue = if (cg.ptr_size == .wasm64 and raw_len == .imm32)
        .{ .imm64 = raw_len.imm32 }
    else
        raw_len;
    const zcu = cg.pt.zcu;
    const abi_size = @as(u32, @intCast(elem_ty.abiSize(zcu)));
    const len_known_neq_0 = switch (len) {
        .imm32 => |imm| if (imm != 0) true else return,
        .imm64 => |imm| if (imm != 0) true else return,
        else => false,
    };
    if (ptr == .promoted) {
        const count: u32 = switch (len) {
            .imm32 => |imm| imm,
            .imm64 => |imm| @intCast(imm),
            else => unreachable,
        };
        if (elem_ty.toIntern() == .u8_type and value == .imm32) {
            const byte_len = count * abi_size;
            const byte_val: u8 = @truncate(value.imm32);
            const leaves = cg.promotedSlotFieldsInRange(ptr.promoted.slot, ptr.promoted.offset, byte_len);
            for (leaves) |f| {
                if (!f.is_read) continue;
                const leaf_wval = try cg.emitBytePatternForLeaf(f.ty, byte_val);
                try cg.emitWValue(leaf_wval);
                try cg.addLocal(.local_set, f.local);
            }
            return;
        }
        var val = if (isByRef(elem_ty, zcu, cg.target)) value else try value.toLocal(cg, elem_ty);
        defer if (value == .stack) val.free(cg);
        for (0..count) |i| {
            try cg.store(ptr, val, elem_ty, .{ .offset = @as(u64, @intCast(i)) * abi_size });
        }
        return;
    }
    // When bulk_memory_opt is enabled, we lower it to wasm's memset instruction.
    // If not, we lower it ourselves.
    // A promoted value lives in locals, so it goes through `store` below.
    if (cg.target.cpu.has(.wasm, .bulk_memory_opt) and abi_size == 1 and value != .promoted) {
        const len0_ok = cg.target.cpu.has(.wasm, .nontrapping_bulk_memory_len0);
        const emit_check = !(len0_ok or len_known_neq_0);

        if (emit_check) {
            try cg.startBlock(.block, .empty);

            // Even if `len` is zero, the spec requires an implementation to trap if `ptr + len` is
            // out of memory bounds. This can easily happen in Zig in a case such as:
            //
            // const ptr: [*]u8 = undefined;
            // var len: usize = runtime_zero();
            // @memset(ptr[0..len], 42);
            //
            // So explicitly avoid using `memory.fill` in the `len == 0` case. Lovely design.
            try cg.emitWValue(len);
            try cg.addTag(switch (cg.ptr_size) {
                .wasm32 => .i32_eqz,
                .wasm64 => .i64_eqz,
            });
            try cg.addLabel(.br_if, 0);
        }

        try cg.emitWValue(ptr);
        try cg.emitWValue(value);
        if (isByRef(elem_ty, zcu, cg.target)) {
            _ = try cg.load(.stack, .u8, .{});
        }
        try cg.emitWValue(len);
        try cg.addExtended(.memory_fill);

        if (emit_check) {
            try cg.endBlock();
        }

        return;
    }

    var owned_final_len: WValue = .none;
    defer owned_final_len.free(cg);
    const final_len: WValue = switch (len) {
        .imm32 => |val| .{ .imm32 = val * abi_size },
        .imm64 => |val| .{ .imm64 = val * abi_size },
        else => if (abi_size != 1) blk: {
            owned_final_len = try cg.allocLocal(Type.usize);
            try cg.emitWValue(len);
            switch (cg.ptr_size) {
                .wasm32 => {
                    try cg.emitWValue(.{ .imm32 = abi_size });
                    try cg.addTag(.i32_mul);
                },
                .wasm64 => {
                    try cg.emitWValue(.{ .imm64 = abi_size });
                    try cg.addTag(.i64_mul);
                },
            }
            try cg.addLocal(.local_set, owned_final_len.local);
            break :blk owned_final_len;
        } else len,
    };

    var end_ptr = try cg.allocLocal(Type.usize);
    defer end_ptr.free(cg);
    var new_ptr = try cg.allocLocal(Type.usize);
    defer new_ptr.free(cg);
    try cg.emitWValue(ptr);
    try cg.addLocal(.local_set, new_ptr.local);

    // get the loop conditional: if current pointer address equals final pointer's address
    try cg.emitWValue(ptr);
    try cg.emitWValue(final_len);
    switch (cg.ptr_size) {
        .wasm32 => try cg.addTag(.i32_add),
        .wasm64 => try cg.addTag(.i64_add),
    }
    try cg.addLocal(.local_set, end_ptr.local);

    // outer block to jump to when loop is done
    try cg.startBlock(.block, .empty);
    try cg.startBlock(.loop, .empty);

    // check for condition for loop end
    try cg.emitWValue(new_ptr);
    try cg.emitWValue(end_ptr);
    switch (cg.ptr_size) {
        .wasm32 => try cg.addTag(.i32_eq),
        .wasm64 => try cg.addTag(.i64_eq),
    }
    try cg.addLabel(.br_if, 1); // jump out of loop into outer block (finished)

    // store the value at the current position of the pointer
    try cg.store(new_ptr, value, elem_ty, .{});

    // move the pointer to the next element
    try cg.emitWValue(new_ptr);
    switch (cg.ptr_size) {
        .wasm32 => {
            try cg.emitWValue(.{ .imm32 = abi_size });
            try cg.addTag(.i32_add);
        },
        .wasm64 => {
            try cg.emitWValue(.{ .imm64 = abi_size });
            try cg.addTag(.i64_add);
        },
    }
    try cg.addLocal(.local_set, new_ptr.local);

    // end of loop
    try cg.addLabel(.br, 0); // jump to start of loop
    try cg.endBlock();
    try cg.endBlock();
}

fn airArrayElemVal(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const array_ty = cg.typeOf(bin_op.lhs);
    const array = try cg.resolveInst(bin_op.lhs);
    const index = try cg.resolveInst(bin_op.rhs);
    const elem_ty = array_ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    if (isByRef(array_ty, zcu, cg.target)) {
        if (array == .promoted) {
            const idx: u64 = switch (index) {
                .imm32 => |v| v,
                .imm64 => |v| v,
                else => unreachable,
            };
            const off = idx * elem_size;
            const result = if (isByRef(elem_ty, zcu, cg.target))
                try cg.offsetPointer(array, off)
            else
                try cg.load(array, elem_ty, .{ .offset = off });
            return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
        }
        try cg.emitWValue(array);
        try cg.emitScaledPointerOffset(index, elem_size, .add);
    } else {
        assert(array_ty.zigTypeTag(zcu) == .vector);

        switch (index) {
            inline .imm32, .imm64 => |lane| {
                const opcode: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
                    8 => if (elem_ty.isSignedInt(zcu)) .i8x16_extract_lane_s else .i8x16_extract_lane_u,
                    16 => if (elem_ty.isSignedInt(zcu)) .i16x8_extract_lane_s else .i16x8_extract_lane_u,
                    32 => if (elem_ty.isAnyFloat()) .f32x4_extract_lane else .i32x4_extract_lane,
                    64 => if (elem_ty.isAnyFloat()) .f64x2_extract_lane else .i64x2_extract_lane,
                    else => unreachable,
                };

                var operands = [_]u32{ @backingInt(opcode), @as(u8, @intCast(lane)) };

                try cg.emitWValue(array);

                const extra_index: u32 = @intCast(cg.mir_extra.items.len);
                try cg.mir_extra.appendSlice(cg.gpa, &operands);
                try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });

                return cg.finishAir(inst, .stack, &.{ bin_op.lhs, bin_op.rhs });
            },
            else => {
                var array_val = if (array == .stack) try array.toLocal(cg, array_ty) else array;
                defer if (array == .stack) array_val.free(cg);
                const stack_vec = try cg.allocStack(array_ty);
                try cg.store(stack_vec, array_val, array_ty, .{});

                // Is a non-unrolled vector (v128)
                try cg.emitWValue(stack_vec);
                try cg.emitScaledPointerOffset(index, elem_size, .add);
            },
        }
    }

    const result = if (isByRef(elem_ty, zcu, cg.target))
        try cg.byRefPart(.stack, 0, elem_ty)
    else
        try cg.load(.stack, elem_ty, .{});
    return cg.finishAir(inst, result, &.{ bin_op.lhs, bin_op.rhs });
}

fn extractSimdLane(cg: *CodeGen, vec: WValue, vec_ty: Type, lane: u8) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    const opcode: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
        8 => if (elem_ty.isSignedInt(zcu)) .i8x16_extract_lane_s else .i8x16_extract_lane_u,
        16 => if (elem_ty.isSignedInt(zcu)) .i16x8_extract_lane_s else .i16x8_extract_lane_u,
        32 => if (elem_ty.isAnyFloat()) .f32x4_extract_lane else .i32x4_extract_lane,
        64 => if (elem_ty.isAnyFloat()) .f64x2_extract_lane else .i64x2_extract_lane,
        else => unreachable,
    };
    try cg.emitWValue(vec);
    try cg.addSimdLane(opcode, lane);
    return .stack;
}

fn replaceSimdLane(cg: *CodeGen, vec: WValue, elem: WValue, vec_ty: Type, lane: u8) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    const opcode: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
        8 => .i8x16_replace_lane,
        16 => .i16x8_replace_lane,
        32 => if (elem_ty.isAnyFloat()) .f32x4_replace_lane else .i32x4_replace_lane,
        64 => if (elem_ty.isAnyFloat()) .f64x2_replace_lane else .i64x2_replace_lane,
        else => unreachable,
    };
    var elem_val = if (vec != .stack and elem == .stack) try elem.toLocal(cg, elem_ty) else elem;
    defer if (vec != .stack and elem == .stack) elem_val.free(cg);
    try cg.emitWValue(vec);
    try cg.emitWValue(elem_val);
    try cg.addSimdLane(opcode, lane);
    return .stack;
}

fn loadVecElem(cg: *CodeGen, vec: WValue, vec_ty: Type, lane: usize) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    if (determineSimdStoreStrategy(vec_ty, zcu, cg.target) == .direct) {
        return cg.extractSimdLane(vec, vec_ty, @intCast(lane));
    }
    const off = lane * @as(usize, @intCast(elem_ty.abiSize(zcu)));
    if (isByRef(elem_ty, zcu, cg.target)) {
        return cg.offsetPointer(vec, off);
    }
    return cg.load(vec, elem_ty, .{ .offset = off });
}

fn emitBinSimd(cg: *CodeGen, ty: Type, lhs: WValue, rhs: WValue, opcode: std.wasm.SimdOpcode) InnerError!WValue {
    var rhs_val = if (lhs != .stack and rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
    defer if (lhs != .stack and rhs == .stack) rhs_val.free(cg);
    try cg.emitWValue(lhs);
    try cg.emitWValue(rhs_val);
    try cg.addSimd(opcode);
    return .stack;
}

fn emitUnSimd(cg: *CodeGen, operand: WValue, opcode: std.wasm.SimdOpcode) InnerError!WValue {
    try cg.emitWValue(operand);
    try cg.addSimd(opcode);
    return .stack;
}

fn emitFloatMinMaxSimd(
    cg: *CodeGen,
    ty: Type,
    lhs: WValue,
    rhs: WValue,
    cmp_op: std.wasm.SimdOpcode,
    ne_op: std.wasm.SimdOpcode,
    pminmax_op: std.wasm.SimdOpcode,
    relaxed_minmax_op: std.wasm.SimdOpcode,
    lhs_non_nan: bool,
    rhs_non_nan: bool,
) InnerError!WValue {
    if (lhs_non_nan and rhs_non_nan and cg.target.cpu.has(.wasm, .relaxed_simd)) {
        return cg.emitBinSimd(ty, lhs, rhs, relaxed_minmax_op);
    }
    if (lhs_non_nan) {
        return cg.emitBinSimd(ty, lhs, rhs, pminmax_op);
    }
    if (rhs_non_nan) {
        var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
        defer if (rhs == .stack) rhs_val.free(cg);
        var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
        defer if (lhs == .stack) lhs_val.free(cg);
        return cg.emitBinSimd(ty, rhs_val, lhs_val, pminmax_op);
    }

    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
    defer if (lhs == .stack) lhs_val.free(cg);

    try cg.emitWValue(lhs_val);
    try cg.emitWValue(rhs_val);
    try cg.emitWValue(lhs_val);
    try cg.emitWValue(rhs_val);
    try cg.addSimd(cmp_op);
    try cg.emitWValue(rhs_val);
    try cg.emitWValue(rhs_val);
    try cg.addSimd(ne_op);
    try cg.addSimd(.v128_or);
    try cg.addSimd(.v128_bitselect);
    return .stack;
}

fn tryEmitVecShiftSimd(
    cg: *CodeGen,
    tag: Air.Inst.Tag,
    ty: Type,
    rhs_ref: Air.Inst.Ref,
    lhs: WValue,
    rhs: WValue,
) InnerError!?WValue {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const elem_ty = ty.childType(zcu);
    const int_info = elem_ty.intInfo(zcu);
    const vec_len: usize = @intCast(ty.vectorLen(zcu));
    const rhs_ty = cg.typeOf(rhs_ref);

    var const_shift_amt: ?u32 = null;
    if (rhs_ref.toInterned()) |rhs_ip| {
        const rhs_val: Value = .fromInterned(rhs_ip);
        if (rhs_val.isUndef(zcu)) return null;
        const elem0 = try rhs_val.elemValue(pt, 0);
        if (elem0.isUndef(zcu)) return null;
        const amt0 = elem0.toUnsignedInt(zcu);
        for (1..vec_len) |lane| {
            const elem_i = try rhs_val.elemValue(pt, lane);
            if (elem_i.isUndef(zcu) or elem_i.toUnsignedInt(zcu) != amt0) return null;
        }
        const_shift_amt = @intCast(amt0);
    } else if (rhs_ref.toIndex()) |rhs_inst| {
        if (cg.air.instructions.items(.tag)[@backingInt(rhs_inst)] != .splat) return null;
    } else {
        return null;
    }

    const opcode: std.wasm.SimdOpcode = switch (tag) {
        .shl, .shl_exact => switch (int_info.bits) {
            8 => .i8x16_shl,
            16 => .i16x8_shl,
            32 => .i32x4_shl,
            64 => .i64x2_shl,
            else => unreachable,
        },
        .shr, .shr_exact => switch (int_info.bits) {
            8 => if (int_info.signedness == .signed) .i8x16_shr_s else .i8x16_shr_u,
            16 => if (int_info.signedness == .signed) .i16x8_shr_s else .i16x8_shr_u,
            32 => if (int_info.signedness == .signed) .i32x4_shr_s else .i32x4_shr_u,
            64 => if (int_info.signedness == .signed) .i64x2_shr_s else .i64x2_shr_u,
            else => unreachable,
        },
        else => unreachable,
    };

    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, rhs_ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    try cg.emitWValue(lhs);
    if (const_shift_amt) |amt| {
        try cg.addImm32(@bitCast(amt));
    } else {
        const shift_amt = try cg.loadVecElem(rhs_val, rhs_ty, 0);
        try cg.emitWValue(shift_amt);
    }
    try cg.addSimd(opcode);
    return .stack;
}

fn vecBinOp(
    cg: *CodeGen,
    tag: Air.Inst.Tag,
    ty: Type,
    lhs_ref: Air.Inst.Ref,
    rhs_ref: Air.Inst.Ref,
    lhs: WValue,
    rhs: WValue,
) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (!ty.hasRuntimeBits(zcu)) return .none;
    const elem_ty = ty.childType(zcu);

    if (determineSimdStoreStrategy(ty, zcu, cg.target) == .direct) {
        if (elem_ty.zigTypeTag(zcu) == .float) {
            switch (elem_ty.floatBits(cg.target)) {
                32 => switch (tag) {
                    .add, .add_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f32x4_add),
                    .sub, .sub_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f32x4_sub),
                    .mul, .mul_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f32x4_mul),
                    .div_float, .div_float_optimized, .div_exact, .div_exact_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f32x4_div),
                    .min => return cg.emitFloatMinMaxSimd(ty, lhs, rhs, .f32x4_lt, .f32x4_ne, .f32x4_pmin, .f32x4_relaxed_min, cg.isKnownNonNanFloat(lhs_ref), cg.isKnownNonNanFloat(rhs_ref)),
                    .max => return cg.emitFloatMinMaxSimd(ty, lhs, rhs, .f32x4_gt, .f32x4_ne, .f32x4_pmax, .f32x4_relaxed_max, cg.isKnownNonNanFloat(lhs_ref), cg.isKnownNonNanFloat(rhs_ref)),
                    else => {},
                },
                64 => switch (tag) {
                    .add, .add_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f64x2_add),
                    .sub, .sub_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f64x2_sub),
                    .mul, .mul_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f64x2_mul),
                    .div_float, .div_float_optimized, .div_exact, .div_exact_optimized => return cg.emitBinSimd(ty, lhs, rhs, .f64x2_div),
                    .min => return cg.emitFloatMinMaxSimd(ty, lhs, rhs, .f64x2_lt, .f64x2_ne, .f64x2_pmin, .f64x2_relaxed_min, cg.isKnownNonNanFloat(lhs_ref), cg.isKnownNonNanFloat(rhs_ref)),
                    .max => return cg.emitFloatMinMaxSimd(ty, lhs, rhs, .f64x2_gt, .f64x2_ne, .f64x2_pmax, .f64x2_relaxed_max, cg.isKnownNonNanFloat(lhs_ref), cg.isKnownNonNanFloat(rhs_ref)),
                    else => {},
                },
                else => {},
            }
        } else if (elem_ty.isAbiInt(zcu)) {
            const int_info = elem_ty.intInfo(zcu);
            const is_signed = int_info.signedness == .signed;
            switch (tag) {
                .add, .add_optimized, .add_wrap => return cg.emitBinSimd(ty, lhs, rhs, switch (int_info.bits) {
                    8 => .i8x16_add,
                    16 => .i16x8_add,
                    32 => .i32x4_add,
                    64 => .i64x2_add,
                    else => unreachable,
                }),
                .sub, .sub_optimized, .sub_wrap => return cg.emitBinSimd(ty, lhs, rhs, switch (int_info.bits) {
                    8 => .i8x16_sub,
                    16 => .i16x8_sub,
                    32 => .i32x4_sub,
                    64 => .i64x2_sub,
                    else => unreachable,
                }),
                .mul, .mul_optimized, .mul_wrap => switch (int_info.bits) {
                    8 => {
                        var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
                        defer if (rhs == .stack) rhs_val.free(cg);
                        var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
                        defer if (lhs == .stack) lhs_val.free(cg);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.addSimd(.i16x8_extmul_low_i8x16_u);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.addSimd(.i16x8_extmul_high_i8x16_u);
                        try cg.addSimdShuffle(.{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30 });
                        return .stack;
                    },
                    16 => return cg.emitBinSimd(ty, lhs, rhs, .i16x8_mul),
                    32 => return cg.emitBinSimd(ty, lhs, rhs, .i32x4_mul),
                    64 => return cg.emitBinSimd(ty, lhs, rhs, .i64x2_mul),
                    else => unreachable,
                },
                .add_sat => switch (int_info.bits) {
                    8 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i8x16_add_sat_s else .i8x16_add_sat_u),
                    16 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i16x8_add_sat_s else .i16x8_add_sat_u),
                    else => {},
                },
                .sub_sat => switch (int_info.bits) {
                    8 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i8x16_sub_sat_s else .i8x16_sub_sat_u),
                    16 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i16x8_sub_sat_s else .i16x8_sub_sat_u),
                    else => {},
                },
                .min => switch (int_info.bits) {
                    8 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i8x16_min_s else .i8x16_min_u),
                    16 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i16x8_min_s else .i16x8_min_u),
                    32 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i32x4_min_s else .i32x4_min_u),
                    64 => if (is_signed) {
                        var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
                        defer if (rhs == .stack) rhs_val.free(cg);
                        var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
                        defer if (lhs == .stack) lhs_val.free(cg);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.addSimd(.i64x2_lt_s);
                        try cg.addSimd(.v128_bitselect);
                        return .stack;
                    },
                    else => unreachable,
                },
                .max => switch (int_info.bits) {
                    8 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i8x16_max_s else .i8x16_max_u),
                    16 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i16x8_max_s else .i16x8_max_u),
                    32 => return cg.emitBinSimd(ty, lhs, rhs, if (is_signed) .i32x4_max_s else .i32x4_max_u),
                    64 => if (is_signed) {
                        var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
                        defer if (rhs == .stack) rhs_val.free(cg);
                        var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
                        defer if (lhs == .stack) lhs_val.free(cg);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.emitWValue(lhs_val);
                        try cg.emitWValue(rhs_val);
                        try cg.addSimd(.i64x2_gt_s);
                        try cg.addSimd(.v128_bitselect);
                        return .stack;
                    },
                    else => unreachable,
                },
                .bit_and => return cg.emitBinSimd(ty, lhs, rhs, .v128_and),
                .bit_or => return cg.emitBinSimd(ty, lhs, rhs, .v128_or),
                .xor => return cg.emitBinSimd(ty, lhs, rhs, .v128_xor),
                .shl, .shl_exact, .shr, .shr_exact => {
                    if (try cg.tryEmitVecShiftSimd(tag, ty, rhs_ref, lhs, rhs)) |res| return res;
                },
                else => {},
            }
        }
    }

    return cg.scalarizeVecBinOp(tag, ty, lhs_ref, rhs_ref, lhs, rhs);
}

fn scalarizeVecBinOp(
    cg: *CodeGen,
    tag: Air.Inst.Tag,
    ty: Type,
    lhs_ref: Air.Inst.Ref,
    rhs_ref: Air.Inst.Ref,
    lhs: WValue,
    rhs: WValue,
) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const lhs_ty = cg.typeOf(lhs_ref);
    const rhs_ty = cg.typeOf(rhs_ref);
    const elem_ty = ty.childType(zcu);
    const lhs_elem_ty = lhs_ty.childType(zcu);
    const rhs_elem_ty = rhs_ty.childType(zcu);
    const vec_len: usize = @intCast(ty.vectorLen(zcu));

    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, rhs_ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, lhs_ty) else lhs;
    defer if (lhs == .stack) lhs_val.free(cg);

    const is_direct = determineSimdStoreStrategy(ty, zcu, cg.target) == .direct;
    var vec_local: WValue = if (is_direct) try cg.allocLocal(ty) else .none;
    defer if (is_direct) vec_local.free(cg);
    const res_alloc: WValue = if (!is_direct) try cg.allocStack(ty) else .none;
    const elem_size: usize = @intCast(elem_ty.abiSize(zcu));

    for (0..vec_len) |lane| {
        const lhs_elem = try cg.loadVecElem(lhs_val, lhs_ty, lane);
        var lhs_elem_val = if (lhs_elem == .stack) try lhs_elem.toLocal(cg, lhs_elem_ty) else lhs_elem;
        defer if (lhs_elem == .stack) lhs_elem_val.free(cg);

        const rhs_elem = try cg.loadVecElem(rhs_val, rhs_ty, lane);
        var rhs_elem_val = if (rhs_elem == .stack) try rhs_elem.toLocal(cg, rhs_elem_ty) else rhs_elem;
        defer if (rhs_elem == .stack) rhs_elem_val.free(cg);

        const res_elem: WValue = if (elem_ty.zigTypeTag(zcu) == .float) blk: {
            const float_ty: FloatType = .fromType(cg, elem_ty);
            break :blk switch (tag) {
                .add, .add_optimized => try cg.floatAdd(float_ty, lhs_elem_val, rhs_elem_val),
                .sub, .sub_optimized => try cg.floatSub(float_ty, lhs_elem_val, rhs_elem_val),
                .mul, .mul_optimized => try cg.floatMul(float_ty, lhs_elem_val, rhs_elem_val),
                .div_float, .div_float_optimized, .div_exact, .div_exact_optimized => try cg.floatDiv(float_ty, lhs_elem_val, rhs_elem_val),
                .div_trunc, .div_trunc_optimized => try cg.floatDivTrunc(float_ty, lhs_elem_val, rhs_elem_val),
                .div_floor, .div_floor_optimized => try cg.floatDivFloor(float_ty, lhs_elem_val, rhs_elem_val),
                .div_ceil, .div_ceil_optimized => try cg.floatDivCeil(float_ty, lhs_elem_val, rhs_elem_val),
                .rem, .rem_optimized => try cg.floatRem(float_ty, lhs_elem_val, rhs_elem_val),
                .mod, .mod_optimized => unreachable, // legalize .expand_float_mod
                .max => try cg.floatMax(float_ty, lhs_elem_val, rhs_elem_val, false, false),
                .min => try cg.floatMin(float_ty, lhs_elem_val, rhs_elem_val, false, false),
                else => unreachable,
            };
        } else blk: {
            const int_ty: IntType = .fromType(cg, elem_ty);
            break :blk switch (tag) {
                .add, .add_optimized => try cg.intAdd(int_ty, lhs_elem_val, rhs_elem_val),
                .sub, .sub_optimized => try cg.intSub(int_ty, lhs_elem_val, rhs_elem_val),
                .mul, .mul_optimized => try cg.intMul(int_ty, lhs_elem_val, rhs_elem_val),
                .add_wrap => try cg.intWrap(int_ty, try cg.intAdd(int_ty, lhs_elem_val, rhs_elem_val)),
                .sub_wrap => try cg.intWrap(int_ty, try cg.intSub(int_ty, lhs_elem_val, rhs_elem_val)),
                .mul_wrap => try cg.intWrap(int_ty, try cg.intMul(int_ty, lhs_elem_val, rhs_elem_val)),
                .add_sat => try cg.intAddSat(int_ty, lhs_elem_val, rhs_elem_val),
                .sub_sat => try cg.intSubSat(int_ty, lhs_elem_val, rhs_elem_val),
                .mul_sat => try cg.intMulSat(int_ty, lhs_elem_val, rhs_elem_val),
                .shl_sat => try cg.intShlSat(int_ty, lhs_elem_val, rhs_elem_ty, rhs_elem_val),
                .div_exact, .div_exact_optimized, .div_trunc, .div_trunc_optimized => try cg.intDiv(int_ty, lhs_elem_val, rhs_elem_val),
                .div_floor, .div_floor_optimized => try cg.intDivFloor(int_ty, lhs_elem_val, rhs_elem_val),
                .div_ceil, .div_ceil_optimized => try cg.intDivCeil(int_ty, lhs_elem_val, rhs_elem_val),
                .rem, .rem_optimized => try cg.intRem(int_ty, lhs_elem_val, rhs_elem_val),
                .mod, .mod_optimized => try cg.intMod(int_ty, lhs_elem_val, rhs_elem_val),
                .max => try cg.intMax(int_ty, lhs_elem_val, rhs_elem_val),
                .min => try cg.intMin(int_ty, lhs_elem_val, rhs_elem_val),
                .shl => try cg.intWrap(int_ty, try cg.intShl(int_ty, lhs_elem_val, rhs_elem_val)),
                .shl_exact => try cg.intShl(int_ty, lhs_elem_val, rhs_elem_val),
                .shr, .shr_exact => try cg.intShr(int_ty, lhs_elem_val, rhs_elem_val),
                .bit_and => try cg.intAnd(int_ty, lhs_elem_val, rhs_elem_val),
                .bit_or => try cg.intOr(int_ty, lhs_elem_val, rhs_elem_val),
                .xor => try cg.intXor(int_ty, lhs_elem_val, rhs_elem_val),
                else => unreachable,
            };
        };

        if (is_direct) {
            if (lane == 0) {
                const splat_op: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
                    8 => .i8x16_splat,
                    16 => .i16x8_splat,
                    32 => if (elem_ty.isAnyFloat()) .f32x4_splat else .i32x4_splat,
                    64 => if (elem_ty.isAnyFloat()) .f64x2_splat else .i64x2_splat,
                    else => unreachable,
                };
                try cg.emitWValue(res_elem);
                try cg.addSimd(splat_op);
            } else {
                const updated = try cg.replaceSimdLane(vec_local, res_elem, ty, @intCast(lane));
                try cg.emitWValue(updated);
            }
            try cg.addLocal(.local_set, vec_local.local);
        } else {
            var res_elem_val = if (res_elem == .stack) try res_elem.toLocal(cg, elem_ty) else res_elem;
            defer if (res_elem == .stack) res_elem_val.free(cg);
            try cg.store(res_alloc, res_elem_val, elem_ty, .{ .offset = lane * elem_size });
        }
    }

    if (is_direct) {
        try cg.emitWValue(vec_local);
        return .stack;
    }
    return res_alloc;
}

fn vecUnOp(cg: *CodeGen, tag: Air.Inst.Tag, ty: Type, operand: WValue) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (!ty.hasRuntimeBits(zcu)) return .none;
    const elem_ty = ty.childType(zcu);

    if (determineSimdStoreStrategy(ty, zcu, cg.target) == .direct) {
        if (tag == .not) {
            return cg.emitUnSimd(operand, .v128_not);
        }
        if (elem_ty.zigTypeTag(zcu) == .float) {
            switch (elem_ty.floatBits(cg.target)) {
                32 => switch (tag) {
                    .abs => return cg.emitUnSimd(operand, .f32x4_abs),
                    .neg, .neg_optimized => return cg.emitUnSimd(operand, .f32x4_neg),
                    .sqrt => return cg.emitUnSimd(operand, .f32x4_sqrt),
                    .floor => return cg.emitUnSimd(operand, .f32x4_floor),
                    .ceil => return cg.emitUnSimd(operand, .f32x4_ceil),
                    .trunc_float => return cg.emitUnSimd(operand, .f32x4_trunc),
                    else => {},
                },
                64 => switch (tag) {
                    .abs => return cg.emitUnSimd(operand, .f64x2_abs),
                    .neg, .neg_optimized => return cg.emitUnSimd(operand, .f64x2_neg),
                    .sqrt => return cg.emitUnSimd(operand, .f64x2_sqrt),
                    .floor => return cg.emitUnSimd(operand, .f64x2_floor),
                    .ceil => return cg.emitUnSimd(operand, .f64x2_ceil),
                    .trunc_float => return cg.emitUnSimd(operand, .f64x2_trunc),
                    else => {},
                },
                else => {},
            }
        } else if (elem_ty.isAbiInt(zcu)) {
            const int_info = elem_ty.intInfo(zcu);
            switch (tag) {
                .abs => {
                    if (int_info.signedness == .unsigned) return operand;
                    return cg.emitUnSimd(operand, switch (int_info.bits) {
                        8 => .i8x16_abs,
                        16 => .i16x8_abs,
                        32 => .i32x4_abs,
                        64 => .i64x2_abs,
                        else => unreachable,
                    });
                },
                .neg => return cg.emitUnSimd(operand, switch (int_info.bits) {
                    8 => .i8x16_neg,
                    16 => .i16x8_neg,
                    32 => .i32x4_neg,
                    64 => .i64x2_neg,
                    else => unreachable,
                }),
                else => {},
            }
        }
    }

    return cg.scalarizeVecUnOp(tag, ty, operand);
}

fn scalarizeVecUnOp(cg: *CodeGen, tag: Air.Inst.Tag, ty: Type, operand: WValue) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const elem_ty = ty.childType(zcu);
    const vec_len: usize = @intCast(ty.vectorLen(zcu));

    var op_val = if (operand == .stack) try operand.toLocal(cg, ty) else operand;
    defer if (operand == .stack) op_val.free(cg);

    const is_direct = determineSimdStoreStrategy(ty, zcu, cg.target) == .direct;
    var vec_local: WValue = if (is_direct) try cg.allocLocal(ty) else .none;
    defer if (is_direct) vec_local.free(cg);
    const res_alloc: WValue = if (!is_direct) try cg.allocStack(ty) else .none;
    const elem_size: usize = @intCast(elem_ty.abiSize(zcu));

    for (0..vec_len) |lane| {
        const elem = try cg.loadVecElem(op_val, ty, lane);
        var elem_val = if (elem == .stack) try elem.toLocal(cg, elem_ty) else elem;
        defer if (elem == .stack) elem_val.free(cg);

        const res_elem: WValue = if (elem_ty.zigTypeTag(zcu) == .float) blk: {
            const float_ty: FloatType = .fromType(cg, elem_ty);
            break :blk switch (tag) {
                .abs => try cg.floatAbs(float_ty, elem_val),
                .sqrt => try cg.floatSqrt(float_ty, elem_val),
                .sin => try cg.floatSin(float_ty, elem_val),
                .cos => try cg.floatCos(float_ty, elem_val),
                .tan => try cg.floatTan(float_ty, elem_val),
                .exp => try cg.floatExp(float_ty, elem_val),
                .exp2 => try cg.floatExp2(float_ty, elem_val),
                .log => try cg.floatLog(float_ty, elem_val),
                .log2 => try cg.floatLog2(float_ty, elem_val),
                .log10 => try cg.floatLog10(float_ty, elem_val),
                .floor => try cg.floatFloor(float_ty, elem_val),
                .ceil => try cg.floatCeil(float_ty, elem_val),
                .round => try cg.floatRound(float_ty, elem_val),
                .trunc_float => try cg.floatTrunc(float_ty, elem_val),
                .neg, .neg_optimized => try cg.floatNeg(float_ty, elem_val),
                else => unreachable,
            };
        } else blk: {
            const int_ty: IntType = .fromType(cg, elem_ty);
            break :blk switch (tag) {
                .abs => try cg.intAbs(int_ty, elem_val),
                .not => try cg.intNot(int_ty, elem_val),
                .clz => try cg.intClz(int_ty, elem_val),
                .ctz => try cg.intCtz(int_ty, elem_val),
                .popcount => try cg.intPopCount(int_ty, elem_val),
                .byte_swap => try cg.intByteSwap(int_ty, elem_val),
                .bit_reverse => try cg.intBitReverse(int_ty, elem_val),
                else => unreachable,
            };
        };

        if (is_direct) {
            if (lane == 0) {
                const splat_op: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
                    8 => .i8x16_splat,
                    16 => .i16x8_splat,
                    32 => if (elem_ty.isAnyFloat()) .f32x4_splat else .i32x4_splat,
                    64 => if (elem_ty.isAnyFloat()) .f64x2_splat else .i64x2_splat,
                    else => unreachable,
                };
                try cg.emitWValue(res_elem);
                try cg.addSimd(splat_op);
            } else {
                const updated = try cg.replaceSimdLane(vec_local, res_elem, ty, @intCast(lane));
                try cg.emitWValue(updated);
            }
            try cg.addLocal(.local_set, vec_local.local);
        } else {
            var res_elem_val = if (res_elem == .stack) try res_elem.toLocal(cg, elem_ty) else res_elem;
            defer if (res_elem == .stack) res_elem_val.free(cg);
            try cg.store(res_alloc, res_elem_val, elem_ty, .{ .offset = lane * elem_size });
        }
    }

    if (is_direct) {
        try cg.emitWValue(vec_local);
        return .stack;
    }
    return res_alloc;
}

fn vecMulAdd(cg: *CodeGen, ty: Type, lhs: WValue, rhs: WValue, addend: WValue) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (!ty.hasRuntimeBits(zcu)) return .none;
    const elem_ty = ty.childType(zcu);

    if (determineSimdStoreStrategy(ty, zcu, cg.target) == .direct and elem_ty.zigTypeTag(zcu) == .float) {
        const float_bits = elem_ty.floatBits(cg.target);
        if (float_bits == 32 or float_bits == 64) {
            if (cg.target.cpu.has(.wasm, .relaxed_simd)) {
                var addend_val = if (addend == .stack) try addend.toLocal(cg, ty) else addend;
                defer if (addend == .stack) addend_val.free(cg);
                var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
                defer if (rhs == .stack) rhs_val.free(cg);
                try cg.emitWValue(lhs);
                try cg.emitWValue(rhs_val);
                try cg.emitWValue(addend_val);
                try cg.addSimd(if (float_bits == 32) .f32x4_relaxed_madd else .f64x2_relaxed_madd);
                return .stack;
            }
            var addend_val = if (addend == .stack) try addend.toLocal(cg, ty) else addend;
            defer if (addend == .stack) addend_val.free(cg);
            const mul_res = try cg.emitBinSimd(ty, lhs, rhs, if (float_bits == 32) .f32x4_mul else .f64x2_mul);
            return cg.emitBinSimd(ty, mul_res, addend_val, if (float_bits == 32) .f32x4_add else .f64x2_add);
        }
    }

    const vec_len: usize = @intCast(ty.vectorLen(zcu));
    var addend_val = if (addend == .stack) try addend.toLocal(cg, ty) else addend;
    defer if (addend == .stack) addend_val.free(cg);
    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, ty) else lhs;
    defer if (lhs == .stack) lhs_val.free(cg);

    const is_direct = determineSimdStoreStrategy(ty, zcu, cg.target) == .direct;
    var vec_local: WValue = if (is_direct) try cg.allocLocal(ty) else .none;
    defer if (is_direct) vec_local.free(cg);
    const res_alloc: WValue = if (!is_direct) try cg.allocStack(ty) else .none;
    const elem_size: usize = @intCast(elem_ty.abiSize(zcu));
    const float_ty: FloatType = .fromType(cg, elem_ty);

    for (0..vec_len) |lane| {
        const lhs_elem = try cg.loadVecElem(lhs_val, ty, lane);
        var lhs_elem_val = if (lhs_elem == .stack) try lhs_elem.toLocal(cg, elem_ty) else lhs_elem;
        defer if (lhs_elem == .stack) lhs_elem_val.free(cg);

        const rhs_elem = try cg.loadVecElem(rhs_val, ty, lane);
        var rhs_elem_val = if (rhs_elem == .stack) try rhs_elem.toLocal(cg, elem_ty) else rhs_elem;
        defer if (rhs_elem == .stack) rhs_elem_val.free(cg);

        const addend_elem = try cg.loadVecElem(addend_val, ty, lane);
        var addend_elem_val = if (addend_elem == .stack) try addend_elem.toLocal(cg, elem_ty) else addend_elem;
        defer if (addend_elem == .stack) addend_elem_val.free(cg);

        const res_elem = try cg.floatMulAdd(float_ty, lhs_elem_val, rhs_elem_val, addend_elem_val);
        if (is_direct) {
            if (lane == 0) {
                const splat_op: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
                    16 => .i16x8_splat,
                    32 => .f32x4_splat,
                    64 => .f64x2_splat,
                    else => unreachable,
                };
                try cg.emitWValue(res_elem);
                try cg.addSimd(splat_op);
            } else {
                const updated = try cg.replaceSimdLane(vec_local, res_elem, ty, @intCast(lane));
                try cg.emitWValue(updated);
            }
            try cg.addLocal(.local_set, vec_local.local);
        } else {
            var res_elem_val = if (res_elem == .stack) try res_elem.toLocal(cg, elem_ty) else res_elem;
            defer if (res_elem == .stack) res_elem_val.free(cg);
            try cg.store(res_alloc, res_elem_val, elem_ty, .{ .offset = lane * elem_size });
        }
    }

    if (is_direct) {
        try cg.emitWValue(vec_local);
        return .stack;
    }
    return res_alloc;
}

fn vecPopCount(cg: *CodeGen, dest_ty: Type, src_ty: Type, operand: WValue) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (!dest_ty.hasRuntimeBits(zcu)) return .none;
    const src_elem_ty = src_ty.childType(zcu);
    const dest_elem_ty = dest_ty.childType(zcu);

    if (determineSimdStoreStrategy(src_ty, zcu, cg.target) == .direct and
        src_elem_ty.isAbiInt(zcu) and dest_elem_ty.abiSize(zcu) == 1)
    {
        switch (src_elem_ty.bitSize(zcu)) {
            8 => {
                const res_alloc = try cg.allocStack(dest_ty);
                var pop_vec = try cg.allocLocal(src_ty);
                defer pop_vec.free(cg);
                try cg.emitWValue(operand);
                try cg.addSimd(.i8x16_popcnt);
                try cg.addLocal(.local_set, pop_vec.local);
                try cg.emitMemBase(res_alloc);
                try cg.emitWValue(pop_vec);
                try cg.addSimdMemArg(.v128_store, .{ .offset = res_alloc.memOffset(), .alignment = .@"1" });
                return res_alloc;
            },
            16 => {
                const res_alloc = try cg.allocStack(dest_ty);
                var pop_vec = try cg.allocLocal(src_ty);
                defer pop_vec.free(cg);
                try cg.emitWValue(operand);
                try cg.addSimd(.i8x16_popcnt);
                try cg.addSimd(.i16x8_extadd_pairwise_i8x16_u);
                try cg.addLocal(.local_set, pop_vec.local);
                try cg.emitMemBase(res_alloc);
                try cg.emitWValue(pop_vec);
                try cg.emitWValue(pop_vec);
                try cg.addSimd(.i8x16_narrow_i16x8_u);
                try cg.addSimdLane(.i64x2_extract_lane, 0);
                try cg.addMemArg(.i64_store, .{ .offset = res_alloc.memOffset(), .alignment = .@"1" });
                return res_alloc;
            },
            32 => {
                const res_alloc = try cg.allocStack(dest_ty);
                var pop_vec = try cg.allocLocal(src_ty);
                defer pop_vec.free(cg);
                try cg.emitWValue(operand);
                try cg.addSimd(.i8x16_popcnt);
                try cg.addSimd(.i16x8_extadd_pairwise_i8x16_u);
                try cg.addSimd(.i32x4_extadd_pairwise_i16x8_u);
                try cg.addLocal(.local_set, pop_vec.local);
                try cg.emitWValue(pop_vec);
                try cg.emitWValue(pop_vec);
                try cg.addSimd(.i16x8_narrow_i32x4_s);
                try cg.addLocal(.local_set, pop_vec.local);
                try cg.emitMemBase(res_alloc);
                try cg.emitWValue(pop_vec);
                try cg.emitWValue(pop_vec);
                try cg.addSimd(.i8x16_narrow_i16x8_u);
                try cg.addSimdLane(.i32x4_extract_lane, 0);
                try cg.addMemArg(.i32_store, .{ .offset = res_alloc.memOffset(), .alignment = .@"1" });
                return res_alloc;
            },
            else => {},
        }
    }

    const vec_len: usize = @intCast(dest_ty.vectorLen(zcu));
    var op_val = if (operand == .stack) try operand.toLocal(cg, src_ty) else operand;
    defer if (operand == .stack) op_val.free(cg);

    const is_direct = determineSimdStoreStrategy(dest_ty, zcu, cg.target) == .direct;
    var vec_local: WValue = if (is_direct) try cg.allocLocal(dest_ty) else .none;
    defer if (is_direct) vec_local.free(cg);
    const res_alloc: WValue = if (!is_direct) try cg.allocStack(dest_ty) else .none;
    const dest_elem_size: usize = @intCast(dest_elem_ty.abiSize(zcu));
    const src_int_ty: IntType = .fromType(cg, src_elem_ty);

    for (0..vec_len) |lane| {
        const elem = try cg.loadVecElem(op_val, src_ty, lane);
        var elem_val = if (elem == .stack) try elem.toLocal(cg, src_elem_ty) else elem;
        defer if (elem == .stack) elem_val.free(cg);

        const res_elem = try cg.intPopCount(src_int_ty, elem_val);
        if (is_direct) {
            if (lane == 0) {
                const splat_op: std.wasm.SimdOpcode = switch (dest_elem_ty.bitSize(zcu)) {
                    8 => .i8x16_splat,
                    16 => .i16x8_splat,
                    32 => .i32x4_splat,
                    64 => .i64x2_splat,
                    else => unreachable,
                };
                try cg.emitWValue(res_elem);
                try cg.addSimd(splat_op);
            } else {
                const updated = try cg.replaceSimdLane(vec_local, res_elem, dest_ty, @intCast(lane));
                try cg.emitWValue(updated);
            }
            try cg.addLocal(.local_set, vec_local.local);
        } else {
            var res_elem_val = if (res_elem == .stack) try res_elem.toLocal(cg, dest_elem_ty) else res_elem;
            defer if (res_elem == .stack) res_elem_val.free(cg);
            try cg.store(res_alloc, res_elem_val, dest_elem_ty, .{ .offset = lane * dest_elem_size });
        }
    }

    if (is_direct) {
        try cg.emitWValue(vec_local);
        return .stack;
    }
    return res_alloc;
}

fn airSplat(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try cg.resolveInst(ty_op.operand);
    const ty = cg.typeOfIndex(inst);
    const elem_ty = ty.childType(zcu);

    if (determineSimdStoreStrategy(ty, zcu, cg.target) == .direct) {
        const opcode: std.wasm.SimdOpcode = switch (elem_ty.bitSize(zcu)) {
            8 => .i8x16_splat,
            16 => .i16x8_splat,
            32 => if (elem_ty.isAnyFloat()) .f32x4_splat else .i32x4_splat,
            64 => if (elem_ty.isAnyFloat()) .f64x2_splat else .i64x2_splat,
            else => unreachable,
        };
        try cg.emitWValue(operand);
        try cg.addSimd(opcode);
        return cg.finishAir(inst, .stack, &.{ty_op.operand});
    }

    var operand_val = if (operand == .stack) try operand.toLocal(cg, elem_ty) else operand;
    defer if (operand == .stack) operand_val.free(cg);

    const vector_len = @as(usize, @intCast(ty.vectorLen(zcu)));
    const result = try cg.allocStack(ty);
    const elem_byte_size = @as(u32, @intCast(elem_ty.abiSize(zcu)));
    var index: usize = 0;
    var offset: u32 = 0;
    while (index < vector_len) : (index += 1) {
        try cg.store(result, operand_val, elem_ty, .{ .offset = offset });
        offset += elem_byte_size;
    }

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airSelect(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = cg.air.extraData(Air.Bin, pl_op.payload).data;
    const pred = try cg.resolveInst(pl_op.operand);
    const lhs = try cg.resolveInst(extra.lhs);
    const rhs = try cg.resolveInst(extra.rhs);
    const pred_ty = cg.typeOf(pl_op.operand);
    const res_ty = cg.typeOfIndex(inst);
    if (!res_ty.hasRuntimeBits(zcu)) return cg.finishAir(inst, .none, &.{ pl_op.operand, extra.lhs, extra.rhs });

    const elem_ty = res_ty.childType(zcu);
    const vec_len: usize = @intCast(res_ty.vectorLen(zcu));
    const pred_is_simd_mask = if (pl_op.operand.toIndex()) |pred_idx|
        cg.cmp_vector_reduce_only.contains(pred_idx)
    else
        false;

    if (pred_is_simd_mask and determineSimdStoreStrategy(res_ty, zcu, cg.target) == .direct) {
        var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, res_ty) else rhs;
        defer if (rhs == .stack) rhs_val.free(cg);
        var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, res_ty) else lhs;
        defer if (lhs == .stack) lhs_val.free(cg);

        try cg.emitWValue(lhs_val);
        try cg.emitWValue(rhs_val);
        try cg.emitWValue(pred);
        try cg.addSimd(.v128_bitselect);
        return cg.finishAir(inst, .stack, &.{ pl_op.operand, extra.lhs, extra.rhs });
    }

    var pred_val = if (pred == .stack) try pred.toLocal(cg, pred_ty) else pred;
    defer if (pred == .stack) pred_val.free(cg);
    var rhs_val = if (rhs == .stack) try rhs.toLocal(cg, res_ty) else rhs;
    defer if (rhs == .stack) rhs_val.free(cg);
    var lhs_val = if (lhs == .stack) try lhs.toLocal(cg, res_ty) else lhs;
    defer if (lhs == .stack) lhs_val.free(cg);

    if (determineSimdStoreStrategy(res_ty, zcu, cg.target) == .direct) {
        try cg.emitWValue(lhs_val);
        try cg.emitWValue(rhs_val);
        const elem_bits = elem_ty.bitSize(zcu);
        if (elem_bits == 8 and pred_val != .promoted) {
            const base_offset = pred_val.memOffset();
            try cg.emitMemBase(pred_val);
            const extra_index: u32 = @intCast(cg.mir_extra.items.len);
            try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 4);
            cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_load));
            _ = try cg.addExtraAssumeCapacity(Mir.MemArg{
                .offset = base_offset,
                .alignment = .@"1",
            });
            try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
            try cg.addSimd(.i8x16_neg);
        } else {
            const splat_op: std.wasm.SimdOpcode = switch (elem_bits) {
                8 => .i8x16_splat,
                16 => .i16x8_splat,
                32 => .i32x4_splat,
                64 => .i64x2_splat,
                else => unreachable,
            };
            const replace_op: std.wasm.SimdOpcode = switch (elem_bits) {
                8 => .i8x16_replace_lane,
                16 => .i16x8_replace_lane,
                32 => .i32x4_replace_lane,
                64 => .i64x2_replace_lane,
                else => unreachable,
            };
            const neg_op: std.wasm.SimdOpcode = switch (elem_bits) {
                8 => .i8x16_neg,
                16 => .i16x8_neg,
                32 => .i32x4_neg,
                64 => .i64x2_neg,
                else => unreachable,
            };
            const b0 = try cg.loadVecElem(pred_val, pred_ty, 0);
            try cg.emitWValue(b0);
            if (elem_bits == 64) try cg.addTag(.i64_extend_i32_u);
            try cg.addSimd(splat_op);
            for (1..vec_len) |lane| {
                const bi = try cg.loadVecElem(pred_val, pred_ty, lane);
                try cg.emitWValue(bi);
                if (elem_bits == 64) try cg.addTag(.i64_extend_i32_u);
                try cg.addSimdLane(replace_op, @intCast(lane));
            }
            try cg.addSimd(neg_op);
        }
        try cg.addSimd(.v128_bitselect);
        return cg.finishAir(inst, .stack, &.{ pl_op.operand, extra.lhs, extra.rhs });
    }

    const res_alloc = try cg.allocStack(res_ty);
    const elem_size: usize = @intCast(elem_ty.abiSize(zcu));
    for (0..vec_len) |lane| {
        const lhs_elem = try cg.loadVecElem(lhs_val, res_ty, lane);
        var lhs_elem_val = if (lhs_elem == .stack) try lhs_elem.toLocal(cg, elem_ty) else lhs_elem;
        defer if (lhs_elem == .stack) lhs_elem_val.free(cg);

        const rhs_elem = try cg.loadVecElem(rhs_val, res_ty, lane);
        var rhs_elem_val = if (rhs_elem == .stack) try rhs_elem.toLocal(cg, elem_ty) else rhs_elem;
        defer if (rhs_elem == .stack) rhs_elem_val.free(cg);

        try cg.emitWValue(lhs_elem_val);
        try cg.emitWValue(rhs_elem_val);
        const pred_elem = try cg.loadVecElem(pred_val, pred_ty, lane);
        try cg.emitWValue(pred_elem);
        try cg.addTag(.select);

        var sel_val = try (WValue{ .stack = {} }).toLocal(cg, elem_ty);
        defer sel_val.free(cg);
        try cg.store(res_alloc, sel_val, elem_ty, .{ .offset = lane * elem_size });
    }
    return cg.finishAir(inst, res_alloc, &.{ pl_op.operand, extra.lhs, extra.rhs });
}

fn airShuffleOne(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;

    const unwrapped = cg.air.unwrapShuffleOne(zcu, inst);
    const result_ty = unwrapped.result_ty;
    const mask = unwrapped.mask;
    const operand = try cg.resolveInst(unwrapped.operand);
    const operand_ty = cg.typeOf(unwrapped.operand);

    const elem_ty = result_ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    if (!isByRef(operand_ty, zcu, cg.target) and
        !isByRef(result_ty, zcu, cg.target) and
        elem_ty.bitSize(zcu) % 8 == 0)
    blk: {
        var lane_map: [16]u8 align(4) = undefined;
        var const_buf: [16]u8 = @splat(0);
        var has_const_val = false;
        const lanes_per_elem: usize = @intCast(elem_ty.bitSize(zcu) / 8);
        for (mask, 0..) |mask_elem, out_idx| {
            const out_first_lane = out_idx * lanes_per_elem;
            const in_first_lane: usize = switch (mask_elem.unwrap()) {
                .elem => |i| i * lanes_per_elem,
                .value => |val_ip| val_blk: {
                    const val: Value = .fromInterned(val_ip);
                    if (val.isUndef(zcu)) break :val_blk 0;
                    val.writeToMemory(zcu, const_buf[out_first_lane..][0..lanes_per_elem]) catch |err| switch (err) {
                        error.ReinterpretDeclRef => break :blk,
                        error.OutOfMemory => return error.OutOfMemory,
                        error.IllDefinedMemoryLayout => unreachable,
                    };
                    has_const_val = true;
                    break :val_blk out_first_lane + 16;
                },
            };
            for (lane_map[out_first_lane..][0..lanes_per_elem], in_first_lane..) |*out, in| {
                out.* = @intCast(in);
            }
        }
        try cg.emitWValue(operand);
        if (has_const_val) {
            const const_vec = try cg.storeSimdImmd(const_buf);
            try cg.emitWValue(const_vec);
        } else {
            try cg.emitWValue(operand);
        }
        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
        try cg.mir_extra.appendSlice(cg.gpa, &.{
            @backingInt(std.wasm.SimdOpcode.i8x16_shuffle),
            @bitCast(lane_map[0..4].*),
            @bitCast(lane_map[4..8].*),
            @bitCast(lane_map[8..12].*),
            @bitCast(lane_map[12..].*),
        });
        try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
        return cg.finishAir(inst, .stack, &.{unwrapped.operand});
    }

    const operand_mem = if (isByRef(operand_ty, zcu, cg.target)) operand else blk: {
        const alloc = try cg.allocStack(operand_ty);
        try cg.store(alloc, operand, operand_ty, .{});
        break :blk alloc;
    };

    const dest_alloc = try cg.allocStack(result_ty);
    for (mask, 0..) |mask_elem, out_idx| {
        if (isByRef(elem_ty, zcu, cg.target)) {
            const elem_val = switch (mask_elem.unwrap()) {
                .elem => |idx| try cg.offsetPointer(operand_mem, elem_size * idx),
                .value => |val| try cg.resolveValue(.fromInterned(val)),
            };
            try cg.store(dest_alloc, elem_val, elem_ty, .{ .offset = elem_size * out_idx });
        } else {
            try cg.emitMemBase(dest_alloc);
            const elem_val = switch (mask_elem.unwrap()) {
                .elem => |idx| try cg.load(operand_mem, elem_ty, .{ .offset = elem_size * idx }),
                .value => |val| try cg.lowerConstant(.fromInterned(val)),
            };
            try cg.store(.stack, elem_val, elem_ty, .{ .offset = dest_alloc.memOffset() + elem_size * out_idx });
        }
    }
    const result = if (isByRef(result_ty, zcu, cg.target))
        dest_alloc
    else
        try cg.load(dest_alloc, result_ty, .{});
    return cg.finishAir(inst, result, &.{unwrapped.operand});
}

fn airShuffleTwo(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;

    const unwrapped = cg.air.unwrapShuffleTwo(zcu, inst);
    const result_ty = unwrapped.result_ty;
    const mask = unwrapped.mask;
    const operand_a = try cg.resolveInst(unwrapped.operand_a);
    const operand_b = try cg.resolveInst(unwrapped.operand_b);

    const a_ty = cg.typeOf(unwrapped.operand_a);
    const b_ty = cg.typeOf(unwrapped.operand_b);
    const elem_ty = result_ty.childType(zcu);
    const elem_size = elem_ty.abiSize(zcu);

    // WASM has `i8x16_shuffle`, which we can apply if the element type bit size is a multiple of 8
    // and the input and output vectors have a bit size of 128 (and are hence not by-ref). Otherwise,
    // we fall back to a naive loop lowering.
    if (!isByRef(a_ty, zcu, cg.target) and
        !isByRef(b_ty, zcu, cg.target) and
        !isByRef(result_ty, zcu, cg.target) and
        elem_ty.bitSize(zcu) % 8 == 0)
    {
        var lane_map: [16]u8 align(4) = undefined;
        const lanes_per_elem: usize = @intCast(elem_ty.bitSize(zcu) / 8);
        for (mask, 0..) |mask_elem, out_idx| {
            const out_first_lane = out_idx * lanes_per_elem;
            const in_first_lane = switch (mask_elem.unwrap()) {
                .a_elem => |i| i * lanes_per_elem,
                .b_elem => |i| i * lanes_per_elem + 16,
                .undef => 0, // doesn't matter
            };
            for (lane_map[out_first_lane..][0..lanes_per_elem], in_first_lane..) |*out, in| {
                out.* = @intCast(in);
            }
        }
        try cg.emitWValue(operand_a);
        try cg.emitWValue(operand_b);
        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
        try cg.mir_extra.appendSlice(cg.gpa, &.{
            @backingInt(std.wasm.SimdOpcode.i8x16_shuffle),
            @bitCast(lane_map[0..4].*),
            @bitCast(lane_map[4..8].*),
            @bitCast(lane_map[8..12].*),
            @bitCast(lane_map[12..].*),
        });
        try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
        return cg.finishAir(inst, .stack, &.{ unwrapped.operand_a, unwrapped.operand_b });
    }

    const a_mem = if (isByRef(a_ty, zcu, cg.target)) operand_a else blk: {
        const alloc = try cg.allocStack(a_ty);
        try cg.store(alloc, operand_a, a_ty, .{});
        break :blk alloc;
    };
    const b_mem = if (isByRef(b_ty, zcu, cg.target)) operand_b else blk: {
        const alloc = try cg.allocStack(b_ty);
        try cg.store(alloc, operand_b, b_ty, .{});
        break :blk alloc;
    };

    const dest_alloc = try cg.allocStack(result_ty);
    for (mask, 0..) |mask_elem, out_idx| {
        if (isByRef(elem_ty, zcu, cg.target)) {
            const elem_val = switch (mask_elem.unwrap()) {
                .a_elem => |idx| try cg.offsetPointer(a_mem, elem_size * idx),
                .b_elem => |idx| try cg.offsetPointer(b_mem, elem_size * idx),
                .undef => try cg.resolveValue(.fromInterned(try pt.intern(.{ .undef = elem_ty.toIntern() }))),
            };
            try cg.store(dest_alloc, elem_val, elem_ty, .{ .offset = elem_size * out_idx });
        } else {
            try cg.emitMemBase(dest_alloc);
            const elem_val = switch (mask_elem.unwrap()) {
                .a_elem => |idx| try cg.load(a_mem, elem_ty, .{ .offset = elem_size * idx }),
                .b_elem => |idx| try cg.load(b_mem, elem_ty, .{ .offset = elem_size * idx }),
                .undef => try cg.emitUndefined(elem_ty),
            };
            try cg.store(.stack, elem_val, elem_ty, .{ .offset = dest_alloc.memOffset() + elem_size * out_idx });
        }
    }
    const result = if (isByRef(result_ty, zcu, cg.target))
        dest_alloc
    else
        try cg.load(dest_alloc, result_ty, .{});
    return cg.finishAir(inst, result, &.{ unwrapped.operand_a, unwrapped.operand_b });
}

fn reduceScalarOp(
    cg: *CodeGen,
    op: std.builtin.ReduceOp,
    ty: Type,
    lhs: WValue,
    rhs: WValue,
    is_optimized: bool,
) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (ty.zigTypeTag(zcu) == .float) {
        const float_ty: FloatType = .fromType(cg, ty);
        return switch (op) {
            .Add => cg.floatAdd(float_ty, lhs, rhs),
            .Mul => cg.floatMul(float_ty, lhs, rhs),
            .Min => cg.floatMin(float_ty, lhs, rhs, is_optimized, is_optimized),
            .Max => cg.floatMax(float_ty, lhs, rhs, is_optimized, is_optimized),
            .And, .Or, .Xor => unreachable,
        };
    }
    const int_ty: IntType = .fromType(cg, ty);
    return switch (op) {
        .Add => cg.intWrap(int_ty, try cg.intAdd(int_ty, lhs, rhs)),
        .Mul => cg.intWrap(int_ty, try cg.intMul(int_ty, lhs, rhs)),
        .And => cg.intAnd(int_ty, lhs, rhs),
        .Or => cg.intOr(int_ty, lhs, rhs),
        .Xor => cg.intXor(int_ty, lhs, rhs),
        .Min => cg.intMin(int_ty, lhs, rhs),
        .Max => cg.intMax(int_ty, lhs, rhs),
    };
}

fn airReduce(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const is_optimized = cg.air.instructions.items(.tag)[@backingInt(inst)] == .reduce_optimized;
    const reduce = cg.air.instructions.items(.data)[@backingInt(inst)].reduce;
    const operand = try cg.resolveInst(reduce.operand);
    const operand_ty = cg.typeOf(reduce.operand);
    const res_ty = cg.typeOfIndex(inst);
    if (!operand_ty.hasRuntimeBits(zcu)) {
        const zero: WValue = if (res_ty.isInt(zcu)) .{ .imm32 = 0 } else .none;
        return cg.finishAir(inst, zero, &.{reduce.operand});
    }

    const vec_len: usize = @intCast(operand_ty.vectorLen(zcu));
    const op: std.builtin.ReduceOp = reduce.operation;

    if (reduce.operand.toIndex()) |op_inst| {
        if (cg.cmp_vector_reduce_only.contains(op_inst)) {
            try cg.emitWValue(operand);
            switch (op) {
                .Or => try cg.addSimd(.v128_any_true),
                .And => {
                    const cmp_ty_pl = cg.air.instructions.items(.data)[@backingInt(op_inst)].ty_pl;
                    const cmp_pl = cg.air.extraData(Air.VectorCmp, cmp_ty_pl.payload).data;
                    const cmp_elem_bits = cg.typeOf(cmp_pl.lhs).childType(zcu).bitSize(zcu);
                    try cg.addSimd(switch (cmp_elem_bits) {
                        8 => .i8x16_all_true,
                        16 => .i16x8_all_true,
                        32 => .i32x4_all_true,
                        64 => .i64x2_all_true,
                        else => unreachable,
                    });
                },
                else => unreachable,
            }
            return cg.finishAir(inst, .stack, &.{reduce.operand});
        }
    }

    var op_val = if (operand == .stack) try operand.toLocal(cg, operand_ty) else operand;
    defer if (operand == .stack) op_val.free(cg);

    if (res_ty.toIntern() == .bool_type and op_val != .promoted and (op == .And or op == .Or)) {
        if (vec_len == 16 and cg.hasSimd()) {
            const base_offset = op_val.memOffset();
            try cg.emitMemBase(op_val);
            const extra_index: u32 = @intCast(cg.mir_extra.items.len);
            try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 4);
            cg.mir_extra.appendAssumeCapacity(@backingInt(std.wasm.SimdOpcode.v128_load));
            _ = try cg.addExtraAssumeCapacity(Mir.MemArg{
                .offset = base_offset,
                .alignment = .@"1",
            });
            try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
            try cg.addSimd(switch (op) {
                .Or => .v128_any_true,
                .And => .i8x16_all_true,
                else => unreachable,
            });
            return cg.finishAir(inst, .stack, &.{reduce.operand});
        } else if (vec_len == 8) {
            const base_offset = op_val.memOffset();
            try cg.emitMemBase(op_val);
            try cg.addMemArg(.i64_load, .{ .offset = base_offset, .alignment = .@"1" });
            switch (op) {
                .Or => {
                    try cg.addImm64(0);
                    try cg.addTag(.i64_ne);
                },
                .And => {
                    try cg.addImm64(0x0101010101010101);
                    try cg.addTag(.i64_and);
                    try cg.addImm64(0x0101010101010101);
                    try cg.addTag(.i64_eq);
                },
                else => unreachable,
            }
            return cg.finishAir(inst, .stack, &.{reduce.operand});
        } else if (vec_len == 4) {
            const base_offset = op_val.memOffset();
            try cg.emitMemBase(op_val);
            try cg.addMemArg(.i32_load, .{ .offset = base_offset, .alignment = .@"1" });
            switch (op) {
                .Or => {
                    try cg.addImm32(0);
                    try cg.addTag(.i32_ne);
                },
                .And => {
                    try cg.addImm32(0x01010101);
                    try cg.addTag(.i32_and);
                    try cg.addImm32(0x01010101);
                    try cg.addTag(.i32_eq);
                },
                else => unreachable,
            }
            return cg.finishAir(inst, .stack, &.{reduce.operand});
        }
    }

    if (determineSimdStoreStrategy(operand_ty, zcu, cg.target) == .direct) {
        if (res_ty.zigTypeTag(zcu) == .float) {
            switch (vec_len) {
                4 => {
                    switch (op) {
                        .Add, .Mul => {
                            const simd_op: std.wasm.SimdOpcode = if (op == .Add) .f32x4_add else .f32x4_mul;
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                            try cg.addSimd(simd_op);
                            var step1 = try (WValue{ .stack = {} }).toLocal(cg, operand_ty);
                            defer step1.free(cg);

                            try cg.emitWValue(step1);
                            try cg.emitWValue(step1);
                            try cg.emitWValue(step1);
                            try cg.addSimdShuffle(.{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 });
                            try cg.addSimd(simd_op);
                        },
                        .Min, .Max => {
                            const cmp_op: std.wasm.SimdOpcode = if (op == .Min) .f32x4_lt else .f32x4_gt;
                            const pminmax_op: std.wasm.SimdOpcode = if (op == .Min) .f32x4_pmin else .f32x4_pmax;
                            const relaxed_minmax_op: std.wasm.SimdOpcode = if (op == .Min) .f32x4_relaxed_min else .f32x4_relaxed_max;
                            const op_non_nan = is_optimized or cg.isKnownNonNanFloat(reduce.operand);
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                            _ = try cg.emitFloatMinMaxSimd(operand_ty, op_val, .stack, cmp_op, .f32x4_ne, pminmax_op, relaxed_minmax_op, op_non_nan, op_non_nan);
                            var step1 = try (WValue{ .stack = {} }).toLocal(cg, operand_ty);
                            defer step1.free(cg);

                            try cg.emitWValue(step1);
                            try cg.emitWValue(step1);
                            try cg.addSimdShuffle(.{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 });
                            _ = try cg.emitFloatMinMaxSimd(operand_ty, step1, .stack, cmp_op, .f32x4_ne, pminmax_op, relaxed_minmax_op, op_non_nan, op_non_nan);
                        },
                        .And, .Or, .Xor => unreachable,
                    }
                    try cg.addSimdLane(.f32x4_extract_lane, 0);
                    return cg.finishAir(inst, .stack, &.{reduce.operand});
                },
                2 => {
                    switch (op) {
                        .Add, .Mul => {
                            const simd_op: std.wasm.SimdOpcode = if (op == .Add) .f64x2_add else .f64x2_mul;
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                            try cg.addSimd(simd_op);
                        },
                        .Min, .Max => {
                            const cmp_op: std.wasm.SimdOpcode = if (op == .Min) .f64x2_lt else .f64x2_gt;
                            const pminmax_op: std.wasm.SimdOpcode = if (op == .Min) .f64x2_pmin else .f64x2_pmax;
                            const relaxed_minmax_op: std.wasm.SimdOpcode = if (op == .Min) .f64x2_relaxed_min else .f64x2_relaxed_max;
                            const op_non_nan = is_optimized or cg.isKnownNonNanFloat(reduce.operand);
                            try cg.emitWValue(op_val);
                            try cg.emitWValue(op_val);
                            try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                            _ = try cg.emitFloatMinMaxSimd(operand_ty, op_val, .stack, cmp_op, .f64x2_ne, pminmax_op, relaxed_minmax_op, op_non_nan, op_non_nan);
                        },
                        .And, .Or, .Xor => unreachable,
                    }
                    try cg.addSimdLane(.f64x2_extract_lane, 0);
                    return cg.finishAir(inst, .stack, &.{reduce.operand});
                },
                else => {},
            }
        } else if (res_ty.isAbiInt(zcu)) {
            const is_signed = res_ty.intInfo(zcu).signedness == .signed;
            switch (vec_len) {
                4 => {
                    const simd_op: std.wasm.SimdOpcode = switch (op) {
                        .Add => .i32x4_add,
                        .Mul => .i32x4_mul,
                        .And => .v128_and,
                        .Or => .v128_or,
                        .Xor => .v128_xor,
                        .Min => if (is_signed) .i32x4_min_s else .i32x4_min_u,
                        .Max => if (is_signed) .i32x4_max_s else .i32x4_max_u,
                    };
                    try cg.emitWValue(op_val);
                    try cg.emitWValue(op_val);
                    try cg.emitWValue(op_val);
                    try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                    try cg.addSimd(simd_op);
                    var step1 = try (WValue{ .stack = {} }).toLocal(cg, operand_ty);
                    defer step1.free(cg);

                    try cg.emitWValue(step1);
                    try cg.emitWValue(step1);
                    try cg.emitWValue(step1);
                    try cg.addSimdShuffle(.{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 });
                    try cg.addSimd(simd_op);
                    try cg.addSimdLane(.i32x4_extract_lane, 0);
                    return cg.finishAir(inst, .stack, &.{reduce.operand});
                },
                2 => {
                    const maybe_simd_op: ?std.wasm.SimdOpcode = switch (op) {
                        .Add => .i64x2_add,
                        .Mul => .i64x2_mul,
                        .And => .v128_and,
                        .Or => .v128_or,
                        .Xor => .v128_xor,
                        .Min, .Max => null,
                    };
                    if (maybe_simd_op) |simd_op| {
                        try cg.emitWValue(op_val);
                        try cg.emitWValue(op_val);
                        try cg.emitWValue(op_val);
                        try cg.addSimdShuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
                        try cg.addSimd(simd_op);
                        try cg.addSimdLane(.i64x2_extract_lane, 0);
                        return cg.finishAir(inst, .stack, &.{reduce.operand});
                    }
                },
                else => {},
            }
        }
    }

    const elem0 = try cg.loadVecElem(op_val, operand_ty, 0);
    if (isByRef(res_ty, zcu, cg.target)) {
        const acc_alloc = try cg.allocStack(res_ty);
        {
            var elem0_val = if (elem0 == .stack) try elem0.toLocal(cg, res_ty) else elem0;
            defer if (elem0 == .stack) elem0_val.free(cg);
            try cg.store(acc_alloc, elem0_val, res_ty, .{});
        }
        for (1..vec_len) |lane| {
            const elem = try cg.loadVecElem(op_val, operand_ty, lane);
            var elem_val = if (elem == .stack) try elem.toLocal(cg, res_ty) else elem;
            defer if (elem == .stack) elem_val.free(cg);
            const next_acc = try cg.reduceScalarOp(op, res_ty, acc_alloc, elem_val, is_optimized);
            var next_val = if (next_acc == .stack) try next_acc.toLocal(cg, res_ty) else next_acc;
            defer if (next_acc == .stack) next_val.free(cg);
            try cg.store(acc_alloc, next_val, res_ty, .{});
        }
        return cg.finishAir(inst, acc_alloc, &.{reduce.operand});
    }

    if (vec_len == 1) {
        return cg.finishAir(inst, elem0, &.{reduce.operand});
    }

    var acc = try cg.allocLocal(res_ty);
    defer acc.free(cg);
    try cg.emitWValue(elem0);
    try cg.addLocal(.local_set, acc.local);

    for (1..vec_len) |lane| {
        const elem = try cg.loadVecElem(op_val, operand_ty, lane);
        var elem_val = if (elem == .stack) try elem.toLocal(cg, res_ty) else elem;
        defer if (elem == .stack) elem_val.free(cg);
        const next_acc = try cg.reduceScalarOp(op, res_ty, acc, elem_val, is_optimized);
        try cg.emitWValue(next_acc);
        try cg.addLocal(.local_set, acc.local);
    }

    try cg.emitWValue(acc);
    return cg.finishAir(inst, .stack, &.{reduce.operand});
}

fn airAggregateInit(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const result_ty = cg.typeOfIndex(inst);
    const len = @as(usize, @intCast(result_ty.arrayLen(zcu)));
    const elements: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[ty_pl.payload..][0..len]);

    const result: WValue = result_value: {
        switch (result_ty.zigTypeTag(zcu)) {
            .array, .vector => {
                const elem_ty = result_ty.childType(zcu);
                if (result_ty.zigTypeTag(zcu) == .vector and determineSimdStoreStrategy(result_ty, zcu, cg.target) == .direct) {
                    const elem_bits = elem_ty.bitSize(zcu);
                    const splat_opcode: std.wasm.SimdOpcode = switch (elem_bits) {
                        8 => .i8x16_splat,
                        16 => .i16x8_splat,
                        32 => if (elem_ty.isAnyFloat()) .f32x4_splat else .i32x4_splat,
                        64 => if (elem_ty.isAnyFloat()) .f64x2_splat else .i64x2_splat,
                        else => unreachable,
                    };
                    const replace_opcode: std.wasm.SimdOpcode = switch (elem_bits) {
                        8 => .i8x16_replace_lane,
                        16 => .i16x8_replace_lane,
                        32 => if (elem_ty.isAnyFloat()) .f32x4_replace_lane else .i32x4_replace_lane,
                        64 => if (elem_ty.isAnyFloat()) .f64x2_replace_lane else .i64x2_replace_lane,
                        else => unreachable,
                    };
                    const elem0 = try cg.resolveInst(elements[0]);
                    try cg.emitWValue(elem0);
                    {
                        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
                        try cg.mir_extra.append(cg.gpa, @backingInt(splat_opcode));
                        try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
                    }
                    for (elements[1..], 1..) |elem, lane| {
                        if (elem == elements[0]) continue;
                        const elem_val = try cg.resolveInst(elem);
                        try cg.emitWValue(elem_val);
                        const extra_index: u32 = @intCast(cg.mir_extra.items.len);
                        try cg.mir_extra.appendSlice(cg.gpa, &.{ @backingInt(replace_opcode), @intCast(lane) });
                        try cg.addInst(.{ .tag = .simd_prefix, .data = .{ .payload = extra_index } });
                    }
                    break :result_value .stack;
                }

                const result = try cg.allocStack(result_ty);
                const elem_size = elem_ty.abiSize(zcu);
                const sentinel = result_ty.sentinel(zcu);

                var offset: u64 = 0;
                for (elements) |elem| {
                    const elem_val = try cg.resolveInst(elem);
                    try cg.store(result, elem_val, elem_ty, .{ .offset = offset });
                    offset += elem_size;
                }
                if (sentinel) |s| {
                    const val = try cg.resolveValue(s);
                    try cg.store(result, val, elem_ty, .{ .offset = offset });
                }
                break :result_value result;
            },
            .@"struct" => switch (result_ty.containerLayout(zcu)) {
                .@"packed" => unreachable, // legalize .expand_packed_aggregate_init
                else => {
                    const result = try cg.allocStack(result_ty);
                    for (elements, 0..) |elem, elem_index| {
                        if (try result_ty.structFieldValueComptime(pt, elem_index) != null) continue;

                        const elem_ty = result_ty.fieldType(elem_index, zcu);
                        const field_offset = result_ty.structFieldOffset(elem_index, zcu);

                        const value = try cg.resolveInst(elem);
                        try cg.store(result, value, elem_ty, .{ .offset = field_offset });
                    }

                    break :result_value result;
                },
            },
            else => unreachable,
        }
    };

    var bt = cg.liveness.iterateBigTomb(inst);
    for (elements) |arg| cg.feed(&bt, arg);
    return cg.finishAirResult(inst, result);
}

fn airUnionInit(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.UnionInit, ty_pl.payload).data;

    const result = result: {
        const union_ty = cg.typeOfIndex(inst);
        const layout = union_ty.unionGetLayout(zcu);
        const union_obj = zcu.typeToUnion(union_ty).?;
        const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[extra.field_index]);
        const field_name = ip.loadEnumType(union_obj.enum_tag_type).field_names.get(ip)[extra.field_index];

        const tag_int = blk: {
            const tag_ty = union_ty.unionTagTypeHypothetical(zcu);
            const enum_field_index = tag_ty.enumFieldIndex(field_name, zcu).?;
            const tag_val = try pt.enumValueFieldIndex(tag_ty, enum_field_index);
            break :blk try cg.lowerConstant(tag_val);
        };
        if (layout.payload_size == 0) {
            if (layout.tag_size == 0) {
                break :result .none;
            }
            assert(!isByRef(union_ty, zcu, cg.target));
            break :result tag_int;
        }

        if (isByRef(union_ty, zcu, cg.target)) {
            if (cg.deferred_union_inits.getPtr(inst)) |info| {
                const tag_first = layout.tag_align.compare(.gte, layout.payload_align);
                const payload_is_undef = if (extra.init.toInterned()) |i| Value.fromInterned(i).isUndef(zcu) else false;
                info.* = .{
                    .field_ty = field_ty,
                    .tag_ty = .fromInterned(union_obj.enum_tag_type),
                    .tag_int = tag_int,
                    .payload_offset = if (tag_first) layout.tag_size else 0,
                    .tag_offset = if (tag_first) 0 else layout.payload_size,
                    .tag_size = layout.tag_size,
                    .payload_is_undef = payload_is_undef,
                };
                if (!field_ty.hasRuntimeBits(zcu) or payload_is_undef) {
                    break :result .none;
                }
                const payload = try cg.resolveInst(extra.init);
                if (payload == .stack) {
                    break :result try payload.toLocal(cg, field_ty);
                }
                break :result payload;
            }
            if (layout.tag_align.compare(.gte, layout.payload_align)) {
                const result_ptr = try cg.allocStack(union_ty);
                const payload = try cg.resolveInst(extra.init);
                try cg.store(result_ptr, payload, field_ty, .{ .offset = layout.tag_size });

                if (layout.tag_size > 0) {
                    try cg.store(result_ptr, tag_int, .fromInterned(union_obj.enum_tag_type), .{});
                }
                break :result result_ptr;
            } else {
                const payload = try cg.resolveInst(extra.init);
                const field_size = field_ty.abiSize(zcu);
                const union_size = union_ty.abiSize(zcu);
                const result_ptr: WValue = if (!cg.promoted_insts.contains(inst) and
                    payload == .stack_offset and
                    cg.liveness.operandDies(inst, 0) and
                    cg.isOwnedRvalueStackSlot(extra.init) and
                    payload.stack_offset.value + field_size == cg.stack_size and
                    union_ty.abiAlignment(zcu).check(payload.stack_offset.value))
                blk: {
                    cg.stack_alignment = cg.stack_alignment.max(union_ty.abiAlignment(zcu));
                    cg.stack_size = @intCast(payload.stack_offset.value + union_size);
                    break :blk payload;
                } else blk: {
                    const ptr = try cg.allocStack(union_ty);
                    try cg.store(ptr, payload, field_ty, .{});
                    break :blk ptr;
                };
                if (layout.tag_size > 0) {
                    try cg.store(
                        result_ptr,
                        tag_int,
                        .fromInterned(union_obj.enum_tag_type),
                        .{ .offset = layout.payload_size },
                    );
                }
                break :result result_ptr;
            }
        } else {
            unreachable;
        }
    };

    return cg.finishAir(inst, result, &.{extra.init});
}

fn airPrefetch(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const prefetch = cg.air.instructions.items(.data)[@backingInt(inst)].prefetch;
    return cg.finishAir(inst, .none, &.{prefetch.ptr});
}

fn airWasmMemorySize(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;

    try cg.addLabel(.memory_size, pl_op.payload);
    return cg.finishAir(inst, .stack, &.{pl_op.operand});
}

fn airWasmMemoryGrow(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;

    const operand = try cg.resolveInst(pl_op.operand);
    try cg.emitWValue(operand);
    try cg.addLabel(.memory_grow, pl_op.payload);
    return cg.finishAir(inst, .stack, &.{pl_op.operand});
}

fn airSetUnionTag(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const un_ty = cg.typeOf(bin_op.lhs).childType(zcu);
    const tag_ty = cg.typeOf(bin_op.rhs);
    const layout = un_ty.unionGetLayout(zcu);
    if (layout.tag_size == 0) return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });

    const union_ptr = try cg.resolveInst(bin_op.lhs);
    const new_tag = try cg.resolveInst(bin_op.rhs);
    if (layout.payload_size == 0) {
        try cg.store(union_ptr, new_tag, tag_ty, .{});
        return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
    }

    // when the tag alignment is smaller than the payload, the field will be stored
    // after the payload.
    const offset: u32 = if (layout.tag_align.compare(.lt, layout.payload_align)) blk: {
        break :blk @intCast(layout.payload_size);
    } else 0;
    try cg.store(union_ptr, new_tag, tag_ty, .{ .offset = offset });
    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

fn airGetUnionTag(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const un_ty = cg.typeOf(ty_op.operand);
    const tag_ty = cg.typeOfIndex(inst);
    const layout = un_ty.unionGetLayout(zcu);
    if (layout.tag_size == 0) return cg.finishAir(inst, .none, &.{ty_op.operand});

    const operand = try cg.resolveInst(ty_op.operand);
    // when the tag alignment is smaller than the payload, the field will be stored
    // after the payload.
    const offset: u32 = if (layout.tag_align.compare(.lt, layout.payload_align))
        @intCast(layout.payload_size)
    else
        0;
    const result = try cg.load(operand, tag_ty, .{ .offset = offset });
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airErrUnionPayloadPtrSet(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const err_set_ty = cg.typeOf(ty_op.operand).childType(zcu);
    const payload_ty = err_set_ty.errorUnionPayload(zcu);
    const operand = try cg.resolveInst(ty_op.operand);

    // set error-tag to '0' to annotate error union is non-error
    try cg.store(
        operand,
        .{ .imm32 = 0 },
        .anyerror,
        .{ .offset = errUnionErrorOffset(payload_ty, zcu) },
    );

    if (!payload_ty.hasRuntimeBits(zcu)) {
        return cg.finishAir(inst, operand, &.{ty_op.operand});
    }

    const result = try cg.offsetPointer(operand, errUnionPayloadOffset(payload_ty, zcu));
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airFieldParentPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pt = cg.pt;
    const zcu = pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.FieldParentPtr, ty_pl.payload).data;

    const field_ptr = try cg.resolveInst(extra.field_ptr);
    const parent_ptr_ty = cg.typeOfIndex(inst);
    const parent_ty = parent_ptr_ty.childType(zcu);
    const field_ptr_ty = cg.typeOf(extra.field_ptr);
    const field_index = extra.field_index;
    const field_offset = switch (parent_ty.containerLayout(zcu)) {
        .auto, .@"extern" => parent_ty.structFieldOffset(field_index, zcu),
        .@"packed" => offset: {
            const parent_ptr_offset = parent_ptr_ty.ptrInfo(zcu).packed_offset.bit_offset;
            const field_offset = if (zcu.typeToStruct(parent_ty)) |loaded_struct| zcu.structPackedFieldBitOffset(loaded_struct, field_index) else 0;
            const field_ptr_offset = field_ptr_ty.ptrInfo(zcu).packed_offset.bit_offset;
            break :offset @divExact(parent_ptr_offset + field_offset - field_ptr_offset, 8);
        },
    };

    if (field_offset == 0) {
        return cg.finishAir(inst, field_ptr, &.{extra.field_ptr});
    }

    // maybe use offsetPointer? sub looks better in disasm
    try cg.emitWValue(field_ptr);
    switch (cg.ptr_size) {
        .wasm32 => {
            try cg.addImm32(@intCast(field_offset));
            try cg.addTag(.i32_sub);
        },
        .wasm64 => {
            try cg.addImm64(field_offset);
            try cg.addTag(.i64_sub);
        },
    }
    return cg.finishAir(inst, .stack, &.{extra.field_ptr});
}

fn sliceOrArrayPtr(cg: *CodeGen, ptr: WValue, ptr_ty: Type) InnerError!WValue {
    const zcu = cg.pt.zcu;
    if (ptr_ty.isSlice(zcu)) {
        return cg.slicePtr(ptr);
    } else {
        return ptr;
    }
}

fn airMemcpy(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dst = try cg.resolveInst(bin_op.lhs);
    const dst_ty = cg.typeOf(bin_op.lhs);
    const ptr_elem_ty = dst_ty.childType(zcu);
    const src = try cg.resolveInst(bin_op.rhs);
    const src_ty = cg.typeOf(bin_op.rhs);
    var len = switch (dst_ty.ptrSize(zcu)) {
        .slice => blk: {
            const slice_len = try cg.sliceLen(dst);
            if (ptr_elem_ty.abiSize(zcu) != 1) {
                try cg.emitWValue(slice_len);
                try cg.emitWValue(cg.usizeImm(ptr_elem_ty.abiSize(zcu)));
                try cg.addTag(switch (cg.ptr_size) {
                    .wasm32 => .i32_mul,
                    .wasm64 => .i64_mul,
                });
                try cg.addLocal(.local_set, slice_len.local);
            }
            break :blk slice_len;
        },
        .one => cg.usizeImm(ptr_elem_ty.arrayLen(zcu) * ptr_elem_ty.childType(zcu).abiSize(zcu)),
        .c, .many => unreachable,
    };
    defer len.free(cg);
    var dst_ptr = try cg.sliceOrArrayPtr(dst, dst_ty);
    defer if (dst_ty.isSlice(zcu)) dst_ptr.free(cg);
    var src_ptr = try cg.sliceOrArrayPtr(src, src_ty);
    defer if (src_ty.isSlice(zcu)) src_ptr.free(cg);
    try cg.memcpy(dst_ptr, src_ptr, len);

    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

fn airMemmove(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dst = try cg.resolveInst(bin_op.lhs);
    const dst_ty = cg.typeOf(bin_op.lhs);
    const ptr_elem_ty = dst_ty.childType(zcu);
    const src = try cg.resolveInst(bin_op.rhs);
    const src_ty = cg.typeOf(bin_op.rhs);
    var len = switch (dst_ty.ptrSize(zcu)) {
        .slice => blk: {
            const slice_len = try cg.sliceLen(dst);
            if (ptr_elem_ty.abiSize(zcu) != 1) {
                try cg.emitWValue(slice_len);
                try cg.emitWValue(cg.usizeImm(ptr_elem_ty.abiSize(zcu)));
                try cg.addTag(switch (cg.ptr_size) {
                    .wasm32 => .i32_mul,
                    .wasm64 => .i64_mul,
                });
                try cg.addLocal(.local_set, slice_len.local);
            }
            break :blk slice_len;
        },
        .one => cg.usizeImm(ptr_elem_ty.arrayLen(zcu) * ptr_elem_ty.childType(zcu).abiSize(zcu)),
        .c, .many => unreachable,
    };
    defer len.free(cg);
    var dst_ptr = try cg.sliceOrArrayPtr(dst, dst_ty);
    defer if (dst_ty.isSlice(zcu)) dst_ptr.free(cg);
    var src_ptr = try cg.sliceOrArrayPtr(src, src_ty);
    defer if (src_ty.isSlice(zcu)) src_ptr.free(cg);
    try cg.memmove(dst_ptr, src_ptr, len);

    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

fn airRetAddr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    // TODO: Implement this properly once stack serialization is solved
    return cg.finishAir(inst, switch (cg.ptr_size) {
        .wasm32 => .{ .imm32 = 0 },
        .wasm64 => .{ .imm64 = 0 },
    }, &.{});
}

fn airErrorName(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);
    // Each entry to this table is a slice (ptr+len).
    // The operand in this instruction represents the index within this table.
    // This means to get the final name, we emit the base pointer and then perform
    // pointer arithmetic to find the pointer to this slice and return that.
    //
    // As the names are global and the slice elements are constant, we do not have
    // to make a copy of the ptr+value but can point towards them directly.
    const pt = cg.pt;
    const name_ty = Type.slice_const_u8_sentinel_0;
    const abi_size = name_ty.abiSize(pt.zcu);

    // Lowers to a i32.const or i64.const with the error table memory address.
    cg.error_name_table_ref_count += 1;
    try cg.addTag(.error_name_table_ref);
    try cg.emitWValue(operand);
    if (cg.ptr_size == .wasm64) try cg.addTag(.i64_extend_i32_u);
    try cg.emitScaledPointerOffset(.stack, abi_size, .add);

    return cg.finishAir(inst, .stack, &.{un_op});
}

fn airPtrSliceFieldPtr(cg: *CodeGen, inst: Air.Inst.Index, offset: u32) InnerError!void {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const slice_ptr = try cg.resolveInst(ty_op.operand);
    const result = try cg.offsetPointer(slice_ptr, offset);
    return cg.finishAir(inst, result, &.{ty_op.operand});
}

fn airDbgStmt(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const dbg_stmt = cg.air.instructions.items(.data)[@backingInt(inst)].dbg_stmt;
    try cg.addInst(.{ .tag = .dbg_line, .data = .{
        .payload = try cg.addExtra(Mir.DbgLineColumn{
            .line = dbg_stmt.line,
            .column = dbg_stmt.column,
        }),
    } });
    return cg.finishAir(inst, .none, &.{});
}

fn airDbgInlineBlock(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const block = cg.air.unwrapDbgBlock(inst);
    // TODO
    try cg.lowerBlock(inst, block.ty, block.body);
}

fn airDbgVar(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    local_tag: link.File.Dwarf.WipNav.LocalVarTag,
    is_ptr: bool,
) InnerError!void {
    _ = is_ptr;
    _ = local_tag;
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    return cg.finishAir(inst, .none, &.{pl_op.operand});
}

fn airTry(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const unwrapped_try = cg.air.unwrapTry(inst);
    const body = unwrapped_try.else_body;
    const err_union = try cg.resolveInst(unwrapped_try.error_union);
    const err_union_ty = cg.typeOf(unwrapped_try.error_union);
    const result = try lowerTry(cg, inst, unwrapped_try.error_union, err_union, body, err_union_ty, false);
    return cg.finishAirWithBranchDeaths(
        inst,
        result,
        &.{unwrapped_try.error_union},
        cg.liveness.getCondBr(inst).then_deaths,
    );
}

fn airTryPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const unwrapped_try = cg.air.unwrapTryPtr(inst);
    const err_union_ptr = try cg.resolveInst(unwrapped_try.error_union_ptr);
    const body = unwrapped_try.else_body;
    const err_union_ty = cg.typeOf(unwrapped_try.error_union_ptr).childType(zcu);
    const result = try lowerTry(cg, inst, unwrapped_try.error_union_ptr, err_union_ptr, body, err_union_ty, true);
    return cg.finishAirWithBranchDeaths(
        inst,
        result,
        &.{unwrapped_try.error_union_ptr},
        cg.liveness.getCondBr(inst).then_deaths,
    );
}

fn lowerTry(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    operand_ref: Air.Inst.Ref,
    err_union: WValue,
    body: []const Air.Inst.Index,
    err_union_ty: Type,
    operand_is_ptr: bool,
) InnerError!WValue {
    const zcu = cg.pt.zcu;
    const branch_liveness = cg.liveness.getCondBr(inst);

    const pl_ty = err_union_ty.errorUnionPayload(zcu);
    const pl_has_bits = pl_ty.hasRuntimeBits(zcu);

    const is_split_eu = !operand_is_ptr and err_union == .promoted and cg.promoted_slots.items[err_union.promoted.slot].is_split_eu;

    if (!err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu) and
        (cg.wantSafety() or !isBodyTriviallyUnreachable(cg.air, body)))
    {
        // Block we can jump out of when error is not set
        try cg.startBlock(.block, .empty);

        // check if the error tag is set for the error union.
        if (is_split_eu) {
            const err_field = cg.promotedSlotFields(err_union.promoted.slot)[1];
            try cg.addLocal(.local_get, err_field.local);
        } else if (pl_has_bits or operand_is_ptr) {
            const err_offset = errUnionErrorOffset(pl_ty, zcu);
            _ = try cg.load(err_union, .anyerror, .{
                .offset = err_offset,
                .alignment = Type.anyerror.abiAlignment(zcu),
            });
        } else {
            try cg.emitWValue(err_union);
        }
        try cg.addTag(.i32_eqz);
        try cg.addLabel(.br_if, 0); // jump out of block when error is '0'

        {
            try cg.pushBranch();
            defer cg.popBranch();
            if (cg.liveness.operandDies(inst, 0)) cg.processDeath(operand_ref);
            for (branch_liveness.else_deaths) |death| cg.processDeath(death.toRef());
            try cg.genBody(body);
        }
        try cg.endBlock();
    }

    // if we reach here it means error was not set, and we want the payload
    if (!pl_has_bits and !operand_is_ptr) {
        return .none;
    }

    if (is_split_eu) {
        const ptr_field = cg.promotedSlotFields(err_union.promoted.slot)[0];
        try cg.addLocal(.local_get, ptr_field.local);
        return .stack;
    }

    const pl_offset = errUnionPayloadOffset(pl_ty, zcu);
    if (operand_is_ptr or isByRef(pl_ty, zcu, cg.target)) {
        return cg.offsetPointer(err_union, pl_offset);
    }
    return cg.load(err_union, pl_ty, .{ .offset = pl_offset });
}

/// Calls a compiler-rt intrinsic by creating an undefined symbol,
/// then lowering the arguments and calling the symbol as a function call.
/// This function call assumes the C-ABI.
/// Asserts arguments are not stack values when the return value is
/// passed as the first parameter.
/// May leave the return value on the stack.
fn callIntrinsic(
    cg: *CodeGen,
    intrinsic: Mir.Intrinsic,
    param_types: []const InternPool.Index,
    return_type: Type,
    args: []const WValue,
) InnerError!WValue {
    assert(param_types.len == args.len);
    const zcu = cg.pt.zcu;

    // Always pass over C-ABI

    const want_sret_param = firstParamSRet(.{ .wasm_mvp = .{} }, return_type, zcu, cg.target);
    // if we want return as first param, we allocate a pointer to stack,
    // and emit it as our first argument
    const sret = if (want_sret_param) blk: {
        const sret_local = try cg.allocStack(return_type);
        try cg.emitWValue(sret_local);
        break :blk sret_local;
    } else .none;

    // Lower all arguments to the stack before we call our function
    for (args, 0..) |arg, arg_i| {
        assert(!(want_sret_param and arg == .stack));
        assert(Type.fromInterned(param_types[arg_i]).hasRuntimeBits(zcu));
        try cg.lowerArg(.{ .wasm_mvp = .{} }, Type.fromInterned(param_types[arg_i]), arg);
    }

    try cg.addInst(.{ .tag = .call_intrinsic, .data = .{ .intrinsic = intrinsic } });

    if (!return_type.hasRuntimeBits(zcu)) {
        return .none;
    } else if (want_sret_param) {
        return sret;
    } else {
        return .stack;
    }
}

fn airTagName(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);
    const enum_ty = cg.typeOf(un_op);

    try cg.addInst(.{ .tag = .enum_tag_name_table_ref, .data = .{ .ip_index = enum_ty.toIntern() } });
    try cg.emitWValue(operand);
    try cg.addInst(.{ .tag = .call_tag_index, .data = .{ .ip_index = enum_ty.toIntern() } });
    if (cg.ptr_size == .wasm64) try cg.addTag(.i64_extend_i32_u);
    try cg.emitScaledPointerOffset(.stack, Type.slice_const_u8_sentinel_0.abiSize(cg.pt.zcu), .add);

    return cg.finishAir(inst, .stack, &.{un_op});
}

fn airIsNamedEnumValue(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try cg.resolveInst(un_op);
    const enum_ty = cg.typeOf(un_op);

    try cg.emitWValue(operand);
    try cg.addInst(.{ .tag = .call_tag_index, .data = .{ .ip_index = enum_ty.toIntern() } });
    try cg.addImm32(~@as(u32, 0));
    try cg.addTag(.i32_ne);

    return cg.finishAir(inst, .stack, &.{un_op});
}

fn airErrorSetHasValue(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ip = &zcu.intern_pool;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try cg.resolveInst(ty_op.operand);
    const error_set_ty = ty_op.ty;
    const result = try cg.allocLocal(Type.bool);

    const names = error_set_ty.errorSetNames(zcu);
    var values = try std.array_list.Managed(u32).initCapacity(cg.gpa, names.len);
    defer values.deinit();

    var lowest: ?u32 = null;
    var highest: ?u32 = null;
    for (0..names.len) |name_index| {
        const err_int = ip.getErrorValueIfExists(names.get(ip)[name_index]).?;
        if (lowest) |*l| {
            if (err_int < l.*) {
                l.* = err_int;
            }
        } else {
            lowest = err_int;
        }
        if (highest) |*h| {
            if (err_int > h.*) {
                h.* = err_int;
            }
        } else {
            highest = err_int;
        }

        values.appendAssumeCapacity(err_int);
    }

    // start block for 'true' branch
    try cg.startBlock(.block, .empty);
    // start block for 'false' branch
    try cg.startBlock(.block, .empty);
    // block for the jump table itself
    try cg.startBlock(.block, .empty);

    // lower operand to determine jump table target
    try cg.emitWValue(operand);
    try cg.addImm32(lowest.?);
    try cg.addTag(.i32_sub);

    // Account for default branch so always add '1'
    const depth = @as(u32, @intCast(highest.? - lowest.? + 1));
    const jump_table: Mir.JumpTable = .{ .length = depth + 1 };
    const table_extra_index = try cg.addExtra(jump_table);
    try cg.addInst(.{ .tag = .br_table, .data = .{ .payload = table_extra_index } });
    try cg.mir_extra.ensureUnusedCapacity(cg.gpa, depth + 1);

    var value: u32 = lowest.?;
    while (value <= highest.?) : (value += 1) {
        const idx: u32 = blk: {
            for (values.items) |val| {
                if (val == value) break :blk 1;
            }
            break :blk 0;
        };
        cg.mir_extra.appendAssumeCapacity(idx);
    }
    cg.mir_extra.appendAssumeCapacity(0); // outside lowest...highest
    try cg.endBlock();

    // 'false' branch (i.e. error set does not have value
    // ensure we set local to 0 in case the local was re-used.
    try cg.addImm32(0);
    try cg.addLocal(.local_set, result.local);
    try cg.addLabel(.br, 1);
    try cg.endBlock();

    // 'true' branch
    try cg.addImm32(1);
    try cg.addLocal(.local_set, result.local);
    try cg.addLabel(.br, 0);
    try cg.endBlock();

    return cg.finishAir(inst, result, &.{ty_op.operand});
}

inline fn useAtomicFeature(cg: *const CodeGen) bool {
    return cg.target.cpu.has(.wasm, .atomics);
}

/// The integer which the instructions of the 'atomics' feature use for a value of type `ty`.
/// It has the lowest bits in it, and the instructions set the bits above the access to zero.
fn atomicRawType(cg: *CodeGen, ty: Type) Type {
    return if (ty.abiSize(cg.pt.zcu) == 8) .u64 else .u32;
}

fn atomicMemArg(cg: *CodeGen, ptr: WValue, ty: Type) Mir.MemArg {
    return .{
        .offset = ptr.memOffset(),
        .alignment = ty.abiAlignment(cg.pt.zcu),
    };
}

/// Leaves `value` on the stack as an integer for an instruction of the 'atomics' feature.
/// The bits which don't fit into the memory access can be anything.
fn emitAtomicOperand(cg: *CodeGen, ty: Type, value: WValue) InnerError!void {
    try cg.emitWValue(value);
    if (ty.isAnyFloat()) switch (FloatType.fromType(cg, ty)) {
        .f16 => {},
        .f32 => try cg.addTag(.i32_reinterpret_f32),
        .f64 => try cg.addTag(.i64_reinterpret_f64),
        .f80, .f128 => unreachable,
    };
}

/// Changes the integer on the stack, which is from an instruction of the 'atomics' feature,
/// into a value of type `ty`.
fn atomicResult(cg: *CodeGen, ty: Type) InnerError!void {
    if (ty.isAnyFloat()) return switch (FloatType.fromType(cg, ty)) {
        .f16 => {},
        .f32 => cg.addTag(.f32_reinterpret_i32),
        .f64 => cg.addTag(.f64_reinterpret_i64),
        .f80, .f128 => unreachable,
    };
    const int_ty: IntType = .fromType(cg, ty);
    if (int_ty.is_signed or int_ty.bits != ty.abiSize(cg.pt.zcu) * 8) {
        _ = try cg.intWrap(int_ty, .stack);
    }
}

/// Loads a value for an operation that doesn't use the 'atomics' feature.
fn nonAtomicLoad(cg: *CodeGen, ptr: WValue, ty: Type) InnerError!WValue {
    const value = try cg.load(ptr, ty, .{});
    // `load` ignores the padding of integers, but not of `bool`.
    return if (ty.toIntern() == .bool_type) cg.intWrap(.fromType(cg, ty), value) else value;
}

/// Leaves an integer for `atomicResult` on the stack.
fn emitAtomicLoad(cg: *CodeGen, ptr: WValue, ty: Type) InnerError!void {
    try cg.emitMemBase(ptr);
    try cg.addAtomicMemArg(switch (ty.abiSize(cg.pt.zcu)) {
        1 => .i32_atomic_load8_u,
        2 => .i32_atomic_load16_u,
        4 => .i32_atomic_load,
        8 => .i64_atomic_load,
        else => |size| return cg.fail("TODO: atomic load of types with abi size {d}", .{size}),
    }, cg.atomicMemArg(ptr, ty));
}

/// Expects the address, the expected value and the new value on the stack.
/// Leaves an integer for `atomicResult` on the stack.
fn addAtomicCmpxchg(cg: *CodeGen, ptr: WValue, ty: Type) InnerError!void {
    try cg.addAtomicMemArg(switch (ty.abiSize(cg.pt.zcu)) {
        1 => .i32_atomic_rmw8_cmpxchg_u,
        2 => .i32_atomic_rmw16_cmpxchg_u,
        4 => .i32_atomic_rmw_cmpxchg,
        8 => .i64_atomic_rmw_cmpxchg,
        else => |size| return cg.fail("TODO: atomic compare and exchange of types with abi size {d}", .{size}),
    }, cg.atomicMemArg(ptr, ty));
}

fn airCmpxchg(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.Cmpxchg, ty_pl.payload).data;

    const ptr_ty = cg.typeOf(extra.ptr);
    const ty = ptr_ty.childType(zcu);
    const result_ty = cg.typeOfIndex(inst);

    const int_ty: IntType = .fromType(cg, ty);

    const ptr_operand = try cg.resolveInst(extra.ptr);
    const expected_val = try cg.resolveInst(extra.expected_value);
    const new_val = try cg.resolveInst(extra.new_value);

    var cmp_result = try cg.allocLocal(Type.bool);
    defer cmp_result.free(cg);

    var ptr_val = if (!cg.useAtomicFeature()) val: {
        if (ty.abiSize(zcu) > 8) {
            return cg.fail("TODO: Implement `@cmpxchg` for types larger than abi size of 8 bytes", .{});
        }
        const ptr_val = try WValue.toLocal(try cg.nonAtomicLoad(ptr_operand, ty), cg, ty);

        try cg.emitMemBase(ptr_operand);
        try cg.emitWValue(new_val);
        try cg.emitWValue(ptr_val);
        _ = try cg.intCmp(int_ty, .eq, ptr_val, expected_val);
        try cg.addLocal(.local_tee, cmp_result.local);
        try cg.addTag(.select);
        try cg.store(.stack, .stack, ty, .{ .offset = ptr_operand.memOffset() });

        break :val ptr_val;
    } else if (int_ty.bits == ty.abiSize(zcu) * 8) val: {
        const ptr_val = try cg.allocLocal(ty);
        try cg.emitMemBase(ptr_operand);
        try cg.emitAtomicOperand(ty, expected_val);
        try cg.emitAtomicOperand(ty, new_val);
        try cg.addAtomicCmpxchg(ptr_operand, ty);
        try cg.atomicResult(ty);
        try cg.addLocal(.local_tee, ptr_val.local);
        _ = try cg.intCmp(int_ty, .eq, .stack, expected_val);
        try cg.addLocal(.local_set, cmp_result.local);
        break :val ptr_val;
    } else val: {
        // The bits in memory which are not part of the value can be anything, but the instruction
        // compares them too. So first find out what they are.
        const raw_ty = cg.atomicRawType(ty);
        const raw_int_ty: IntType = .fromType(cg, raw_ty);
        const ptr_val = try cg.allocLocal(ty);
        try cg.emitAtomicLoad(ptr_operand, ty);
        var expected_raw = try WValue.toLocal(.stack, cg, raw_ty);
        defer expected_raw.free(cg);
        var actual_raw = try cg.allocLocal(raw_ty);
        defer actual_raw.free(cg);

        try cg.startBlock(.block, .empty);
        try cg.startBlock(.loop, .empty);
        try cg.emitWValue(expected_raw);
        try cg.atomicResult(ty);
        try cg.addLocal(.local_tee, ptr_val.local);
        _ = try cg.intCmp(int_ty, .eq, .stack, expected_val);
        try cg.addLocal(.local_tee, cmp_result.local);
        try cg.addTag(.i32_eqz);
        try cg.addLabel(.br_if, 1);

        try cg.emitMemBase(ptr_operand);
        try cg.emitWValue(expected_raw);
        try cg.emitAtomicOperand(ty, new_val);
        try cg.addAtomicCmpxchg(ptr_operand, ty);
        try cg.addLocal(.local_tee, actual_raw.local);
        _ = try cg.intCmp(raw_int_ty, .neq, .stack, expected_raw);
        try cg.emitWValue(actual_raw);
        try cg.addLocal(.local_set, expected_raw.local);
        try cg.addLabel(.br_if, 0);
        try cg.endBlock();
        try cg.endBlock();
        break :val ptr_val;
    };

    const result = if (isByRef(result_ty, zcu, cg.target)) val: {
        try cg.emitWValue(cmp_result);
        try cg.addImm32(~@as(u32, 0));
        try cg.addTag(.i32_xor);
        try cg.addImm32(1);
        try cg.addTag(.i32_and);
        var and_result = try WValue.toLocal(.stack, cg, Type.bool);
        defer and_result.free(cg);
        const result_ptr = try cg.allocStack(result_ty);
        try cg.store(result_ptr, and_result, .bool, .{ .offset = ty.abiSize(zcu) });
        try cg.store(result_ptr, ptr_val, ty, .{});
        break :val result_ptr;
    } else val: {
        try cg.emitWValue(if (int_ty.bits > 32) .{ .imm64 = 0 } else .{ .imm32 = 0 });
        try cg.emitWValue(ptr_val);
        try cg.emitWValue(cmp_result);
        try cg.addTag(.select);
        break :val .stack;
    };
    defer ptr_val.free(cg);

    return cg.finishAir(inst, result, &.{ extra.ptr, extra.expected_value, extra.new_value });
}

fn airAtomicLoad(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const atomic_load = cg.air.instructions.items(.data)[@backingInt(inst)].atomic_load;
    const ptr = try cg.resolveInst(atomic_load.ptr);
    const ty = cg.typeOfIndex(inst);

    if (cg.useAtomicFeature()) {
        try cg.emitAtomicLoad(ptr, ty);
        try cg.atomicResult(ty);
    } else {
        _ = try cg.nonAtomicLoad(ptr, ty);
    }

    return cg.finishAir(inst, .stack, &.{atomic_load.ptr});
}

/// Returns the value which `@atomicRmw` stores. `old` and `operand` must not be on the stack.
fn atomicRmwValue(cg: *CodeGen, op: std.lang.AtomicRmwOp, ty: Type, old: WValue, operand: WValue) InnerError!WValue {
    if (op == .Xchg) return operand;
    if (ty.isAnyFloat()) {
        const float_ty: FloatType = .fromType(cg, ty);
        return switch (op) {
            .Add => cg.floatAdd(float_ty, old, operand),
            .Sub => cg.floatSub(float_ty, old, operand),
            .Max => cg.floatMax(float_ty, old, operand, false, false),
            .Min => cg.floatMin(float_ty, old, operand, false, false),
            .Xchg, .And, .Nand, .Or, .Xor => unreachable,
        };
    }
    const int_ty: IntType = .fromType(cg, ty);
    return switch (op) {
        .Add => cg.intWrap(int_ty, try cg.intAdd(int_ty, old, operand)),
        .Sub => cg.intWrap(int_ty, try cg.intSub(int_ty, old, operand)),
        .And => cg.intAnd(int_ty, old, operand),
        .Nand => cg.intNot(int_ty, try cg.intAnd(int_ty, old, operand)),
        .Or => cg.intOr(int_ty, old, operand),
        .Xor => cg.intXor(int_ty, old, operand),
        .Max => cg.intMax(int_ty, old, operand),
        .Min => cg.intMin(int_ty, old, operand),
        .Xchg => unreachable,
    };
}

/// Returns null if there is no instruction for the operation.
fn atomicRmwOpcode(cg: *CodeGen, op: std.lang.AtomicRmwOp, ty: Type) ?std.wasm.AtomicsOpcode {
    const abi_size = ty.abiSize(cg.pt.zcu);
    switch (op) {
        .Xchg => {},
        .And, .Or, .Xor => {},
        // The result would not be wrapped to the bits of a type like `u5`.
        .Add, .Sub => if (ty.isAnyFloat() or IntType.fromType(cg, ty).bits != abi_size * 8) return null,
        .Nand, .Max, .Min => return null,
    }
    return switch (abi_size) {
        1 => switch (op) {
            .Xchg => .i32_atomic_rmw8_xchg_u,
            .Add => .i32_atomic_rmw8_add_u,
            .Sub => .i32_atomic_rmw8_sub_u,
            .And => .i32_atomic_rmw8_and_u,
            .Or => .i32_atomic_rmw8_or_u,
            .Xor => .i32_atomic_rmw8_xor_u,
            .Nand, .Max, .Min => unreachable,
        },
        2 => switch (op) {
            .Xchg => .i32_atomic_rmw16_xchg_u,
            .Add => .i32_atomic_rmw16_add_u,
            .Sub => .i32_atomic_rmw16_sub_u,
            .And => .i32_atomic_rmw16_and_u,
            .Or => .i32_atomic_rmw16_or_u,
            .Xor => .i32_atomic_rmw16_xor_u,
            .Nand, .Max, .Min => unreachable,
        },
        4 => switch (op) {
            .Xchg => .i32_atomic_rmw_xchg,
            .Add => .i32_atomic_rmw_add,
            .Sub => .i32_atomic_rmw_sub,
            .And => .i32_atomic_rmw_and,
            .Or => .i32_atomic_rmw_or,
            .Xor => .i32_atomic_rmw_xor,
            .Nand, .Max, .Min => unreachable,
        },
        8 => switch (op) {
            .Xchg => .i64_atomic_rmw_xchg,
            .Add => .i64_atomic_rmw_add,
            .Sub => .i64_atomic_rmw_sub,
            .And => .i64_atomic_rmw_and,
            .Or => .i64_atomic_rmw_or,
            .Xor => .i64_atomic_rmw_xor,
            .Nand, .Max, .Min => unreachable,
        },
        else => null,
    };
}

fn airAtomicRmw(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = cg.air.extraData(Air.AtomicRmw, pl_op.payload).data;

    const ptr = try cg.resolveInst(pl_op.operand);
    const operand = try cg.resolveInst(extra.operand);
    const ty = cg.typeOfIndex(inst);
    const op: std.lang.AtomicRmwOp = extra.op();

    const result: WValue = if (!cg.useAtomicFeature()) result: {
        const loaded = try cg.nonAtomicLoad(ptr, ty);
        const old = try loaded.toLocal(cg, ty);

        try cg.emitMemBase(ptr);
        const new = try cg.atomicRmwValue(op, ty, old, operand);
        try cg.storeAfterMemBase(ptr, new, ty, 0);
        break :result old;
    } else if (cg.atomicRmwOpcode(op, ty)) |opcode| result: {
        try cg.emitMemBase(ptr);
        try cg.emitAtomicOperand(ty, operand);
        try cg.addAtomicMemArg(opcode, cg.atomicMemArg(ptr, ty));
        try cg.atomicResult(ty);
        break :result .stack;
    } else result: {
        // Try to exchange the value until no other thread has changed it in the meantime.
        const raw_ty = cg.atomicRawType(ty);
        const raw_int_ty: IntType = .fromType(cg, raw_ty);
        const old = try cg.allocLocal(ty);
        try cg.emitAtomicLoad(ptr, ty);
        var old_raw = try WValue.toLocal(.stack, cg, raw_ty);
        defer old_raw.free(cg);
        var actual_raw = try cg.allocLocal(raw_ty);
        defer actual_raw.free(cg);

        try cg.startBlock(.loop, .empty);
        try cg.emitWValue(old_raw);
        try cg.atomicResult(ty);
        try cg.addLocal(.local_set, old.local);

        try cg.emitMemBase(ptr);
        try cg.emitWValue(old_raw);
        const new = try cg.atomicRmwValue(op, ty, old, operand);
        try cg.emitAtomicOperand(ty, new);
        try cg.addAtomicCmpxchg(ptr, ty);
        try cg.addLocal(.local_tee, actual_raw.local);
        _ = try cg.intCmp(raw_int_ty, .neq, .stack, old_raw);
        try cg.emitWValue(actual_raw);
        try cg.addLocal(.local_set, old_raw.local);
        try cg.addLabel(.br_if, 0);
        try cg.endBlock();
        break :result old;
    };

    return cg.finishAir(inst, result, &.{ pl_op.operand, extra.operand });
}

fn airAtomicStore(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const zcu = cg.pt.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const ptr = try cg.resolveInst(bin_op.lhs);
    const operand = try cg.resolveInst(bin_op.rhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const ty = ptr_ty.childType(zcu);

    if (cg.useAtomicFeature()) {
        const tag: std.wasm.AtomicsOpcode = switch (ty.abiSize(zcu)) {
            1 => .i32_atomic_store8,
            2 => .i32_atomic_store16,
            4 => .i32_atomic_store,
            8 => .i64_atomic_store,
            else => |size| return cg.fail("TODO: @atomicStore for types with abi size {d}", .{size}),
        };
        try cg.emitMemBase(ptr);
        try cg.emitAtomicOperand(ty, operand);
        try cg.addAtomicMemArg(tag, cg.atomicMemArg(ptr, ty));
    } else {
        try cg.store(ptr, operand, ty, .{});
    }

    return cg.finishAir(inst, .none, &.{ bin_op.lhs, bin_op.rhs });
}

fn airFrameAddress(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    try cg.emitWValue(cg.bottom_stack_value);
    return cg.finishAir(inst, .stack, &.{});
}

fn airRuntimeNavPtr(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const ty_nav = cg.air.instructions.items(.data)[@backingInt(inst)].ty_nav;
    const zcu = cg.pt.zcu;
    const mod = zcu.navFileScope(cg.owner_nav).mod.?;
    if (mod.single_threaded) {
        const result: WValue = .{ .nav_ref = .{
            .nav_index = ty_nav.nav,
            .offset = 0,
        } };
        return cg.finishAir(inst, result, &.{});
    }
    const tls_base_str = try zcu.intern_pool.getOrPutString(cg.gpa, zcu.comp.io, cg.pt.tid, "__tls_base", .no_embedded_nulls);
    try cg.addInst(.{ .tag = .global_get, .data = .{ .str = tls_base_str } });
    try cg.addInst(.{ .tag = .tls_nav_ref, .data = .{ .nav_index = ty_nav.nav } });
    try cg.addTag(switch (cg.ptr_size) {
        .wasm32 => .i32_add,
        .wasm64 => .i64_add,
    });
    return cg.finishAir(inst, .stack, &.{});
}

fn airAsm(cg: *CodeGen, inst: Air.Inst.Index) InnerError!void {
    const unwrapped_asm = cg.air.unwrapAsm(inst);
    const outputs = unwrapped_asm.outputs;
    const inputs = unwrapped_asm.inputs;

    const pt = cg.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const cc = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?.cc;
    const output_ty = cg.typeOfIndex(inst);

    const result: WValue = if (output_ty.hasRuntimeBits(zcu))
        try cg.allocLocal(output_ty)
    else
        .none;

    if (unwrapped_asm.source.len != 0) {
        var operand_map: assembly.OperandMap = .empty;
        defer operand_map.deinit(cg.gpa);
        var input_locals: std.ArrayList(WValue) = try .initCapacity(cg.gpa, inputs.len);
        defer {
            for (input_locals.items) |*input_local| input_local.free(cg);
            input_locals.deinit(cg.gpa);
        }

        {
            var it = unwrapped_asm.iterateOutputs();
            if (it.next()) |output| {
                const constraint = output.constraint;
                assert(output.operand == .none);
                const name = output.name;

                if (!mem.eql(u8, constraint, "=r")) {
                    return cg.fail("Self-hosted wasm backend requires output constraint to be equal \"=r\"", .{});
                }

                const gop = try operand_map.getOrPutValue(cg.gpa, name, .{ .local = result.local });
                assert(!gop.found_existing); // first value

                assert(it.next() == null);
            }
        }

        {
            var it = unwrapped_asm.iterateInputs();
            while (it.next()) |input| {
                const constraint = input.constraint;
                const operand = try cg.resolveInst(input.operand);
                const name = input.name;

                if (mem.eql(u8, constraint, "r")) {
                    const op_local = if (cc == .naked and operand == .local)
                        operand
                    else blk: {
                        try cg.emitWValue(operand);
                        const loc = try WValue.toLocal(.stack, cg, cg.typeOf(input.operand));
                        input_locals.appendAssumeCapacity(loc);
                        break :blk loc;
                    };

                    const gop = try operand_map.getOrPutValue(cg.gpa, name, .{ .local = op_local.local });
                    if (gop.found_existing) {
                        return cg.fail("Duplicate asm variable name \"{s}\"", .{name});
                    }
                } else if (mem.eql(u8, constraint, "i") or mem.eql(u8, constraint, "X")) {
                    const resolved_op: assembly.Operand = blk: {
                        if (input.operand.toInterned()) |interned| {
                            const val: Value = .fromInterned(interned);
                            switch (ip.indexToKey(val.toIntern())) {
                                .int => {
                                    const imm: i64 = if (val.typeOf(zcu).intInfo(zcu).signedness == .signed)
                                        val.toSignedInt(zcu)
                                    else
                                        @bitCast(val.toUnsignedInt(zcu));
                                    break :blk .{ .imm = imm };
                                },
                                inline .func, .@"extern" => |x| break :blk .{ .func_nav = x.owner_nav },
                                .ptr => |ptr| if (ptr.byte_offset == 0) switch (ptr.base_addr) {
                                    .nav => |nav| if (ip.isFunctionType(ip.getNav(nav).resolved.?.type)) {
                                        break :blk .{ .func_nav = nav };
                                    },
                                    else => {},
                                },
                                else => {},
                            }
                        }
                        switch (operand) {
                            .imm32 => |imm| break :blk .{ .imm = imm },
                            .imm64 => |imm| break :blk .{ .imm = @bitCast(imm) },
                            .nav_ref => |nav_ref| if (nav_ref.offset == 0 and ip.isFunctionType(ip.getNav(nav_ref.nav_index).resolved.?.type)) {
                                break :blk .{ .func_nav = nav_ref.nav_index };
                            },
                            else => {},
                        }
                        if (mem.eql(u8, constraint, "i")) {
                            return cg.fail("asm input with constraint \"i\" is not an immediate constant", .{});
                        }
                        const op_local = if (cc == .naked and operand == .local)
                            operand
                        else loc_blk: {
                            try cg.emitWValue(operand);
                            const loc = try WValue.toLocal(.stack, cg, cg.typeOf(input.operand));
                            input_locals.appendAssumeCapacity(loc);
                            break :loc_blk loc;
                        };
                        break :blk .{ .local = op_local.local };
                    };

                    const gop = try operand_map.getOrPutValue(cg.gpa, name, resolved_op);
                    if (gop.found_existing) {
                        return cg.fail("Duplicate asm variable name \"{s}\"", .{name});
                    }
                } else {
                    return cg.fail("Self-hosted wasm backend requires input constraint to be \"r\", \"i\", or \"X\"", .{});
                }
            }
        }

        try assembly.assemble(cg, unwrapped_asm.source, &operand_map);
    }

    var bt = cg.liveness.iterateBigTomb(inst);
    for (outputs) |output| if (output != .none) cg.feed(&bt, output);
    for (inputs) |input| cg.feed(&bt, input);
    return cg.finishAirResult(inst, result);
}

fn typeOf(cg: *const CodeGen, inst: Air.Inst.Ref) Type {
    const zcu = cg.pt.zcu;
    return cg.air.typeOf(inst, &zcu.intern_pool);
}

fn typeOfIndex(cg: *const CodeGen, inst: Air.Inst.Index) Type {
    const zcu = cg.pt.zcu;
    return cg.air.typeOfIndex(inst, &zcu.intern_pool);
}

fn canonicalScalarLeafType(cg: *const CodeGen, ty: Type) ?Type {
    return canonicalScalarLeafTypeForTarget(ty, cg.pt.zcu, cg.target);
}

fn canonicalScalarLeafTypeForTarget(ty: Type, zcu: *const Zcu, target: *const std.Target) ?Type {
    if (!ty.hasRuntimeBits(zcu)) return null;
    if (isByRef(ty, zcu, target)) return null;

    return switch (ty.zigTypeTag(zcu)) {
        .bool => .bool,
        .error_set => .anyerror,
        .pointer, .@"fn" => .usize,
        .int, .@"enum" => {
            const bits = ty.intInfo(zcu).bits;
            if (bits == 0 or bits > 64) return null;
            return ty;
        },
        .float => switch (ty.floatBits(target)) {
            16, 32, 64 => ty,
            else => null,
        },
        .@"struct", .@"union" => {
            if (ty.containerLayout(zcu) != .@"packed") return null;
            const backing_ty = ty.backingIntType(zcu);
            if (backing_ty.intInfo(zcu).bits > 64) return null;
            return backing_ty;
        },
        .optional => {
            if (!ty.optionalReprIsPayload(zcu)) {
                if (!ty.optionalChild(zcu).hasRuntimeBits(zcu)) return .bool;
                return null;
            }
            return canonicalScalarLeafTypeForTarget(ty.optionalChild(zcu), zcu, target);
        },
        .error_union => {
            if (ty.errorUnionPayload(zcu).hasRuntimeBits(zcu)) return null;
            return .anyerror;
        },
        .vector => {
            if (determineSimdStoreStrategy(ty, zcu, target) != .direct) return null;
            return ty;
        },
        else => null,
    };
}

fn scalarLeafTypesCompatible(cg: *const CodeGen, leaf_ty: Type, access_ty: Type) bool {
    const zcu = cg.pt.zcu;
    const canon_leaf = cg.canonicalScalarLeafType(leaf_ty) orelse return false;
    const canon_access = cg.canonicalScalarLeafType(access_ty) orelse return false;

    if (canon_leaf.abiSize(zcu) != canon_access.abiSize(zcu)) return false;
    if (typeToValtype(canon_leaf, zcu, cg.target) != typeToValtype(canon_access, zcu, cg.target)) return false;

    const leaf_tag = canon_leaf.zigTypeTag(zcu);
    const access_tag = canon_access.zigTypeTag(zcu);

    if (canon_leaf.toIntern() == canon_access.toIntern()) return true;

    // An error is the same as an integer that uses all of its bits.
    const error_int: InternPool.Index = switch (Type.anyerror.abiSize(zcu)) {
        1 => .u8_type,
        2 => .u16_type,
        4 => .u32_type,
        else => unreachable,
    };
    if ((leaf_tag == .error_set or canon_leaf.toIntern() == error_int) and
        (access_tag == .error_set or canon_access.toIntern() == error_int))
    {
        return true;
    }

    if (canon_leaf.isAbiInt(zcu) and canon_access.isAbiInt(zcu)) {
        const leaf_int = IntType.fromType(cg, canon_leaf);
        const access_int = IntType.fromType(cg, canon_access);
        return leaf_int.bits == access_int.bits and leaf_int.is_signed == access_int.is_signed;
    }

    return false;
}

fn flattenScalarizableType(
    cg: *const CodeGen,
    ty: Type,
    base_offset: u32,
    out_fields: *std.ArrayList(PromotedField),
) !bool {
    const zcu = cg.pt.zcu;
    const abi_size = ty.abiSize(zcu);
    if (abi_size > max_sroa_bytes) return false;
    if (!ty.hasRuntimeBits(zcu)) return true;

    const start_idx = out_fields.items.len;
    if (!(try cg.flattenScalarizableTypeInner(ty, base_offset, out_fields))) return false;

    const slice = out_fields.items[start_idx..];
    std.mem.sort(PromotedField, slice, {}, struct {
        fn lessThan(_: void, a: PromotedField, b: PromotedField) bool {
            return a.offset < b.offset;
        }
    }.lessThan);

    for (slice, 0..) |f, i| {
        if (f.size == 0) return false;
        if (f.offset < base_offset or f.offset + f.size > base_offset + @as(u32, @intCast(abi_size))) return false;
        if (i > 0) {
            const prev = slice[i - 1];
            if (prev.offset + prev.size > f.offset) return false;
        }
    }
    return true;
}

fn isNonBitpackedPtr(ptr_info: InternPool.Key.PtrType) bool {
    return (ptr_info.flags.vector_index != .none or ptr_info.packed_offset.host_size == 0) and
        ptr_info.packed_offset.bit_offset == 0;
}

fn vectorIndexByteOffset(ptr_info: InternPool.Key.PtrType, elem_size: u32) u32 {
    return switch (ptr_info.flags.vector_index) {
        .none => 0,
        else => |index| @as(u32, @backingInt(index)) * elem_size,
    };
}

fn flattenScalarizableTypeInner(
    cg: *const CodeGen,
    ty: Type,
    base_offset: u32,
    out_fields: *std.ArrayList(PromotedField),
) !bool {
    const pt = cg.pt;
    const zcu = pt.zcu;

    if (!ty.hasRuntimeBits(zcu)) return true;
    if (ty.abiSize(zcu) > max_sroa_bytes) return false;

    if (!isByRef(ty, zcu, cg.target)) {
        const canon_ty = cg.canonicalScalarLeafType(ty) orelse return false;
        if (out_fields.items.len >= max_sroa_leaves) return false;
        try out_fields.append(cg.gpa, .{
            .offset = base_offset,
            .size = @intCast(canon_ty.abiSize(zcu)),
            .ty = canon_ty,
            .local = 0,
        });
        return true;
    }

    if (ty.isSlice(zcu)) {
        if (out_fields.items.len + 2 > max_sroa_leaves) return false;
        const ptr_bytes = cg.ptrSize();
        try out_fields.append(cg.gpa, .{
            .offset = base_offset,
            .size = ptr_bytes,
            .ty = .usize,
            .local = 0,
        });
        try out_fields.append(cg.gpa, .{
            .offset = base_offset + ptr_bytes,
            .size = ptr_bytes,
            .ty = .usize,
            .local = 0,
        });
        return true;
    }

    switch (ty.zigTypeTag(zcu)) {
        .int, .@"enum" => {
            if (ty.abiSize(zcu) != 16 or ty.intInfo(zcu).bits != 128) return false;
            if (out_fields.items.len + 2 > max_sroa_leaves) return false;
            try out_fields.append(cg.gpa, .{
                .offset = base_offset,
                .size = 8,
                .ty = .u64,
                .local = 0,
            });
            try out_fields.append(cg.gpa, .{
                .offset = base_offset + 8,
                .size = 8,
                .ty = .u64,
                .local = 0,
            });
            return true;
        },
        .@"struct" => {
            const layout = ty.containerLayout(zcu);
            if (layout != .auto and layout != .@"extern") return false;
            const field_count = ty.structFieldCount(zcu);
            for (0..field_count) |field_idx| {
                if ((try ty.structFieldValueComptime(pt, field_idx)) != null) continue;
                const field_ty = ty.fieldType(field_idx, zcu);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                const field_off: u32 = @intCast(ty.structFieldOffset(field_idx, zcu));
                if (!(try cg.flattenScalarizableTypeInner(field_ty, base_offset + field_off, out_fields))) {
                    return false;
                }
            }
            return true;
        },
        .array, .vector => |tag| {
            const elem_ty = ty.childType(zcu);
            if (!elem_ty.hasRuntimeBits(zcu)) return true;
            const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
            const len = switch (tag) {
                .array => ty.arrayLenIncludingSentinel(zcu),
                .vector => ty.vectorLen(zcu),
                else => unreachable,
            };
            if (len > max_sroa_leaves) return false;
            for (0..@as(usize, @intCast(len))) |idx| {
                const elem_off = base_offset + @as(u32, @intCast(idx)) * elem_size;
                if (!(try cg.flattenScalarizableTypeInner(elem_ty, elem_off, out_fields))) {
                    return false;
                }
            }
            return true;
        },
        .optional => {
            const pl_ty = ty.optionalChild(zcu);
            if (ty.optionalReprIsPayload(zcu)) {
                return cg.flattenScalarizableTypeInner(pl_ty, base_offset, out_fields);
            }
            if (pl_ty.hasRuntimeBits(zcu)) {
                if (!(try cg.flattenScalarizableTypeInner(pl_ty, base_offset, out_fields))) {
                    return false;
                }
            }
            if (out_fields.items.len >= max_sroa_leaves) return false;
            try out_fields.append(cg.gpa, .{
                .offset = base_offset + @as(u32, @intCast(pl_ty.abiSize(zcu))),
                .size = 1,
                .ty = .u8,
                .local = 0,
            });
            return true;
        },
        .error_union => {
            const pl_ty = ty.errorUnionPayload(zcu);
            const err_off: u32 = @intCast(errUnionErrorOffset(pl_ty, zcu));
            const pl_off: u32 = @intCast(errUnionPayloadOffset(pl_ty, zcu));
            if (out_fields.items.len >= max_sroa_leaves) return false;
            try out_fields.append(cg.gpa, .{
                .offset = base_offset + err_off,
                .size = @intCast(Type.anyerror.abiSize(zcu)),
                .ty = .anyerror,
                .local = 0,
            });
            if (pl_ty.hasRuntimeBits(zcu)) {
                if (!(try cg.flattenScalarizableTypeInner(pl_ty, base_offset + pl_off, out_fields))) {
                    return false;
                }
            }
            return true;
        },
        else => return false,
    }
}

const SroaAnalysis = struct {
    const RefKind = enum { ptr, byref_val };

    const RefInfo = struct {
        root_id: u32,
        offset: u32,
        kind: RefKind,
    };

    const CandidateRoot = struct {
        inst: Air.Inst.Index,
        ty: Type,
        size: u32,
        fields_start: u32,
        fields_len: u32,
        scalar_access_count: u32 = 0,
        has_whole_mem_load: bool = false,
        has_whole_mem_store: bool = false,
        escaped: bool = false,
        demoted: bool = false,
        is_split_eu: bool = false,
    };

    const EscapeEdge = struct {
        from_root: u32,
        to_root: u32,
    };

    const CopyEdge = struct {
        dst_root: u32,
        dst_offset: u32,
        src_root: u32,
        src_offset: u32,
        size: u32,
    };

    cg: *CodeGen,
    roots: std.ArrayList(CandidateRoot) = .empty,
    all_fields: std.ArrayList(PromotedField) = .empty,
    temp_fields: std.ArrayList(PromotedField) = .empty,
    inst_refs: std.AutoHashMapUnmanaged(Air.Inst.Index, RefInfo) = .empty,
    escape_edges: std.ArrayList(EscapeEdge) = .empty,
    copy_edges: std.ArrayList(CopyEdge) = .empty,

    fn deinit(self: *SroaAnalysis) void {
        const gpa = self.cg.gpa;
        self.roots.deinit(gpa);
        self.all_fields.deinit(gpa);
        self.temp_fields.deinit(gpa);
        self.inst_refs.deinit(gpa);
        self.escape_edges.deinit(gpa);
        self.copy_edges.deinit(gpa);
    }

    fn rootFields(self: *const SroaAnalysis, root_id: u32) []const PromotedField {
        const r = self.roots.items[root_id];
        return self.all_fields.items[r.fields_start..][0..r.fields_len];
    }

    fn rootFieldsMut(self: *SroaAnalysis, root_id: u32) []PromotedField {
        const r = self.roots.items[root_id];
        return self.all_fields.items[r.fields_start..][0..r.fields_len];
    }

    fn markRangeRead(self: *SroaAnalysis, root_id: u32, offset: u32, size: u32) bool {
        if (size == 0) return false;
        const end = offset + size;
        var changed = false;
        for (self.rootFieldsMut(root_id)) |*f| {
            if (f.offset < end and f.offset + f.size > offset) {
                if (!f.is_read) {
                    f.is_read = true;
                    changed = true;
                }
                if (offset <= f.offset and end >= f.offset + f.size) {
                    if (!f.has_full_access) {
                        f.has_full_access = true;
                        changed = true;
                    }
                } else {
                    if (!f.has_sublane_access) {
                        f.has_sublane_access = true;
                        changed = true;
                    }
                }
            }
            if (f.offset >= end) break;
        }
        return changed;
    }

    fn hasSublaneOnlyVectorRead(self: *const SroaAnalysis, root_id: u32) bool {
        const zcu = self.cg.pt.zcu;
        var found_sublane = false;
        for (self.rootFields(root_id)) |f| {
            if (f.ty.zigTypeTag(zcu) == .vector and f.is_read) {
                if (f.has_full_access) return false;
                if (f.has_sublane_access) found_sublane = true;
            }
        }
        return found_sublane;
    }

    fn markIsNullRead(self: *SroaAnalysis, root_id: u32, offset: u32, optional_ty: Type) void {
        const zcu = self.cg.pt.zcu;
        self.roots.items[root_id].scalar_access_count += 1;
        const payload_ty = optional_ty.optionalChild(zcu);
        if (!optional_ty.optionalReprIsPayload(zcu)) {
            if (!payload_ty.hasRuntimeBits(zcu)) return;
            const tag_off = offset + @as(u32, @intCast(payload_ty.abiSize(zcu)));
            _ = self.markRangeRead(root_id, tag_off, 1);
        } else {
            const read_ty: Type = if (payload_ty.zigTypeTag(zcu) == .error_set) .anyerror else .usize;
            _ = self.markRangeRead(root_id, offset, @intCast(read_ty.abiSize(zcu)));
        }
    }

    fn tryAddCandidateRoot(self: *SroaAnalysis, inst: Air.Inst.Index, ty: Type, kind: RefKind) !bool {
        const zcu = self.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return false;

        self.temp_fields.clearRetainingCapacity();
        if (!(try self.cg.flattenScalarizableType(ty, 0, &self.temp_fields))) return false;
        if (self.temp_fields.items.len == 0) return false;

        const root_id: u32 = @intCast(self.roots.items.len);
        const fields_start: u32 = @intCast(self.all_fields.items.len);
        const fields_len: u32 = @intCast(self.temp_fields.items.len);

        try self.all_fields.appendSlice(self.cg.gpa, self.temp_fields.items);
        try self.roots.append(self.cg.gpa, .{
            .inst = inst,
            .ty = ty,
            .size = @intCast(ty.abiSize(zcu)),
            .fields_start = fields_start,
            .fields_len = fields_len,
        });
        try self.inst_refs.put(self.cg.gpa, inst, .{
            .root_id = root_id,
            .offset = 0,
            .kind = kind,
        });
        return true;
    }

    fn tryAddSplitEuRoot(self: *SroaAnalysis, inst: Air.Inst.Index, ty: Type) !bool {
        const zcu = self.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return false;
        if (ty.zigTypeTag(zcu) != .error_union) return false;
        if (ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) return false;
        const pl_ty = ty.errorUnionPayload(zcu);
        if (!pl_ty.hasRuntimeBits(zcu) or !isByRef(pl_ty, zcu, self.cg.target)) return false;

        const ptr_bytes = self.cg.ptrSize();
        const root_id: u32 = @intCast(self.roots.items.len);
        const fields_start: u32 = @intCast(self.all_fields.items.len);

        try self.all_fields.append(self.cg.gpa, .{
            .offset = 0,
            .size = ptr_bytes,
            .ty = .usize,
            .local = 0,
        });
        try self.all_fields.append(self.cg.gpa, .{
            .offset = ptr_bytes,
            .size = @intCast(Type.anyerror.abiSize(self.cg.pt.zcu)),
            .ty = .anyerror,
            .local = 0,
        });
        try self.roots.append(self.cg.gpa, .{
            .inst = inst,
            .ty = ty,
            .size = @intCast(ty.abiSize(zcu)),
            .fields_start = fields_start,
            .fields_len = 2,
            .is_split_eu = true,
        });
        try self.inst_refs.put(self.cg.gpa, inst, .{
            .root_id = root_id,
            .offset = 0,
            .kind = .byref_val,
        });
        return true;
    }

    fn getRef(self: *const SroaAnalysis, op: Air.Inst.Ref) ?RefInfo {
        const idx = op.toIndex() orelse return null;
        return self.inst_refs.get(idx);
    }

    fn markEscaped(self: *SroaAnalysis, op: Air.Inst.Ref) void {
        if (self.getRef(op)) |ref| {
            self.roots.items[ref.root_id].escaped = true;
        }
    }

    fn checkScalarAccess(self: *const SroaAnalysis, root_id: u32, offset: u32, access_ty: Type) bool {
        if (self.roots.items[root_id].is_split_eu) return false;
        const zcu = self.cg.pt.zcu;
        if (!access_ty.hasRuntimeBits(zcu)) return true;
        const fields = self.rootFields(root_id);
        for (fields) |f| {
            if (offset >= f.offset and offset < f.offset + f.size) {
                if (f.offset == offset and self.cg.scalarLeafTypesCompatible(f.ty, access_ty)) {
                    return true;
                }
                if (f.ty.zigTypeTag(zcu) == .vector) {
                    const vec_elem_ty = f.ty.childType(zcu);
                    const elem_size: u32 = @intCast(vec_elem_ty.abiSize(zcu));
                    const access_size: u32 = @intCast(access_ty.abiSize(zcu));
                    return elem_size > 0 and
                        (offset - f.offset) % elem_size == 0 and
                        offset + access_size <= f.offset + f.size and
                        self.cg.scalarLeafTypesCompatible(vec_elem_ty, access_ty);
                }
                return false;
            }
            if (f.offset > offset) break;
        }
        return false;
    }

    fn checkSubAggregateAccess(self: *SroaAnalysis, root_id: u32, offset: u32, sub_ty: Type) !bool {
        if (self.roots.items[root_id].is_split_eu) return false;
        const zcu = self.cg.pt.zcu;
        if (!sub_ty.hasRuntimeBits(zcu)) return true;
        const sub_size: u32 = @intCast(sub_ty.abiSize(zcu));
        const root = self.roots.items[root_id];
        if (offset + sub_size > root.size) return false;

        self.temp_fields.clearRetainingCapacity();
        if (!(try self.cg.flattenScalarizableType(sub_ty, offset, &self.temp_fields))) return false;

        const root_fields = self.rootFields(root_id);
        const end = offset + sub_size;
        var start_idx: usize = root_fields.len;
        var end_idx: usize = root_fields.len;
        for (root_fields, 0..) |f, i| {
            if (f.offset < offset and f.offset + f.size > offset) return false;
            if (f.offset < end and f.offset + f.size > end) return false;
            if (start_idx == root_fields.len and f.offset >= offset) start_idx = i;
            if (f.offset >= end) {
                end_idx = i;
                break;
            }
        }
        const sub_root_fields = if (start_idx <= end_idx) root_fields[start_idx..end_idx] else root_fields[0..0];
        if (sub_root_fields.len != self.temp_fields.items.len) return false;
        for (sub_root_fields, self.temp_fields.items) |rf, tf| {
            if (rf.offset != tf.offset or rf.size != tf.size) return false;
            if (!self.cg.scalarLeafTypesCompatible(rf.ty, tf.ty)) return false;
        }
        return true;
    }

    fn checkAccess(self: *SroaAnalysis, root_id: u32, offset: u32, ty: Type) !bool {
        const zcu = self.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return true;
        if (isByRef(ty, zcu, self.cg.target)) {
            return self.checkSubAggregateAccess(root_id, offset, ty);
        } else {
            return self.checkScalarAccess(root_id, offset, ty);
        }
    }

    fn checkIsNullAccess(self: *const SroaAnalysis, root_id: u32, offset: u32, optional_ty: Type) bool {
        const zcu = self.cg.pt.zcu;
        const payload_ty = optional_ty.optionalChild(zcu);
        if (!optional_ty.optionalReprIsPayload(zcu)) {
            if (!payload_ty.hasRuntimeBits(zcu)) return false;
            const tag_off = offset + @as(u32, @intCast(payload_ty.abiSize(zcu)));
            return self.checkScalarAccess(root_id, tag_off, .u8);
        } else if (payload_ty.isSlice(zcu)) {
            return self.checkScalarAccess(root_id, offset, .usize);
        } else if (payload_ty.zigTypeTag(zcu) == .error_set) {
            return self.checkScalarAccess(root_id, offset, .anyerror);
        } else {
            return self.checkScalarAccess(root_id, offset, .usize);
        }
    }

    fn constIndex(self: *const SroaAnalysis, op: Air.Inst.Ref) ?u32 {
        const zcu = self.cg.pt.zcu;
        const ip_idx = op.toInterned() orelse return null;
        const val = Value.fromInterned(ip_idx);
        if (val.isUndef(zcu)) return null;
        const int_val = val.toUnsignedInt(zcu);
        return std.math.cast(u32, int_val);
    }

    fn scanBody(self: *SroaAnalysis, body: []const Air.Inst.Index) InnerError!void {
        for (body) |inst| {
            try self.scanInst(inst);
        }
    }

    fn escapeAllOperands(self: *SroaAnalysis, inst: Air.Inst.Index) void {
        const tags = self.cg.air.instructions.items(.tag);
        const datas = self.cg.air.instructions.items(.data);
        const tag = tags[@backingInt(inst)];
        const data = datas[@backingInt(inst)];

        switch (tag) {
            .arg,
            .alloc,
            .ret_ptr,
            .breakpoint,
            .dbg_stmt,
            .dbg_empty_stmt,
            .unreach,
            .trap,
            .repeat,
            .wasm_memory_size,
            .err_return_trace,
            .save_err_return_trace_index,
            .frame_addr,
            .ret_addr,
            .c_va_end,
            .c_va_start,
            .work_item_id,
            .work_group_size,
            .work_group_id,
            .runtime_nav_ptr,
            => {},

            .not,
            .bit_cast,
            .bit_cast_safe,
            .ptr_cast,
            .ptr_from_int,
            .int_from_ptr,
            .error_cast,
            .error_from_int,
            .int_from_error,
            .union_from_enum,
            .load,
            .fpext,
            .fptrunc,
            .int_cast,
            .int_cast_safe,
            .trunc,
            .optional_payload,
            .optional_payload_ptr,
            .optional_payload_ptr_set,
            .wrap_optional,
            .unwrap_errunion_payload,
            .unwrap_errunion_err,
            .unwrap_errunion_payload_ptr,
            .unwrap_errunion_err_ptr,
            .errunion_payload_ptr_set,
            .wrap_errunion_payload,
            .wrap_errunion_err,
            .slice_ptr,
            .slice_len,
            .ptr_slice_len_ptr,
            .ptr_slice_ptr_ptr,
            .array_to_slice,
            .array_to_vector,
            .int_from_float,
            .int_from_float_optimized,
            .int_from_float_safe,
            .int_from_float_optimized_safe,
            .float_from_int,
            .splat,
            .get_union_tag,
            .clz,
            .ctz,
            .popcount,
            .byte_swap,
            .bit_reverse,
            .abs,
            .addrspace_cast,
            .error_set_has_value,
            .c_va_arg,
            .c_va_copy,
            => self.markEscaped(data.ty_op.operand),

            .is_null,
            .is_non_null,
            .is_null_ptr,
            .is_non_null_ptr,
            .is_err,
            .is_non_err,
            .is_err_ptr,
            .is_non_err_ptr,
            .ret,
            .ret_safe,
            .ret_load,
            .is_named_enum_value,
            .tag_name,
            .error_name,
            .sqrt,
            .sin,
            .cos,
            .tan,
            .exp,
            .exp2,
            .log,
            .log2,
            .log10,
            .floor,
            .ceil,
            .round,
            .trunc_float,
            .neg,
            .neg_optimized,
            .cmp_lte_errors_len,
            .set_err_return_trace,
            => self.markEscaped(data.un_op),

            .add,
            .add_safe,
            .add_optimized,
            .add_wrap,
            .add_sat,
            .sub,
            .sub_safe,
            .sub_optimized,
            .sub_wrap,
            .sub_sat,
            .mul,
            .mul_safe,
            .mul_optimized,
            .mul_wrap,
            .mul_sat,
            .div_float,
            .div_float_optimized,
            .div_trunc,
            .div_trunc_optimized,
            .div_floor,
            .div_floor_optimized,
            .div_ceil,
            .div_ceil_optimized,
            .div_exact,
            .div_exact_optimized,
            .rem,
            .rem_optimized,
            .mod,
            .mod_optimized,
            .bit_and,
            .bit_or,
            .xor,
            .cmp_lt,
            .cmp_lt_optimized,
            .cmp_lte,
            .cmp_lte_optimized,
            .cmp_eq,
            .cmp_eq_optimized,
            .cmp_gte,
            .cmp_gte_optimized,
            .cmp_gt,
            .cmp_gt_optimized,
            .cmp_neq,
            .cmp_neq_optimized,
            .store,
            .store_safe,
            .array_elem_val,
            .slice_elem_val,
            .ptr_elem_val,
            .legalize_vec_elem_val,
            .shl,
            .shl_exact,
            .shl_sat,
            .shr,
            .shr_exact,
            .set_union_tag,
            .min,
            .max,
            .memcpy,
            .memmove,
            .memset,
            .memset_safe,
            .atomic_store_unordered,
            .atomic_store_monotonic,
            .atomic_store_release,
            .atomic_store_seq_cst,
            => {
                self.markEscaped(data.bin_op.lhs);
                self.markEscaped(data.bin_op.rhs);
            },

            .ptr_add,
            .ptr_sub,
            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            .slice,
            .slice_elem_ptr,
            .ptr_elem_ptr,
            => {
                const bin = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                self.markEscaped(bin.lhs);
                self.markEscaped(bin.rhs);
            },

            .block, .loop => {},
            .dbg_inline_block => {},

            .struct_field_ptr, .agg_field_val, .spirv_runtime_array_len => {
                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                self.markEscaped(extra.struct_operand);
            },
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            => self.markEscaped(data.ty_op.operand),

            .field_parent_ptr => {
                const extra = self.cg.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                self.markEscaped(extra.field_ptr);
            },

            .br, .switch_dispatch => self.markEscaped(data.br.operand),

            .cond_br,
            .switch_br,
            .loop_switch_br,
            .@"try",
            .try_cold,
            .wasm_memory_grow,
            .dbg_var_ptr,
            .dbg_var_val,
            .dbg_arg_inline,
            => self.markEscaped(data.pl_op.operand),

            .try_ptr, .try_ptr_cold => {
                const extra = self.cg.air.extraData(Air.TryPtr, data.ty_pl.payload).data;
                self.markEscaped(extra.ptr);
            },

            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                self.markEscaped(data.pl_op.operand);
                const extra = self.cg.air.extraData(Air.Call, data.pl_op.payload);
                const args: []const Air.Inst.Ref = @ptrCast(self.cg.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |arg| self.markEscaped(arg);
            },

            .legalize_compiler_rt_call => {
                const unwrapped = self.cg.air.unwrapCompilerRtCall(inst);
                for (unwrapped.args) |arg| self.markEscaped(arg);
            },

            .aggregate_init => {
                const res_ty = self.cg.typeOfIndex(inst);
                const elements_len = @as(usize, @intCast(res_ty.arrayLen(self.cg.pt.zcu)));
                const elements: []const Air.Inst.Ref = @ptrCast(self.cg.air.extra.items[data.ty_pl.payload..][0..elements_len]);
                for (elements) |elem| self.markEscaped(elem);
            },

            .union_init => {
                const extra = self.cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                self.markEscaped(extra.init);
            },

            .prefetch => self.markEscaped(data.prefetch.ptr),

            .mul_add, .legalize_vec_store_elem => {
                const bin = self.cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                self.markEscaped(data.pl_op.operand);
                self.markEscaped(bin.lhs);
                self.markEscaped(bin.rhs);
            },
            .select => {
                const bin = self.cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                if (data.pl_op.operand.toIndex()) |pred_idx| {
                    if (!self.cg.cmp_vector_reduce_only.contains(pred_idx)) {
                        self.markEscaped(data.pl_op.operand);
                    }
                } else {
                    self.markEscaped(data.pl_op.operand);
                }
                self.markEscaped(bin.lhs);
                self.markEscaped(bin.rhs);
            },

            .shuffle_one => {
                const unwrapped = self.cg.air.unwrapShuffleOne(self.cg.pt.zcu, inst);
                self.markEscaped(unwrapped.operand);
            },
            .shuffle_two => {
                const unwrapped = self.cg.air.unwrapShuffleTwo(self.cg.pt.zcu, inst);
                self.markEscaped(unwrapped.operand_a);
                self.markEscaped(unwrapped.operand_b);
            },
            .cmp_vector, .cmp_vector_optimized => {
                const extra = self.cg.air.extraData(Air.VectorCmp, data.ty_pl.payload).data;
                self.markEscaped(extra.lhs);
                self.markEscaped(extra.rhs);
            },
            .reduce, .reduce_optimized => {
                if (data.reduce.operand.toIndex()) |op_idx| {
                    if (!self.cg.cmp_vector_reduce_only.contains(op_idx)) {
                        self.markEscaped(data.reduce.operand);
                    }
                } else {
                    self.markEscaped(data.reduce.operand);
                }
            },

            .atomic_load => self.markEscaped(data.atomic_load.ptr),
            .atomic_rmw => {
                const extra = self.cg.air.extraData(Air.AtomicRmw, data.pl_op.payload).data;
                self.markEscaped(data.pl_op.operand);
                self.markEscaped(extra.operand);
            },
            .cmpxchg_weak, .cmpxchg_strong => {
                const extra = self.cg.air.extraData(Air.Cmpxchg, data.ty_pl.payload).data;
                self.markEscaped(extra.ptr);
                self.markEscaped(extra.expected_value);
                self.markEscaped(extra.new_value);
            },

            .assembly => {
                const unwrapped = self.cg.air.unwrapAsm(inst);
                for (unwrapped.outputs) |out| if (out != .none) self.markEscaped(out);
                for (unwrapped.inputs) |in| self.markEscaped(in);
            },

            .inferred_alloc, .inferred_alloc_comptime => unreachable,
        }
    }

    fn scanInst(self: *SroaAnalysis, inst: Air.Inst.Index) InnerError!void {
        const zcu = self.cg.pt.zcu;
        const tags = self.cg.air.instructions.items(.tag);
        const datas = self.cg.air.instructions.items(.data);
        const tag = tags[@backingInt(inst)];
        const data = datas[@backingInt(inst)];

        switch (tag) {
            .arg => {
                const arg_ty = self.cg.typeOfIndex(inst);
                const fn_info = zcu.typeToFunc(zcu.navValue(self.cg.owner_nav).typeOf(zcu)).?;
                if (fn_info.cc == .auto and !self.cg.liveness.isUnused(inst) and
                    arg_ty.hasRuntimeBits(zcu) and isByRef(arg_ty, zcu, self.cg.target) and
                    classifyAutoParam(arg_ty, zcu, self.cg.target) == .scalars)
                {
                    _ = try self.tryAddCandidateRoot(inst, arg_ty, .byref_val);
                }
            },

            .alloc => {
                const ptr_ty = self.cg.typeOfIndex(inst);
                const child_ty = ptr_ty.childType(zcu);
                _ = try self.tryAddCandidateRoot(inst, child_ty, .ptr);
            },

            .ret_ptr => {
                const ptr_ty = self.cg.typeOfIndex(inst);
                const child_ty = ptr_ty.childType(zcu);
                const fn_info = zcu.typeToFunc(zcu.navValue(self.cg.owner_nav).typeOf(zcu)).?;
                const ret_ty: Type = .fromInterned(fn_info.return_type);
                const sret = firstParamSRet(fn_info.cc, ret_ty, zcu, self.cg.target);
                if (!sret) {
                    _ = try self.tryAddCandidateRoot(inst, child_ty, .ptr);
                }
            },

            .block => {
                const block = self.cg.air.unwrapBlock(inst);
                if (!block.ty.isNoReturn(zcu) and isByRef(block.ty, zcu, self.cg.target)) {
                    if (!(try self.tryAddCandidateRoot(inst, block.ty, .byref_val))) {
                        _ = try self.tryAddSplitEuRoot(inst, block.ty);
                    }
                }
                try self.scanBody(block.body);
            },

            .dbg_inline_block => {
                const block = self.cg.air.unwrapDbgBlock(inst);
                if (!block.ty.isNoReturn(zcu) and isByRef(block.ty, zcu, self.cg.target)) {
                    if (!(try self.tryAddCandidateRoot(inst, block.ty, .byref_val))) {
                        _ = try self.tryAddSplitEuRoot(inst, block.ty);
                    }
                }
                try self.scanBody(block.body);
            },

            .loop => {
                const block = self.cg.air.unwrapBlock(inst);
                try self.scanBody(block.body);
            },

            .cond_br => {
                self.markEscaped(data.pl_op.operand);
                const branch = self.cg.air.unwrapCondBr(inst);
                try self.scanBody(branch.then_body);
                try self.scanBody(branch.else_body);
            },

            .switch_br, .loop_switch_br => {
                self.markEscaped(data.pl_op.operand);
                const switch_br = self.cg.air.unwrapSwitch(inst);
                var it = switch_br.iterateCases();
                while (it.next()) |case| {
                    try self.scanBody(case.body);
                }
                try self.scanBody(it.elseBody());
            },

            .struct_field_ptr => {
                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                try self.handleStructFieldPtr(inst, extra.struct_operand, extra.field_index);
            },
            .struct_field_ptr_index_0 => try self.handleStructFieldPtr(inst, data.ty_op.operand, 0),
            .struct_field_ptr_index_1 => try self.handleStructFieldPtr(inst, data.ty_op.operand, 1),
            .struct_field_ptr_index_2 => try self.handleStructFieldPtr(inst, data.ty_op.operand, 2),
            .struct_field_ptr_index_3 => try self.handleStructFieldPtr(inst, data.ty_op.operand, 3),

            .agg_field_val => {
                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                const operand = extra.struct_operand;
                const field_idx = extra.field_index;
                if (self.getRef(operand)) |ref| {
                    const struct_ty = self.cg.typeOf(operand);
                    const field_ty = self.cg.typeOfIndex(inst);
                    const layout = struct_ty.containerLayout(zcu);
                    if (ref.kind == .byref_val and struct_ty.zigTypeTag(zcu) == .@"struct" and
                        (layout == .auto or layout == .@"extern"))
                    {
                        const f_off = ref.offset + @as(u32, @intCast(struct_ty.structFieldOffset(field_idx, zcu)));
                        if (try self.checkAccess(ref.root_id, f_off, field_ty)) {
                            if (field_ty.hasRuntimeBits(zcu)) {
                                if (isByRef(field_ty, zcu, self.cg.target)) {
                                    try self.inst_refs.put(self.cg.gpa, inst, .{
                                        .root_id = ref.root_id,
                                        .offset = f_off,
                                        .kind = .byref_val,
                                    });
                                } else {
                                    self.roots.items[ref.root_id].scalar_access_count += 1;
                                    _ = self.markRangeRead(ref.root_id, f_off, @intCast(field_ty.abiSize(zcu)));
                                }
                            }
                            return;
                        }
                    }
                    self.markEscaped(operand);
                }
            },

            .load => {
                const ty_op = data.ty_op;
                const elem_ty = ty_op.ty;
                const elem_size: u32 = if (elem_ty.hasRuntimeBits(zcu)) @intCast(elem_ty.abiSize(zcu)) else 0;
                var src_ref_opt: ?RefInfo = null;
                if (self.getRef(ty_op.operand)) |ref| {
                    const ptr_info = self.cg.typeOf(ty_op.operand).ptrInfo(zcu);
                    const access_off = ref.offset + vectorIndexByteOffset(ptr_info, elem_size);
                    if (ref.kind == .ptr and !ptr_info.flags.is_volatile and
                        isNonBitpackedPtr(ptr_info) and
                        (try self.checkAccess(ref.root_id, access_off, elem_ty)))
                    {
                        src_ref_opt = .{
                            .root_id = ref.root_id,
                            .offset = access_off,
                            .kind = ref.kind,
                        };
                    } else {
                        self.markEscaped(ty_op.operand);
                    }
                }
                if (isByRef(elem_ty, zcu, self.cg.target)) {
                    const added = try self.tryAddCandidateRoot(inst, elem_ty, .byref_val);
                    if (src_ref_opt) |src_ref| {
                        if (added) {
                            const dst_root = self.inst_refs.get(inst).?.root_id;
                            try self.copy_edges.append(self.cg.gpa, .{
                                .dst_root = dst_root,
                                .dst_offset = 0,
                                .src_root = src_ref.root_id,
                                .src_offset = src_ref.offset,
                                .size = elem_size,
                            });
                        } else {
                            _ = self.markRangeRead(src_ref.root_id, src_ref.offset, elem_size);
                        }
                    } else if (added) {
                        const dst_root = self.inst_refs.get(inst).?.root_id;
                        self.roots.items[dst_root].has_whole_mem_load = true;
                    }
                } else if (src_ref_opt) |src_ref| {
                    self.roots.items[src_ref.root_id].scalar_access_count += 1;
                    _ = self.markRangeRead(src_ref.root_id, src_ref.offset, elem_size);
                }
            },

            .store, .store_safe => {
                const bin_op = data.bin_op;
                const ptr_ty = self.cg.typeOf(bin_op.lhs);
                const ptr_info = ptr_ty.ptrInfo(zcu);
                const elem_ty = ptr_ty.childType(zcu);
                const elem_size: u32 = if (elem_ty.hasRuntimeBits(zcu)) @intCast(elem_ty.abiSize(zcu)) else 0;

                var valid_rhs_ref: ?RefInfo = null;
                if (self.getRef(bin_op.rhs)) |rhs_ref| {
                    if (rhs_ref.kind == .byref_val and isByRef(elem_ty, zcu, self.cg.target) and
                        (try self.checkSubAggregateAccess(rhs_ref.root_id, rhs_ref.offset, elem_ty)))
                    {
                        valid_rhs_ref = rhs_ref;
                    } else {
                        self.markEscaped(bin_op.rhs);
                    }
                }

                var valid_lhs_ref: ?RefInfo = null;
                if (self.getRef(bin_op.lhs)) |lhs_ref| {
                    const access_off = lhs_ref.offset + vectorIndexByteOffset(ptr_info, elem_size);
                    if (lhs_ref.kind == .ptr and !ptr_info.flags.is_volatile and
                        isNonBitpackedPtr(ptr_info) and
                        (try self.checkAccess(lhs_ref.root_id, access_off, elem_ty)))
                    {
                        valid_lhs_ref = .{
                            .root_id = lhs_ref.root_id,
                            .offset = access_off,
                            .kind = lhs_ref.kind,
                        };
                    } else {
                        self.markEscaped(bin_op.lhs);
                    }
                }

                if (isByRef(elem_ty, zcu, self.cg.target)) {
                    if (valid_rhs_ref) |rhs_ref| {
                        if (valid_lhs_ref) |lhs_ref| {
                            try self.copy_edges.append(self.cg.gpa, .{
                                .dst_root = lhs_ref.root_id,
                                .dst_offset = lhs_ref.offset,
                                .src_root = rhs_ref.root_id,
                                .src_offset = rhs_ref.offset,
                                .size = elem_size,
                            });
                        } else {
                            if (elem_size > 16) {
                                self.roots.items[rhs_ref.root_id].has_whole_mem_store = true;
                            }
                            _ = self.markRangeRead(rhs_ref.root_id, rhs_ref.offset, elem_size);
                        }
                    } else if (valid_lhs_ref) |lhs_ref| {
                        const rhs_is_const = blk: {
                            var cur_ref = bin_op.rhs;
                            while (cur_ref.toIndex()) |cur_idx| {
                                const cur_tag = self.cg.air.instructions.items(.tag)[@backingInt(cur_idx)];
                                if (cur_tag == .bit_cast or cur_tag == .ptr_cast) {
                                    cur_ref = self.cg.air.instructions.items(.data)[@backingInt(cur_idx)].ty_op.operand;
                                    continue;
                                }
                                break :blk cur_tag == .aggregate_init;
                            }
                            break :blk true;
                        };
                        if (elem_size > 16 and !rhs_is_const) {
                            self.roots.items[lhs_ref.root_id].has_whole_mem_load = true;
                        }
                    }
                } else if (valid_lhs_ref) |lhs_ref| {
                    self.roots.items[lhs_ref.root_id].scalar_access_count += 1;
                }
            },

            .slice_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, ref.offset, .usize)) {
                        self.roots.items[ref.root_id].scalar_access_count += 1;
                        _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize());
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .slice_len => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const len_off = ref.offset + self.cg.ptrSize();
                    if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, len_off, .usize)) {
                        self.roots.items[ref.root_id].scalar_access_count += 1;
                        _ = self.markRangeRead(ref.root_id, len_off, self.cg.ptrSize());
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .ptr_slice_ptr_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, ref.offset, .usize)) {
                        try self.inst_refs.put(self.cg.gpa, inst, ref);
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .ptr_slice_len_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const len_off = ref.offset + self.cg.ptrSize();
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, len_off, .usize)) {
                        try self.inst_refs.put(self.cg.gpa, inst, .{
                            .root_id = ref.root_id,
                            .offset = len_off,
                            .kind = .ptr,
                        });
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .slice_elem_val => {
                const bin_op = data.bin_op;
                self.markEscaped(bin_op.rhs);
                if (self.getRef(bin_op.lhs)) |ref| {
                    if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, ref.offset, .usize)) {
                        self.roots.items[ref.root_id].scalar_access_count += 1;
                        _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize());
                    } else {
                        self.markEscaped(bin_op.lhs);
                    }
                }
                const elem_ty = self.cg.typeOfIndex(inst);
                if (isByRef(elem_ty, zcu, self.cg.target)) {
                    if (try self.tryAddCandidateRoot(inst, elem_ty, .byref_val)) {
                        const dst_root = self.inst_refs.get(inst).?.root_id;
                        self.roots.items[dst_root].has_whole_mem_load = true;
                    }
                }
            },

            .slice_elem_ptr => {
                const bin_op = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                self.markEscaped(bin_op.rhs);
                if (self.getRef(bin_op.lhs)) |ref| {
                    if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, ref.offset, .usize)) {
                        self.roots.items[ref.root_id].scalar_access_count += 1;
                        _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize());
                    } else {
                        self.markEscaped(bin_op.lhs);
                    }
                }
            },

            .ptr_elem_val => {
                const bin_op = data.bin_op;
                const ptr_ty = self.cg.typeOf(bin_op.lhs);
                const elem_ty = ptr_ty.childType(zcu);
                const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
                self.markEscaped(bin_op.rhs);

                var src_elem_ref: ?RefInfo = null;
                if (self.getRef(bin_op.lhs)) |ref| {
                    if (ptr_ty.isSlice(zcu)) {
                        if (ref.kind == .byref_val and !ptr_ty.isVolatilePtr(zcu) and
                            self.checkScalarAccess(ref.root_id, ref.offset, .usize))
                        {
                            self.roots.items[ref.root_id].scalar_access_count += 1;
                            _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize());
                        } else {
                            self.markEscaped(bin_op.lhs);
                        }
                    } else if (ref.kind == .ptr and !ptr_ty.isVolatilePtr(zcu)) {
                        if (self.constIndex(bin_op.rhs)) |idx| {
                            const elem_off = ref.offset + idx * elem_size;
                            if (elem_off + elem_size <= self.roots.items[ref.root_id].size and
                                (try self.checkAccess(ref.root_id, elem_off, elem_ty)))
                            {
                                src_elem_ref = .{
                                    .root_id = ref.root_id,
                                    .offset = elem_off,
                                    .kind = .ptr,
                                };
                            } else {
                                self.markEscaped(bin_op.lhs);
                            }
                        } else {
                            self.markEscaped(bin_op.lhs);
                        }
                    } else {
                        self.markEscaped(bin_op.lhs);
                    }
                }

                if (isByRef(elem_ty, zcu, self.cg.target)) {
                    const added = try self.tryAddCandidateRoot(inst, elem_ty, .byref_val);
                    if (src_elem_ref) |src_ref| {
                        if (added) {
                            const dst_root = self.inst_refs.get(inst).?.root_id;
                            try self.copy_edges.append(self.cg.gpa, .{
                                .dst_root = dst_root,
                                .dst_offset = 0,
                                .src_root = src_ref.root_id,
                                .src_offset = src_ref.offset,
                                .size = elem_size,
                            });
                        } else {
                            _ = self.markRangeRead(src_ref.root_id, src_ref.offset, elem_size);
                        }
                    } else if (added) {
                        const dst_root = self.inst_refs.get(inst).?.root_id;
                        self.roots.items[dst_root].has_whole_mem_load = true;
                    }
                } else if (src_elem_ref) |src_ref| {
                    self.roots.items[src_ref.root_id].scalar_access_count += 1;
                    _ = self.markRangeRead(src_ref.root_id, src_ref.offset, elem_size);
                }
            },

            .ptr_elem_ptr => {
                const bin_op = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const ptr_ty = self.cg.typeOf(bin_op.lhs);
                const elem_ty = data.ty_pl.ty.childType(zcu);
                const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
                self.markEscaped(bin_op.rhs);

                if (self.getRef(bin_op.lhs)) |ref| {
                    if (ptr_ty.isSlice(zcu)) {
                        if (ref.kind == .byref_val and !ptr_ty.isVolatilePtr(zcu) and
                            self.checkScalarAccess(ref.root_id, ref.offset, .usize))
                        {
                            self.roots.items[ref.root_id].scalar_access_count += 1;
                            _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize());
                        } else {
                            self.markEscaped(bin_op.lhs);
                        }
                    } else if (ref.kind == .ptr and !ptr_ty.isVolatilePtr(zcu)) {
                        if (self.constIndex(bin_op.rhs)) |idx| {
                            const elem_off = ref.offset + idx * elem_size;
                            if (elem_off + elem_size <= self.roots.items[ref.root_id].size) {
                                try self.inst_refs.put(self.cg.gpa, inst, .{
                                    .root_id = ref.root_id,
                                    .offset = elem_off,
                                    .kind = .ptr,
                                });
                            } else {
                                self.markEscaped(bin_op.lhs);
                            }
                        } else {
                            self.markEscaped(bin_op.lhs);
                        }
                    } else {
                        self.markEscaped(bin_op.lhs);
                    }
                }
            },

            .array_elem_val => {
                const bin_op = data.bin_op;
                const array_ty = self.cg.typeOf(bin_op.lhs);
                const elem_ty = array_ty.childType(zcu);
                const elem_size: u32 = @intCast(elem_ty.abiSize(zcu));
                self.markEscaped(bin_op.rhs);

                if (self.getRef(bin_op.lhs)) |ref| {
                    if (ref.kind == .byref_val and isByRef(array_ty, zcu, self.cg.target)) {
                        if (self.constIndex(bin_op.rhs)) |idx| {
                            const elem_off = ref.offset + idx * elem_size;
                            if (elem_off + elem_size <= self.roots.items[ref.root_id].size and
                                (try self.checkAccess(ref.root_id, elem_off, elem_ty)))
                            {
                                if (elem_ty.hasRuntimeBits(zcu)) {
                                    if (isByRef(elem_ty, zcu, self.cg.target)) {
                                        try self.inst_refs.put(self.cg.gpa, inst, .{
                                            .root_id = ref.root_id,
                                            .offset = elem_off,
                                            .kind = .byref_val,
                                        });
                                    } else {
                                        self.roots.items[ref.root_id].scalar_access_count += 1;
                                        _ = self.markRangeRead(ref.root_id, elem_off, elem_size);
                                    }
                                }
                                return;
                            }
                        }
                    }
                    self.markEscaped(bin_op.lhs);
                }
            },

            .slice => {
                const bin_op = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                self.markEscaped(bin_op.lhs);
                self.markEscaped(bin_op.rhs);
                const slice_ty = self.cg.typeOfIndex(inst);
                _ = try self.tryAddCandidateRoot(inst, slice_ty, .byref_val);
            },

            .array_to_slice => {
                self.markEscaped(data.ty_op.operand);
                const slice_ty = data.ty_op.ty;
                _ = try self.tryAddCandidateRoot(inst, slice_ty, .byref_val);
            },

            .aggregate_init => {
                const res_ty = self.cg.typeOfIndex(inst);
                if (!res_ty.isVector(zcu) or isByRef(res_ty, zcu, self.cg.target)) {
                    const dst_root_opt: ?u32 = if (isByRef(res_ty, zcu, self.cg.target) and
                        (try self.tryAddCandidateRoot(inst, res_ty, .byref_val)))
                        self.inst_refs.get(inst).?.root_id
                    else
                        null;
                    const elements_len = @as(usize, @intCast(res_ty.arrayLen(zcu)));
                    const elements: []const Air.Inst.Ref = @ptrCast(self.cg.air.extra.items[data.ty_pl.payload..][0..elements_len]);
                    for (elements, 0..) |elem, elem_idx| {
                        if (self.getRef(elem)) |elem_ref| {
                            const elem_ty = switch (res_ty.zigTypeTag(zcu)) {
                                .array, .vector => res_ty.childType(zcu),
                                .@"struct" => res_ty.fieldType(elem_idx, zcu),
                                else => unreachable,
                            };
                            if (elem_ref.kind == .byref_val and isByRef(elem_ty, zcu, self.cg.target) and
                                (try self.checkSubAggregateAccess(elem_ref.root_id, elem_ref.offset, elem_ty)))
                            {
                                const elem_size: u32 = if (elem_ty.hasRuntimeBits(zcu)) @intCast(elem_ty.abiSize(zcu)) else 0;
                                if (dst_root_opt) |dst_root| {
                                    const elem_off: u32 = switch (res_ty.zigTypeTag(zcu)) {
                                        .array, .vector => @as(u32, @intCast(elem_idx)) * elem_size,
                                        .@"struct" => @intCast(res_ty.structFieldOffset(elem_idx, zcu)),
                                        else => unreachable,
                                    };
                                    try self.copy_edges.append(self.cg.gpa, .{
                                        .dst_root = dst_root,
                                        .dst_offset = elem_off,
                                        .src_root = elem_ref.root_id,
                                        .src_offset = elem_ref.offset,
                                        .size = elem_size,
                                    });
                                } else {
                                    _ = self.markRangeRead(elem_ref.root_id, elem_ref.offset, elem_size);
                                }
                            } else {
                                self.markEscaped(elem);
                            }
                        } else if (dst_root_opt) |dst_root| {
                            self.roots.items[dst_root].scalar_access_count +|= 1;
                        }
                    }
                } else {
                    self.escapeAllOperands(inst);
                }
            },

            .optional_payload_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    if (ref.kind == .ptr) {
                        try self.inst_refs.put(self.cg.gpa, inst, ref);
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .optional_payload_ptr_set => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const opt_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = opt_ty.optionalChild(zcu);
                    if (ref.kind == .ptr) {
                        const tag_ok = opt_ty.optionalReprIsPayload(zcu) or
                            self.checkScalarAccess(ref.root_id, ref.offset + @as(u32, @intCast(pl_ty.abiSize(zcu))), .u8);
                        if (tag_ok) {
                            try self.inst_refs.put(self.cg.gpa, inst, ref);
                            return;
                        }
                    }
                    self.markEscaped(op);
                }
            },

            .optional_payload => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const opt_ty = self.cg.typeOf(op);
                    const pl_ty = self.cg.typeOfIndex(inst);
                    if (ref.kind == .byref_val and (try self.checkAccess(ref.root_id, ref.offset, pl_ty))) {
                        if (pl_ty.hasRuntimeBits(zcu)) {
                            if (opt_ty.optionalReprIsPayload(zcu) or isByRef(pl_ty, zcu, self.cg.target)) {
                                try self.inst_refs.put(self.cg.gpa, inst, ref);
                            } else {
                                self.roots.items[ref.root_id].scalar_access_count += 1;
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(pl_ty.abiSize(zcu)));
                            }
                        }
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .wrap_optional => {
                const op = data.ty_op.operand;
                const payload_ty = self.cg.typeOf(op);
                const opt_ty = self.cg.typeOfIndex(inst);

                if (!payload_ty.hasRuntimeBits(zcu)) return;
                if (opt_ty.optionalReprIsPayload(zcu)) {
                    if (self.getRef(op)) |ref| {
                        if (ref.kind == .byref_val) {
                            try self.inst_refs.put(self.cg.gpa, inst, ref);
                        } else {
                            self.markEscaped(op);
                        }
                    }
                    return;
                }

                var valid_src_ref: ?RefInfo = null;
                if (self.getRef(op)) |ref| {
                    if (ref.kind == .byref_val and isByRef(payload_ty, zcu, self.cg.target) and
                        (try self.checkSubAggregateAccess(ref.root_id, ref.offset, payload_ty)))
                    {
                        valid_src_ref = ref;
                    } else {
                        self.markEscaped(op);
                    }
                }
                const added = try self.tryAddCandidateRoot(inst, opt_ty, .byref_val);
                if (valid_src_ref) |src_ref| {
                    const pl_size: u32 = @intCast(payload_ty.abiSize(zcu));
                    if (added) {
                        const dst_root = self.inst_refs.get(inst).?.root_id;
                        try self.copy_edges.append(self.cg.gpa, .{
                            .dst_root = dst_root,
                            .dst_offset = 0,
                            .src_root = src_ref.root_id,
                            .src_offset = src_ref.offset,
                            .size = pl_size,
                        });
                    } else {
                        _ = self.markRangeRead(src_ref.root_id, src_ref.offset, pl_size);
                    }
                }
            },

            .is_null, .is_non_null => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    const opt_ty = self.cg.typeOf(op);
                    if (ref.kind == .byref_val and self.checkIsNullAccess(ref.root_id, ref.offset, opt_ty)) {
                        self.markIsNullRead(ref.root_id, ref.offset, opt_ty);
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .is_null_ptr, .is_non_null_ptr => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    const opt_ty = self.cg.typeOf(op).childType(zcu);
                    if (ref.kind == .ptr and self.checkIsNullAccess(ref.root_id, ref.offset, opt_ty)) {
                        self.markIsNullRead(ref.root_id, ref.offset, opt_ty);
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .is_err, .is_non_err => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    if (self.roots.items[ref.root_id].is_split_eu) {
                        if (ref.kind == .byref_val and ref.offset == 0) {
                            self.rootFieldsMut(ref.root_id)[1].is_read = true;
                            return;
                        }
                        self.markEscaped(op);
                        return;
                    }
                    const eu_ty = self.cg.typeOf(op);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    if (ref.kind == .byref_val and pl_ty.hasRuntimeBits(zcu) and
                        self.checkScalarAccess(ref.root_id, err_off, .anyerror))
                    {
                        _ = self.markRangeRead(ref.root_id, err_off, @intCast(Type.anyerror.abiSize(zcu)));
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .is_err_ptr, .is_non_err_ptr => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    const eu_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, err_off, .anyerror)) {
                        _ = self.markRangeRead(ref.root_id, err_off, @intCast(Type.anyerror.abiSize(zcu)));
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .unwrap_errunion_err => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    if (self.roots.items[ref.root_id].is_split_eu) {
                        if (ref.kind == .byref_val and ref.offset == 0) {
                            self.rootFieldsMut(ref.root_id)[1].is_read = true;
                            return;
                        }
                        self.markEscaped(op);
                        return;
                    }
                    const eu_ty = self.cg.typeOf(op);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    if (ref.kind == .byref_val and pl_ty.hasRuntimeBits(zcu) and
                        self.checkScalarAccess(ref.root_id, err_off, .anyerror))
                    {
                        _ = self.markRangeRead(ref.root_id, err_off, @intCast(Type.anyerror.abiSize(zcu)));
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .unwrap_errunion_err_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const eu_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, err_off, .anyerror)) {
                        try self.inst_refs.put(self.cg.gpa, inst, .{
                            .root_id = ref.root_id,
                            .offset = err_off,
                            .kind = .ptr,
                        });
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .unwrap_errunion_payload => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    if (self.roots.items[ref.root_id].is_split_eu) {
                        if (ref.kind == .byref_val and ref.offset == 0) {
                            self.rootFieldsMut(ref.root_id)[0].is_read = true;
                            return;
                        }
                        self.markEscaped(op);
                        return;
                    }
                    const eu_ty = self.cg.typeOf(op);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const pl_off = ref.offset + @as(u32, @intCast(errUnionPayloadOffset(pl_ty, zcu)));
                    if (ref.kind == .byref_val and (try self.checkAccess(ref.root_id, pl_off, pl_ty))) {
                        if (pl_ty.hasRuntimeBits(zcu)) {
                            if (isByRef(pl_ty, zcu, self.cg.target)) {
                                try self.inst_refs.put(self.cg.gpa, inst, .{
                                    .root_id = ref.root_id,
                                    .offset = pl_off,
                                    .kind = .byref_val,
                                });
                            } else {
                                _ = self.markRangeRead(ref.root_id, pl_off, @intCast(pl_ty.abiSize(zcu)));
                            }
                        }
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .unwrap_errunion_payload_ptr => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const eu_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const pl_off = if (pl_ty.hasRuntimeBits(zcu))
                        ref.offset + @as(u32, @intCast(errUnionPayloadOffset(pl_ty, zcu)))
                    else
                        ref.offset;
                    if (ref.kind == .ptr) {
                        try self.inst_refs.put(self.cg.gpa, inst, .{
                            .root_id = ref.root_id,
                            .offset = pl_off,
                            .kind = .ptr,
                        });
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .errunion_payload_ptr_set => {
                const op = data.ty_op.operand;
                if (self.getRef(op)) |ref| {
                    const eu_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    const pl_off = if (pl_ty.hasRuntimeBits(zcu))
                        ref.offset + @as(u32, @intCast(errUnionPayloadOffset(pl_ty, zcu)))
                    else
                        ref.offset;
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, err_off, .anyerror)) {
                        try self.inst_refs.put(self.cg.gpa, inst, .{
                            .root_id = ref.root_id,
                            .offset = pl_off,
                            .kind = .ptr,
                        });
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .wrap_errunion_payload => {
                const op = data.ty_op.operand;
                const pl_ty = self.cg.typeOf(op);
                const err_ty = self.cg.typeOfIndex(inst);
                if (!pl_ty.hasRuntimeBits(zcu)) {
                    self.markEscaped(op);
                    return;
                }
                var valid_src_ref: ?RefInfo = null;
                if (self.getRef(op)) |ref| {
                    if (ref.kind == .byref_val and isByRef(pl_ty, zcu, self.cg.target) and
                        (try self.checkSubAggregateAccess(ref.root_id, ref.offset, pl_ty)))
                    {
                        valid_src_ref = ref;
                    } else {
                        self.markEscaped(op);
                    }
                }
                const added = try self.tryAddCandidateRoot(inst, err_ty, .byref_val);
                if (!added) {
                    if (try self.tryAddSplitEuRoot(inst, err_ty)) {
                        self.markEscaped(op);
                        return;
                    }
                }
                if (valid_src_ref) |src_ref| {
                    const pl_size: u32 = @intCast(pl_ty.abiSize(zcu));
                    const dst_pl_off: u32 = @intCast(errUnionPayloadOffset(pl_ty, zcu));
                    if (added) {
                        const dst_root = self.inst_refs.get(inst).?.root_id;
                        try self.copy_edges.append(self.cg.gpa, .{
                            .dst_root = dst_root,
                            .dst_offset = dst_pl_off,
                            .src_root = src_ref.root_id,
                            .src_offset = src_ref.offset,
                            .size = pl_size,
                        });
                    } else {
                        _ = self.markRangeRead(src_ref.root_id, src_ref.offset, pl_size);
                    }
                }
            },

            .wrap_errunion_err => {
                const op = data.ty_op.operand;
                self.markEscaped(op);
                const err_ty = data.ty_op.ty;
                const pl_ty = err_ty.errorUnionPayload(zcu);
                if (pl_ty.hasRuntimeBits(zcu)) {
                    if (!(try self.tryAddCandidateRoot(inst, err_ty, .byref_val))) {
                        _ = try self.tryAddSplitEuRoot(inst, err_ty);
                    }
                }
            },

            .@"try", .try_cold => {
                const unwrapped = self.cg.air.unwrapTry(inst);
                const op = unwrapped.error_union;
                if (self.getRef(op)) |ref| {
                    if (self.roots.items[ref.root_id].is_split_eu) {
                        if (ref.kind == .byref_val and ref.offset == 0) {
                            const fields = self.rootFieldsMut(ref.root_id);
                            fields[0].is_read = true;
                            fields[1].is_read = true;
                        } else {
                            self.markEscaped(op);
                        }
                        try self.scanBody(unwrapped.else_body);
                        return;
                    }
                    const eu_ty = self.cg.typeOf(op);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    const pl_off = ref.offset + @as(u32, @intCast(errUnionPayloadOffset(pl_ty, zcu)));
                    if (ref.kind == .byref_val and pl_ty.hasRuntimeBits(zcu) and
                        self.checkScalarAccess(ref.root_id, err_off, .anyerror) and
                        (try self.checkAccess(ref.root_id, pl_off, pl_ty)))
                    {
                        _ = self.markRangeRead(ref.root_id, err_off, @intCast(Type.anyerror.abiSize(zcu)));
                        if (isByRef(pl_ty, zcu, self.cg.target)) {
                            try self.inst_refs.put(self.cg.gpa, inst, .{
                                .root_id = ref.root_id,
                                .offset = pl_off,
                                .kind = .byref_val,
                            });
                        } else {
                            _ = self.markRangeRead(ref.root_id, pl_off, @intCast(pl_ty.abiSize(zcu)));
                        }
                    } else {
                        self.markEscaped(op);
                    }
                }
                try self.scanBody(unwrapped.else_body);
            },

            .try_ptr, .try_ptr_cold => {
                const unwrapped = self.cg.air.unwrapTryPtr(inst);
                const op = unwrapped.error_union_ptr;
                if (self.getRef(op)) |ref| {
                    const eu_ty = self.cg.typeOf(op).childType(zcu);
                    const pl_ty = eu_ty.errorUnionPayload(zcu);
                    const err_off = ref.offset + @as(u32, @intCast(errUnionErrorOffset(pl_ty, zcu)));
                    const pl_off = ref.offset + @as(u32, @intCast(errUnionPayloadOffset(pl_ty, zcu)));
                    if (ref.kind == .ptr and self.checkScalarAccess(ref.root_id, err_off, .anyerror)) {
                        _ = self.markRangeRead(ref.root_id, err_off, @intCast(Type.anyerror.abiSize(zcu)));
                        if (pl_ty.hasRuntimeBits(zcu)) {
                            try self.inst_refs.put(self.cg.gpa, inst, .{
                                .root_id = ref.root_id,
                                .offset = pl_off,
                                .kind = .ptr,
                            });
                        }
                    } else {
                        self.markEscaped(op);
                    }
                }
                try self.scanBody(unwrapped.else_body);
            },

            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            => {
                const bin = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                self.markEscaped(bin.lhs);
                self.markEscaped(bin.rhs);
                const lhs_ty = self.cg.typeOf(bin.lhs);
                if (!lhs_ty.isVector(zcu) and IntType.fromType(self.cg, lhs_ty).bits <= 64) {
                    const tuple_ty = self.cg.typeOfIndex(inst);
                    _ = try self.tryAddCandidateRoot(inst, tuple_ty, .byref_val);
                }
            },

            .ret_load => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    const fn_info = zcu.typeToFunc(zcu.navValue(self.cg.owner_nav).typeOf(zcu)).?;
                    const ret_ty: Type = .fromInterned(fn_info.return_type);
                    const sret = firstParamSRet(fn_info.cc, ret_ty, zcu, self.cg.target);
                    if (ref.kind == .ptr and !sret and ret_ty.hasRuntimeBits(zcu)) {
                        if (fn_info.cc == .wasm_mvp) {
                            const scalar_ty = switch (abi.classifyType(ret_ty, zcu, self.cg.target)) {
                                .direct => |scalar_type| scalar_type,
                                .double_i64, .indirect => unreachable,
                                .small_vector, .bool_vector => ret_ty,
                                .unrolled => |vector| vector.elem_type,
                            };
                            if (!isByRef(scalar_ty, zcu, self.cg.target) and
                                self.checkScalarAccess(ref.root_id, ref.offset, scalar_ty))
                            {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (fn_info.cc == .wasm_multivalue) {
                            const ok = switch (abi.classifyReturnMultiValue(ret_ty, zcu, self.cg.target)) {
                                .direct => |scalar_type| !isByRef(scalar_type, zcu, self.cg.target) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, scalar_type),
                                .fields => |fields| blk: {
                                    for (fields.items[0..fields.len]) |f| {
                                        if (!self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty)) break :blk false;
                                    }
                                    break :blk true;
                                },
                                .indirect => unreachable,
                                .small_vector, .bool_vector => false,
                                .unrolled => |vector| vector.len == 1 and !isByRef(vector.elem_type, zcu, self.cg.target) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, vector.elem_type),
                            };
                            if (ok) {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (fn_info.cc == .auto) {
                            const ok = switch (classifyAutoReturn(ret_ty, zcu, self.cg.target)) {
                                .scalar => !isByRef(ret_ty, zcu, self.cg.target) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, ret_ty),
                                .one_field => |f| self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty),
                                inline .two_fields, .three_fields, .four_fields => |fs| blk: {
                                    for (fs) |f| {
                                        if (!self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty)) break :blk false;
                                    }
                                    break :blk true;
                                },
                                .sret => unreachable,
                            };
                            if (ok) {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (!isByRef(ret_ty, zcu, self.cg.target) and
                            self.checkScalarAccess(ref.root_id, ref.offset, ret_ty))
                        {
                            _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                            return;
                        }
                    }
                    self.markEscaped(op);
                }
            },

            .ret, .ret_safe => {
                const op = data.un_op;
                if (self.getRef(op)) |ref| {
                    const fn_info = zcu.typeToFunc(zcu.navValue(self.cg.owner_nav).typeOf(zcu)).?;
                    const ret_ty: Type = .fromInterned(fn_info.return_type);
                    const sret = firstParamSRet(fn_info.cc, ret_ty, zcu, self.cg.target);
                    if (ref.kind == .byref_val and ret_ty.hasRuntimeBits(zcu)) {
                        if (sret) {
                            if (isByRef(ret_ty, zcu, self.cg.target) and
                                !firstParamIsPackedSRet(fn_info.cc, ret_ty, zcu, self.cg.target) and
                                (try self.checkSubAggregateAccess(ref.root_id, ref.offset, ret_ty)))
                            {
                                if (ret_ty.abiSize(zcu) > 16) {
                                    self.roots.items[ref.root_id].has_whole_mem_store = true;
                                }
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (fn_info.cc == .wasm_mvp) {
                            const scalar_ty = switch (abi.classifyType(ret_ty, zcu, self.cg.target)) {
                                .direct => |scalar_type| scalar_type,
                                .double_i64, .indirect => unreachable,
                                .small_vector, .bool_vector => ret_ty,
                                .unrolled => |vector| vector.elem_type,
                            };
                            if (!isByRef(scalar_ty, zcu, self.cg.target) and
                                self.checkScalarAccess(ref.root_id, ref.offset, scalar_ty))
                            {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (fn_info.cc == .wasm_multivalue) {
                            const ok = switch (abi.classifyReturnMultiValue(ret_ty, zcu, self.cg.target)) {
                                .direct => |scalar_type| !isByRef(scalar_type, zcu, self.cg.target) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, scalar_type),
                                .fields => |fields| blk: {
                                    for (fields.items[0..fields.len]) |f| {
                                        if (!self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty)) break :blk false;
                                    }
                                    break :blk true;
                                },
                                .indirect => unreachable,
                                .small_vector, .bool_vector => false,
                                .unrolled => |vector| vector.len == 1 and !isByRef(vector.elem_type, zcu, self.cg.target) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, vector.elem_type),
                            };
                            if (ok) {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        } else if (fn_info.cc == .auto) {
                            const ok = switch (classifyAutoReturn(ret_ty, zcu, self.cg.target)) {
                                .scalar => false,
                                .one_field => |f| self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty),
                                inline .two_fields, .three_fields, .four_fields => |fs| blk: {
                                    for (fs) |f| {
                                        if (!self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty)) break :blk false;
                                    }
                                    break :blk true;
                                },
                                .sret => unreachable,
                            };
                            if (ok) {
                                _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(ret_ty.abiSize(zcu)));
                                return;
                            }
                        }
                    }
                    self.markEscaped(op);
                }
            },

            .memset, .memset_safe => {
                const bin_op = data.bin_op;
                const ptr_ty = self.cg.typeOf(bin_op.lhs);
                if (self.getRef(bin_op.lhs)) |lhs_ref| {
                    var allowed = false;
                    if (ptr_ty.isSlice(zcu)) {
                        if (lhs_ref.kind == .byref_val and
                            self.checkScalarAccess(lhs_ref.root_id, lhs_ref.offset, .usize) and
                            self.checkScalarAccess(lhs_ref.root_id, lhs_ref.offset + self.cg.ptrSize(), .usize))
                        {
                            _ = self.markRangeRead(lhs_ref.root_id, lhs_ref.offset, self.cg.ptrSize() * 2);
                            allowed = true;
                        }
                    } else if (lhs_ref.kind == .ptr and ptr_ty.ptrSize(zcu) == .one) {
                        const array_ty = ptr_ty.childType(zcu);
                        const elem_ty = array_ty.childType(zcu);
                        if (elem_ty.toIntern() == .u8_type) {
                            if (bin_op.rhs.toInterned() != null) {
                                const array_bytes: u32 = @intCast(array_ty.abiSize(zcu));
                                const end = lhs_ref.offset + array_bytes;
                                if (end <= self.roots.items[lhs_ref.root_id].size) {
                                    var straddles = false;
                                    for (self.rootFields(lhs_ref.root_id)) |f| {
                                        if (f.offset < lhs_ref.offset and f.offset + f.size > lhs_ref.offset) straddles = true;
                                        if (f.offset < end and f.offset + f.size > end) straddles = true;
                                    }
                                    if (!straddles) {
                                        allowed = true;
                                    }
                                }
                            }
                        }
                        if (!allowed and (try self.checkSubAggregateAccess(lhs_ref.root_id, lhs_ref.offset, array_ty))) {
                            allowed = true;
                        }
                    }
                    if (!allowed) self.markEscaped(bin_op.lhs);
                }

                if (self.getRef(bin_op.rhs)) |rhs_ref| {
                    const elem_ty = if (ptr_ty.ptrSize(zcu) == .one)
                        ptr_ty.childType(zcu).childType(zcu)
                    else
                        ptr_ty.childType(zcu);
                    if (rhs_ref.kind == .byref_val and isByRef(elem_ty, zcu, self.cg.target) and
                        (try self.checkSubAggregateAccess(rhs_ref.root_id, rhs_ref.offset, elem_ty)))
                    {
                        _ = self.markRangeRead(rhs_ref.root_id, rhs_ref.offset, @intCast(elem_ty.abiSize(zcu)));
                    } else {
                        self.markEscaped(bin_op.rhs);
                    }
                }
            },

            .memcpy, .memmove => {
                const bin_op = data.bin_op;
                for ([_]Air.Inst.Ref{ bin_op.lhs, bin_op.rhs }) |op| {
                    if (self.getRef(op)) |ref| {
                        const op_ty = self.cg.typeOf(op);
                        if (op_ty.isSlice(zcu) and ref.kind == .byref_val and
                            self.checkScalarAccess(ref.root_id, ref.offset, .usize) and
                            self.checkScalarAccess(ref.root_id, ref.offset + self.cg.ptrSize(), .usize))
                        {
                            _ = self.markRangeRead(ref.root_id, ref.offset, self.cg.ptrSize() * 2);
                        } else {
                            self.markEscaped(op);
                        }
                    }
                }
            },

            .cmp_eq, .cmp_neq, .cmp_eq_optimized, .cmp_neq_optimized => {
                const bin_op = data.bin_op;
                const op_ty = self.cg.typeOf(bin_op.lhs);
                if (op_ty.zigTypeTag(zcu) == .optional and !op_ty.optionalReprIsPayload(zcu)) {
                    const pl_ty = op_ty.optionalChild(zcu);
                    if (pl_ty.hasRuntimeBits(zcu) and !isByRef(pl_ty, zcu, self.cg.target)) {
                        for ([_]Air.Inst.Ref{ bin_op.lhs, bin_op.rhs }) |op| {
                            if (self.getRef(op)) |ref| {
                                if (ref.kind == .byref_val and
                                    self.checkIsNullAccess(ref.root_id, ref.offset, op_ty) and
                                    self.checkScalarAccess(ref.root_id, ref.offset, pl_ty))
                                {
                                    self.markIsNullRead(ref.root_id, ref.offset, op_ty);
                                    _ = self.markRangeRead(ref.root_id, ref.offset, @intCast(pl_ty.abiSize(zcu)));
                                } else {
                                    self.markEscaped(op);
                                }
                            }
                        }
                        return;
                    }
                }
                self.markEscaped(bin_op.lhs);
                self.markEscaped(bin_op.rhs);
            },

            .ptr_cast => {
                const op = data.ty_op.operand;
                const operand_ty = self.cg.typeOf(op);
                const dest_ty = self.cg.typeOfIndex(inst);
                if (self.getRef(op)) |ref| {
                    if (operand_ty.zigTypeTag(zcu) == .pointer and dest_ty.zigTypeTag(zcu) == .pointer) {
                        if (operand_ty.isSlice(zcu) and dest_ty.isSlice(zcu)) {
                            if (ref.kind == .byref_val and
                                !operand_ty.isVolatilePtr(zcu) and !dest_ty.isVolatilePtr(zcu) and
                                (try self.checkSubAggregateAccess(ref.root_id, ref.offset, dest_ty)))
                            {
                                try self.inst_refs.put(self.cg.gpa, inst, ref);
                                return;
                            }
                        } else if (!operand_ty.isSlice(zcu) and !dest_ty.isSlice(zcu)) {
                            const src_info = operand_ty.ptrInfo(zcu);
                            const dst_info = dest_ty.ptrInfo(zcu);
                            if (ref.kind == .ptr and !src_info.flags.is_volatile and !dst_info.flags.is_volatile and
                                isNonBitpackedPtr(src_info) and isNonBitpackedPtr(dst_info))
                            {
                                const src_elem_ty = operand_ty.childType(zcu);
                                const dst_elem_ty = dest_ty.childType(zcu);
                                const src_elem_size: u32 = if (src_elem_ty.hasRuntimeBits(zcu)) @intCast(src_elem_ty.abiSize(zcu)) else 0;
                                const dst_elem_size: u32 = if (dst_elem_ty.hasRuntimeBits(zcu)) @intCast(dst_elem_ty.abiSize(zcu)) else 0;
                                const src_vec_off = vectorIndexByteOffset(src_info, src_elem_size);
                                const dst_vec_off = vectorIndexByteOffset(dst_info, dst_elem_size);
                                if (src_info.flags.vector_index == .none or
                                    (dst_info.flags.vector_index != .none and src_vec_off == dst_vec_off))
                                {
                                    try self.inst_refs.put(self.cg.gpa, inst, ref);
                                    return;
                                }
                            }
                        }
                    }
                    self.markEscaped(op);
                }
            },

            .bit_cast, .error_cast => {
                const op = data.ty_op.operand;
                const operand_ty = self.cg.typeOf(op);
                const dest_ty = self.cg.typeOfIndex(inst);
                if (self.getRef(op)) |ref| {
                    if (tag == .error_cast and self.roots.items[ref.root_id].is_split_eu) {
                        if (ref.kind == .byref_val and ref.offset == 0 and
                            operand_ty.zigTypeTag(zcu) == .error_union and dest_ty.zigTypeTag(zcu) == .error_union and
                            operand_ty.errorUnionPayload(zcu).toIntern() == dest_ty.errorUnionPayload(zcu).toIntern())
                        {
                            try self.inst_refs.put(self.cg.gpa, inst, ref);
                            return;
                        }
                        self.markEscaped(op);
                        return;
                    }
                    if (ref.kind == .byref_val and isByRef(operand_ty, zcu, self.cg.target) and
                        isByRef(dest_ty, zcu, self.cg.target) and
                        (try self.checkSubAggregateAccess(ref.root_id, ref.offset, dest_ty)))
                    {
                        try self.inst_refs.put(self.cg.gpa, inst, ref);
                        return;
                    }
                    self.markEscaped(op);
                }
            },

            .br => {
                const br = data.br;
                if (self.inst_refs.get(br.block_inst)) |block_ref| {
                    if (self.roots.items[block_ref.root_id].is_split_eu) {
                        const block_ty = self.cg.typeOfIndex(br.block_inst);
                        if (self.getRef(br.operand)) |op_ref| {
                            if (self.roots.items[op_ref.root_id].is_split_eu and
                                op_ref.kind == .byref_val and op_ref.offset == 0 and
                                self.cg.typeOf(br.operand).errorUnionPayload(zcu).toIntern() == block_ty.errorUnionPayload(zcu).toIntern())
                            {
                                try self.escape_edges.append(self.cg.gpa, .{
                                    .from_root = block_ref.root_id,
                                    .to_root = op_ref.root_id,
                                });
                                try self.escape_edges.append(self.cg.gpa, .{
                                    .from_root = op_ref.root_id,
                                    .to_root = block_ref.root_id,
                                });
                                try self.copy_edges.append(self.cg.gpa, .{
                                    .dst_root = block_ref.root_id,
                                    .dst_offset = 0,
                                    .src_root = op_ref.root_id,
                                    .src_offset = 0,
                                    .size = self.cg.ptrSize() + @as(u32, @intCast(Type.anyerror.abiSize(zcu))),
                                });
                                return;
                            }
                            self.roots.items[block_ref.root_id].escaped = true;
                            self.markEscaped(br.operand);
                            return;
                        }
                        if (br.operand.toInterned() != null) {
                            return;
                        }
                        self.roots.items[block_ref.root_id].escaped = true;
                        return;
                    }
                }
                if (self.getRef(br.operand)) |op_ref| {
                    const block_ty = self.cg.typeOfIndex(br.block_inst);
                    if (self.inst_refs.get(br.block_inst)) |block_ref| {
                        if (!self.roots.items[op_ref.root_id].is_split_eu and
                            block_ref.kind == .byref_val and op_ref.kind == .byref_val and
                            (try self.checkSubAggregateAccess(op_ref.root_id, op_ref.offset, block_ty)))
                        {
                            try self.escape_edges.append(self.cg.gpa, .{
                                .from_root = block_ref.root_id,
                                .to_root = op_ref.root_id,
                            });
                            if (block_ty.hasRuntimeBits(zcu)) {
                                try self.copy_edges.append(self.cg.gpa, .{
                                    .dst_root = block_ref.root_id,
                                    .dst_offset = block_ref.offset,
                                    .src_root = op_ref.root_id,
                                    .src_offset = op_ref.offset,
                                    .size = @intCast(block_ty.abiSize(zcu)),
                                });
                            }
                            return;
                        }
                    }
                    self.markEscaped(br.operand);
                }
            },

            .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => {},

            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                const call = self.cg.air.unwrapCall(inst);
                const callee_ty = self.cg.typeOf(call.callee);
                const fn_ty = switch (callee_ty.zigTypeTag(zcu)) {
                    .@"fn" => callee_ty,
                    .pointer => callee_ty.childType(zcu),
                    else => unreachable,
                };
                const fn_info = zcu.typeToFunc(fn_ty).?;
                const cc = fn_info.cc;
                const fixed_arg_count = fn_info.param_types.len;
                self.markEscaped(call.callee);
                for (call.args, 0..) |arg, arg_i| {
                    if (cc == .auto and (!fn_info.is_var_args or arg_i < fixed_arg_count)) {
                        const arg_ty = self.cg.typeOf(arg);
                        if (arg_ty.hasRuntimeBits(zcu) and isByRef(arg_ty, zcu, self.cg.target)) {
                            switch (classifyAutoParam(arg_ty, zcu, self.cg.target)) {
                                .scalars => |sc| {
                                    if (self.getRef(arg)) |ref| {
                                        var all_ok = ref.kind == .byref_val;
                                        if (all_ok) {
                                            for (sc.fields[0..sc.len]) |f| {
                                                if (!self.checkScalarAccess(ref.root_id, ref.offset + f.offset, f.ty)) {
                                                    all_ok = false;
                                                    break;
                                                }
                                            }
                                        }
                                        if (all_ok) {
                                            for (sc.fields[0..sc.len]) |f| {
                                                _ = self.markRangeRead(ref.root_id, ref.offset + f.offset, @intCast(f.ty.abiSize(zcu)));
                                            }
                                        } else {
                                            self.markEscaped(arg);
                                        }
                                    } else {
                                        self.markEscaped(arg);
                                    }
                                    continue;
                                },
                                .by_ref => {},
                            }
                        }
                    }
                    self.markEscaped(arg);
                }
                const ret_ty = self.cg.typeOfIndex(inst);
                if (tag != .call_always_tail and cc == .auto and !self.cg.liveness.isUnused(inst) and
                    !ret_ty.isNoReturn(zcu) and ret_ty.hasRuntimeBits(zcu) and
                    isByRef(ret_ty, zcu, self.cg.target) and
                    !firstParamSRet(cc, ret_ty, zcu, self.cg.target))
                {
                    _ = try self.tryAddCandidateRoot(inst, ret_ty, .byref_val);
                }
            },

            .int_cast => {
                const op = data.ty_op.operand;
                const src_ty = self.cg.typeOf(op);
                const dst_ty = data.ty_op.ty;
                if (dst_ty.isAbiInt(zcu) and !dst_ty.isVector(zcu)) {
                    const dst_info = dst_ty.intInfo(zcu);
                    if (dst_info.bits == 128 and src_ty.isAbiInt(zcu) and !src_ty.isVector(zcu) and
                        src_ty.intInfo(zcu).bits <= 64)
                    {
                        self.markEscaped(op);
                        _ = try self.tryAddCandidateRoot(inst, .u128, .byref_val);
                        return;
                    }
                    if (dst_info.bits <= 64 and src_ty.isAbiInt(zcu) and !src_ty.isVector(zcu) and
                        src_ty.intInfo(zcu).bits == 128)
                    {
                        if (self.getRef(op)) |ref| {
                            if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, ref.offset, .u64)) {
                                self.roots.items[ref.root_id].scalar_access_count += 1;
                                _ = self.markRangeRead(ref.root_id, ref.offset, 8);
                                return;
                            }
                        }
                    }
                }
                self.markEscaped(op);
            },

            .trunc => {
                const op = data.ty_op.operand;
                const src_ty = self.cg.typeOf(op);
                const dst_ty = data.ty_op.ty;
                if (dst_ty.isAbiInt(zcu) and !dst_ty.isVector(zcu) and
                    src_ty.isAbiInt(zcu) and !src_ty.isVector(zcu) and
                    dst_ty.intInfo(zcu).bits <= 64 and src_ty.intInfo(zcu).bits == 128)
                {
                    if (self.getRef(op)) |ref| {
                        if (ref.kind == .byref_val and self.checkScalarAccess(ref.root_id, ref.offset, .u64)) {
                            self.roots.items[ref.root_id].scalar_access_count += 1;
                            _ = self.markRangeRead(ref.root_id, ref.offset, 8);
                            return;
                        }
                    }
                }
                self.markEscaped(op);
            },

            .mul, .mul_wrap, .add, .add_wrap, .sub, .sub_wrap, .bit_and, .bit_or, .xor => {
                const bin_op = data.bin_op;
                const res_ty = self.cg.typeOfIndex(inst);
                if (res_ty.isAbiInt(zcu) and !res_ty.isVector(zcu) and res_ty.intInfo(zcu).bits == 128) {
                    const is_mul = tag == .mul or tag == .mul_wrap;
                    const both_sign_ext = is_mul and self.cg.target.cpu.has(.wasm, .wide_arithmetic) and
                        self.cg.isInt128SignExtended(bin_op.lhs) and self.cg.isInt128SignExtended(bin_op.rhs);
                    for ([_]Air.Inst.Ref{ bin_op.lhs, bin_op.rhs }, [_]bool{
                        (is_mul and self.cg.isInt128HighZero(bin_op.lhs)) or both_sign_ext,
                        (is_mul and self.cg.isInt128HighZero(bin_op.rhs)) or both_sign_ext,
                    }) |op, hi_zero| {
                        if (self.getRef(op)) |ref| {
                            if (ref.kind == .byref_val and
                                self.checkScalarAccess(ref.root_id, ref.offset, .u64) and
                                (hi_zero or self.checkScalarAccess(ref.root_id, ref.offset + 8, .u64)))
                            {
                                self.roots.items[ref.root_id].scalar_access_count += 1;
                                _ = self.markRangeRead(ref.root_id, ref.offset, if (hi_zero) 8 else 16);
                            } else {
                                self.markEscaped(op);
                            }
                        }
                    }
                    _ = try self.tryAddCandidateRoot(inst, .u128, .byref_val);
                    return;
                }
                self.markEscaped(bin_op.lhs);
                self.markEscaped(bin_op.rhs);
            },

            .shl, .shl_exact, .shr, .shr_exact => {
                const bin_op = data.bin_op;
                const res_ty = self.cg.typeOfIndex(inst);
                if (res_ty.isAbiInt(zcu) and !res_ty.isVector(zcu) and res_ty.intInfo(zcu).bits == 128) {
                    self.markEscaped(bin_op.rhs);
                    if (self.getRef(bin_op.lhs)) |ref| {
                        if (ref.kind == .byref_val and
                            self.checkScalarAccess(ref.root_id, ref.offset, .u64) and
                            self.checkScalarAccess(ref.root_id, ref.offset + 8, .u64))
                        {
                            self.roots.items[ref.root_id].scalar_access_count += 1;
                            var const_shift: ?u64 = null;
                            if (bin_op.rhs.toInterned()) |rhs_ip| {
                                const rhs_val: Value = .fromInterned(rhs_ip);
                                if (!rhs_val.isUndef(zcu)) {
                                    const_shift = rhs_val.getUnsignedInt(zcu);
                                }
                            }
                            const is_shr = tag == .shr or tag == .shr_exact;
                            if (const_shift) |shift_amt| {
                                if (is_shr and shift_amt >= 64) {
                                    _ = self.markRangeRead(ref.root_id, ref.offset + 8, 8);
                                } else if (!is_shr and shift_amt >= 64) {
                                    _ = self.markRangeRead(ref.root_id, ref.offset, 8);
                                } else {
                                    _ = self.markRangeRead(ref.root_id, ref.offset, 16);
                                }
                            } else {
                                _ = self.markRangeRead(ref.root_id, ref.offset, 16);
                            }
                        } else {
                            self.markEscaped(bin_op.lhs);
                        }
                    }
                    _ = try self.tryAddCandidateRoot(inst, .u128, .byref_val);
                    return;
                }
                self.markEscaped(bin_op.lhs);
                self.markEscaped(bin_op.rhs);
            },

            else => self.escapeAllOperands(inst),
        }
    }

    fn handleStructFieldPtr(self: *SroaAnalysis, inst: Air.Inst.Index, operand: Air.Inst.Ref, field_idx: u32) !void {
        const zcu = self.cg.pt.zcu;
        if (self.getRef(operand)) |ref| {
            const struct_ty = self.cg.typeOf(operand).childType(zcu);
            const ptr_info = self.cg.typeOfIndex(inst).ptrInfo(zcu);
            const layout = struct_ty.containerLayout(zcu);
            if (ref.kind == .ptr and struct_ty.zigTypeTag(zcu) == .@"struct" and
                (layout == .auto or layout == .@"extern") and
                !ptr_info.flags.is_volatile and ptr_info.packed_offset.host_size == 0)
            {
                const f_off = ref.offset + @as(u32, @intCast(struct_ty.structFieldOffset(field_idx, zcu)));
                try self.inst_refs.put(self.cg.gpa, inst, .{
                    .root_id = ref.root_id,
                    .offset = f_off,
                    .kind = .ptr,
                });
                return;
            }
            self.markEscaped(operand);
        }
    }
};

const CmpVectorReduceAnalysis = struct {
    const Counts = struct {
        total_uses: u32 = 0,
        reduce_and_or_uses: u32 = 0,
    };

    cg: *CodeGen,
    candidates: std.AutoHashMapUnmanaged(Air.Inst.Index, Counts) = .empty,

    fn deinit(self: *CmpVectorReduceAnalysis) void {
        self.candidates.deinit(self.cg.gpa);
    }

    fn noteUse(self: *CmpVectorReduceAnalysis, op: Air.Inst.Ref) void {
        const idx = op.toIndex() orelse return;
        if (self.candidates.getPtr(idx)) |counts| {
            counts.total_uses += 1;
        }
    }

    fn scanBody(self: *CmpVectorReduceAnalysis, body: []const Air.Inst.Index) InnerError!void {
        for (body) |inst| {
            try self.scanInst(inst);
        }
    }

    fn scanInst(self: *CmpVectorReduceAnalysis, inst: Air.Inst.Index) InnerError!void {
        const zcu = self.cg.pt.zcu;
        const tags = self.cg.air.instructions.items(.tag);
        const datas = self.cg.air.instructions.items(.data);
        const tag = tags[@backingInt(inst)];
        const data = datas[@backingInt(inst)];

        switch (tag) {
            .arg,
            .alloc,
            .ret_ptr,
            .breakpoint,
            .dbg_stmt,
            .dbg_empty_stmt,
            .unreach,
            .trap,
            .repeat,
            .wasm_memory_size,
            .err_return_trace,
            .save_err_return_trace_index,
            .frame_addr,
            .ret_addr,
            .c_va_start,
            .work_item_id,
            .work_group_size,
            .work_group_id,
            .runtime_nav_ptr,
            .dbg_var_ptr,
            .dbg_var_val,
            .dbg_arg_inline,
            => {},

            .not,
            .bit_cast,
            .bit_cast_safe,
            .ptr_cast,
            .ptr_from_int,
            .int_from_ptr,
            .error_cast,
            .error_from_int,
            .int_from_error,
            .union_from_enum,
            .load,
            .fpext,
            .fptrunc,
            .int_cast,
            .int_cast_safe,
            .trunc,
            .optional_payload,
            .optional_payload_ptr,
            .optional_payload_ptr_set,
            .wrap_optional,
            .unwrap_errunion_payload,
            .unwrap_errunion_err,
            .unwrap_errunion_payload_ptr,
            .unwrap_errunion_err_ptr,
            .errunion_payload_ptr_set,
            .wrap_errunion_payload,
            .wrap_errunion_err,
            .slice_ptr,
            .slice_len,
            .ptr_slice_len_ptr,
            .ptr_slice_ptr_ptr,
            .array_to_slice,
            .array_to_vector,
            .int_from_float,
            .int_from_float_optimized,
            .int_from_float_safe,
            .int_from_float_optimized_safe,
            .float_from_int,
            .splat,
            .get_union_tag,
            .clz,
            .ctz,
            .popcount,
            .byte_swap,
            .bit_reverse,
            .abs,
            .addrspace_cast,
            .error_set_has_value,
            .c_va_arg,
            .c_va_copy,
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            => self.noteUse(data.ty_op.operand),

            .is_null,
            .is_non_null,
            .is_null_ptr,
            .is_non_null_ptr,
            .is_err,
            .is_non_err,
            .is_err_ptr,
            .is_non_err_ptr,
            .ret,
            .ret_safe,
            .ret_load,
            .is_named_enum_value,
            .tag_name,
            .error_name,
            .sqrt,
            .sin,
            .cos,
            .tan,
            .exp,
            .exp2,
            .log,
            .log2,
            .log10,
            .floor,
            .ceil,
            .round,
            .trunc_float,
            .neg,
            .neg_optimized,
            .cmp_lte_errors_len,
            .set_err_return_trace,
            .c_va_end,
            => self.noteUse(data.un_op),

            .add,
            .add_safe,
            .add_optimized,
            .add_wrap,
            .add_sat,
            .sub,
            .sub_safe,
            .sub_optimized,
            .sub_wrap,
            .sub_sat,
            .mul,
            .mul_safe,
            .mul_optimized,
            .mul_wrap,
            .mul_sat,
            .div_float,
            .div_float_optimized,
            .div_trunc,
            .div_trunc_optimized,
            .div_floor,
            .div_floor_optimized,
            .div_ceil,
            .div_ceil_optimized,
            .div_exact,
            .div_exact_optimized,
            .rem,
            .rem_optimized,
            .mod,
            .mod_optimized,
            .bit_and,
            .bit_or,
            .xor,
            .cmp_lt,
            .cmp_lt_optimized,
            .cmp_lte,
            .cmp_lte_optimized,
            .cmp_eq,
            .cmp_eq_optimized,
            .cmp_gte,
            .cmp_gte_optimized,
            .cmp_gt,
            .cmp_gt_optimized,
            .cmp_neq,
            .cmp_neq_optimized,
            .store,
            .store_safe,
            .array_elem_val,
            .slice_elem_val,
            .ptr_elem_val,
            .legalize_vec_elem_val,
            .shl,
            .shl_exact,
            .shl_sat,
            .shr,
            .shr_exact,
            .set_union_tag,
            .min,
            .max,
            .memcpy,
            .memmove,
            .memset,
            .memset_safe,
            .atomic_store_unordered,
            .atomic_store_monotonic,
            .atomic_store_release,
            .atomic_store_seq_cst,
            => {
                self.noteUse(data.bin_op.lhs);
                self.noteUse(data.bin_op.rhs);
            },

            .ptr_add,
            .ptr_sub,
            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            .slice,
            .slice_elem_ptr,
            .ptr_elem_ptr,
            => {
                const bin = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                self.noteUse(bin.lhs);
                self.noteUse(bin.rhs);
            },

            .block, .loop => {
                const block = self.cg.air.unwrapBlock(inst);
                try self.scanBody(block.body);
            },
            .dbg_inline_block => {
                const block = self.cg.air.unwrapDbgBlock(inst);
                try self.scanBody(block.body);
            },

            .struct_field_ptr, .agg_field_val, .spirv_runtime_array_len => {
                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                self.noteUse(extra.struct_operand);
            },

            .field_parent_ptr => {
                const extra = self.cg.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                self.noteUse(extra.field_ptr);
            },

            .br, .switch_dispatch => self.noteUse(data.br.operand),

            .cond_br => {
                self.noteUse(data.pl_op.operand);
                const branch = self.cg.air.unwrapCondBr(inst);
                try self.scanBody(branch.then_body);
                try self.scanBody(branch.else_body);
            },
            .switch_br, .loop_switch_br => {
                self.noteUse(data.pl_op.operand);
                const switch_br = self.cg.air.unwrapSwitch(inst);
                var it = switch_br.iterateCases();
                while (it.next()) |case| {
                    try self.scanBody(case.body);
                }
                try self.scanBody(it.elseBody());
            },
            .@"try", .try_cold => {
                const unwrapped = self.cg.air.unwrapTry(inst);
                self.noteUse(unwrapped.error_union);
                try self.scanBody(unwrapped.else_body);
            },
            .try_ptr, .try_ptr_cold => {
                const unwrapped = self.cg.air.unwrapTryPtr(inst);
                self.noteUse(unwrapped.error_union_ptr);
                try self.scanBody(unwrapped.else_body);
            },
            .wasm_memory_grow => self.noteUse(data.pl_op.operand),

            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                self.noteUse(data.pl_op.operand);
                const extra = self.cg.air.extraData(Air.Call, data.pl_op.payload);
                const args: []const Air.Inst.Ref = @ptrCast(self.cg.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |arg| self.noteUse(arg);
            },

            .legalize_compiler_rt_call => {
                const unwrapped = self.cg.air.unwrapCompilerRtCall(inst);
                for (unwrapped.args) |arg| self.noteUse(arg);
            },

            .aggregate_init => {
                const res_ty = self.cg.typeOfIndex(inst);
                const elements_len = @as(usize, @intCast(res_ty.arrayLen(zcu)));
                const elements: []const Air.Inst.Ref = @ptrCast(self.cg.air.extra.items[data.ty_pl.payload..][0..elements_len]);
                for (elements) |elem| self.noteUse(elem);
            },

            .union_init => {
                const extra = self.cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                self.noteUse(extra.init);
            },

            .prefetch => self.noteUse(data.prefetch.ptr),

            .mul_add, .legalize_vec_store_elem => {
                const bin = self.cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                self.noteUse(data.pl_op.operand);
                self.noteUse(bin.lhs);
                self.noteUse(bin.rhs);
            },
            .select => {
                const bin = self.cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                self.noteUse(data.pl_op.operand);
                self.noteUse(bin.lhs);
                self.noteUse(bin.rhs);
                const res_ty = self.cg.typeOfIndex(inst);
                if (determineSimdStoreStrategy(res_ty, zcu, self.cg.target) == .direct) {
                    if (data.pl_op.operand.toIndex()) |pred_idx| {
                        if (self.candidates.getPtr(pred_idx)) |counts| {
                            const cmp_ty_pl = self.cg.air.instructions.items(.data)[@backingInt(pred_idx)].ty_pl;
                            const cmp_pl = self.cg.air.extraData(Air.VectorCmp, cmp_ty_pl.payload).data;
                            const cmp_elem_bits = self.cg.typeOf(cmp_pl.lhs).childType(zcu).bitSize(zcu);
                            if (cmp_elem_bits == res_ty.childType(zcu).bitSize(zcu)) {
                                counts.reduce_and_or_uses += 1;
                            }
                        }
                    }
                }
            },

            .shuffle_one => {
                const unwrapped = self.cg.air.unwrapShuffleOne(zcu, inst);
                self.noteUse(unwrapped.operand);
            },
            .shuffle_two => {
                const unwrapped = self.cg.air.unwrapShuffleTwo(zcu, inst);
                self.noteUse(unwrapped.operand_a);
                self.noteUse(unwrapped.operand_b);
            },
            .cmp_vector, .cmp_vector_optimized => {
                const extra = self.cg.air.extraData(Air.VectorCmp, data.ty_pl.payload).data;
                self.noteUse(extra.lhs);
                self.noteUse(extra.rhs);
                const res_ty = self.cg.typeOfIndex(inst);
                const operand_ty = self.cg.typeOf(extra.lhs);
                const elem_ty = operand_ty.childType(zcu);
                const op = extra.compareOperator();
                if (res_ty.hasRuntimeBits(zcu) and
                    determineSimdStoreStrategy(operand_ty, zcu, self.cg.target) == .direct and
                    simdCmpOpcode(elem_ty, op, zcu, self.cg.target) != null)
                {
                    try self.candidates.put(self.cg.gpa, inst, .{});
                }
            },
            .reduce, .reduce_optimized => {
                self.noteUse(data.reduce.operand);
                if (data.reduce.operation == .And or data.reduce.operation == .Or) {
                    if (data.reduce.operand.toIndex()) |op_idx| {
                        if (self.candidates.getPtr(op_idx)) |counts| {
                            counts.reduce_and_or_uses += 1;
                        }
                    }
                }
            },

            .atomic_load => self.noteUse(data.atomic_load.ptr),
            .atomic_rmw => {
                const extra = self.cg.air.extraData(Air.AtomicRmw, data.pl_op.payload).data;
                self.noteUse(data.pl_op.operand);
                self.noteUse(extra.operand);
            },
            .cmpxchg_weak, .cmpxchg_strong => {
                const extra = self.cg.air.extraData(Air.Cmpxchg, data.ty_pl.payload).data;
                self.noteUse(extra.ptr);
                self.noteUse(extra.expected_value);
                self.noteUse(extra.new_value);
            },

            .assembly => {
                const unwrapped = self.cg.air.unwrapAsm(inst);
                for (unwrapped.outputs) |out| if (out != .none) self.noteUse(out);
                for (unwrapped.inputs) |in| self.noteUse(in);
            },

            .inferred_alloc, .inferred_alloc_comptime => unreachable,
        }
    }
};

fn bodyIsPureAbort(cg: *const CodeGen, body: []const Air.Inst.Index) bool {
    if (body.len == 0) return false;
    const tags = cg.air.instructions.items(.tag);
    const last_tag = tags[@backingInt(body[body.len - 1])];
    if (last_tag != .unreach and last_tag != .trap) return false;
    for (body[0 .. body.len - 1]) |inst| {
        switch (tags[@backingInt(inst)]) {
            .dbg_stmt,
            .dbg_empty_stmt,
            .dbg_var_ptr,
            .dbg_var_val,
            .dbg_arg_inline,
            .call,
            .call_never_inline,
            => {},
            else => return false,
        }
    }
    return true;
}

fn instMayWriteOrCall(cg: *const CodeGen, inst: Air.Inst.Index, sroa: ?*const SroaAnalysis) bool {
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    return switch (tags[@backingInt(inst)]) {
        .block => {
            const block = cg.air.unwrapBlock(inst);
            for (block.body) |sub_inst| {
                if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
            }
            return false;
        },
        .dbg_inline_block => {
            const block = cg.air.unwrapDbgBlock(inst);
            for (block.body) |sub_inst| {
                if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
            }
            return false;
        },
        .cond_br => {
            const branch = cg.air.unwrapCondBr(inst);
            if (!bodyIsPureAbort(cg, branch.then_body)) {
                for (branch.then_body) |sub_inst| {
                    if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
                }
            }
            if (!bodyIsPureAbort(cg, branch.else_body)) {
                for (branch.else_body) |sub_inst| {
                    if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
                }
            }
            return false;
        },
        .switch_br => {
            const switch_br = cg.air.unwrapSwitch(inst);
            var it = switch_br.iterateCases();
            while (it.next()) |case| {
                if (!bodyIsPureAbort(cg, case.body)) {
                    for (case.body) |sub_inst| {
                        if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
                    }
                }
            }
            const else_body = it.elseBody();
            if (!bodyIsPureAbort(cg, else_body)) {
                for (else_body) |sub_inst| {
                    if (instMayWriteOrCall(cg, sub_inst, sroa)) return true;
                }
            }
            return false;
        },
        .store,
        .store_safe,
        => {
            if (cg.elided_init_stores.contains(inst)) return false;
            if (sroa) |s| {
                if (s.getRef(datas[@backingInt(inst)].bin_op.lhs)) |ref| {
                    if (ref.kind == .ptr and !s.roots.items[ref.root_id].escaped and
                        !s.hasSublaneOnlyVectorRead(ref.root_id))
                    {
                        return false;
                    }
                }
            }
            return true;
        },
        .optional_payload_ptr_set,
        .errunion_payload_ptr_set,
        => {
            if (sroa) |s| {
                if (s.getRef(datas[@backingInt(inst)].ty_op.operand)) |ref| {
                    if (ref.kind == .ptr and !s.roots.items[ref.root_id].escaped and
                        !s.hasSublaneOnlyVectorRead(ref.root_id))
                    {
                        return false;
                    }
                }
            }
            return true;
        },
        .set_union_tag,
        .memset,
        .memset_safe,
        => {
            if (sroa) |s| {
                if (s.getRef(datas[@backingInt(inst)].bin_op.lhs)) |ref| {
                    if (ref.kind == .ptr and !s.roots.items[ref.root_id].escaped and
                        !s.hasSublaneOnlyVectorRead(ref.root_id))
                    {
                        return false;
                    }
                }
            }
            return true;
        },
        .memcpy,
        .memmove,
        .atomic_store_unordered,
        .atomic_store_monotonic,
        .atomic_store_release,
        .atomic_store_seq_cst,
        .atomic_rmw,
        .cmpxchg_weak,
        .cmpxchg_strong,
        .legalize_vec_store_elem,
        .c_va_start,
        .c_va_copy,
        .c_va_arg,
        .c_va_end,
        .set_err_return_trace,
        .save_err_return_trace_index,
        .wasm_memory_grow,
        .call,
        .call_always_tail,
        .call_never_tail,
        .call_never_inline,
        .legalize_compiler_rt_call,
        .assembly,
        .loop,
        .loop_switch_br,
        .@"try",
        .try_cold,
        .try_ptr,
        .try_ptr_cold,
        .switch_dispatch,
        .repeat,
        .ret,
        .ret_safe,
        .ret_load,
        .unreach,
        .trap,
        => true,
        else => false,
    };
}

fn forEachRuntimeOperand(
    cg: *const CodeGen,
    inst: Air.Inst.Index,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx), Air.Inst.Ref) void,
) void {
    const zcu = cg.pt.zcu;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    const tag = tags[@backingInt(inst)];
    const data = datas[@backingInt(inst)];

    switch (tag) {
        .arg,
        .alloc,
        .ret_ptr,
        .breakpoint,
        .dbg_stmt,
        .dbg_empty_stmt,
        .unreach,
        .trap,
        .repeat,
        .wasm_memory_size,
        .err_return_trace,
        .save_err_return_trace_index,
        .frame_addr,
        .ret_addr,
        .c_va_start,
        .work_item_id,
        .work_group_size,
        .work_group_id,
        .runtime_nav_ptr,
        .dbg_var_ptr,
        .dbg_var_val,
        .dbg_arg_inline,
        .block,
        .loop,
        .dbg_inline_block,
        => {},

        .not,
        .bit_cast,
        .bit_cast_safe,
        .ptr_cast,
        .ptr_from_int,
        .int_from_ptr,
        .error_cast,
        .error_from_int,
        .int_from_error,
        .union_from_enum,
        .load,
        .fpext,
        .fptrunc,
        .int_cast,
        .int_cast_safe,
        .trunc,
        .optional_payload,
        .optional_payload_ptr,
        .optional_payload_ptr_set,
        .wrap_optional,
        .unwrap_errunion_payload,
        .unwrap_errunion_err,
        .unwrap_errunion_payload_ptr,
        .unwrap_errunion_err_ptr,
        .errunion_payload_ptr_set,
        .wrap_errunion_payload,
        .wrap_errunion_err,
        .slice_ptr,
        .slice_len,
        .ptr_slice_len_ptr,
        .ptr_slice_ptr_ptr,
        .array_to_slice,
        .array_to_vector,
        .int_from_float,
        .int_from_float_optimized,
        .int_from_float_safe,
        .int_from_float_optimized_safe,
        .float_from_int,
        .splat,
        .get_union_tag,
        .clz,
        .ctz,
        .popcount,
        .byte_swap,
        .bit_reverse,
        .abs,
        .addrspace_cast,
        .error_set_has_value,
        .c_va_arg,
        .c_va_copy,
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        => func(ctx, data.ty_op.operand),

        .is_null,
        .is_non_null,
        .is_null_ptr,
        .is_non_null_ptr,
        .is_err,
        .is_non_err,
        .is_err_ptr,
        .is_non_err_ptr,
        .ret,
        .ret_safe,
        .ret_load,
        .is_named_enum_value,
        .tag_name,
        .error_name,
        .sqrt,
        .sin,
        .cos,
        .tan,
        .exp,
        .exp2,
        .log,
        .log2,
        .log10,
        .floor,
        .ceil,
        .round,
        .trunc_float,
        .neg,
        .neg_optimized,
        .cmp_lte_errors_len,
        .set_err_return_trace,
        .c_va_end,
        => func(ctx, data.un_op),

        .add,
        .add_safe,
        .add_optimized,
        .add_wrap,
        .add_sat,
        .sub,
        .sub_safe,
        .sub_optimized,
        .sub_wrap,
        .sub_sat,
        .mul,
        .mul_safe,
        .mul_optimized,
        .mul_wrap,
        .mul_sat,
        .div_float,
        .div_float_optimized,
        .div_trunc,
        .div_trunc_optimized,
        .div_floor,
        .div_floor_optimized,
        .div_ceil,
        .div_ceil_optimized,
        .div_exact,
        .div_exact_optimized,
        .rem,
        .rem_optimized,
        .mod,
        .mod_optimized,
        .bit_and,
        .bit_or,
        .xor,
        .cmp_lt,
        .cmp_lt_optimized,
        .cmp_lte,
        .cmp_lte_optimized,
        .cmp_eq,
        .cmp_eq_optimized,
        .cmp_gte,
        .cmp_gte_optimized,
        .cmp_gt,
        .cmp_gt_optimized,
        .cmp_neq,
        .cmp_neq_optimized,
        .store,
        .store_safe,
        .array_elem_val,
        .slice_elem_val,
        .ptr_elem_val,
        .legalize_vec_elem_val,
        .shl,
        .shl_exact,
        .shl_sat,
        .shr,
        .shr_exact,
        .set_union_tag,
        .min,
        .max,
        .memcpy,
        .memmove,
        .memset,
        .memset_safe,
        .atomic_store_unordered,
        .atomic_store_monotonic,
        .atomic_store_release,
        .atomic_store_seq_cst,
        => {
            func(ctx, data.bin_op.lhs);
            func(ctx, data.bin_op.rhs);
        },

        .ptr_add,
        .ptr_sub,
        .add_with_overflow,
        .sub_with_overflow,
        .mul_with_overflow,
        .shl_with_overflow,
        .slice,
        .slice_elem_ptr,
        .ptr_elem_ptr,
        => {
            const bin = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
            func(ctx, bin.lhs);
            func(ctx, bin.rhs);
        },

        .struct_field_ptr, .agg_field_val, .spirv_runtime_array_len => {
            const extra = cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
            func(ctx, extra.struct_operand);
        },

        .field_parent_ptr => {
            const extra = cg.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
            func(ctx, extra.field_ptr);
        },

        .br, .switch_dispatch => func(ctx, data.br.operand),

        .cond_br,
        .switch_br,
        .loop_switch_br,
        .@"try",
        .try_cold,
        .wasm_memory_grow,
        => func(ctx, data.pl_op.operand),

        .try_ptr, .try_ptr_cold => {
            const unwrapped = cg.air.unwrapTryPtr(inst);
            func(ctx, unwrapped.error_union_ptr);
        },

        .call, .call_always_tail, .call_never_tail, .call_never_inline => {
            func(ctx, data.pl_op.operand);
            const extra = cg.air.extraData(Air.Call, data.pl_op.payload);
            const args: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[extra.end..][0..extra.data.args_len]);
            for (args) |arg| func(ctx, arg);
        },

        .legalize_compiler_rt_call => {
            const unwrapped = cg.air.unwrapCompilerRtCall(inst);
            for (unwrapped.args) |arg| func(ctx, arg);
        },

        .aggregate_init => {
            const res_ty = cg.typeOfIndex(inst);
            const elements_len = @as(usize, @intCast(res_ty.arrayLen(zcu)));
            const elements: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..elements_len]);
            for (elements) |elem| func(ctx, elem);
        },

        .union_init => {
            const extra = cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
            func(ctx, extra.init);
        },

        .prefetch => func(ctx, data.prefetch.ptr),

        .mul_add, .select, .legalize_vec_store_elem => {
            const bin = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
            func(ctx, data.pl_op.operand);
            func(ctx, bin.lhs);
            func(ctx, bin.rhs);
        },

        .shuffle_one => {
            const unwrapped = cg.air.unwrapShuffleOne(zcu, inst);
            func(ctx, unwrapped.operand);
        },
        .shuffle_two => {
            const unwrapped = cg.air.unwrapShuffleTwo(zcu, inst);
            func(ctx, unwrapped.operand_a);
            func(ctx, unwrapped.operand_b);
        },
        .cmp_vector, .cmp_vector_optimized => {
            const extra = cg.air.extraData(Air.VectorCmp, data.ty_pl.payload).data;
            func(ctx, extra.lhs);
            func(ctx, extra.rhs);
        },
        .reduce, .reduce_optimized => func(ctx, data.reduce.operand),

        .atomic_load => func(ctx, data.atomic_load.ptr),
        .atomic_rmw => {
            const extra = cg.air.extraData(Air.AtomicRmw, data.pl_op.payload).data;
            func(ctx, data.pl_op.operand);
            func(ctx, extra.operand);
        },
        .cmpxchg_weak, .cmpxchg_strong => {
            const extra = cg.air.extraData(Air.Cmpxchg, data.ty_pl.payload).data;
            func(ctx, extra.ptr);
            func(ctx, extra.expected_value);
            func(ctx, extra.new_value);
        },

        .assembly => {
            const unwrapped = cg.air.unwrapAsm(inst);
            for (unwrapped.outputs) |out| if (out != .none) func(ctx, out);
            for (unwrapped.inputs) |in| func(ctx, in);
        },

        .inferred_alloc, .inferred_alloc_comptime => unreachable,
    }
}

fn countBodyUses(cg: *const CodeGen, body: []const Air.Inst.Index, use_counts: []u32) void {
    const tags = cg.air.instructions.items(.tag);
    const Helper = struct {
        fn addUse(counts: []u32, op: Air.Inst.Ref) void {
            if (op.toIndex()) |idx| {
                counts[@backingInt(idx)] += 1;
            }
        }
    };
    for (body) |inst| {
        forEachRuntimeOperand(cg, inst, use_counts, Helper.addUse);
        switch (tags[@backingInt(inst)]) {
            .block, .loop => countBodyUses(cg, cg.air.unwrapBlock(inst).body, use_counts),
            .dbg_inline_block => countBodyUses(cg, cg.air.unwrapDbgBlock(inst).body, use_counts),
            .cond_br => {
                const branch = cg.air.unwrapCondBr(inst);
                countBodyUses(cg, branch.then_body, use_counts);
                countBodyUses(cg, branch.else_body, use_counts);
            },
            .switch_br, .loop_switch_br => {
                const switch_br = cg.air.unwrapSwitch(inst);
                var it = switch_br.iterateCases();
                while (it.next()) |case| countBodyUses(cg, case.body, use_counts);
                countBodyUses(cg, it.elseBody(), use_counts);
            },
            .@"try", .try_cold => countBodyUses(cg, cg.air.unwrapTry(inst).else_body, use_counts),
            .try_ptr, .try_ptr_cold => countBodyUses(cg, cg.air.unwrapTryPtr(inst).else_body, use_counts),
            else => {},
        }
    }
}

fn baseAllocInst(cg: *const CodeGen, start_op: Air.Inst.Ref) ?Air.Inst.Index {
    const zcu = cg.pt.zcu;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    var cur = start_op;
    while (cur.toIndex()) |idx| {
        const tag = tags[@backingInt(idx)];
        const data = datas[@backingInt(idx)];
        switch (tag) {
            .alloc => return idx,
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            .optional_payload_ptr,
            .optional_payload_ptr_set,
            .unwrap_errunion_payload_ptr,
            .unwrap_errunion_err_ptr,
            .errunion_payload_ptr_set,
            .ptr_cast,
            => {
                cur = data.ty_op.operand;
            },
            .struct_field_ptr => {
                cur = cg.air.extraData(Air.StructField, data.ty_pl.payload).data.struct_operand;
            },
            .ptr_elem_ptr, .ptr_add, .ptr_sub => {
                const bin_op = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                if (cg.typeOf(bin_op.lhs).isSlice(zcu)) return null;
                cur = bin_op.lhs;
            },
            else => return null,
        }
    }
    return null;
}

fn hasFreshRvalueAliasRoot(cg: *const CodeGen, alloc_inst: Air.Inst.Index) bool {
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    var cur = alloc_inst;
    var depth: u32 = 0;
    while (depth < 16) : (depth += 1) {
        const src_ref = cg.readonly_alloc_aliases.get(cur) orelse return false;
        var src_idx = src_ref.toIndex() orelse return false;
        while (tags[@backingInt(src_idx)] == .bit_cast or tags[@backingInt(src_idx)] == .ptr_cast) {
            src_idx = datas[@backingInt(src_idx)].ty_op.operand.toIndex() orelse return false;
        }
        switch (tags[@backingInt(src_idx)]) {
            .call,
            .call_always_tail,
            .call_never_tail,
            .call_never_inline,
            => return true,
            .@"try", .try_cold => {
                const unwrapped = cg.air.unwrapTry(src_idx);
                const eu_idx = unwrapped.error_union.toIndex() orelse return false;
                return switch (tags[@backingInt(eu_idx)]) {
                    .call, .call_always_tail, .call_never_tail, .call_never_inline => true,
                    else => false,
                };
            },
            .optional_payload, .unwrap_errunion_payload => {
                const op_idx = datas[@backingInt(src_idx)].ty_op.operand.toIndex() orelse return false;
                cur = baseAllocInst(cg, op_idx.toRef()) orelse return false;
                continue;
            },
            .agg_field_val => {
                const sf = cg.air.extraData(Air.StructField, datas[@backingInt(src_idx)].ty_pl.payload).data;
                cur = baseAllocInst(cg, sf.struct_operand) orelse return false;
                continue;
            },
            else => return false,
        }
    }
    return false;
}

const BlockCont = struct {
    block_inst: Air.Inst.Index,
    tail: []const Air.Inst.Index,
    parent: ?*const BlockCont,
};

fn scanBlockForLoadElisions(
    cg: *CodeGen,
    analysis: *const SroaAnalysis,
    use_counts: []const u32,
    body: []const Air.Inst.Index,
    cont: ?*const BlockCont,
) InnerError!void {
    const zcu = cg.pt.zcu;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);

    var derived_byref: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty;
    defer derived_byref.deinit(cg.gpa);

    for (body, 0..) |inst, i| {
        switch (tags[@backingInt(inst)]) {
            .block => {
                const sub_cont: BlockCont = .{ .block_inst = inst, .tail = body[i + 1 ..], .parent = cont };
                const is_value_promoted = if (cg.promoted_insts.get(inst)) |s| !cg.promoted_slots.items[s].is_split_eu else false;
                const next_cont: ?*const BlockCont = if (is_value_promoted) null else &sub_cont;
                try scanBlockForLoadElisions(cg, analysis, use_counts, cg.air.unwrapBlock(inst).body, next_cont);
            },
            .dbg_inline_block => {
                const sub_cont: BlockCont = .{ .block_inst = inst, .tail = body[i + 1 ..], .parent = cont };
                const is_value_promoted = if (cg.promoted_insts.get(inst)) |s| !cg.promoted_slots.items[s].is_split_eu else false;
                const next_cont: ?*const BlockCont = if (is_value_promoted) null else &sub_cont;
                try scanBlockForLoadElisions(cg, analysis, use_counts, cg.air.unwrapDbgBlock(inst).body, next_cont);
            },
            .loop => try scanBlockForLoadElisions(cg, analysis, use_counts, cg.air.unwrapBlock(inst).body, null),
            .cond_br => {
                const branch = cg.air.unwrapCondBr(inst);
                try scanBlockForLoadElisions(cg, analysis, use_counts, branch.then_body, cont);
                try scanBlockForLoadElisions(cg, analysis, use_counts, branch.else_body, cont);
            },
            .switch_br => {
                const switch_br = cg.air.unwrapSwitch(inst);
                var it = switch_br.iterateCases();
                while (it.next()) |case| try scanBlockForLoadElisions(cg, analysis, use_counts, case.body, cont);
                try scanBlockForLoadElisions(cg, analysis, use_counts, it.elseBody(), cont);
            },
            .loop_switch_br => {
                const switch_br = cg.air.unwrapSwitch(inst);
                var it = switch_br.iterateCases();
                while (it.next()) |case| try scanBlockForLoadElisions(cg, analysis, use_counts, case.body, null);
                try scanBlockForLoadElisions(cg, analysis, use_counts, it.elseBody(), null);
            },
            .@"try", .try_cold => try scanBlockForLoadElisions(cg, analysis, use_counts, cg.air.unwrapTry(inst).else_body, null),
            .try_ptr, .try_ptr_cold => try scanBlockForLoadElisions(cg, analysis, use_counts, cg.air.unwrapTryPtr(inst).else_body, null),
            .load, .slice_elem_val, .ptr_elem_val => |tag| {
                if (cg.promoted_insts.contains(inst) or cg.elided_readonly_loads.contains(inst)) continue;
                const total_uses = use_counts[@backingInt(inst)];
                if (total_uses == 0) continue;

                const elem_ty = cg.typeOfIndex(inst);
                if (!elem_ty.hasRuntimeBits(zcu) or !isByRef(elem_ty, zcu, cg.target)) continue;

                const ptr_op = switch (tag) {
                    .load => datas[@backingInt(inst)].ty_op.operand,
                    .slice_elem_val, .ptr_elem_val => datas[@backingInt(inst)].bin_op.lhs,
                    else => unreachable,
                };
                const ptr_ty = cg.typeOf(ptr_op);
                const ptr_info = ptr_ty.ptrInfo(zcu);
                if (ptr_info.flags.is_volatile or !isNonBitpackedPtr(ptr_info)) continue;
                if (tag != .slice_elem_val and !ptr_ty.isSlice(zcu)) {
                    if (analysis.getRef(ptr_op)) |ref| {
                        if (!analysis.roots.items[ref.root_id].escaped) continue;
                    }
                }

                // 1. Check if all uses of this by-ref load are scalar bit_casts in this block.
                if (tag == .load) {
                    var bitcast_ok = true;
                    var bitcast_seen: u32 = 0;
                    for (body[i + 1 ..]) |later| {
                        const MatchCtx = struct {
                            target: Air.Inst.Ref,
                            count: u32 = 0,
                            fn cb(self: *@This(), op: Air.Inst.Ref) void {
                                if (op == self.target) self.count += 1;
                            }
                        };
                        var mctx: MatchCtx = .{ .target = inst.toRef() };
                        forEachRuntimeOperand(cg, later, &mctx, MatchCtx.cb);
                        if (mctx.count > 0) {
                            if (mctx.count != 1 or tags[@backingInt(later)] != .bit_cast) {
                                bitcast_ok = false;
                                break;
                            }
                            const dest_ty = cg.typeOfIndex(later);
                            if (!dest_ty.hasRuntimeBits(zcu) or isByRef(dest_ty, zcu, cg.target) or
                                dest_ty.abiSize(zcu) != elem_ty.abiSize(zcu))
                            {
                                bitcast_ok = false;
                                break;
                            }
                            const valid_size = switch (dest_ty.abiSize(zcu)) {
                                1, 2, 4, 8 => true,
                                16 => dest_ty.zigTypeTag(zcu) == .vector,
                                else => false,
                            };
                            if (!valid_size) {
                                bitcast_ok = false;
                                break;
                            }
                            bitcast_seen += 1;
                            if (bitcast_seen == total_uses) break;
                        }
                        if (instMayWriteOrCall(cg, later, analysis)) {
                            bitcast_ok = false;
                            break;
                        }
                    }
                    if (bitcast_ok and bitcast_seen == total_uses) {
                        try cg.bitcast_load_aligns.put(cg.gpa, inst, ptr_ty.ptrAlignment(zcu));
                        continue;
                    }
                }

                // 2. Check if all uses of this by-ref load are read-only value extractions in this block.
                if (ptr_ty.ptrAlignment(zcu).compare(.lt, elem_ty.abiAlignment(zcu))) continue;
                derived_byref.clearRetainingCapacity();
                try derived_byref.put(cg.gpa, inst, {});
                var needed_uses: u32 = total_uses;
                var seen_uses: u32 = 0;
                var readonly_ok = true;

                const PendingCallCopy = struct {
                    call_inst: Air.Inst.Index,
                    arg_i: u5,
                };
                var pending_call_copies: std.ArrayList(PendingCallCopy) = .empty;
                defer pending_call_copies.deinit(cg.gpa);

                const ExtractChecker = struct {
                    cg: *CodeGen,
                    analysis: *const SroaAnalysis,
                    use_counts: []const u32,
                    derived_byref: *std.AutoHashMapUnmanaged(Air.Inst.Index, void),
                    pending_call_copies: *std.ArrayList(PendingCallCopy),
                    needed_uses: *u32,
                    seen_uses: *u32,
                    readonly_ok: *bool,
                    tag: Air.Inst.Tag,
                    inst: Air.Inst.Index,
                    ptr_op: Air.Inst.Ref,
                    elem_ty: Type,
                    total_uses: u32,
                    cont: ?*const BlockCont,

                    fn isPromotedSplitEu(self: *const @This(), ref: Air.Inst.Ref) bool {
                        if (self.analysis.getRef(ref)) |r| {
                            const root = self.analysis.roots.items[r.root_id];
                            return root.is_split_eu and !root.escaped;
                        }
                        return false;
                    }

                    fn checkInst(self: *@This(), later: Air.Inst.Index, saw_write: *bool) InnerError!void {
                        if (!self.readonly_ok.* or self.seen_uses.* == self.needed_uses.*) return;
                        const zcu_inner = self.cg.pt.zcu;
                        const tags_inner = self.cg.air.instructions.items(.tag);
                        const datas_inner = self.cg.air.instructions.items(.data);

                        const SetCtx = struct {
                            set: *const std.AutoHashMapUnmanaged(Air.Inst.Index, void),
                            count: u32 = 0,
                            matched_op: Air.Inst.Ref = .none,
                            fn cb(ctx: *@This(), op: Air.Inst.Ref) void {
                                if (op.toIndex()) |idx| {
                                    if (ctx.set.contains(idx)) {
                                        ctx.count += 1;
                                        ctx.matched_op = op;
                                    }
                                }
                            }
                        };
                        var sctx: SetCtx = .{ .set = self.derived_byref };
                        forEachRuntimeOperand(self.cg, later, &sctx, SetCtx.cb);
                        if (sctx.count > 0) {
                            if (sctx.count != 1 or saw_write.*) {
                                self.readonly_ok.* = false;
                                return;
                            }
                            const later_tag = tags_inner[@backingInt(later)];
                            const later_data = datas_inner[@backingInt(later)];
                            const op = sctx.matched_op;
                            const valid_extract = switch (later_tag) {
                                .agg_field_val => blk: {
                                    const extra = self.cg.air.extraData(Air.StructField, later_data.ty_pl.payload).data;
                                    const st_ty = self.cg.typeOf(op);
                                    const layout = st_ty.containerLayout(zcu_inner);
                                    const type_tag = st_ty.zigTypeTag(zcu_inner);
                                    break :blk extra.struct_operand == op and
                                        (type_tag == .@"struct" or type_tag == .@"union") and
                                        (layout == .auto or layout == .@"extern");
                                },
                                .get_union_tag => later_data.ty_op.operand == op,
                                .struct_field_ptr => blk: {
                                    const extra = self.cg.air.extraData(Air.StructField, later_data.ty_pl.payload).data;
                                    break :blk extra.struct_operand == op and !self.cg.typeOfIndex(later).isVolatilePtr(zcu_inner);
                                },
                                .struct_field_ptr_index_0,
                                .struct_field_ptr_index_1,
                                .struct_field_ptr_index_2,
                                .struct_field_ptr_index_3,
                                .optional_payload_ptr,
                                .unwrap_errunion_payload_ptr,
                                .unwrap_errunion_err_ptr,
                                .ptr_slice_ptr_ptr,
                                .ptr_slice_len_ptr,
                                => later_data.ty_op.operand == op and !self.cg.typeOfIndex(later).isVolatilePtr(zcu_inner),
                                .ptr_elem_ptr => blk: {
                                    const bin = self.cg.air.extraData(Air.Bin, later_data.ty_pl.payload).data;
                                    break :blk bin.lhs == op and !self.cg.typeOf(op).isSlice(zcu_inner) and !self.cg.typeOfIndex(later).isVolatilePtr(zcu_inner);
                                },
                                .ptr_add, .ptr_sub => blk: {
                                    const bin = self.cg.air.extraData(Air.Bin, later_data.ty_pl.payload).data;
                                    break :blk bin.lhs == op and !self.cg.typeOfIndex(later).isVolatilePtr(zcu_inner);
                                },
                                .ptr_cast => blk: {
                                    const src_ty = self.cg.typeOf(op);
                                    const dst_ty = self.cg.typeOfIndex(later);
                                    if (later_data.ty_op.operand != op or src_ty.isVolatilePtr(zcu_inner) or dst_ty.isVolatilePtr(zcu_inner)) break :blk false;
                                    if (src_ty.isSlice(zcu_inner) and dst_ty.isSlice(zcu_inner)) break :blk true;
                                    break :blk src_ty.zigTypeTag(zcu_inner) == .pointer and
                                        dst_ty.zigTypeTag(zcu_inner) == .pointer and
                                        !src_ty.isSlice(zcu_inner) and !dst_ty.isSlice(zcu_inner);
                                },
                                .bit_cast, .error_cast => blk: {
                                    const src_ty = self.cg.typeOf(op);
                                    const dst_ty = self.cg.typeOfIndex(later);
                                    break :blk later_data.ty_op.operand == op and
                                        isByRef(src_ty, zcu_inner, self.cg.target) and
                                        isByRef(dst_ty, zcu_inner, self.cg.target) and
                                        dst_ty.abiSize(zcu_inner) == src_ty.abiSize(zcu_inner) and
                                        (later_tag == .error_cast or !self.cg.bitcastNeedsWrapping(dst_ty, src_ty));
                                },
                                .load => later_data.ty_op.operand == op and !self.cg.typeOf(op).isVolatilePtr(zcu_inner),
                                .ptr_elem_val => later_data.bin_op.lhs == op and !self.cg.typeOf(op).isVolatilePtr(zcu_inner) and !self.cg.typeOf(op).isSlice(zcu_inner),
                                .is_null_ptr, .is_non_null_ptr, .is_err_ptr, .is_non_err_ptr => later_data.un_op == op and !self.cg.typeOf(op).isVolatilePtr(zcu_inner),
                                .wrap_optional => blk: {
                                    if (later_data.ty_op.operand != op) break :blk false;
                                    const op_idx = op.toIndex() orelse break :blk false;
                                    if (tags_inner[@backingInt(op_idx)] != .optional_payload) break :blk false;
                                    const src_opt_ref = datas_inner[@backingInt(op_idx)].ty_op.operand;
                                    const src_opt_idx = src_opt_ref.toIndex() orelse break :blk false;
                                    if (!self.derived_byref.contains(src_opt_idx)) break :blk false;
                                    const src_opt_ty = self.cg.typeOf(src_opt_ref);
                                    const dst_opt_ty = self.cg.typeOfIndex(later);
                                    break :blk !src_opt_ty.optionalReprIsPayload(zcu_inner) and
                                        src_opt_ty.abiSize(zcu_inner) == dst_opt_ty.abiSize(zcu_inner) and
                                        src_opt_ty.abiAlignment(zcu_inner).compare(.gte, dst_opt_ty.abiAlignment(zcu_inner));
                                },
                                .wrap_errunion_payload => later_data.ty_op.operand == op and self.isPromotedSplitEu(later.toRef()),
                                .@"try", .try_cold => blk: {
                                    const unwrapped = self.cg.air.unwrapTry(later);
                                    break :blk unwrapped.error_union == op and self.isPromotedSplitEu(op);
                                },
                                .union_init => blk: {
                                    const extra = self.cg.air.extraData(Air.UnionInit, later_data.ty_pl.payload).data;
                                    break :blk extra.init == op;
                                },
                                .br => blk: {
                                    const br = later_data.br;
                                    if (br.operand != op) break :blk false;
                                    if (self.cg.promoted_insts.get(br.block_inst)) |s| {
                                        if (!self.cg.promoted_slots.items[s].is_split_eu) break :blk true;
                                    }
                                    var c = self.cont;
                                    while (c) |cur| : (c = cur.parent) {
                                        if (cur.block_inst == br.block_inst) break :blk true;
                                    }
                                    break :blk false;
                                },
                                .array_elem_val => later_data.bin_op.lhs == op and isByRef(self.cg.typeOf(op), zcu_inner, self.cg.target),
                                .slice_ptr, .slice_len, .optional_payload, .unwrap_errunion_err, .unwrap_errunion_payload => later_data.ty_op.operand == op,
                                .slice_elem_val => later_data.bin_op.lhs == op,
                                .is_null, .is_non_null, .is_err, .is_non_err => later_data.un_op == op,
                                .store, .store_safe => blk: {
                                    if (later_data.bin_op.rhs != op or later_data.bin_op.lhs == op) break :blk false;
                                    if (self.cg.elided_init_stores.contains(later)) {
                                        break :blk later_data.bin_op.lhs.toIndex() != null;
                                    }
                                    const lhs_ptr_info = self.cg.typeOf(later_data.bin_op.lhs).ptrInfo(zcu_inner);
                                    if (lhs_ptr_info.flags.is_volatile or lhs_ptr_info.flags.vector_index != .none or lhs_ptr_info.packed_offset.host_size != 0) break :blk false;
                                    if (self.analysis.getRef(later_data.bin_op.lhs)) |lhs_ref| {
                                        const lhs_root = self.analysis.roots.items[lhs_ref.root_id];
                                        if (lhs_ref.kind == .ptr and !lhs_root.escaped and
                                            !self.analysis.hasSublaneOnlyVectorRead(lhs_ref.root_id))
                                        {
                                            break :blk true;
                                        }
                                    }
                                    const lhs_alloc = baseAllocInst(self.cg, later_data.bin_op.lhs);
                                    const src_alloc = if (self.tag == .load) baseAllocInst(self.cg, self.ptr_op) else null;
                                    break :blk (lhs_alloc != null or src_alloc != null) and
                                        (lhs_alloc == null or src_alloc == null or lhs_alloc.? != src_alloc.?);
                                },
                                .call, .call_always_tail, .call_never_tail, .call_never_inline => blk: {
                                    const call = self.cg.air.unwrapCall(later);
                                    if (call.callee == op) break :blk false;
                                    const callee_ty = self.cg.typeOf(call.callee);
                                    const fn_ty = switch (callee_ty.zigTypeTag(zcu_inner)) {
                                        .@"fn" => callee_ty,
                                        .pointer => callee_ty.childType(zcu_inner),
                                        else => break :blk false,
                                    };
                                    const fn_info = zcu_inner.typeToFunc(fn_ty) orelse break :blk false;
                                    if (fn_info.cc != .auto) break :blk false;
                                    const op_ty = self.cg.typeOf(op);
                                    const is_scalar_param = classifyAutoParam(op_ty, zcu_inner, self.cg.target) == .scalars;
                                    var match_count: u32 = 0;
                                    var matched_arg_i: usize = 0;
                                    for (call.args, 0..) |arg, arg_i| {
                                        if (arg == op) {
                                            if (fn_info.is_var_args and arg_i >= fn_info.param_types.len) {
                                                match_count = 0;
                                                break;
                                            }
                                            match_count += 1;
                                            matched_arg_i = arg_i;
                                        }
                                    }
                                    if (match_count != 1) break :blk false;
                                    if (is_scalar_param) {
                                        break :blk self.seen_uses.* + 1 == self.needed_uses.* and self.tag == .load;
                                    }
                                    const src_alloc = if (self.tag == .load) baseAllocInst(self.cg, self.ptr_op) else null;
                                    const direct_safe = if (src_alloc) |sa| safe_blk: {
                                        if (self.seen_uses.* + 1 != self.needed_uses.*) break :safe_blk false;
                                        const is_unescaped_sroa = if (self.analysis.getRef(self.ptr_op)) |root_ref|
                                            root_ref.kind == .ptr and !self.analysis.roots.items[root_ref.root_id].escaped
                                        else
                                            false;
                                        const is_safe_root = if (self.cg.readonly_alloc_aliases.contains(sa))
                                            self.cg.hasFreshRvalueAliasRoot(sa)
                                        else
                                            is_unescaped_sroa;
                                        if (!is_safe_root or baseAllocInst(self.cg, call.callee) == sa) break :safe_blk false;
                                        for (call.args) |arg| {
                                            if (arg != op and baseAllocInst(self.cg, arg) == sa) break :safe_blk false;
                                        }
                                        break :safe_blk true;
                                    } else false;
                                    if (direct_safe) break :blk true;
                                    // Materialize a fresh stack copy of the by-ref argument at the call site
                                    // (typically inside a cold slow-path branch), keeping the hot path zero-copy.
                                    if (matched_arg_i < 32) {
                                        try self.pending_call_copies.append(self.cg.gpa, .{
                                            .call_inst = later,
                                            .arg_i = @intCast(matched_arg_i),
                                        });
                                        break :blk true;
                                    }
                                    break :blk false;
                                },
                                else => false,
                            };
                            if (!valid_extract) {
                                self.readonly_ok.* = false;
                                return;
                            }
                            self.seen_uses.* += 1;
                            if (later_tag == .call or later_tag == .call_always_tail or
                                later_tag == .call_never_tail or later_tag == .call_never_inline)
                            {
                                saw_write.* = true;
                                return;
                            }
                            if (later_tag == .@"try" or later_tag == .try_cold) {
                                const unwrapped = self.cg.air.unwrapTry(later);
                                var else_write = saw_write.*;
                                for (unwrapped.else_body) |sub_inst| {
                                    try self.checkInst(sub_inst, &else_write);
                                    if (!self.readonly_ok.*) return;
                                }
                                const later_ty = self.cg.typeOfIndex(later);
                                if (later_ty.hasRuntimeBits(zcu_inner) and isByRef(later_ty, zcu_inner, self.cg.target)) {
                                    try self.derived_byref.put(self.cg.gpa, later, {});
                                    self.needed_uses.* += self.use_counts[@backingInt(later)];
                                }
                                return;
                            }
                            if (later_tag == .br) {
                                const br = later_data.br;
                                const is_value_promoted = if (self.cg.promoted_insts.get(br.block_inst)) |s|
                                    !self.cg.promoted_slots.items[s].is_split_eu
                                else
                                    false;
                                if (!is_value_promoted) {
                                    if ((try self.derived_byref.fetchPut(self.cg.gpa, br.block_inst, {})) == null) {
                                        self.needed_uses.* += self.use_counts[@backingInt(br.block_inst)];
                                    }
                                }
                                return;
                            }
                            if ((later_tag == .store or later_tag == .store_safe) and self.cg.elided_init_stores.contains(later)) {
                                const lhs_idx = later_data.bin_op.lhs.toIndex().?;
                                if ((try self.derived_byref.fetchPut(self.cg.gpa, lhs_idx, {})) == null) {
                                    self.needed_uses.* += self.use_counts[@backingInt(lhs_idx)] - 1;
                                }
                                return;
                            }
                            const later_ty = self.cg.typeOfIndex(later);
                            const is_derived_ptr = switch (later_tag) {
                                .struct_field_ptr,
                                .struct_field_ptr_index_0,
                                .struct_field_ptr_index_1,
                                .struct_field_ptr_index_2,
                                .struct_field_ptr_index_3,
                                .optional_payload_ptr,
                                .unwrap_errunion_payload_ptr,
                                .unwrap_errunion_err_ptr,
                                .ptr_slice_ptr_ptr,
                                .ptr_slice_len_ptr,
                                .ptr_elem_ptr,
                                .ptr_add,
                                .ptr_sub,
                                .ptr_cast,
                                => true,
                                else => false,
                            };
                            const is_derived_val = isByRef(later_ty, zcu_inner, self.cg.target) and switch (later_tag) {
                                .agg_field_val,
                                .array_elem_val,
                                .optional_payload,
                                .unwrap_errunion_payload,
                                .bit_cast,
                                .error_cast,
                                .wrap_optional,
                                .wrap_errunion_payload,
                                => true,
                                .load,
                                .ptr_elem_val,
                                .slice_elem_val,
                                => self.cg.elided_readonly_loads.contains(later),
                                else => false,
                            };
                            if (later_ty.hasRuntimeBits(zcu_inner) and (is_derived_ptr or is_derived_val)) {
                                try self.derived_byref.put(self.cg.gpa, later, {});
                                self.needed_uses.* += self.use_counts[@backingInt(later)];
                            }
                            return;
                        }

                        switch (tags_inner[@backingInt(later)]) {
                            .block => {
                                const block = self.cg.air.unwrapBlock(later);
                                for (block.body) |sub_inst| {
                                    try self.checkInst(sub_inst, saw_write);
                                    if (!self.readonly_ok.* or self.seen_uses.* == self.needed_uses.*) return;
                                }
                                return;
                            },
                            .dbg_inline_block => {
                                const block = self.cg.air.unwrapDbgBlock(later);
                                for (block.body) |sub_inst| {
                                    try self.checkInst(sub_inst, saw_write);
                                    if (!self.readonly_ok.* or self.seen_uses.* == self.needed_uses.*) return;
                                }
                                return;
                            },
                            .cond_br => {
                                const branch = self.cg.air.unwrapCondBr(later);
                                var then_write = saw_write.*;
                                for (branch.then_body) |sub_inst| {
                                    try self.checkInst(sub_inst, &then_write);
                                    if (!self.readonly_ok.*) return;
                                }
                                var else_write = saw_write.*;
                                for (branch.else_body) |sub_inst| {
                                    try self.checkInst(sub_inst, &else_write);
                                    if (!self.readonly_ok.*) return;
                                }
                                saw_write.* = then_write or else_write;
                                if (self.seen_uses.* < self.needed_uses.* and saw_write.*) {
                                    self.readonly_ok.* = false;
                                }
                                return;
                            },
                            .switch_br => {
                                const switch_br = self.cg.air.unwrapSwitch(later);
                                var any_case_write = saw_write.*;
                                var it = switch_br.iterateCases();
                                while (it.next()) |case| {
                                    var case_write = saw_write.*;
                                    for (case.body) |sub_inst| {
                                        try self.checkInst(sub_inst, &case_write);
                                        if (!self.readonly_ok.*) return;
                                    }
                                    any_case_write = any_case_write or case_write;
                                }
                                {
                                    var else_write = saw_write.*;
                                    for (it.elseBody()) |sub_inst| {
                                        try self.checkInst(sub_inst, &else_write);
                                        if (!self.readonly_ok.*) return;
                                    }
                                    any_case_write = any_case_write or else_write;
                                }
                                saw_write.* = any_case_write;
                                if (self.seen_uses.* < self.needed_uses.* and saw_write.*) {
                                    self.readonly_ok.* = false;
                                }
                                return;
                            },
                            else => {},
                        }

                        if (instMayWriteOrCall(self.cg, later, self.analysis)) {
                            saw_write.* = true;
                        }
                    }
                };

                var checker: ExtractChecker = .{
                    .cg = cg,
                    .analysis = analysis,
                    .use_counts = use_counts,
                    .derived_byref = &derived_byref,
                    .pending_call_copies = &pending_call_copies,
                    .needed_uses = &needed_uses,
                    .seen_uses = &seen_uses,
                    .readonly_ok = &readonly_ok,
                    .tag = tag,
                    .inst = inst,
                    .ptr_op = ptr_op,
                    .elem_ty = elem_ty,
                    .total_uses = total_uses,
                    .cont = cont,
                };
                var saw_write = false;
                for (body[i + 1 ..]) |later| {
                    try checker.checkInst(later, &saw_write);
                    if (!readonly_ok or seen_uses == needed_uses) break;
                }
                var cur_cont = cont;
                while (cur_cont) |c| : (cur_cont = c.parent) {
                    if (!readonly_ok or seen_uses == needed_uses) break;
                    if (!derived_byref.contains(c.block_inst)) continue;
                    for (c.tail) |later| {
                        try checker.checkInst(later, &saw_write);
                        if (!readonly_ok or seen_uses == needed_uses) break;
                    }
                }
                if (readonly_ok and seen_uses == needed_uses) {
                    try cg.elided_readonly_loads.put(cg.gpa, inst, {});
                    for (pending_call_copies.items) |pcc| {
                        const gop = try cg.call_copy_args.getOrPutValue(cg.gpa, pcc.call_inst, 0);
                        gop.value_ptr.* |= (@as(u32, 1) << pcc.arg_i);
                    }
                }
            },
            else => {},
        }
    }
}

const ReadOnlyAllocAliasAnalysis = struct {
    const Candidate = struct {
        alloc_inst: Air.Inst.Index,
        alloc_body_idx: usize,
        defining_body: []const Air.Inst.Index,
        active_body_idx: ?usize = null,
        init_store: ?Air.Inst.Index = null,
        src_inst: ?Air.Inst.Index = null,
        parent_alloc: ?Air.Inst.Index = null,
        src_is_load: bool = false,
        src_load_body_idx: usize = 0,
        last_use_body_idx: usize = 0,
        invalid: bool = false,
    };

    const SeenInst = struct {
        body_ptr: [*]const Air.Inst.Index,
        body_idx: usize,
    };

    cg: *CodeGen,
    sroa: *const SroaAnalysis,
    use_counts: []const u32,
    candidates: std.AutoArrayHashMapUnmanaged(Air.Inst.Index, Candidate) = .empty,
    derived_to_alloc: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    seen_insts: std.AutoHashMapUnmanaged(Air.Inst.Index, SeenInst) = .empty,

    fn deinit(self: *ReadOnlyAllocAliasAnalysis) void {
        const gpa = self.cg.gpa;
        self.candidates.deinit(gpa);
        self.derived_to_alloc.deinit(gpa);
        self.seen_insts.deinit(gpa);
    }

    fn invalidateOp(self: *ReadOnlyAllocAliasAnalysis, op: Air.Inst.Ref) void {
        const idx = op.toIndex() orelse return;
        if (self.derived_to_alloc.get(idx)) |alloc_inst| {
            if (self.candidates.getPtr(alloc_inst)) |cand| {
                cand.invalid = true;
            }
        }
    }

    fn hasSrcLoad(self: *const ReadOnlyAllocAliasAnalysis, alloc_inst: Air.Inst.Index) bool {
        var cur_opt: ?Air.Inst.Index = alloc_inst;
        while (cur_opt) |cur| {
            const c = self.candidates.get(cur) orelse return true;
            if (c.src_is_load) return true;
            cur_opt = c.parent_alloc;
        }
        return false;
    }

    fn hasFreshRvalueRoot(self: *const ReadOnlyAllocAliasAnalysis, alloc_inst: Air.Inst.Index) bool {
        const tags = self.cg.air.instructions.items(.tag);
        var cur = alloc_inst;
        while (true) {
            const c = self.candidates.get(cur) orelse return false;
            if (c.src_is_load) return false;
            if (c.parent_alloc) |pa| {
                cur = pa;
                continue;
            }
            const src_inst = c.src_inst orelse return false;
            const src_tag = tags[@backingInt(src_inst)];
            return switch (src_tag) {
                .call,
                .call_always_tail,
                .call_never_tail,
                .call_never_inline,
                => true,
                .@"try", .try_cold => blk: {
                    const unwrapped = self.cg.air.unwrapTry(src_inst);
                    const eu_idx = unwrapped.error_union.toIndex() orelse break :blk false;
                    break :blk switch (tags[@backingInt(eu_idx)]) {
                        .call, .call_always_tail, .call_never_tail, .call_never_inline => true,
                        else => false,
                    };
                },
                else => false,
            };
        }
    }

    fn scanBody(self: *ReadOnlyAllocAliasAnalysis, body: []const Air.Inst.Index, in_top_level: bool) InnerError!void {
        const zcu = self.cg.pt.zcu;
        const tags = self.cg.air.instructions.items(.tag);
        const datas = self.cg.air.instructions.items(.data);
        var scope_active = true;
        _ = in_top_level;

        defer {
            for (self.candidates.values()) |*cand| {
                if (cand.defining_body.ptr == body.ptr) {
                    cand.active_body_idx = null;
                }
            }
        }

        for (body, 0..) |inst, body_idx| {
            for (self.candidates.values()) |*cand| {
                if (cand.defining_body.ptr == body.ptr) {
                    cand.active_body_idx = body_idx;
                }
            }

            const tag = tags[@backingInt(inst)];
            const data = datas[@backingInt(inst)];

            if (scope_active) {
                try self.seen_insts.put(self.cg.gpa, inst, .{
                    .body_ptr = body.ptr,
                    .body_idx = body_idx,
                });
            }

            if (scope_active and tag == .alloc) {
                const alloc_promoted = if (self.sroa.getRef(inst.toRef())) |ref|
                    !self.sroa.roots.items[ref.root_id].escaped and
                        !self.sroa.hasSublaneOnlyVectorRead(ref.root_id)
                else
                    false;
                if (!alloc_promoted and !self.cg.liveness.isUnused(inst)) {
                    const ptr_ty = self.cg.typeOfIndex(inst);
                    const elem_ty = ptr_ty.childType(zcu);
                    if (!ptr_ty.isVolatilePtr(zcu) and elem_ty.hasRuntimeBits(zcu) and isByRef(elem_ty, zcu, self.cg.target)) {
                        try self.candidates.put(self.cg.gpa, inst, .{
                            .alloc_inst = inst,
                            .alloc_body_idx = body_idx,
                            .defining_body = body,
                            .active_body_idx = body_idx,
                        });
                        try self.derived_to_alloc.put(self.cg.gpa, inst, inst);
                    }
                }
                continue;
            }

            if (scope_active and (tag == .store or tag == .store_safe)) {
                const bin_op = data.bin_op;
                if (bin_op.lhs.toIndex()) |lhs_idx| {
                    if (self.candidates.getPtr(lhs_idx)) |cand| {
                        if (!cand.invalid and cand.init_store == null and cand.defining_body.ptr == body.ptr) {
                            var ok = false;
                            if (bin_op.rhs.toIndex()) |orig_rhs_idx| {
                                var rhs_idx = orig_rhs_idx;
                                while ((tags[@backingInt(rhs_idx)] == .bit_cast or tags[@backingInt(rhs_idx)] == .ptr_cast or tags[@backingInt(rhs_idx)] == .error_cast) and
                                    self.use_counts[@backingInt(rhs_idx)] == 1)
                                {
                                    const bc_op = datas[@backingInt(rhs_idx)].ty_op.operand;
                                    const bc_src_ty = self.cg.typeOf(bc_op);
                                    const bc_dst_ty = self.cg.typeOfIndex(rhs_idx);
                                    const valid_noop = if (tags[@backingInt(rhs_idx)] == .ptr_cast)
                                        bc_src_ty.isSlice(zcu) and bc_dst_ty.isSlice(zcu) and
                                            !bc_src_ty.isVolatilePtr(zcu) and !bc_dst_ty.isVolatilePtr(zcu)
                                    else
                                        isByRef(bc_src_ty, zcu, self.cg.target) and
                                            isByRef(bc_dst_ty, zcu, self.cg.target) and
                                            bc_src_ty.abiSize(zcu) == bc_dst_ty.abiSize(zcu) and
                                            (tags[@backingInt(rhs_idx)] == .error_cast or !self.cg.bitcastNeedsWrapping(bc_dst_ty, bc_src_ty));
                                    if (!valid_noop) break;
                                    rhs_idx = bc_op.toIndex() orelse break;
                                }
                                const rhs_tag = tags[@backingInt(rhs_idx)];
                                const alloc_ptr_ty = self.cg.typeOfIndex(lhs_idx);
                                const ptr_info = alloc_ptr_ty.ptrInfo(zcu);
                                const elem_ty = alloc_ptr_ty.childType(zcu);
                                const rhs_ty = self.cg.typeOfIndex(rhs_idx);
                                const alloc_escaped = if (self.sroa.getRef(lhs_idx.toRef())) |ref|
                                    self.sroa.roots.items[ref.root_id].escaped
                                else
                                    true;
                                const rhs_escaped = if (self.sroa.getRef(rhs_idx.toRef())) |ref|
                                    self.sroa.roots.items[ref.root_id].escaped
                                else
                                    true;
                                if (isNonBitpackedPtr(ptr_info) and
                                    isByRef(rhs_ty, zcu, self.cg.target) and
                                    rhs_ty.abiSize(zcu) == elem_ty.abiSize(zcu))
                                {
                                    if (self.derived_to_alloc.get(orig_rhs_idx)) |parent_alloc| {
                                        if (parent_alloc != lhs_idx) {
                                            const parent_cand = self.candidates.getPtr(parent_alloc).?;
                                            if (!parent_cand.invalid and parent_cand.init_store != null and
                                                parent_cand.active_body_idx != null and
                                                alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, rhs_ty.abiAlignment(zcu)))
                                            {
                                                var pa_opt: ?Air.Inst.Index = parent_alloc;
                                                while (pa_opt) |pa| {
                                                    const pa_cand = self.candidates.getPtr(pa).?;
                                                    if (pa_cand.active_body_idx) |pa_idx| {
                                                        if (pa_idx > pa_cand.last_use_body_idx) {
                                                            pa_cand.last_use_body_idx = pa_idx;
                                                        }
                                                    }
                                                    pa_opt = pa_cand.parent_alloc;
                                                }
                                                cand.init_store = inst;
                                                cand.src_inst = orig_rhs_idx;
                                                cand.parent_alloc = parent_alloc;
                                                cand.src_is_load = false;
                                                try self.derived_to_alloc.put(self.cg.gpa, lhs_idx, parent_alloc);
                                                ok = true;
                                            }
                                        }
                                    } else if (rhs_tag == .arg and (alloc_escaped or rhs_escaped) and
                                        self.seen_insts.contains(rhs_idx) and
                                        alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, rhs_ty.abiAlignment(zcu)))
                                    {
                                        cand.init_store = inst;
                                        cand.src_inst = rhs_idx;
                                        cand.src_is_load = false;
                                        ok = true;
                                    } else if ((rhs_tag == .call or rhs_tag == .call_always_tail or
                                        rhs_tag == .call_never_tail or rhs_tag == .call_never_inline) and
                                        self.use_counts[@backingInt(rhs_idx)] == 1 and
                                        (alloc_escaped or rhs_escaped) and
                                        self.seen_insts.contains(rhs_idx) and
                                        alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, rhs_ty.abiAlignment(zcu)))
                                    {
                                        cand.init_store = inst;
                                        cand.src_inst = rhs_idx;
                                        cand.src_is_load = false;
                                        ok = true;
                                    } else if ((rhs_tag == .@"try" or rhs_tag == .try_cold) and
                                        (alloc_escaped or rhs_escaped) and
                                        self.seen_insts.contains(rhs_idx) and
                                        alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, rhs_ty.abiAlignment(zcu)))
                                    {
                                        const unwrapped_try = self.cg.air.unwrapTry(rhs_idx);
                                        if (unwrapped_try.error_union.toIndex()) |orig_eu_idx| {
                                            const CountOp = struct {
                                                target: Air.Inst.Index,
                                                count: u32 = 0,
                                                fn cb(ctx: *@This(), op: Air.Inst.Ref) void {
                                                    if (op.toIndex()) |idx| {
                                                        if (idx == ctx.target) ctx.count += 1;
                                                    }
                                                }
                                                fn scan(ctx: *@This(), cg_inner: *CodeGen, b: []const Air.Inst.Index) void {
                                                    const t = cg_inner.air.instructions.items(.tag);
                                                    for (b) |sub| {
                                                        forEachRuntimeOperand(cg_inner, sub, ctx, cb);
                                                        switch (t[@backingInt(sub)]) {
                                                            .block => ctx.scan(cg_inner, cg_inner.air.unwrapBlock(sub).body),
                                                            .dbg_inline_block => ctx.scan(cg_inner, cg_inner.air.unwrapDbgBlock(sub).body),
                                                            .loop => ctx.scan(cg_inner, cg_inner.air.unwrapBlock(sub).body),
                                                            .cond_br => {
                                                                const br = cg_inner.air.unwrapCondBr(sub);
                                                                ctx.scan(cg_inner, br.then_body);
                                                                ctx.scan(cg_inner, br.else_body);
                                                            },
                                                            .switch_br, .loop_switch_br => {
                                                                const sw = cg_inner.air.unwrapSwitch(sub);
                                                                var it = sw.iterateCases();
                                                                while (it.next()) |c| ctx.scan(cg_inner, c.body);
                                                                ctx.scan(cg_inner, it.elseBody());
                                                            },
                                                            .@"try", .try_cold => ctx.scan(cg_inner, cg_inner.air.unwrapTry(sub).else_body),
                                                            .try_ptr, .try_ptr_cold => ctx.scan(cg_inner, cg_inner.air.unwrapTryPtr(sub).else_body),
                                                            else => {},
                                                        }
                                                    }
                                                }
                                            };
                                            var else_uses: CountOp = .{ .target = orig_eu_idx };
                                            else_uses.scan(self.cg, unwrapped_try.else_body);
                                            if (self.use_counts[@backingInt(orig_eu_idx)] == 1 + else_uses.count) {
                                                var eu_idx = orig_eu_idx;
                                                var chain_ok = true;
                                                while (tags[@backingInt(eu_idx)] == .error_cast) {
                                                    const next_eu = datas[@backingInt(eu_idx)].ty_op.operand.toIndex() orelse {
                                                        chain_ok = false;
                                                        break;
                                                    };
                                                    if (self.use_counts[@backingInt(next_eu)] != 1) {
                                                        chain_ok = false;
                                                        break;
                                                    }
                                                    eu_idx = next_eu;
                                                }
                                                const eu_tag = tags[@backingInt(eu_idx)];
                                                const eu_ty = self.cg.typeOfIndex(orig_eu_idx);
                                                const pl_off = errUnionPayloadOffset(rhs_ty, zcu);
                                                const eff_align = if (pl_off == 0)
                                                    eu_ty.abiAlignment(zcu)
                                                else
                                                    eu_ty.abiAlignment(zcu).min(Alignment.fromByteUnits(@as(usize, 1) << @min(@ctz(pl_off), 16)));
                                                if (chain_ok and
                                                    alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, eff_align) and
                                                    (eu_tag == .call or eu_tag == .call_always_tail or
                                                        eu_tag == .call_never_tail or eu_tag == .call_never_inline or
                                                        eu_tag == .arg or eu_tag == .block or eu_tag == .dbg_inline_block))
                                                {
                                                    cand.init_store = inst;
                                                    cand.src_inst = rhs_idx;
                                                    cand.src_is_load = false;
                                                    ok = true;
                                                }
                                            }
                                        }
                                    } else if ((rhs_tag == .optional_payload or rhs_tag == .unwrap_errunion_payload or
                                        rhs_tag == .agg_field_val or rhs_tag == .block or rhs_tag == .dbg_inline_block) and
                                        self.use_counts[@backingInt(rhs_idx)] == 1 and
                                        (alloc_escaped or rhs_escaped) and
                                        self.seen_insts.contains(rhs_idx) and
                                        alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, rhs_ty.abiAlignment(zcu)))
                                    {
                                        const src_align_ok = switch (rhs_tag) {
                                            .optional_payload, .unwrap_errunion_payload => alloc_ptr_ty.ptrAlignment(zcu).compare(
                                                .lte,
                                                self.cg.typeOf(datas[@backingInt(rhs_idx)].ty_op.operand).abiAlignment(zcu),
                                            ),
                                            .agg_field_val => blk: {
                                                const sf = self.cg.air.extraData(Air.StructField, datas[@backingInt(rhs_idx)].ty_pl.payload).data;
                                                const st_ty = self.cg.typeOf(sf.struct_operand);
                                                const off = st_ty.structFieldOffset(sf.field_index, zcu);
                                                const eff_align = if (off == 0)
                                                    st_ty.abiAlignment(zcu)
                                                else
                                                    st_ty.abiAlignment(zcu).min(Alignment.fromByteUnits(@as(usize, 1) << @min(@ctz(off), 16)));
                                                break :blk alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, eff_align);
                                            },
                                            .block, .dbg_inline_block => true,
                                            else => unreachable,
                                        };
                                        if (src_align_ok) {
                                            cand.init_store = inst;
                                            cand.src_inst = rhs_idx;
                                            cand.src_is_load = false;
                                            ok = true;
                                        }
                                    } else if ((rhs_tag == .load or rhs_tag == .slice_elem_val or rhs_tag == .ptr_elem_val) and
                                        self.use_counts[@backingInt(rhs_idx)] == 1)
                                    {
                                        if (self.seen_insts.get(rhs_idx)) |seen_load| {
                                            if (seen_load.body_ptr == body.ptr) {
                                                const load_ptr_op = switch (rhs_tag) {
                                                    .load => datas[@backingInt(rhs_idx)].ty_op.operand,
                                                    .slice_elem_val, .ptr_elem_val => datas[@backingInt(rhs_idx)].bin_op.lhs,
                                                    else => unreachable,
                                                };
                                                const load_ptr_ty = self.cg.typeOf(load_ptr_op);
                                                const load_ptr_info = load_ptr_ty.ptrInfo(zcu);
                                                const load_parent_alloc = if (load_ptr_op.toIndex()) |lp_idx|
                                                    self.derived_to_alloc.get(lp_idx)
                                                else
                                                    null;
                                                const src_escaped = if (rhs_tag == .slice_elem_val or load_ptr_ty.isSlice(zcu))
                                                    true
                                                else if (load_parent_alloc) |pa|
                                                    !self.candidates.get(pa).?.invalid
                                                else if (self.sroa.getRef(load_ptr_op)) |ref|
                                                    self.sroa.roots.items[ref.root_id].escaped
                                                else
                                                    true;
                                                if (!load_ptr_info.flags.is_volatile and
                                                    isNonBitpackedPtr(load_ptr_info) and
                                                    src_escaped and
                                                    alloc_ptr_ty.ptrAlignment(zcu).compare(.lte, load_ptr_ty.ptrAlignment(zcu)))
                                                {
                                                    cand.init_store = inst;
                                                    cand.src_inst = rhs_idx;
                                                    cand.parent_alloc = load_parent_alloc;
                                                    cand.src_is_load = true;
                                                    cand.src_load_body_idx = seen_load.body_idx;
                                                    cand.last_use_body_idx = body_idx;
                                                    ok = true;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if (!ok) {
                                cand.invalid = true;
                                self.invalidateOp(bin_op.rhs);
                            }
                            continue;
                        }
                    }
                }
            }

            // Check if this instruction uses any pointer derived from a candidate alloc.
            const OpCheck = struct {
                analysis: *ReadOnlyAllocAliasAnalysis,
                matched_alloc: ?Air.Inst.Index = null,
                matched_op: Air.Inst.Ref = .none,
                match_count: u32 = 0,
                fn cb(ctx: *@This(), op: Air.Inst.Ref) void {
                    if (op.toIndex()) |idx| {
                        if (ctx.analysis.derived_to_alloc.get(idx)) |alloc_inst| {
                            ctx.match_count += 1;
                            ctx.matched_alloc = alloc_inst;
                            ctx.matched_op = op;
                        }
                    }
                }
            };
            var op_check: OpCheck = .{ .analysis = self };
            forEachRuntimeOperand(self.cg, inst, &op_check, OpCheck.cb);

            if (op_check.match_count > 0) {
                if (op_check.match_count != 1) {
                    forEachRuntimeOperand(self.cg, inst, self, invalidateOp);
                } else {
                    const alloc_inst = op_check.matched_alloc.?;
                    const cand = self.candidates.getPtr(alloc_inst).?;
                    const op = op_check.matched_op;
                    if (cand.invalid or cand.init_store == null or cand.active_body_idx == null) {
                        cand.invalid = true;
                    } else {
                        const active_idx = cand.active_body_idx.?;
                        if (active_idx > cand.last_use_body_idx) {
                            cand.last_use_body_idx = active_idx;
                        }
                        var pa_opt = cand.parent_alloc;
                        while (pa_opt) |pa| {
                            const pa_cand = self.candidates.getPtr(pa).?;
                            if (pa_cand.active_body_idx) |pa_idx| {
                                if (pa_idx > pa_cand.last_use_body_idx) {
                                    pa_cand.last_use_body_idx = pa_idx;
                                }
                            }
                            pa_opt = pa_cand.parent_alloc;
                        }
                        const op_ty = self.cg.typeOf(op);
                        const op_is_ptr = op == alloc_inst.toRef() or
                            (op_ty.zigTypeTag(zcu) == .pointer and !op_ty.isSlice(zcu));
                        var derived_ok = false;
                        var read_ok = false;
                        switch (tag) {
                            .struct_field_ptr => {
                                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                                derived_ok = extra.struct_operand == op and !self.cg.typeOfIndex(inst).isVolatilePtr(zcu);
                            },
                            .struct_field_ptr_index_0,
                            .struct_field_ptr_index_1,
                            .struct_field_ptr_index_2,
                            .struct_field_ptr_index_3,
                            .optional_payload_ptr,
                            .unwrap_errunion_payload_ptr,
                            .unwrap_errunion_err_ptr,
                            .ptr_slice_ptr_ptr,
                            .ptr_slice_len_ptr,
                            => {
                                derived_ok = data.ty_op.operand == op and !self.cg.typeOfIndex(inst).isVolatilePtr(zcu);
                            },
                            .ptr_elem_ptr => {
                                const bin = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                                derived_ok = bin.lhs == op and !self.cg.typeOf(op).isSlice(zcu) and !self.cg.typeOfIndex(inst).isVolatilePtr(zcu);
                            },
                            .ptr_add, .ptr_sub => {
                                const bin = self.cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                                derived_ok = bin.lhs == op and !self.cg.typeOfIndex(inst).isVolatilePtr(zcu);
                            },
                            .ptr_cast => {
                                const src_ty = self.cg.typeOf(op);
                                const dst_ty = self.cg.typeOfIndex(inst);
                                derived_ok = data.ty_op.operand == op and
                                    src_ty.zigTypeTag(zcu) == .pointer and
                                    dst_ty.zigTypeTag(zcu) == .pointer and
                                    src_ty.isSlice(zcu) == dst_ty.isSlice(zcu) and
                                    !src_ty.isVolatilePtr(zcu) and !dst_ty.isVolatilePtr(zcu);
                            },
                            .load => {
                                const res_ty = self.cg.typeOfIndex(inst);
                                if (data.ty_op.operand == op and !self.cg.typeOf(op).isVolatilePtr(zcu)) {
                                    if (!isByRef(res_ty, zcu, self.cg.target)) {
                                        read_ok = true;
                                    } else {
                                        derived_ok = true;
                                    }
                                }
                            },
                            .ptr_elem_val => {
                                const res_ty = self.cg.typeOfIndex(inst);
                                if (data.bin_op.lhs == op and !self.cg.typeOf(op).isVolatilePtr(zcu) and
                                    !self.cg.typeOf(op).isSlice(zcu))
                                {
                                    if (!isByRef(res_ty, zcu, self.cg.target)) {
                                        read_ok = true;
                                    } else {
                                        derived_ok = true;
                                    }
                                }
                            },
                            .agg_field_val => {
                                const extra = self.cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                                const st_ty = self.cg.typeOf(op);
                                const layout = st_ty.containerLayout(zcu);
                                const type_tag = st_ty.zigTypeTag(zcu);
                                if (extra.struct_operand == op and
                                    (type_tag == .@"struct" or type_tag == .@"union") and
                                    (layout == .auto or layout == .@"extern"))
                                {
                                    const res_ty = self.cg.typeOfIndex(inst);
                                    if (res_ty.hasRuntimeBits(zcu) and isByRef(res_ty, zcu, self.cg.target)) {
                                        derived_ok = true;
                                    } else {
                                        read_ok = true;
                                    }
                                }
                            },
                            .get_union_tag,
                            .slice_ptr,
                            .slice_len,
                            => {
                                read_ok = data.ty_op.operand == op;
                            },
                            .bit_cast, .error_cast => {
                                const src_ty = self.cg.typeOf(op);
                                const dst_ty = self.cg.typeOfIndex(inst);
                                if (data.ty_op.operand == op and isByRef(src_ty, zcu, self.cg.target) and
                                    isByRef(dst_ty, zcu, self.cg.target) and
                                    dst_ty.abiSize(zcu) == src_ty.abiSize(zcu) and
                                    (tag == .error_cast or !self.cg.bitcastNeedsWrapping(dst_ty, src_ty)))
                                {
                                    derived_ok = true;
                                }
                            },
                            .is_null_ptr,
                            .is_non_null_ptr,
                            .is_err_ptr,
                            .is_non_err_ptr,
                            .is_null,
                            .is_non_null,
                            .is_err,
                            .is_non_err,
                            .ret_load,
                            => {
                                read_ok = data.un_op == op;
                            },
                            .optional_payload,
                            .unwrap_errunion_payload,
                            .unwrap_errunion_err,
                            => {
                                if (data.ty_op.operand == op) {
                                    const res_ty = self.cg.typeOfIndex(inst);
                                    if (res_ty.hasRuntimeBits(zcu) and isByRef(res_ty, zcu, self.cg.target)) {
                                        derived_ok = true;
                                    } else {
                                        read_ok = true;
                                    }
                                }
                            },
                            .union_init => {
                                const extra = self.cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                                read_ok = !op_is_ptr and extra.init == op;
                            },
                            .wrap_optional,
                            .wrap_errunion_payload,
                            => {
                                read_ok = !op_is_ptr and data.ty_op.operand == op;
                            },
                            .aggregate_init => {
                                read_ok = !op_is_ptr;
                            },
                            .store,
                            .store_safe,
                            => {
                                if (!op_is_ptr and data.bin_op.rhs == op and data.bin_op.lhs != op) {
                                    if (!self.hasSrcLoad(alloc_inst)) {
                                        read_ok = true;
                                    } else if (self.sroa.getRef(data.bin_op.lhs)) |lhs_ref| {
                                        const lhs_root = self.sroa.roots.items[lhs_ref.root_id];
                                        if (lhs_ref.kind == .ptr and !lhs_root.escaped and
                                            !self.sroa.hasSublaneOnlyVectorRead(lhs_ref.root_id))
                                        {
                                            read_ok = true;
                                        }
                                    }
                                    if (!read_ok) {
                                        if (baseAllocInst(self.cg, data.bin_op.lhs)) |lhs_alloc| {
                                            if (lhs_alloc != alloc_inst) {
                                                read_ok = true;
                                            }
                                        }
                                    }
                                }
                            },
                            .ret,
                            .ret_safe,
                            => {
                                read_ok = !op_is_ptr and !self.hasSrcLoad(alloc_inst) and data.un_op == op;
                            },
                            .call,
                            .call_always_tail,
                            .call_never_tail,
                            .call_never_inline,
                            => {
                                const call = self.cg.air.unwrapCall(inst);
                                if (call.callee != op) {
                                    const callee_ty = self.cg.typeOf(call.callee);
                                    const fn_ty: ?Type = switch (callee_ty.zigTypeTag(zcu)) {
                                        .@"fn" => callee_ty,
                                        .pointer => callee_ty.childType(zcu),
                                        else => null,
                                    };
                                    if (fn_ty) |ft| {
                                        if (zcu.typeToFunc(ft)) |fn_info| {
                                            if (fn_info.cc == .auto) {
                                                const is_scalar_arg = !op_is_ptr and
                                                    classifyAutoParam(op_ty, zcu, self.cg.target) == .scalars;
                                                const ptr_ok = !op_is_ptr or op_ty.isConstPtr(zcu);
                                                if (ptr_ok and (is_scalar_arg or (!self.hasSrcLoad(alloc_inst) and self.hasFreshRvalueRoot(alloc_inst)))) {
                                                    var match_count: u32 = 0;
                                                    for (call.args, 0..) |arg, arg_i| {
                                                        if (arg == op) {
                                                            if (fn_info.is_var_args and arg_i >= fn_info.param_types.len) {
                                                                match_count = 0;
                                                                break;
                                                            }
                                                            match_count += 1;
                                                        }
                                                    }
                                                    read_ok = match_count == 1;
                                                }
                                            }
                                        }
                                    }
                                }
                            },
                            else => {},
                        }
                        if (derived_ok) {
                            try self.derived_to_alloc.put(self.cg.gpa, inst, alloc_inst);
                        } else if (!read_ok) {
                            cand.invalid = true;
                        }
                    }
                }
            }

            switch (tag) {
                .block => try self.scanBody(self.cg.air.unwrapBlock(inst).body, false),
                .dbg_inline_block => try self.scanBody(self.cg.air.unwrapDbgBlock(inst).body, false),
                .loop => {
                    scope_active = false;
                    try self.scanBody(self.cg.air.unwrapBlock(inst).body, false);
                },
                .cond_br => {
                    const branch = self.cg.air.unwrapCondBr(inst);
                    try self.scanBody(branch.then_body, false);
                    try self.scanBody(branch.else_body, false);
                },
                .switch_br, .loop_switch_br => {
                    const switch_br = self.cg.air.unwrapSwitch(inst);
                    var it = switch_br.iterateCases();
                    while (it.next()) |case| try self.scanBody(case.body, false);
                    try self.scanBody(it.elseBody(), false);
                },
                .@"try", .try_cold => try self.scanBody(self.cg.air.unwrapTry(inst).else_body, false),
                .try_ptr, .try_ptr_cold => try self.scanBody(self.cg.air.unwrapTryPtr(inst).else_body, false),
                .ret, .ret_safe, .ret_load, .unreach, .trap, .repeat => {
                    scope_active = false;
                },
                else => {},
            }
        }
    }
};

fn analyzeSroa(cg: *CodeGen, main_body: []const Air.Inst.Index) InnerError!void {
    cg.cmp_vector_reduce_only.clearRetainingCapacity();
    cg.bitcast_load_aligns.clearRetainingCapacity();
    cg.readonly_alloc_aliases.clearRetainingCapacity();
    cg.elided_init_stores.clearRetainingCapacity();
    cg.elided_readonly_loads.clearRetainingCapacity();
    cg.call_copy_args.clearRetainingCapacity();
    cg.deferred_union_inits.clearRetainingCapacity();
    if (cg.hasSimd()) {
        var cmp_analysis: CmpVectorReduceAnalysis = .{ .cg = cg };
        defer cmp_analysis.deinit();
        try cmp_analysis.scanBody(main_body);
        var it = cmp_analysis.candidates.iterator();
        while (it.next()) |entry| {
            const counts = entry.value_ptr.*;
            if (counts.total_uses > 0 and counts.total_uses == counts.reduce_and_or_uses) {
                try cg.cmp_vector_reduce_only.put(cg.gpa, entry.key_ptr.*, {});
            }
        }
    }

    var analysis: SroaAnalysis = .{ .cg = cg };
    defer analysis.deinit();

    try analysis.scanBody(main_body);

    var changed = true;
    while (changed) {
        changed = false;
        for (analysis.escape_edges.items) |edge| {
            if (analysis.roots.items[edge.from_root].escaped and !analysis.roots.items[edge.to_root].escaped) {
                analysis.roots.items[edge.to_root].escaped = true;
                changed = true;
            }
        }
    }

    if (analysis.roots.items.len > 0) {
        const comp_id = try cg.gpa.alloc(u32, analysis.roots.items.len);
        defer cg.gpa.free(comp_id);
        const comp_scalar_accesses = try cg.gpa.alloc(u32, analysis.roots.items.len);
        defer cg.gpa.free(comp_scalar_accesses);

        var demoted_any = true;
        while (demoted_any) {
            demoted_any = false;

            for (analysis.copy_edges.items) |edge| {
                if (edge.size <= 16) continue;
                const src_escaped = analysis.roots.items[edge.src_root].escaped;
                const dst_escaped = analysis.roots.items[edge.dst_root].escaped;
                if (src_escaped and !dst_escaped) {
                    analysis.roots.items[edge.dst_root].has_whole_mem_load = true;
                }
                if (dst_escaped and !src_escaped) {
                    analysis.roots.items[edge.src_root].has_whole_mem_store = true;
                }
            }

            for (comp_id, 0..) |*cid, idx| {
                cid.* = @intCast(idx);
                comp_scalar_accesses[idx] = 0;
            }

            var prop_changed = true;
            while (prop_changed) {
                prop_changed = false;
                for (analysis.copy_edges.items) |edge| {
                    if (edge.size <= 16) continue;
                    const src = &analysis.roots.items[edge.src_root];
                    const dst = &analysis.roots.items[edge.dst_root];
                    if (src.escaped or dst.escaped) continue;
                    if (src.size <= 16 or src.fields_len <= 4 or dst.size <= 16 or dst.fields_len <= 4) continue;

                    if (src.has_whole_mem_load and !dst.has_whole_mem_load) {
                        dst.has_whole_mem_load = true;
                        prop_changed = true;
                    }
                    if (dst.has_whole_mem_store and !src.has_whole_mem_store) {
                        src.has_whole_mem_store = true;
                        prop_changed = true;
                    }
                    const min_c = @min(comp_id[edge.src_root], comp_id[edge.dst_root]);
                    if (comp_id[edge.src_root] != min_c) {
                        comp_id[edge.src_root] = min_c;
                        prop_changed = true;
                    }
                    if (comp_id[edge.dst_root] != min_c) {
                        comp_id[edge.dst_root] = min_c;
                        prop_changed = true;
                    }
                }
            }

            for (analysis.roots.items, 0..) |root, r_idx| {
                if (root.escaped or root.size <= 16 or root.fields_len <= 4) continue;
                comp_scalar_accesses[comp_id[r_idx]] +|= root.scalar_access_count;
            }

            for (analysis.roots.items, 0..) |*root, r_idx| {
                if (root.escaped or root.size <= 16 or root.fields_len <= 4) continue;

                const cid = comp_id[r_idx];
                if (root.has_whole_mem_load and root.has_whole_mem_store and
                    comp_scalar_accesses[cid] <= root.fields_len / 2)
                {
                    root.escaped = true;
                    root.demoted = true;
                    demoted_any = true;
                    continue;
                }

                if (root.has_whole_mem_load and root.scalar_access_count == 0) {
                    var has_outgoing = false;
                    var all_outgoing_escaped = true;
                    for (analysis.copy_edges.items) |edge| {
                        if (edge.src_root == r_idx) {
                            has_outgoing = true;
                            if (!analysis.roots.items[edge.dst_root].escaped) {
                                all_outgoing_escaped = false;
                                break;
                            }
                        }
                    }
                    if (has_outgoing and all_outgoing_escaped) {
                        root.escaped = true;
                        root.demoted = true;
                        demoted_any = true;
                    }
                }
            }

            if (demoted_any) {
                changed = true;
                while (changed) {
                    changed = false;
                    for (analysis.escape_edges.items) |edge| {
                        if (analysis.roots.items[edge.from_root].escaped and !analysis.roots.items[edge.to_root].escaped) {
                            analysis.roots.items[edge.to_root].escaped = true;
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    const use_counts = try cg.gpa.alloc(u32, cg.air.instructions.len);
    defer cg.gpa.free(use_counts);
    @memset(use_counts, 0);
    countBodyUses(cg, main_body, use_counts);

    var alloc_alias: ReadOnlyAllocAliasAnalysis = .{
        .cg = cg,
        .sroa = &analysis,
        .use_counts = use_counts,
    };
    defer alloc_alias.deinit();
    try alloc_alias.scanBody(main_body, true);

    for (alloc_alias.candidates.values()) |cand| {
        if (cand.invalid) continue;
        if (cand.parent_alloc) |pa| {
            if (!cg.readonly_alloc_aliases.contains(pa)) continue;
        }
        const init_store = cand.init_store orelse continue;
        const src_inst = cand.src_inst orelse continue;
        if (analysis.getRef(src_inst.toRef())) |ref| {
            analysis.roots.items[ref.root_id].escaped = true;
        }
        const src_tag = cg.air.instructions.items(.tag)[@backingInt(src_inst)];
        switch (src_tag) {
            .@"try", .try_cold => {
                var eu_ref = cg.air.unwrapTry(src_inst).error_union;
                while (eu_ref.toIndex()) |eu_idx| {
                    if (analysis.getRef(eu_ref)) |ref| {
                        if (!analysis.roots.items[ref.root_id].is_split_eu) {
                            analysis.roots.items[ref.root_id].escaped = true;
                        }
                    }
                    if (cg.air.instructions.items(.tag)[@backingInt(eu_idx)] != .error_cast) break;
                    eu_ref = cg.air.instructions.items(.data)[@backingInt(eu_idx)].ty_op.operand;
                }
            },
            .optional_payload, .unwrap_errunion_payload => {
                if (analysis.getRef(cg.air.instructions.items(.data)[@backingInt(src_inst)].ty_op.operand)) |ref| {
                    analysis.roots.items[ref.root_id].escaped = true;
                }
            },
            .agg_field_val => {
                const sf = cg.air.extraData(Air.StructField, cg.air.instructions.items(.data)[@backingInt(src_inst)].ty_pl.payload).data;
                if (analysis.getRef(sf.struct_operand)) |ref| {
                    analysis.roots.items[ref.root_id].escaped = true;
                }
            },
            else => {},
        }
        if (analysis.getRef(cand.alloc_inst.toRef())) |ref| {
            analysis.roots.items[ref.root_id].escaped = true;
        }
        try cg.readonly_alloc_aliases.put(cg.gpa, cand.alloc_inst, src_inst.toRef());
        try cg.elided_init_stores.put(cg.gpa, init_store, {});
    }

    changed = true;
    while (changed) {
        changed = false;
        for (analysis.escape_edges.items) |edge| {
            if (analysis.roots.items[edge.from_root].escaped and !analysis.roots.items[edge.to_root].escaped) {
                analysis.roots.items[edge.to_root].escaped = true;
                changed = true;
            }
        }
    }

    for (alloc_alias.candidates.values()) |cand| {
        if (!cg.readonly_alloc_aliases.contains(cand.alloc_inst)) continue;
        const init_store = cand.init_store orelse continue;
        const src_inst = cand.src_inst orelse continue;
        if (cand.src_is_load) {
            var write_between = false;
            for (cand.defining_body[cand.src_load_body_idx + 1 .. cand.last_use_body_idx + 1]) |between_inst| {
                if (between_inst == init_store) continue;
                if (instMayWriteOrCall(cg, between_inst, &analysis)) {
                    write_between = true;
                    break;
                }
            }
            if (!write_between) {
                try cg.elided_readonly_loads.put(cg.gpa, src_inst, {});
            }
        }
        var iter = alloc_alias.derived_to_alloc.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.* == cand.alloc_inst) {
                const derived_inst = entry.key_ptr.*;
                const derived_tag = cg.air.instructions.items(.tag)[@backingInt(derived_inst)];
                if (derived_tag == .load or derived_tag == .ptr_elem_val) {
                    try cg.elided_readonly_loads.put(cg.gpa, derived_inst, {});
                }
            }
        }
    }

    for (analysis.copy_edges.items) |edge| {
        if (!analysis.roots.items[edge.src_root].escaped and analysis.roots.items[edge.dst_root].escaped) {
            _ = analysis.markRangeRead(edge.src_root, edge.src_offset, edge.size);
        }
    }

    changed = true;
    while (changed) {
        changed = false;
        for (analysis.copy_edges.items) |edge| {
            if (analysis.roots.items[edge.src_root].escaped or analysis.roots.items[edge.dst_root].escaped) continue;
            const dst_fields = analysis.rootFields(edge.dst_root);
            const dst_end = edge.dst_offset + edge.size;
            for (dst_fields) |df| {
                if (df.offset >= edge.dst_offset and df.offset + df.size <= dst_end and df.is_read) {
                    const src_off = edge.src_offset + (df.offset - edge.dst_offset);
                    if (analysis.markRangeRead(edge.src_root, src_off, df.size)) {
                        changed = true;
                    }
                }
                if (df.offset >= dst_end) break;
            }
        }
    }

    for (analysis.roots.items, 0..) |root, root_id| {
        if (root.escaped) continue;

        const slot_idx: u32 = @intCast(cg.promoted_slots.items.len);
        const fields_start: u32 = @intCast(cg.promoted_fields.items.len);
        const src_fields = analysis.rootFields(@intCast(root_id));

        for (src_fields) |f| {
            try cg.promoted_fields.append(cg.gpa, .{
                .offset = f.offset,
                .size = f.size,
                .ty = f.ty,
                .local = math.maxInt(u32),
                .is_read = f.is_read,
            });
        }

        try cg.promoted_slots.append(cg.gpa, .{
            .ty = root.ty,
            .size = root.size,
            .fields_start = fields_start,
            .fields_len = root.fields_len,
            .is_split_eu = root.is_split_eu,
        });
        try cg.promoted_insts.putNoClobber(cg.gpa, root.inst, slot_idx);
    }

    try scanBlockForLoadElisions(cg, &analysis, use_counts, main_body, null);

    if (!cg.wantSafety()) {
        try collectDeferredUnionInits(cg, &analysis, use_counts, main_body);
    }
}

fn collectDeferredUnionInits(
    cg: *CodeGen,
    analysis: *const SroaAnalysis,
    use_counts: []const u32,
    body: []const Air.Inst.Index,
) InnerError!void {
    const zcu = cg.pt.zcu;
    const ip = &zcu.intern_pool;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);

    for (body) |inst| {
        const tag = tags[@backingInt(inst)];
        switch (tag) {
            .block => try collectDeferredUnionInits(cg, analysis, use_counts, cg.air.unwrapBlock(inst).body),
            .dbg_inline_block => try collectDeferredUnionInits(cg, analysis, use_counts, cg.air.unwrapDbgBlock(inst).body),
            .loop => try collectDeferredUnionInits(cg, analysis, use_counts, cg.air.unwrapBlock(inst).body),
            .cond_br => {
                const branch = cg.air.unwrapCondBr(inst);
                try collectDeferredUnionInits(cg, analysis, use_counts, branch.then_body);
                try collectDeferredUnionInits(cg, analysis, use_counts, branch.else_body);
            },
            .switch_br, .loop_switch_br => {
                const sw = cg.air.unwrapSwitch(inst);
                var it = sw.iterateCases();
                while (it.next()) |case| try collectDeferredUnionInits(cg, analysis, use_counts, case.body);
                try collectDeferredUnionInits(cg, analysis, use_counts, it.elseBody());
            },
            .@"try", .try_cold => try collectDeferredUnionInits(cg, analysis, use_counts, cg.air.unwrapTry(inst).else_body),
            .try_ptr, .try_ptr_cold => try collectDeferredUnionInits(cg, analysis, use_counts, cg.air.unwrapTryPtr(inst).else_body),
            .store, .store_safe => {
                if (cg.elided_init_stores.contains(inst)) continue;
                const bin_op = datas[@backingInt(inst)].bin_op;
                const rhs_idx = bin_op.rhs.toIndex() orelse continue;
                if (tags[@backingInt(rhs_idx)] != .union_init) continue;
                if (use_counts[@backingInt(rhs_idx)] != 1) continue;
                if (cg.promoted_insts.contains(rhs_idx)) continue;
                if (analysis.getRef(bin_op.lhs)) |lhs_ref| {
                    if (!analysis.roots.items[lhs_ref.root_id].escaped) continue;
                }
                const ptr_ty = cg.typeOf(bin_op.lhs);
                const ptr_info = ptr_ty.ptrInfo(zcu);
                if (ptr_info.flags.is_volatile or !isNonBitpackedPtr(ptr_info)) continue;
                const union_ty = cg.typeOfIndex(rhs_idx);
                if (!union_ty.hasRuntimeBits(zcu) or !isByRef(union_ty, zcu, cg.target)) continue;
                if (union_ty.containerLayout(zcu) != .auto) continue;
                const layout = union_ty.unionGetLayout(zcu);
                if (layout.payload_size == 0) continue;
                const union_obj = zcu.typeToUnion(union_ty) orelse continue;
                const ty_pl = datas[@backingInt(rhs_idx)].ty_pl;
                const extra = cg.air.extraData(Air.UnionInit, ty_pl.payload).data;
                const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[extra.field_index]);
                if (field_ty.hasRuntimeBits(zcu) and isByRef(field_ty, zcu, cg.target)) continue;
                if (field_ty.abiSize(zcu) + layout.tag_size >= union_ty.abiSize(zcu)) continue;
                try cg.deferred_union_inits.put(cg.gpa, rhs_idx, .{
                    .field_ty = field_ty,
                    .tag_ty = .fromInterned(union_obj.enum_tag_type),
                });
            },
            else => {},
        }
    }
}

test {
    _ = Mir;
}
