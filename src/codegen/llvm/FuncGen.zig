const FuncGen = @This();

object: *Object,
nav_index: InternPool.Nav.Index,
pt: Zcu.PerThread,
gpa: Allocator,
air: Air,
liveness: Air.Liveness,
wip: Builder.WipFunction,
is_naked: bool,
fuzz: ?Fuzz,

file: Builder.Metadata,
scope: Builder.Metadata,

inlined_at: Builder.Metadata.Optional,

base_line: u32,
prev_dbg_line: u32,
prev_dbg_column: u32,

/// This stores the LLVM values used in a function, such that they can be referred to
/// in other instructions. This table is cleared before every function is generated.
func_inst_table: std.AutoHashMapUnmanaged(Air.Inst.Ref, Builder.Value),

/// If the return type is sret, this is the result pointer. Otherwise null.
/// Note that this can disagree with isByRef for the return type in the case
/// of C ABI functions.
ret_ptr: Builder.Value,
/// Any function that needs to perform Valgrind client requests needs an array alloca
/// instruction, however a maximum of one per function is needed.
valgrind_client_request_array: Builder.Value = .none,
/// These fields are used to refer to the LLVM value of the function parameters
/// in an Arg instruction.
/// This list may be shorter than the list according to the zig type system;
/// it omits 0-bit types. If the function uses sret as the first parameter,
/// this slice does not include it.
args: []const Builder.Value,
arg_index: u32,
arg_inline_index: u32,

err_ret_trace: Builder.Value,

/// This data structure is used to implement breaking to blocks.
blocks: std.AutoHashMapUnmanaged(Air.Inst.Index, struct {
    parent_bb: Builder.Function.Block.Index,
    breaks: *BreakList,
}),

/// Maps `loop` instructions to the bb to branch to to repeat the loop.
loops: std.AutoHashMapUnmanaged(Air.Inst.Index, Builder.Function.Block.Index),

/// Maps `loop_switch_br` instructions to the information required to lower
/// dispatches (`switch_dispatch` instructions).
switch_dispatch_info: std.AutoHashMapUnmanaged(Air.Inst.Index, SwitchDispatchInfo),

sync_scope: Builder.SyncScope,

disable_intrinsics: bool,

/// Have we seen loads or stores involving `allowzero` pointers?
allowzero_access: bool,

/// In general, codegen should never emit errors; we cannot report useful source locations for them
/// and they don't really play nicely with incremental compilation. The LLVM backend mostly obeys
/// this rule. Where it does not, it calls `todo` to emit an error, and results in this error set
/// being used for the function
///
/// Please avoid using this error set in new code. Ideally, every fallible function in this file
/// should have the error set `Allocator.Error`.
const TodoError = Zcu.CodegenFailError;

/// Avoid introducing new calls to this function---see documentation comment on `TodoError`.
fn todo(fg: *FuncGen, comptime format: []const u8, args: anytype) TodoError {
    @branchHint(.cold);
    return fg.object.zcu.codegenFail(
        fg.nav_index,
        "TODO (LLVM): " ++ format,
        args,
    );
}

fn ownerModule(fg: *const FuncGen) *Module {
    return fg.object.zcu.navFileScope(fg.nav_index).mod.?;
}

fn maybeMarkAllowZeroAccess(self: *FuncGen, info: InternPool.Key.PtrType) void {
    // LLVM already considers null pointers to be valid in non-generic address spaces, so avoid
    // pessimizing optimization for functions with accesses to such pointers.
    if (info.flags.address_space == .generic and info.flags.is_allowzero) self.allowzero_access = true;
}

pub const Fuzz = struct {
    counters_variable: Builder.Variable.Index,
    pcs: std.ArrayList(Builder.Constant),

    fn deinit(f: *Fuzz, gpa: Allocator) void {
        f.pcs.deinit(gpa);
        f.* = undefined;
    }
};

const SwitchDispatchInfo = struct {
    /// These are the blocks corresponding to each switch case.
    /// The final element corresponds to the `else` case.
    /// Slices allocated into `gpa`.
    case_blocks: []Builder.Function.Block.Index,
    /// This is `.none` if `jmp_table` is set, since we won't use a `switch` instruction to dispatch.
    switch_weights: Builder.Function.Instruction.BrCond.Weights,
    /// If not `null`, we have manually constructed a jump table to reach the desired block.
    /// `table` can be used if the value is between `min` and `max` inclusive.
    /// We perform this lowering manually to avoid some questionable behavior from LLVM.
    /// See `airSwitchBr` for details.
    jmp_table: ?JmpTable,

    const JmpTable = struct {
        min: Builder.Constant,
        max: Builder.Constant,
        in_bounds_hint: enum { none, unpredictable, likely, unlikely },
        /// Pointer to the jump table itself, to be used with `indirectbr`.
        /// The index into the jump table is the dispatch condition minus `min`.
        /// The table values are `blockaddress` constants corresponding to blocks in `case_blocks`.
        table: Builder.Constant,
        /// `true` if `table` conatins a reference to the `else` block.
        /// In this case, the `indirectbr` must include the `else` block in its target list.
        table_includes_else: bool,
    };
};

const BreakList = union {
    list: std.MultiArrayList(struct {
        bb: Builder.Function.Block.Index,
        val: Builder.Value,
    }),
    len: usize,
};

pub fn deinit(self: *FuncGen) void {
    const gpa = self.gpa;
    if (self.fuzz) |*f| f.deinit(self.gpa);
    self.wip.deinit();
    self.func_inst_table.deinit(gpa);
    self.blocks.deinit(gpa);
    self.loops.deinit(gpa);
    var it = self.switch_dispatch_info.valueIterator();
    while (it.next()) |info| {
        self.gpa.free(info.case_blocks);
    }
    self.switch_dispatch_info.deinit(gpa);
}

fn resolveInst(self: *FuncGen, inst: Air.Inst.Ref) Allocator.Error!Builder.Value {
    const gpa = self.gpa;
    const gop = try self.func_inst_table.getOrPut(gpa, inst);
    if (gop.found_existing) return gop.value_ptr.*;

    const llvm_val = try self.resolveValue(.fromInterned(inst.toInterned().?));
    gop.value_ptr.* = llvm_val.toValue();
    return llvm_val.toValue();
}

fn resolveValue(self: *FuncGen, val: Value) Allocator.Error!Builder.Constant {
    const o = self.object;
    const zcu = o.zcu;
    const ty = val.typeOf(zcu);
    if (!isByRef(ty, zcu)) {
        return o.lowerValue(val.toIntern(), .as_value);
    } else {
        // We need a pointer to a global constant, i.e. a UAV.
        return o.lowerUavRef(
            val.toIntern(),
            ty.abiAlignment(zcu).toLlvm(),
            target_util.defaultAddressSpace(zcu.getTarget(), .global_constant),
        );
    }
}

/// Whether `ty` is a vector with one element of the type `elem_ty`.
fn isVectorOf(ty: Builder.Type, elem_ty: Builder.Type, builder: *const Builder) bool {
    return ty.isVector(builder) and ty.vectorLen(builder) == 1 and ty.childType(builder) == elem_ty;
}

/// Returns the number of bits that each element of a vector gets if the vector is a by-value parameter or result.
/// Returns null if the elements don't need more bits than they have.
///
/// For aarch64 without optimization, LLVM uses GlobalISel, but SelectionDAG for each function that GlobalISel does
/// not support. So the caller and the callee can have different ones, and they only use the same registers for a
/// vector if the number of registers for each element is a power of two. C has no vectors with such large elements.
pub fn abiElementBits(ty: Type, zcu: *const Zcu) ?u24 {
    if (zcu.getTarget().cpu.arch != .aarch64 or elementCount(ty, zcu) == null) return null;
    const elem_ty = ty.childType(zcu);
    if (!elem_ty.isAbiInt(zcu)) return null;
    const registers: u24 = @divCeil(elem_ty.intInfo(zcu).bits, 64);
    if (std.math.isPowerOfTwo(registers)) return null;
    return std.math.ceilPowerOfTwoAssert(u24, registers) * 64;
}

/// Converts a by-value argument or result from `Object.lowerAbiType`.
fn fromAbiValue(fg: *FuncGen, val: Builder.Value, ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    if (!ty.isVector(o.zcu) or isByRef(ty, o.zcu)) return val;
    const abi_ty = val.typeOfWip(&fg.wip);
    const llvm_ty = try o.lowerType(ty, .as_value);
    if (abi_ty == llvm_ty) return val;
    if (abiElementBits(ty, o.zcu) != null) return fg.wip.cast(.trunc, val, llvm_ty, "");
    if (isVectorOf(abi_ty, llvm_ty, &o.builder)) return fg.wip.extractElement(val, .@"0", "");

    const ptr = try fg.buildAlloca(abi_ty, .fromByteUnits(16));
    _ = try fg.wip.store(.normal, val, ptr, .fromByteUnits(16));
    return fg.load(ptr, .@"16", ty, .normal);
}

/// Converts a by-value argument or result to `Object.lowerAbiType`.
fn toAbiValue(
    fg: *FuncGen,
    val: Builder.Value,
    ty: Type,
    abi_ty: Builder.Type,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const llvm_ty = val.typeOfWip(&fg.wip);
    if (llvm_ty == abi_ty) return val;
    if (abiElementBits(ty, o.zcu) != null) return fg.wip.cast(.zext, val, abi_ty, "");
    if (isVectorOf(abi_ty, llvm_ty, &o.builder)) {
        return fg.wip.insertElement(try o.builder.poisonValue(abi_ty), val, .@"0", "");
    }

    const ptr = try fg.buildAlloca(abi_ty, .fromByteUnits(16));
    try fg.store(ptr, .@"16", val, ty, .normal);
    return fg.wip.load(.normal, abi_ty, ptr, .fromByteUnits(16), "");
}

/// Returns an element of a by-value vector.
fn extractVectorElem(
    fg: *FuncGen,
    vec_ty: Type,
    vec: Builder.Value,
    index: Builder.Value,
    name: []const u8,
) Allocator.Error!Builder.Value {
    if (isSingleElementVector(vec_ty, fg.object.zcu)) return vec;
    return fg.wip.extractElement(vec, index, name);
}

/// Returns a by-value vector as an LLVM vector, also if it has one element, for `shufflevector`.
fn resolveVector(fg: *FuncGen, inst: Air.Inst.Ref) Allocator.Error!Builder.Value {
    const o = fg.object;
    const val = try fg.resolveInst(inst);
    if (!isSingleElementVector(fg.typeOf(inst), o.zcu)) return val;
    const vector_ty = try o.builder.vectorType(.normal, 1, val.typeOfWip(&fg.wip));
    return fg.wip.insertElement(try o.builder.poisonValue(vector_ty), val, .@"0", "");
}

/// Populates `fg.ret_ptr`, `fg.err_ret_trace`, and `fg.args` based on the parameters of the
/// function type, then generates the entire function body.
///
/// The caller may initialize `fg.ret_ptr`, `fg.err_ret_trace`, and `fg.args` to undefined.
pub fn genMainBody(fg: *FuncGen) TodoError!void {
    const o = fg.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const comp = zcu.comp;
    const gpa = comp.gpa;

    const fn_ty: Type = .fromInterned(ip.getNav(fg.nav_index).resolved.?.type);
    const fn_info = zcu.typeToFunc(fn_ty).?;
    const param_types = fn_info.param_types.get(ip);
    const ret_strat = try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type));

    var it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, param_types, .fromInterned(fn_info.return_type), ret_strat);

    // Populate `fg.ret_ptr`...
    fg.ret_ptr = if (it.sretIndex()) |i| fg.wip.arg(i) else .none;
    // ...and `fg.err_ret_trace`...
    fg.err_ret_trace = if (it.errorReturnTraceIndex()) |i| fg.wip.arg(i) else .none;

    // ...and as for `fg.args`, we'll put all of the arguments into this ArrayList, and once that's
    // done we'll use its buffer as `fg.args`.
    var args: std.ArrayList(Builder.Value) = .empty;
    defer args.deinit(gpa);

    while (try it.next()) |lowering| {
        try args.ensureUnusedCapacity(gpa, 1);

        switch (lowering) {
            .no_bits => continue,
            .byval => {
                assert(it.byval_attr == null);
                const param_index = it.zig_index - 1;
                const param_ty: Type = .fromInterned(param_types[param_index]);
                const param = fg.wip.arg(it.llvm_index - 1);

                if (isByRef(param_ty, zcu)) {
                    const alignment = param_ty.abiAlignment(zcu).toLlvm();
                    const arg_ptr = try fg.buildZigAlloca(param_ty, .none);
                    // We don't need to handle non-ABI-sized integer types in memory here since they
                    // are never by-ref.
                    _ = try fg.wip.store(.normal, param, arg_ptr, alignment);
                    args.appendAssumeCapacity(arg_ptr);
                } else {
                    args.appendAssumeCapacity(try fg.fromAbiValue(param, param_ty));
                }
            },
            .byref, .byref_mut => {
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                const param = fg.wip.arg(it.llvm_index - 1);
                const alignment = if (it.byval_attr) |byval_attr| byval_attr.alignment else .none;

                if (alignment == .none and isByRef(param_ty, zcu)) {
                    args.appendAssumeCapacity(param);
                } else {
                    args.appendAssumeCapacity(try fg.loadForC(param, alignment, param_ty));
                }
            },
            .abi_sized_int => {
                assert(it.byval_attr == null);
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                const param = fg.wip.arg(it.llvm_index - 1);

                const alignment = param_ty.abiAlignment(zcu).toLlvm();
                const arg_ptr = try fg.buildZigAlloca(param_ty, .none);
                _ = try fg.wip.store(.normal, param, arg_ptr, alignment);

                if (isByRef(param_ty, zcu)) {
                    args.appendAssumeCapacity(arg_ptr);
                } else {
                    args.appendAssumeCapacity(try fg.loadForC(arg_ptr, .none, param_ty));
                }
            },
            .slice => {
                assert(it.byval_attr == null);
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                assert(!isByRef(param_ty, zcu));
                const slice_val = try fg.wip.buildAggregate(
                    try o.lowerType(param_ty, .as_value),
                    &.{ fg.wip.arg(it.llvm_index - 2), fg.wip.arg(it.llvm_index - 1) },
                    "",
                );
                args.appendAssumeCapacity(slice_val);
            },
            .multiple_llvm_types => {
                assert(it.byval_attr == null);
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                const param_alignment = param_ty.abiAlignment(zcu);
                // The parameters are larger or smaller than the type, if it has padding at the end.
                const llvm_ty = try o.builder.arrayType(@max(it.offsets_buffer[it.types_len], param_ty.abiSize(zcu)), .i8);
                const arg_ptr = try fg.buildAlloca(llvm_ty, param_alignment.toLlvm());
                const llvm_args_start = it.llvm_index - it.types_len;
                for (llvm_args_start.., it.offsets_buffer[0..it.types_len]) |llvm_arg_index, offset| {
                    const param = fg.wip.arg(@intCast(llvm_arg_index));
                    const part_ptr = try fg.ptraddConst(arg_ptr, offset);
                    _ = try fg.wip.store(.normal, param, part_ptr, param_alignment.offset(offset).toLlvm());
                }

                if (isByRef(param_ty, zcu)) {
                    args.appendAssumeCapacity(arg_ptr);
                } else {
                    args.appendAssumeCapacity(try fg.loadForC(arg_ptr, .none, param_ty));
                }
            },
            .float_array => {
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                const param = fg.wip.arg(it.llvm_index - 1);

                const alignment = param_ty.abiAlignment(zcu).toLlvm();
                const arg_ptr = try fg.buildZigAlloca(param_ty, .none);
                _ = try fg.wip.store(.normal, param, arg_ptr, alignment);

                if (isByRef(param_ty, zcu)) {
                    args.appendAssumeCapacity(arg_ptr);
                } else {
                    args.appendAssumeCapacity(try fg.loadForC(arg_ptr, .none, param_ty));
                }
            },
            .i32_array, .i64_array => {
                const param_ty: Type = .fromInterned(param_types[it.zig_index - 1]);
                const param = fg.wip.arg(it.llvm_index - 1);

                const alignment = param_ty.abiAlignment(zcu).toLlvm();
                const arg_ptr = try fg.buildAlloca(param.typeOfWip(&fg.wip), alignment);
                _ = try fg.wip.store(.normal, param, arg_ptr, alignment);

                if (isByRef(param_ty, zcu)) {
                    args.appendAssumeCapacity(arg_ptr);
                } else {
                    args.appendAssumeCapacity(try fg.loadForC(arg_ptr, .none, param_ty));
                }
            },
        }
    }

    fg.args = args.items;

    try fg.genBody(fg.air.getMainBody(), .poi);
}

fn genBody(self: *FuncGen, body: []const Air.Inst.Index, coverage_point: Air.CoveragePoint) TodoError!void {
    const o = self.object;
    const zcu = self.object.zcu;
    const ip = &zcu.intern_pool;
    const air_tags = self.air.instructions.items(.tag);
    switch (coverage_point) {
        .none => {},
        .poi => if (self.fuzz) |*fuzz| {
            const poi_index = fuzz.pcs.items.len;
            const base_ptr = fuzz.counters_variable.toValue(&o.builder);
            const ptr = try self.ptraddConst(base_ptr, poi_index);
            const one = try o.builder.intValue(.i8, 1);
            _ = try self.wip.atomicrmw(.normal, .add, ptr, one, self.sync_scope, .monotonic, .default, "");

            // LLVM does not allow blockaddress on the entry block.
            const pc = if (self.wip.cursor.block == .entry)
                self.wip.function.toConst(&o.builder)
            else
                try o.builder.blockAddrConst(self.wip.function, self.wip.cursor.block);
            const gpa = self.gpa;
            try fuzz.pcs.append(gpa, pc);
        },
    }
    for (body) |inst| {
        if (self.liveness.isUnused(inst) and !self.air.mustLower(inst, ip)) continue;

        const val: Builder.Value = switch (air_tags[@backingInt(inst)]) {
            // zig fmt: off

            // Required due to `.scalarize_bit_cast_vector_non_elementwise` being enabled.
            .legalize_vec_elem_val   => try self.airLegalizeVecElemVal(inst),
            .legalize_vec_store_elem => try self.airLegalizeVecStoreElem(inst),

            // No soft float legalizations are enabled.
            .legalize_compiler_rt_call => unreachable,

            .add            => try self.airAdd(inst, .normal),
            .add_optimized  => try self.airAdd(inst, .fast),
            .add_wrap       => try self.airAddWrap(inst),
            .add_sat        => try self.airAddSat(inst),

            .sub            => try self.airSub(inst, .normal),
            .sub_optimized  => try self.airSub(inst, .fast),
            .sub_wrap       => try self.airSubWrap(inst),
            .sub_sat        => try self.airSubSat(inst),

            .mul           => try self.airMul(inst, .normal),
            .mul_optimized => try self.airMul(inst, .fast),
            .mul_wrap      => try self.airMulWrap(inst),
            .mul_sat       => try self.airMulSat(inst),

            .add_safe => try self.airSafeArithmetic(inst, .@"sadd.with.overflow", .@"uadd.with.overflow"),
            .sub_safe => try self.airSafeArithmetic(inst, .@"ssub.with.overflow", .@"usub.with.overflow"),
            .mul_safe => try self.airSafeArithmetic(inst, .@"smul.with.overflow", .@"umul.with.overflow"),

            .div_float => try self.airDivFloat(inst, .normal),
            .div_trunc => try self.airDivTrunc(inst, .normal),
            .div_floor => try self.airDivFloor(inst, .normal),
            .div_ceil  => try self.airDivCeil(inst, .normal),
            .div_exact => try self.airDivExact(inst, .normal),
            .rem       => try self.airRem(inst, .normal),
            .mod       => try self.airMod(inst, .normal),
            .abs       => try self.airAbs(inst),
            .ptr_add   => try self.airPtrAdd(inst),
            .ptr_sub   => try self.airPtrSub(inst),
            .shl       => try self.airShl(inst),
            .shl_sat   => try self.airShlSat(inst),
            .shl_exact => try self.airShlExact(inst),
            .min       => try self.airMin(inst),
            .max       => try self.airMax(inst),
            .slice     => try self.airSlice(inst),
            .mul_add   => try self.airMulAdd(inst),

            .div_float_optimized => try self.airDivFloat(inst, .fast),
            .div_trunc_optimized => try self.airDivTrunc(inst, .fast),
            .div_floor_optimized => try self.airDivFloor(inst, .fast),
            .div_ceil_optimized  => try self.airDivCeil(inst, .fast),
            .div_exact_optimized => try self.airDivExact(inst, .fast),
            .rem_optimized       => try self.airRem(inst, .fast),
            .mod_optimized       => try self.airMod(inst, .fast),

            .add_with_overflow => try self.airOverflow(inst, .@"sadd.with.overflow", .@"uadd.with.overflow"),
            .sub_with_overflow => try self.airOverflow(inst, .@"ssub.with.overflow", .@"usub.with.overflow"),
            .mul_with_overflow => try self.airOverflow(inst, .@"smul.with.overflow", .@"umul.with.overflow"),
            .shl_with_overflow => try self.airShlWithOverflow(inst),

            .bit_and   => try self.airAnd(inst),
            .bit_or    => try self.airOr(inst),
            .xor       => try self.airXor(inst),
            .shr       => try self.airShr(inst, false),
            .shr_exact => try self.airShr(inst, true),

            .sqrt         => try self.airUnaryOp(inst, .sqrt),
            .sin          => try self.airUnaryOp(inst, .sin),
            .cos          => try self.airUnaryOp(inst, .cos),
            .tan          => try self.airUnaryOp(inst, .tan),
            .exp          => try self.airUnaryOp(inst, .exp),
            .exp2         => try self.airUnaryOp(inst, .exp2),
            .log          => try self.airUnaryOp(inst, .log),
            .log2         => try self.airUnaryOp(inst, .log2),
            .log10        => try self.airUnaryOp(inst, .log10),
            .floor        => try self.airUnaryOp(inst, .floor),
            .ceil         => try self.airUnaryOp(inst, .ceil),
            .round        => try self.airUnaryOp(inst, .round),
            .trunc_float  => try self.airUnaryOp(inst, .trunc),

            .neg           => try self.airNeg(inst, .normal),
            .neg_optimized => try self.airNeg(inst, .fast),

            .cmp_eq  => try self.airCmp(inst, .eq, .normal),
            .cmp_gt  => try self.airCmp(inst, .gt, .normal),
            .cmp_gte => try self.airCmp(inst, .gte, .normal),
            .cmp_lt  => try self.airCmp(inst, .lt, .normal),
            .cmp_lte => try self.airCmp(inst, .lte, .normal),
            .cmp_neq => try self.airCmp(inst, .neq, .normal),

            .cmp_eq_optimized  => try self.airCmp(inst, .eq, .fast),
            .cmp_gt_optimized  => try self.airCmp(inst, .gt, .fast),
            .cmp_gte_optimized => try self.airCmp(inst, .gte, .fast),
            .cmp_lt_optimized  => try self.airCmp(inst, .lt, .fast),
            .cmp_lte_optimized => try self.airCmp(inst, .lte, .fast),
            .cmp_neq_optimized => try self.airCmp(inst, .neq, .fast),

            .cmp_vector           => try self.airCmpVector(inst, .normal),
            .cmp_vector_optimized => try self.airCmpVector(inst, .fast),
            .cmp_lte_errors_len   => try self.airCmpLteErrorsLen(inst),

            .is_non_null     => try self.airIsNonNull(inst, false, .ne),
            .is_non_null_ptr => try self.airIsNonNull(inst, true , .ne),
            .is_null         => try self.airIsNonNull(inst, false, .eq),
            .is_null_ptr     => try self.airIsNonNull(inst, true , .eq),

            .is_non_err      => try self.airIsErr(inst, .eq, false),
            .is_non_err_ptr  => try self.airIsErr(inst, .eq, true),
            .is_err          => try self.airIsErr(inst, .ne, false),
            .is_err_ptr      => try self.airIsErr(inst, .ne, true),

            .alloc           => try self.airAlloc(inst),
            .ret_ptr         => try self.airRetPtr(inst),
            .arg             => try self.airArg(inst),
            .bit_cast        => try self.airBitCast(inst, false),
            .bit_cast_safe   => try self.airBitCast(inst, true),
            .ptr_cast        => try self.airNopCast(inst),
            .ptr_from_int    => try self.airPtrFromInt(inst),
            .int_from_ptr    => try self.airIntFromPtr(inst),
            .error_cast      => try self.airNopCast(inst),
            .error_from_int  => try self.airNopCast(inst),
            .int_from_error  => try self.airNopCast(inst),
            .union_from_enum => try self.airUnionFromEnum(inst),
            .breakpoint      => try self.airBreakpoint(inst),
            .ret_addr        => try self.airRetAddr(inst),
            .frame_addr      => try self.airFrameAddress(inst),
            .@"try"          => try self.airTry(inst, false),
            .try_cold        => try self.airTry(inst, true),
            .try_ptr         => try self.airTryPtr(inst, false),
            .try_ptr_cold    => try self.airTryPtr(inst, true),
            .int_cast        => try self.airIntCast(inst, false),
            .int_cast_safe   => try self.airIntCast(inst, true),
            .trunc           => try self.airTrunc(inst),
            .fptrunc         => try self.airFptrunc(inst),
            .fpext           => try self.airFpext(inst),
            .load            => try self.airLoad(inst),
            .not             => try self.airNot(inst),
            .store           => try self.airStore(inst, false),
            .store_safe      => try self.airStore(inst, true),
            .assembly        => try self.airAssembly(inst),
            .slice_ptr       => try self.airSliceField(inst, 0),
            .slice_len       => try self.airSliceField(inst, 1),

            .ptr_slice_ptr_ptr => try self.airPtrSliceFieldPtr(inst, 0),
            .ptr_slice_len_ptr => try self.airPtrSliceFieldPtr(inst, 1),

            .int_from_float           => try self.airIntFromFloat(inst, .normal),
            .int_from_float_optimized => try self.airIntFromFloat(inst, .fast),
            .int_from_float_safe           => unreachable, // handled by `legalizeFeatures`
            .int_from_float_optimized_safe => unreachable, // handled by `legalizeFeatures`

            .array_to_slice => try self.airArrayToSlice(inst),
            .array_to_vector => try self.airArrayToVector(inst),
            .float_from_int => try self.airFloatFromInt(inst),
            .cmpxchg_weak   => try self.airCmpxchg(inst, .weak),
            .cmpxchg_strong => try self.airCmpxchg(inst, .strong),
            .atomic_rmw     => try self.airAtomicRmw(inst),
            .atomic_load    => try self.airAtomicLoad(inst),
            .memset         => try self.airMemset(inst, false),
            .memset_safe    => try self.airMemset(inst, true),
            .memcpy         => try self.airMemcpy(inst),
            .memmove        => try self.airMemmove(inst),
            .set_union_tag  => try self.airSetUnionTag(inst),
            .get_union_tag  => try self.airGetUnionTag(inst),
            .clz            => try self.airClzCtz(inst, .ctlz),
            .ctz            => try self.airClzCtz(inst, .cttz),
            .popcount       => try self.airBitOp(inst, .ctpop),
            .byte_swap      => try self.airByteSwap(inst),
            .bit_reverse    => try self.airBitOp(inst, .bitreverse),
            .tag_name       => try self.airTagName(inst),
            .error_name     => try self.airErrorName(inst),
            .splat          => try self.airSplat(inst),
            .select         => try self.airSelect(inst),
            .shuffle_one    => try self.airShuffleOne(inst),
            .shuffle_two    => try self.airShuffleTwo(inst),
            .aggregate_init => try self.airAggregateInit(inst),
            .union_init     => try self.airUnionInit(inst),
            .prefetch       => try self.airPrefetch(inst),
            .addrspace_cast => try self.airAddrSpaceCast(inst),

            .is_named_enum_value => try self.airIsNamedEnumValue(inst),
            .error_set_has_value => try self.airErrorSetHasValue(inst),

            .reduce           => try self.airReduce(inst, .normal),
            .reduce_optimized => try self.airReduce(inst, .fast),

            .atomic_store_unordered => try self.airAtomicStore(inst, .unordered),
            .atomic_store_monotonic => try self.airAtomicStore(inst, .monotonic),
            .atomic_store_release   => try self.airAtomicStore(inst, .release),
            .atomic_store_seq_cst   => try self.airAtomicStore(inst, .seq_cst),

            .struct_field_ptr => try self.airStructFieldPtr(inst),
            .agg_field_val => try self.airAggFieldVal(inst),

            .struct_field_ptr_index_0 => try self.airStructFieldPtrIndex(inst, 0),
            .struct_field_ptr_index_1 => try self.airStructFieldPtrIndex(inst, 1),
            .struct_field_ptr_index_2 => try self.airStructFieldPtrIndex(inst, 2),
            .struct_field_ptr_index_3 => try self.airStructFieldPtrIndex(inst, 3),

            .field_parent_ptr => try self.airFieldParentPtr(inst),

            .array_elem_val     => try self.airArrayElemVal(inst),
            .slice_elem_val     => try self.airSliceElemVal(inst),
            .slice_elem_ptr     => try self.airSliceElemPtr(inst),
            .ptr_elem_val       => try self.airPtrElemVal(inst),
            .ptr_elem_ptr       => try self.airPtrElemPtr(inst),

            .optional_payload         => try self.airOptionalPayload(inst),
            .optional_payload_ptr     => try self.airOptionalPayloadPtr(inst),
            .optional_payload_ptr_set => try self.airOptionalPayloadPtrSet(inst),

            .unwrap_errunion_payload     => try self.airErrUnionPayload(inst),
            .unwrap_errunion_payload_ptr => try self.airErrUnionPayloadPtr(inst),
            .unwrap_errunion_err         => try self.airErrUnionErr(inst, false),
            .unwrap_errunion_err_ptr     => try self.airErrUnionErr(inst, true),
            .errunion_payload_ptr_set    => try self.airErrUnionPayloadPtrSet(inst),
            .err_return_trace            => try self.airErrReturnTrace(inst),
            .set_err_return_trace        => try self.airSetErrReturnTrace(inst),
            .save_err_return_trace_index => try self.airSaveErrReturnTraceIndex(inst),

            .wrap_optional         => try self.airWrapOptional(inst),
            .wrap_errunion_payload => try self.airWrapErrUnionPayload(inst),
            .wrap_errunion_err     => try self.airWrapErrUnionErr(inst),

            .wasm_memory_size => try self.airWasmMemorySize(inst),
            .wasm_memory_grow => try self.airWasmMemoryGrow(inst),

            .runtime_nav_ptr => try self.airRuntimeNavPtr(inst),

            .inferred_alloc, .inferred_alloc_comptime => unreachable,

            .dbg_stmt => try self.airDbgStmt(inst),
            .dbg_empty_stmt => try self.airDbgEmptyStmt(inst),
            .dbg_var_ptr => try self.airDbgVarPtr(inst),
            .dbg_var_val => try self.airDbgVarVal(inst, false),
            .dbg_arg_inline => try self.airDbgVarVal(inst, true),

            .c_va_arg => try self.airCVaArg(inst),
            .c_va_copy => try self.airCVaCopy(inst),
            .c_va_end => try self.airCVaEnd(inst),
            .c_va_start => try self.airCVaStart(inst),

            .work_item_id => try self.airWorkItemId(inst),
            .work_group_size => try self.airWorkGroupSize(inst),
            .work_group_id => try self.airWorkGroupId(inst),
            .spirv_runtime_array_len => unreachable,

            // Instructions that are known to always be `noreturn` based on their tag.
            .br              => return self.airBr(inst),
            .repeat          => return self.airRepeat(inst),
            .switch_dispatch => return self.airSwitchDispatch(inst),
            .cond_br         => return self.airCondBr(inst),
            .switch_br       => return self.airSwitchBr(inst, false),
            .loop_switch_br  => return self.airSwitchBr(inst, true),
            .loop            => return self.airLoop(inst),
            .ret             => return self.airRet(inst, false),
            .ret_safe        => return self.airRet(inst, true),
            .ret_load        => return self.airRetLoad(inst),
            .trap            => return self.airTrap(inst),
            .unreach         => return self.airUnreach(inst),

            // Instructions which may be `noreturn`.
            .block => res: {
                const block = self.air.unwrapBlock(inst);
                const res = try self.lowerBlock(inst, null, block.body);
                if (block.ty.isNoReturn(zcu)) return;
                break :res res;
            },
            .dbg_inline_block => res: {
                const block = self.air.unwrapDbgBlock(inst);
                self.arg_inline_index = 0;
                const res = try self.lowerBlock(inst, block.func, block.body);
                if (block.ty.isNoReturn(zcu)) return;
                break :res res;
            },
            .call, .call_always_tail, .call_never_tail, .call_never_inline => |tag| res: {
                if (tag == .call_always_tail) try self.checkTailCall(inst);
                const res = try self.airCall(inst, switch (tag) {
                    .call              => .auto,
                    .call_always_tail  => .always_tail,
                    .call_never_tail   => .never_tail,
                    .call_never_inline => .never_inline,
                    else               => unreachable,
                });
                // TODO: the AIR we emit for calls is a bit weird - the instruction has
                // type `noreturn`, but there are instructions (and maybe a safety check) following
                // nonetheless. The `unreachable` or safety check should be emitted by backends instead.
                //if (self.typeOfIndex(inst).isNoReturn(mod)) return;
                break :res res;
            },

            // zig fmt: on
        };
        if (val != .none) try self.func_inst_table.putNoClobber(self.gpa, inst.toRef(), val);
    }
    unreachable;
}

fn genBodyDebugScope(
    self: *FuncGen,
    maybe_inline_func: ?InternPool.Index,
    body: []const Air.Inst.Index,
    coverage_point: Air.CoveragePoint,
) TodoError!void {
    const o = self.object;

    if (self.wip.strip) return self.genBody(body, coverage_point);

    const old_debug_location = self.wip.debug_location;
    const old_file = self.file;
    const old_inlined_at = self.inlined_at;
    const old_base_line = self.base_line;
    defer if (maybe_inline_func) |_| {
        self.wip.debug_location = old_debug_location;
        self.file = old_file;
        self.inlined_at = old_inlined_at;
        self.base_line = old_base_line;
    };

    const old_scope = self.scope;
    defer self.scope = old_scope;

    if (maybe_inline_func) |inline_func| {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const func = zcu.funcInfo(inline_func);
        const nav = ip.getNav(func.owner_nav);
        const file_scope = zcu.navFileScopeIndex(func.owner_nav);
        const mod = zcu.fileByIndex(file_scope).mod.?;

        self.file = try o.getDebugFile(file_scope);

        self.base_line = zcu.navSrcLine(func.owner_nav);
        const line_number = self.base_line + 1;
        self.inlined_at = try self.wip.debug_location.toMetadata(&o.builder);

        self.scope = try o.builder.debugSubprogram(
            self.file,
            try o.builder.metadataString(nav.name.toSlice(&zcu.intern_pool)),
            try o.builder.metadataString(nav.fqn.toSlice(&zcu.intern_pool)),
            line_number,
            line_number + func.lbrace_line,
            try o.builder.debugSubroutineType(null),
            .{
                .di_flags = .{ .StaticMember = true },
                .sp_flags = .{
                    .Optimized = mod.optimize_mode != .debug,
                    .Definition = true,
                    .LocalToUnit = true, // inline functions cannot be exported
                },
            },
            o.debug_compile_unit.unwrap().?,
        );
    }

    self.scope = try o.builder.debugLexicalBlock(
        self.scope,
        self.file,
        self.prev_dbg_line,
        self.prev_dbg_column,
    );
    self.wip.debug_location = .{ .location = .{
        .line = self.prev_dbg_line,
        .column = self.prev_dbg_column,
        .scope = self.scope.toOptional(),
        .inlined_at = self.inlined_at,
    } };
    defer self.wip.debug_location.location.scope = old_scope.toOptional();

    try self.genBody(body, coverage_point);
}

/// Reports an error for tail calls that LLVM crashes for, or that would give wrong results.
fn checkTailCall(fg: *FuncGen, inst: Air.Inst.Index) TodoError!void {
    const o = fg.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    // The type of the callee is the same.
    const fn_info: Object.FuncInfo = .fromIntern(zcu.typeToFunc(.fromInterned(ip.getNav(fg.nav_index).resolved.?.type)).?, ip);
    const ret_strat = try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type));

    if (ret_strat == .sret) switch (zcu.getTarget().cpu.arch) {
        .riscv32, .riscv32be, .riscv64, .riscv64be, .loongarch32, .loongarch64 => return fg.todo("tail call with a result in memory", .{}),
        else => {},
    };
    if (ret_strat == .by_val and llvmAddsResultPointer(zcu, fn_info.cc, .fromInterned(fn_info.return_type))) {
        return fg.todo("tail call with a result in memory and LTO", .{});
    }

    const args = fg.air.unwrapCall(inst).args;
    // LLVM would do a normal call.
    if (zcu.getTarget().cpu.arch == .sparc64 and try fg.sparc64ArgumentsSize(fn_info, ret_strat, args) > sparc64_argument_registers * 8) {
        return fg.todo("tail call with arguments on the stack", .{});
    }

    // The memory of this function does not exist any more when the callee reads its parameters. But this
    // function can pass on its own parameters, and constants.
    var it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, fn_info.param_types, .fromInterned(fn_info.return_type), ret_strat);
    while (try it.next()) |lowering| {
        switch (lowering) {
            .byref => if (it.byval_attr != null) continue, // LLVM copies it.
            .byref_mut => {},
            .byval => {
                // LLVM passes a pointer to a copy of most vectors.
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                if (fn_info.cc != .x86_64_win or !param_ty.isVector(zcu)) continue;
                const len = param_ty.vectorLen(zcu);
                switch (x86_64_abi.classifyWindows(param_ty, zcu, zcu.getTarget(), .arg)) {
                    .integer, .integer_per_element, .sse, .sse_per_element => continue,
                    .bool_vector_mask => if (!std.math.isPowerOfTwo(len)) continue,
                    else => {},
                }
            },
            else => continue,
        }
        const arg = fg.tupleElement(args[it.zig_index - 1]);
        const can_pass_on = isByRef(fg.typeOf(arg), zcu) and if (arg.toIndex()) |arg_inst|
            fg.air.instructions.items(.tag)[@backingInt(arg_inst)] == .arg
        else
            lowering == .byref;
        // The callee can change a `byref_mut` parameter, so it needs memory of its own.
        const is_shared = lowering == .byref_mut and for (args, 1..) |other, i| {
            if (i != it.zig_index and fg.tupleElement(other) == arg) break true;
        } else false;
        if (can_pass_on and !is_shared) continue;
        return fg.todo("tail call with a new value of type '{f}', which is passed in memory", .{fg.typeOf(arg).fmt(zcu)});
    }
}

const sparc64_argument_registers = 6;

/// The size that LLVM uses for the arguments of a call on SPARC V9, in registers and then on the stack. This is
/// `CC_Sparc64_Full` and `CC_Sparc64_Half` in LLVM, with everything that `ParamTypeIterator` adds.
fn sparc64ArgumentsSize(
    fg: *FuncGen,
    fn_info: Object.FuncInfo,
    ret_strat: FnReturnStrat,
    args: []const Air.Inst.Ref,
) Allocator.Error!u64 {
    const o = fg.object;
    // There can be more arguments than parameters.
    const arg_types = try fg.gpa.alloc(InternPool.Index, args.len);
    defer fg.gpa.free(arg_types);
    for (arg_types, args) |*arg_type, arg| arg_type.* = fg.typeOf(arg).toIntern();

    var it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, fn_info.param_types, .fromInterned(fn_info.return_type), ret_strat);
    // The pointers for the result and for the error return trace.
    var size: u64 = @as(u64, it.llvm_index) * 8;
    while (try it.nextCall(arg_types)) |lowering| switch (lowering) {
        .no_bits => {},
        .byref, .byref_mut => size += 8,
        .slice => size += 16,
        .byval => {
            const llvm_ty = try o.lowerAbiType(.fromInterned(arg_types[it.zig_index - 1]), fn_info.cc, .param);
            const len: u64 = if (llvm_ty.isVector(&o.builder)) llvm_ty.vectorLen(&o.builder) else 1;
            const scalar_ty = llvm_ty.scalarType(&o.builder);
            if (scalar_ty == .fp128) {
                size = std.mem.alignForward(u64, size, 16) + len * 16;
                continue;
            }
            // Each element has its own registers.
            const elem_registers = @divCeil(@as(u64, scalar_ty.scalarBits(&o.builder)), 64);
            const registers = if (len > 1) len * std.math.ceilPowerOfTwoAssert(u64, elem_registers) else elem_registers;
            if (registers > 1) size = std.mem.alignForward(u64, size, 16);
            size += registers * 8;
        },
        .multiple_llvm_types => for (it.types_buffer[0..it.types_len], 0..) |llvm_ty, i| switch (llvm_ty) {
            .fp128, .i128 => size = std.mem.alignForward(u64, size, 16) + 16,
            .float, .i32 => size += if (i >= it.types_len - it.inreg_len) 4 else 8,
            else => size += 8,
        },
        .abi_sized_int, .float_array, .i32_array, .i64_array => unreachable,
    };
    return size;
}

/// `Sema` takes the arguments of `@call` from a tuple. If it is built right there, this returns the value
/// that was put into it, instead of a copy.
fn tupleElement(fg: *FuncGen, arg: Air.Inst.Ref) Air.Inst.Ref {
    const tags = fg.air.instructions.items(.tag);
    const data = fg.air.instructions.items(.data);
    const inst = arg.toIndex() orelse return arg;
    if (tags[@backingInt(inst)] != .agg_field_val) return arg;
    const field = fg.air.extraData(Air.StructField, data[@backingInt(inst)].ty_pl.payload).data;
    const tuple = field.struct_operand.toIndex() orelse return arg;
    if (tags[@backingInt(tuple)] != .aggregate_init) return arg;
    return @fromBackingInt(fg.air.extra.items[data[@backingInt(tuple)].ty_pl.payload + field.field_index]);
}
fn airCall(fg: *FuncGen, inst: Air.Inst.Index, modifier: std.lang.CallModifier) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const air_call = fg.air.unwrapCall(inst);
    const args = air_call.args;
    const ip = &zcu.intern_pool;
    const callee_ty = fg.typeOf(air_call.callee);
    const zig_fn_ty = switch (callee_ty.zigTypeTag(zcu)) {
        .@"fn" => callee_ty,
        .pointer => callee_ty.childType(zcu),
        else => unreachable,
    };
    const fn_info = zcu.typeToFunc(zig_fn_ty).?;
    const llvm_fn = llvm_fn: {
        // If the callee is a function *body*, we need to use a pointer to the global.
        if (air_call.callee.toInterned()) |ip_index| switch (ip.indexToKey(ip_index)) {
            .@"extern" => |e| break :llvm_fn (try o.lowerNavRef(e.owner_nav)).toValue(),
            .func => |f| break :llvm_fn (try o.lowerNavRef(f.owner_nav)).toValue(),
            else => {},
        };
        // Otherwise, the operand is already a function pointer (possibly runtime-known).
        break :llvm_fn try fg.resolveInst(air_call.callee);
    };

    const arg_types = try fg.gpa.alloc(InternPool.Index, args.len);
    defer fg.gpa.free(arg_types);
    const arg_values = try fg.gpa.alloc(Builder.Value, args.len);
    defer fg.gpa.free(arg_values);
    for (arg_types, arg_values, args) |*arg_type, *arg_value, original_arg| {
        const arg = if (modifier == .always_tail) fg.tupleElement(original_arg) else original_arg;
        const arg_ty = fg.typeOf(arg);
        arg_type.* = arg_ty.toIntern();
        arg_value.* = if (arg_ty.hasRuntimeBits(zcu)) try fg.resolveInst(arg) else .none;
    }
    return fg.buildCall(.{
        .is_unused = fg.liveness.isUnused(inst),
        .modifier = modifier,
    }, try o.lowerType(zig_fn_ty, .as_value), llvm_fn, .fromIntern(fn_info, ip), arg_types, arg_values);
}

fn buildCall(
    fg: *FuncGen,
    opts: struct {
        is_unused: bool = false,
        modifier: std.lang.CallModifier = .auto,
    },
    llvm_fn_ty: Builder.Type,
    llvm_fn: Builder.Value,
    fn_info: Object.FuncInfo,
    arg_types: []const InternPool.Index,
    arg_values: []const Builder.Value,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const pt = fg.pt;
    const zcu = o.zcu;
    const return_type: Type = .fromInterned(fn_info.return_type);
    const target = zcu.getTarget();
    const ret_strat = try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type));

    var llvm_args: std.ArrayList(Builder.Value) = .empty;
    defer llvm_args.deinit(fg.gpa);

    var attributes: Builder.FunctionAttributes.Wip = .{};
    defer attributes.deinit(&o.builder);

    if (fg.disable_intrinsics) {
        try attributes.addFnAttr(.nobuiltin, &o.builder);
    }

    switch (opts.modifier) {
        .auto, .always_tail => {},
        .never_tail, .never_inline => try attributes.addFnAttr(.@"noinline", &o.builder),
        .no_suspend, .always_inline, .compile_time => unreachable,
    }

    const sret_alloc: ?Builder.Value = switch (ret_strat) {
        .sret => sret_alloc: {
            const alignment = return_type.abiAlignment(zcu).toLlvm();
            try o.addSRetFnAttributes(&attributes, try o.lowerType(return_type, .in_memory), alignment, .callsite);

            // The function types are the same, so the callee can write our own result.
            const ptr = if (opts.modifier == .always_tail) fg.ret_ptr else try fg.buildZigAlloca(return_type, .none);
            try llvm_args.append(fg.gpa, ptr);
            break :sret_alloc ptr;
        },
        else => sret_alloc: {
            if (ccAbiPromoteInt(fn_info.cc, zcu, .fromInterned(fn_info.return_type))) |s| switch (s) {
                .signed => try attributes.addRetAttr(.signext, &o.builder),
                .unsigned => try attributes.addRetAttr(.zeroext, &o.builder),
            };
            if (isInRegResult(fn_info.cc, return_type, ret_strat, zcu)) try attributes.addRetAttr(.inreg, &o.builder);
            break :sret_alloc null;
        },
    };

    var it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, fn_info.param_types, .fromInterned(fn_info.return_type), ret_strat);
    if (it.errorReturnTraceIndex() != null) {
        assert(fg.err_ret_trace != .none);
        try llvm_args.append(fg.gpa, fg.err_ret_trace);
    }

    while (try it.nextCall(arg_types)) |lowering| {
        const arg_ty: Type = .fromInterned(arg_types[it.zig_index - 1]);
        const arg_val = arg_values[it.zig_index - 1];
        switch (lowering) {
            .no_bits => continue,
            .byval => {
                if (isByRef(arg_ty, zcu)) {
                    const alignment = arg_ty.abiAlignment(zcu).toLlvm();
                    // We don't need to handle non-ABI-sized integer types in memory here since they are
                    // never by-ref.
                    const llvm_arg_ty = try o.lowerType(arg_ty, .memory_access);
                    const loaded = try fg.wip.load(.normal, llvm_arg_ty, arg_val, alignment, "");
                    try llvm_args.append(fg.gpa, loaded);
                } else {
                    try llvm_args.append(fg.gpa, try fg.toAbiValue(arg_val, arg_ty, try o.lowerAbiType(arg_ty, fn_info.cc, .param)));
                }
            },
            .byref => {
                if (isByRef(arg_ty, zcu)) {
                    try llvm_args.append(fg.gpa, arg_val);
                } else {
                    const arg_ptr = try fg.buildZigAlloca(arg_ty, .none);
                    try fg.storeForC(arg_ptr, .none, arg_val, arg_ty);
                    try llvm_args.append(fg.gpa, arg_ptr);
                }
                // The attributes below are only for parameters, not for variadic arguments.
                if (it.zig_index > fn_info.param_types.len) {
                    try o.addByRefParamAttrs(&attributes, @intCast(llvm_args.items.len - 1), it.byval_attr, arg_ty);
                }
            },
            .byref_mut => if (opts.modifier == .always_tail) {
                // This is our own parameter, see `checkTailCall`.
                try llvm_args.append(fg.gpa, arg_val);
            } else {
                const arg_ptr = try fg.buildZigAlloca(arg_ty, .none);
                try fg.storeForC(arg_ptr, .none, arg_val, arg_ty);
                try llvm_args.append(fg.gpa, arg_ptr);
            },
            .abi_sized_int => {
                const int_llvm_ty = try o.builder.intType(@intCast(arg_ty.abiSize(zcu) * 8));

                if (isByRef(arg_ty, zcu)) {
                    const alignment = arg_ty.abiAlignment(zcu).toLlvm();
                    const loaded = try fg.wip.load(.normal, int_llvm_ty, arg_val, alignment, "");
                    try llvm_args.append(fg.gpa, loaded);
                } else {
                    // LLVM does not allow bitcasting structs so we must allocate
                    // a local, store as one type, and then load as another type.
                    const alignment = arg_ty.abiAlignment(zcu).toLlvm();
                    const ptr = try fg.buildAlloca(int_llvm_ty, alignment);
                    try fg.storeForC(ptr, .none, arg_val, arg_ty);
                    const loaded = try fg.wip.load(.normal, int_llvm_ty, ptr, alignment, "");
                    try llvm_args.append(fg.gpa, loaded);
                }
            },
            .slice => {
                const ptr = try fg.wip.extractValue(arg_val, &.{0}, "");
                const len = try fg.wip.extractValue(arg_val, &.{1}, "");
                try llvm_args.appendSlice(fg.gpa, &.{ ptr, len });
            },
            .multiple_llvm_types => {
                const arg_alignment = arg_ty.abiAlignment(zcu);
                // The arguments are larger or smaller than the type, if it has padding at the end.
                const llvm_ty = try o.builder.arrayType(@max(it.offsets_buffer[it.types_len], arg_ty.abiSize(zcu)), .i8);
                const arg_ptr = try fg.buildAlloca(llvm_ty, arg_alignment.toLlvm());
                try fg.storeForC(arg_ptr, .none, arg_val, arg_ty);

                try llvm_args.ensureUnusedCapacity(fg.gpa, it.types_len);
                for (it.types_buffer[0..it.types_len], it.offsets_buffer[0..it.types_len]) |field_ty, offset| {
                    const field_ptr = try fg.ptraddConst(arg_ptr, offset);
                    const loaded = try fg.wip.load(.normal, field_ty, field_ptr, arg_alignment.offset(offset).toLlvm(), "");
                    llvm_args.appendAssumeCapacity(loaded);
                }
            },
            .float_array => |count| {
                const arg_ptr: Builder.Value = if (!isByRef(arg_ty, zcu)) ptr: {
                    const ptr = try fg.buildZigAlloca(arg_ty, .none);
                    try fg.storeForC(ptr, .none, arg_val, arg_ty);
                    break :ptr ptr;
                } else arg_val;

                const float_ty = try o.lowerType(codegen.homogeneousFloats(arg_ty, zcu).?.ty, .memory_access);
                const array_ty = try o.builder.arrayType(count, float_ty);

                const loaded = try fg.wip.load(.normal, array_ty, arg_ptr, arg_ty.abiAlignment(zcu).toLlvm(), "");
                try llvm_args.append(fg.gpa, loaded);
                if (it.zig_index > fn_info.param_types.len) {
                    try o.addFloatArrayParamAttrs(&attributes, @intCast(llvm_args.items.len - 1), fn_info.cc, arg_ty);
                }
            },
            .i32_array, .i64_array => |arr_len| {
                const elem_ty: Builder.Type, const elem_size: u64 = if (lowering == .i32_array) .{ .i32, 4 } else .{ .i64, 8 };
                const array_ty = try o.builder.arrayType(arr_len, elem_ty);
                const alignment = arg_ty.abiAlignment(zcu).toLlvm();

                const arg_ptr: Builder.Value = if (!isByRef(arg_ty, zcu) or arg_ty.abiSize(zcu) < arr_len * elem_size) ptr: {
                    const ptr = try fg.buildAlloca(array_ty, alignment);
                    try fg.storeForC(ptr, .none, arg_val, arg_ty);
                    break :ptr ptr;
                } else arg_val;

                const loaded = try fg.wip.load(.normal, array_ty, arg_ptr, alignment, "");
                try llvm_args.append(fg.gpa, loaded);
            },
        }
    }

    const cc_info = llvm.toLlvmCallConv(fn_info.cc, target).?;

    {
        // Add argument attributes.
        it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, fn_info.param_types, .fromInterned(fn_info.return_type), ret_strat);
        var remaining_inreg_int = cc_info.inreg_int_params;
        var remaining_inreg_float = cc_info.inreg_float_params;
        while (try it.next()) |lowering| switch (lowering) {
            .byval => {
                const param_index = it.zig_index - 1;
                const param_ty = Type.fromInterned(fn_info.param_types[param_index]);
                if (!isByRef(param_ty, zcu)) {
                    try o.addByValParamAttrs(pt, &attributes, param_ty, param_index, fn_info, it.llvm_index - 1);
                }

                if (remaining_inreg_int > 0 and
                    (param_ty.isPtrAtRuntime(zcu) or
                        (param_ty.isAbiInt(zcu) and param_ty.abiSize(zcu) <= Type.usize.abiSize(zcu))))
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_int -= 1;
                }

                if (remaining_inreg_float > 0 and
                    param_ty.zigTypeTag(zcu) == .float)
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_float -= 1;
                }
            },
            .byref => {
                const param_index = it.zig_index - 1;
                const param_ty: Type = .fromInterned(fn_info.param_types[param_index]);
                try o.addByRefParamAttrs(&attributes, it.llvm_index - 1, it.byval_attr, param_ty);
            },
            .byref_mut => try attributes.addParamAttr(it.llvm_index - 1, .noundef, &o.builder),
            .float_array => {
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                try o.addFloatArrayParamAttrs(&attributes, it.llvm_index - 1, fn_info.cc, param_ty);
            },
            .multiple_llvm_types => try o.addInRegParamAttrs(&attributes, &it),
            // No attributes needed for these.
            .no_bits,
            .abi_sized_int,
            .i32_array,
            .i64_array,
            => continue,

            .slice => {
                assert(it.byval_attr == null);
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                const ptr_info = param_ty.ptrInfo(zcu);
                const llvm_arg_i = it.llvm_index - 2;

                if (math.cast(u5, it.zig_index - 1)) |i| {
                    if (@as(u1, @truncate(fn_info.noalias_bits >> i)) != 0) {
                        try attributes.addParamAttr(llvm_arg_i, .@"noalias", &o.builder);
                    }
                }
                if (param_ty.zigTypeTag(zcu) != .optional and
                    !ptr_info.flags.is_allowzero and
                    ptr_info.flags.address_space == .generic)
                {
                    try attributes.addParamAttr(llvm_arg_i, .nonnull, &o.builder);
                }
                if (ptr_info.flags.is_const) {
                    try attributes.addParamAttr(llvm_arg_i, .readonly, &o.builder);
                }
                const elem_align: Builder.Alignment.Lazy = switch (ptr_info.flags.alignment) {
                    else => |a| .wrap(a.toLlvm()),
                    .none => try o.lazyAbiAlignment(pt, .fromInterned(ptr_info.child)),
                };
                try attributes.addParamAttr(llvm_arg_i, .{ .@"align" = elem_align }, &o.builder);
            },
        };
    }

    const call = try fg.wip.call(
        switch (opts.modifier) {
            .auto, .never_inline => .normal,
            .never_tail => .notail,
            .always_tail => .musttail,
            .no_suspend, .always_inline, .compile_time => unreachable,
        },
        cc_info.llvm_cc,
        try attributes.finish(&o.builder),
        llvm_fn_ty,
        llvm_fn,
        llvm_args.items,
        "",
    );

    if (opts.is_unused) return .none;
    if (fn_info.return_type == .noreturn_type and opts.modifier != .always_tail) return .none;

    // Only `ret` can follow a `musttail` call, so `airRet` returns this value without a conversion.
    if (opts.modifier == .always_tail) return switch (ret_strat) {
        .void, .sret => .none,
        .by_val, .mem_cast => call,
    };

    // We exit this `switch` if we have a pointer to the return value.
    const ret_val_ptr: Builder.Value = switch (ret_strat) {
        .void => return .none,
        .by_val => return fg.fromAbiValue(call, return_type),

        .sret => sret_alloc.?,
        .mem_cast => |llvm_ret_ty| ret_val_ptr: {
            const alignment = return_type.abiAlignment(zcu).toLlvm();
            var members_buf: [2]codegen.FlattenedItem = undefined;
            if (resultMembers(&members_buf, fn_info.cc, return_type, zcu)) |members| {
                const ptr = try fg.buildZigAlloca(return_type, .none);
                for (members, 0..) |member, i| {
                    const member_ty = member.type.?;
                    const member_ptr = try fg.ptraddConst(ptr, member.offset);
                    const member_align = return_type.abiAlignment(zcu).offset(member.offset);
                    const member_val = try fg.wip.extractValue(call, &.{@intCast(i)}, "");
                    if (isByRef(member_ty, zcu)) {
                        _ = try fg.wip.store(.normal, member_val, member_ptr, member_align.toLlvm());
                    } else {
                        try fg.store(member_ptr, member_align, member_val, member_ty, .normal);
                    }
                }
                break :ret_val_ptr ptr;
            }
            // The type can have padding at the end that is not returned.
            const size = return_type.abiSize(zcu);
            const memory_ty = if (llvm_ret_ty.storeSize(&o.builder).fixed < size) try o.builder.arrayType(size, .i8) else llvm_ret_ty;
            const ptr = try fg.buildAlloca(memory_ty, alignment);
            _ = try fg.wip.store(.normal, call, ptr, alignment);
            break :ret_val_ptr ptr;
        },
    };
    if (isByRef(return_type, zcu)) {
        return ret_val_ptr;
    } else {
        return fg.loadForC(ret_val_ptr, .none, return_type);
    }
}

fn buildSimplePanic(fg: *FuncGen, panic_id: Zcu.SimplePanicId) Allocator.Error!void {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const panic_func = zcu.funcInfo(zcu.std_lang_decl_values.get(panic_id.toStdLangDecl()));
    const fn_info = zcu.typeToFunc(.fromInterned(panic_func.ty)).?;
    const llvm_panic_fn_ty = try o.lowerType(.fromInterned(panic_func.ty), .as_value);

    const llvm_panic_fn_ref = try o.lowerNavRef(panic_func.owner_nav);

    const has_err_trace = zcu.comp.config.any_error_tracing and fn_info.cc == .auto;
    if (has_err_trace) assert(fg.err_ret_trace != .none);
    _ = try fg.wip.callIntrinsicAssumeCold();
    _ = try fg.wip.call(
        .normal,
        llvm.toLlvmCallConvTag(fn_info.cc, target).?,
        .none,
        llvm_panic_fn_ty,
        llvm_panic_fn_ref.toValue(),
        if (has_err_trace) &.{fg.err_ret_trace} else &.{},
        "",
    );
    _ = try fg.wip.@"unreachable"();
}

fn airRet(self: *FuncGen, inst: Air.Inst.Index, safety: bool) Allocator.Error!void {
    const o = self.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;

    const ret_ty = self.typeOf(un_op);

    const fn_info = zcu.typeToFunc(Type.fromInterned(ip.getNav(self.nav_index).resolved.?.type)).?;

    const ret_strat = try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type));
    const val_is_undef = if (un_op.toInterned()) |i| Value.fromInterned(i).isUndef(zcu) else false;
    const ret_ty_align = ret_ty.abiAlignment(zcu);

    if (val_is_undef and safety and !self.needMemsetWorkaround(ret_ty.abiSize(zcu))) {
        const rp = switch (self.ret_ptr) {
            .none => try self.buildZigAlloca(ret_ty, .none),
            else => |rp| rp,
        };
        const len = try o.builder.intValue(try o.lowerType(.usize, .as_value), ret_ty.abiSize(zcu));
        _ = try self.wip.callMemSet(
            rp,
            ret_ty_align.toLlvm(),
            try o.builder.intValue(.i8, 0xaa),
            len,
            .normal,
            self.disable_intrinsics,
        );
        const owner_mod = self.ownerModule();
        if (owner_mod.valgrind) {
            try self.valgrindMarkUndef(rp, len);
        }
        switch (ret_strat) {
            .void => unreachable, // value is undef so return type cannot be OPV
            .sret => {
                // We just stored directly to `self.ret_ptr`.
                _ = try self.wip.retVoid();
            },
            .by_val => {
                const loaded = try self.load(rp, .none, ret_ty, .normal);
                _ = try self.wip.ret(try self.toAbiValue(loaded, ret_ty, try o.lowerAbiType(ret_ty, fn_info.cc, .result)));
            },
            .mem_cast => |llvm_abi_ret_ty| {
                _ = try self.wip.ret(try self.loadMemCast(fn_info.cc, ret_ty, llvm_abi_ret_ty, rp));
            },
        }
        return;
    }

    if (un_op.toIndex()) |operand_inst| {
        if (self.air.instructions.items(.tag)[@backingInt(operand_inst)] == .call_always_tail) {
            // The function types are the same, so this is already what we have to return.
            _ = switch (ret_strat) {
                .void, .sret => try self.wip.retVoid(),
                .by_val, .mem_cast => try self.wip.ret(try self.resolveInst(un_op)),
            };
            return;
        }
    }

    switch (ret_strat) {
        .void => _ = try self.wip.retVoid(),
        .sret => {
            const operand = try self.resolveInst(un_op);
            try self.storeForC(self.ret_ptr, .none, operand, ret_ty);
            _ = try self.wip.retVoid();
        },
        .by_val => {
            assert(!isByRef(ret_ty, zcu));
            const operand = try self.resolveInst(un_op);
            _ = try self.wip.ret(try self.toAbiValue(operand, ret_ty, try o.lowerAbiType(ret_ty, fn_info.cc, .result)));
        },
        .mem_cast => |llvm_ret_ty| {
            const operand = try self.resolveInst(un_op);
            const ptr: Builder.Value = if (!isByRef(ret_ty, zcu)) ptr: {
                const ptr = try self.buildZigAlloca(ret_ty, .none);
                try self.storeForC(ptr, .none, operand, ret_ty);
                break :ptr ptr;
            } else operand;
            _ = try self.wip.ret(try self.loadMemCast(fn_info.cc, ret_ty, llvm_ret_ty, ptr));
        },
    }
}

/// Loads a result for `FnReturnStrat.mem_cast`.
fn loadMemCast(
    fg: *FuncGen,
    cc: std.lang.CallingConvention,
    ret_ty: Type,
    llvm_ret_ty: Builder.Type,
    ptr: Builder.Value,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    var members_buf: [2]codegen.FlattenedItem = undefined;
    const members = resultMembers(&members_buf, cc, ret_ty, zcu) orelse {
        const alignment = ret_ty.abiAlignment(zcu).toLlvm();
        const size = ret_ty.abiSize(zcu);
        if (llvm_ret_ty.storeSize(&o.builder).fixed <= size) return fg.wip.load(.normal, llvm_ret_ty, ptr, alignment, "");
        // The registers are larger than the type. LLVM removes the stores to the memory at `ptr` if we load
        // more than that from it.
        const copy = try fg.buildAlloca(llvm_ret_ty, alignment);
        _ = try fg.wip.callMemCpy(
            copy,
            alignment,
            ptr,
            alignment,
            try o.builder.intValue(try o.lowerType(.usize, .as_value), size),
            .normal,
            fg.disable_intrinsics,
        );
        return fg.wip.load(.normal, llvm_ret_ty, copy, alignment, "");
    };
    var vals: [2]Builder.Value = undefined;
    for (members, vals[0..members.len]) |member, *val| {
        const member_ty = member.type.?;
        const member_ptr = try fg.ptraddConst(ptr, member.offset);
        const member_align = ret_ty.abiAlignment(zcu).offset(member.offset);
        val.* = if (isByRef(member_ty, zcu))
            try fg.wip.load(.normal, try lowerResultMember(fg.object, member_ty), member_ptr, member_align.toLlvm(), "")
        else
            try fg.load(member_ptr, member_align, member_ty, .normal);
    }
    return fg.wip.buildAggregate(llvm_ret_ty, vals[0..members.len], "");
}

fn airRetLoad(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    const o = self.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const ptr_ty = self.typeOf(un_op);
    const ret_ty = ptr_ty.childType(zcu);
    const fn_info = zcu.typeToFunc(.fromInterned(ip.getNav(self.nav_index).resolved.?.type)).?;
    const ptr = try self.resolveInst(un_op);
    switch (try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type))) {
        .void => _ = try self.wip.retVoid(),
        .sret => {
            assert(self.ret_ptr != .none);
            // The function body wrote the result directly to `self.ret_ptr`.
            try self.convertForC(self.ret_ptr, ret_ty);
            _ = try self.wip.retVoid();
        },
        .by_val => {
            assert(self.ret_ptr == .none);
            const loaded = try self.load(ptr, .none, ret_ty, .normal);
            _ = try self.wip.ret(try self.toAbiValue(loaded, ret_ty, try o.lowerAbiType(ret_ty, fn_info.cc, .result)));
        },
        .mem_cast => |llvm_abi_ret_ty| {
            assert(self.ret_ptr == .none);
            try self.convertForC(ptr, ret_ty);
            _ = try self.wip.ret(try self.loadMemCast(fn_info.cc, ret_ty, llvm_abi_ret_ty, ptr));
        },
    }
}

fn airCVaArg(self: *FuncGen, inst: Air.Inst.Index) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const list = try self.resolveInst(ty_op.operand);
    const arg_ty = ty_op.ty;

    const cc = target.cCallingConvention().?;
    const arg_size = arg_ty.abiSize(zcu);
    const is_aggregate = isAggregate(arg_ty, zcu);
    if (arg_ty.isVector(zcu) and !isBoolVector(arg_ty, zcu)) {
        const elem_ty = arg_ty.childType(zcu);
        const is_in_c = switch (elem_ty.bitSize(zcu)) {
            8, 16, 32, 64 => true,
            80 => elem_ty.isRuntimeFloat() and target.cpu.arch == .x86_64,
            128 => target.cpu.arch != .x86 or arg_ty.vectorLen(zcu) == 1,
            else => false,
        };
        if (!is_in_c) return self.failCVaArg(arg_ty);
    }
    if (target.cpu.arch.isAARCH64() and isBoolVector(arg_ty, zcu) and arg_size > 4 and arg_size <= 16 and
        isLegalArmVector(arg_ty, zcu)) return self.failCVaArg(arg_ty);

    switch (cc) {
        .aarch64_aapcs => return self.airCVaArgAapcsAarch64(list, arg_ty),
        .s390x_sysv => return self.airCVaArgS390x(list, arg_ty),
        .hexagon_sysv => return self.airCVaArgHexagon(list, arg_ty),
        .powerpc_sysv => return self.airCVaArgPowerpc(list, arg_ty),
        // LLVM reads a `c_int` as if it took less space than it does on x86_64 and sparc64, and an `f64` as if
        // it had more alignment than it has on x86.
        .x86_64_win, .x86_win, .x86_mingw, .sparc64_sysv => return self.loadVaArgSlot(list, arg_ty, try self.vaArgSlot(cc, arg_ty)),
        // LLVM reads everything that is not a float from the registers for integers.
        .x86_64_sysv, .x86_64_x32 => if (is_aggregate or arg_ty.isVector(zcu) or arg_size > 8 or
            (arg_ty.isRuntimeFloat() and target.cpu.has(.x86, .soft_float)))
        {
            return self.airCVaArgX86_64SysV(list, arg_ty);
        },
        else => {},
    }

    // The instruction `va_arg` of LLVM is only complete for small scalars.
    const is_scalar = !is_aggregate and !arg_ty.isVector(zcu) and !isByRef(arg_ty, zcu);
    const max_scalar_size: u64 = switch (cc) {
        .riscv32_ilp32 => 4,
        .mips64_n64, .mips64_n32, .powerpc64_elf, .powerpc64_elf_v2 => 8,
        .x86_sysv => if (arg_ty.isAbiInt(zcu)) 8 else 16,
        else => 16,
    };
    if (is_scalar and arg_size <= max_scalar_size) return self.wip.vaArg(list, try o.lowerType(arg_ty, .as_value), "");

    return self.loadVaArgSlot(list, arg_ty, try self.vaArgSlot(cc, arg_ty));
}

/// Whether a vector of 16 bytes is passed as it is.
fn hasX86VectorRegisters(vector_ty: Type, zcu: *const Zcu) bool {
    const cpu = &zcu.getTarget().cpu;
    const elem_ty = vector_ty.childType(zcu);
    const is_f32 = elem_ty.isRuntimeFloat() and elem_ty.floatBits(zcu.getTarget()) == 32;
    return !cpu.has(.x86, .soft_float) and cpu.has(.x86, if (is_f32) .sse else .sse2);
}

/// If clang does not convert such a vector to another type, LLVM passes each element on its own. Then
/// `va_arg` of clang does not work either.
fn isBoolVector(ty: Type, zcu: *const Zcu) bool {
    return ty.isVector(zcu) and ty.childType(zcu).toIntern() == .bool_type;
}

fn failCVaArg(self: *FuncGen, arg_ty: Type) TodoError {
    return self.todo("@cVaArg with the type '{f}'", .{arg_ty.fmt(self.object.zcu)});
}

/// How an argument is passed, if the list is a pointer to the next argument.
const VaArgSlot = struct {
    /// All arguments take a multiple of this, and are aligned to it.
    size: u64,
    /// An argument that is passed directly can have a larger alignment.
    alignment: InternPool.Alignment,
    /// An argument that is passed directly takes at least this.
    min_size: u64 = 0,
    /// The slot has a pointer to the argument.
    is_indirect: bool = false,
    /// If the argument is smaller than the slot, it is at the end on big-endian.
    is_right_adjusted: bool = false,
};

/// This is what clang calls `EmitVAArg`. For some types, clang does not read what it passes in a call.
/// Then we read what is passed, or fail if that is not simple.
fn vaArgSlot(self: *FuncGen, cc: std.lang.CallingConvention, arg_ty: Type) TodoError!VaArgSlot {
    const zcu = self.object.zcu;
    const target = zcu.getTarget();
    const size = arg_ty.abiSize(zcu);
    const alignment = arg_ty.abiAlignment(zcu);
    const is_vector = arg_ty.isVector(zcu);
    const is_float_vector = is_vector and arg_ty.childType(zcu).isRuntimeFloat();
    const is_bool_vector = isBoolVector(arg_ty, zcu);
    if (is_float_vector and arg_ty.childType(zcu).floatBits(target) == 16) switch (target.cpu.arch) {
        .x86, .x86_64 => if (size == 2) return self.failCVaArg(arg_ty),
        // C has no such vectors, and LLVM passes them in different ways.
        .mips, .mipsel, .mips64, .mips64el, .powerpc64, .powerpc64le => if (size > 8) return self.failCVaArg(arg_ty),
        else => {},
    };
    switch (cc) {
        .aarch64_aapcs_darwin => return .{
            .size = 8,
            .alignment = alignment,
            .is_indirect = aarch64_c_abi.classifyType(arg_ty, zcu) == .memory,
        },
        .aarch64_aapcs_win => {
            // These are passed in registers for vectors, which are not in the list.
            if (is_vector and size > 4 and size <= 16) return self.failCVaArg(arg_ty);
            return .{
                .size = 8,
                .alignment = alignment.min(.@"16"),
                .is_indirect = aarch64_c_abi.classifyTypeForIntRegisters(arg_ty, zcu) == .memory,
            };
        },
        .arm_aapcs, .arm_aapcs_vfp => {
            // On Android, clang passes each element of these on its own.
            if (is_vector and target.abi.isAndroid() and arg_ty.vectorLen(zcu) > 1 and
                (size <= 4 or arg_ty.vectorLen(zcu) == 3)) return self.failCVaArg(arg_ty);
            const is_legal = !is_vector or isLegalArmVector(arg_ty, zcu);
            if (is_vector and is_legal and size > 4) {
                if (is_bool_vector) return self.failCVaArg(arg_ty);
                const elem_size = arg_ty.childType(zcu).abiSize(zcu);
                if (cc == .arm_aapcs_vfp and target.cpu.has(.arm, .neon)) {
                    // In the registers, the elements have the opposite order.
                    if (target.cpu.arch.endian() == .big and elem_size < 8 and size <= 16) return self.failCVaArg(arg_ty);
                } else {
                    // Each element is passed on its own.
                    if (elem_size < 4 and !is_float_vector) return self.failCVaArg(arg_ty);
                }
            }
            return .{ .size = 4, .alignment = alignment.min(.@"8"), .is_indirect = !is_legal and size > 16 };
        },
        .loongarch32_ilp32, .loongarch64_lp64, .riscv32_ilp32, .riscv64_lp64 => {
            const register_size = Type.ptrAbiSize(target);
            const is_rv32e = target.cpu.arch.isRiscv32() and target.cpu.has(.riscv, .e);
            return .{
                .size = register_size,
                .alignment = if (is_rv32e) .@"4" else alignment,
                .is_indirect = size > 2 * register_size,
            };
        },
        .sparc64_sysv => {
            // LLVM passes each element on its own, and an `f32` in a register for floats.
            if (is_vector and size <= 16 and (arg_ty.vectorLen(zcu) > 1 or is_bool_vector or (is_float_vector and size == 4)))
                return self.failCVaArg(arg_ty);
            return .{
                .size = 8,
                .alignment = alignment,
                .is_indirect = size > 16,
                .is_right_adjusted = !isAggregate(arg_ty, zcu),
            };
        },
        .mips_o32 => return .{ .size = 4, .alignment = alignment.min(.@"8") },
        .mips64_n64, .mips64_n32 => return .{ .size = 8, .alignment = if (arg_ty.isAbiInt(zcu)) .@"8" else alignment.min(.@"16") },
        .powerpc64_elf, .powerpc64_elf_v2 => |_, abi| {
            if (abi == .powerpc64_elf and isAggregate(arg_ty, zcu)) return self.failCVaArg(arg_ty); // see `ParamTypeIterator`
            // Without registers for these vectors, each element is passed on its own.
            if (is_vector and size == 16 and (is_bool_vector or
                !target.cpu.has(.powerpc, if (arg_ty.childType(zcu).bitSize(zcu) >= 64) .vsx else .altivec))) return self.failCVaArg(arg_ty);
            const is_float_array = if (try powerpc64FloatArray(self.object, arg_ty)) |_|
                codegen.homogeneousFloats(arg_ty, zcu).?.ty.floatBits(target) <= 64
            else
                false;
            return .{
                .size = 8,
                .alignment = if (arg_ty.isAbiInt(zcu) or is_float_array) .@"8" else alignment.min(.@"16"),
                .is_indirect = is_vector and size > 16,
                .is_right_adjusted = true,
            };
        },
        .wasm_mvp => {
            // The caller does not align the list to more than 16 bytes.
            if (is_vector and size > 16) return self.failCVaArg(arg_ty);
            return .{
                .size = 4,
                .alignment = alignment,
                .is_indirect = wasm_c_abi.classifyTypeForLlvm(arg_ty, zcu) == .indirect,
            };
        },
        .x86_64_win => {
            const has_elements = is_vector and arg_ty.vectorLen(zcu) > 1;
            // Other vectors are split.
            if (has_elements and x86_64_abi.classifyWindows(arg_ty, zcu, target, .arg) != .memory) return self.failCVaArg(arg_ty);
            return .{
                .size = 8,
                .alignment = .@"8",
                .is_indirect = has_elements or size > 8 or !std.math.isPowerOfTwo(size),
            };
        },
        .x86_sysv, .x86_win, .x86_mingw => {
            // Clang passes the first ones in registers for vectors.
            if (is_vector and cc == .x86_win) return self.failCVaArg(arg_ty);
            if (!is_vector or arg_ty.vectorLen(zcu) == 1 or (arg_ty.bitSize(zcu) == 64 and !is_float_vector)) {
                const is_f128 = arg_ty.isRuntimeFloat() and arg_ty.floatBits(target) == 128;
                // With soft float, it is passed like a struct.
                return .{ .size = 4, .alignment = if (is_f128 and !isByRef(arg_ty, zcu)) .@"16" else .@"4" };
            }
            // Without registers for vectors, each element is passed on its own.
            if (is_bool_vector or !hasX86VectorRegisters(arg_ty, zcu)) return self.failCVaArg(arg_ty);
            // Clang expects something else for vectors that are smaller or larger than the registers.
            const max_alignment: InternPool.Alignment = if (target.cpu.has(.x86, .avx512f)) .@"64" else if (target.cpu.has(.x86, .avx)) .@"32" else .@"16";
            // This is also the case for these.
            if (!std.math.isPowerOfTwo(arg_ty.vectorLen(zcu)) and
                (alignment.compareStrict(.gt, max_alignment) or (size <= 8 and !is_float_vector))) return self.failCVaArg(arg_ty);
            return .{ .size = 4, .alignment = alignment.min(max_alignment).max(.@"16"), .min_size = 16 };
        },
        else => return self.failCVaArg(arg_ty),
    }
}

/// Returns the address of the next argument, and moves `list` to the one after it.
fn nextVaArgSlot(self: *FuncGen, list: Builder.Value, size: u64, slot: VaArgSlot) Allocator.Error!Builder.Value {
    const o = self.object;
    const target = o.zcu.getTarget();
    const ptr_align = Type.ptrAbiAlignment(target).toLlvm();
    var ptr = try self.wip.load(.normal, .ptr, list, ptr_align, "");
    const alignment = (if (slot.is_indirect) Type.ptrAbiAlignment(target) else slot.alignment).toByteUnits().?;
    if (alignment > slot.size) {
        const usize_ty = try o.lowerType(.usize, .as_value);
        const end = try self.wip.cast(.ptrtoint, try self.ptraddConst(ptr, alignment - 1), usize_ty, "");
        const mask = try o.builder.intValue(usize_ty, -@as(i64, @intCast(alignment)));
        ptr = try self.wip.cast(.inttoptr, try self.wip.bin(.@"and", end, mask, ""), .ptr, "");
    }
    const next = try self.ptraddConst(ptr, std.mem.alignForward(u64, @max(size, slot.min_size), slot.size));
    _ = try self.wip.store(.normal, next, list, ptr_align);
    if (slot.is_right_adjusted and size < slot.size and target.cpu.arch.endian() == .big) {
        return self.ptraddConst(ptr, slot.size - size);
    }
    return ptr;
}

fn loadVaArgSlot(self: *FuncGen, list: Builder.Value, arg_ty: Type, slot: VaArgSlot) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const target = zcu.getTarget();
    if (slot.is_indirect) {
        const ptr = try self.nextVaArgSlot(list, Type.ptrAbiSize(target), slot);
        const arg_ptr = try self.wip.load(.normal, .ptr, ptr, Type.ptrAbiAlignment(target).toLlvm(), "");
        return self.loadForC(arg_ptr, .none, arg_ty);
    }
    const ptr = try self.nextVaArgSlot(list, arg_ty.abiSize(zcu), slot);
    const alignment = slot.alignment.max(.fromByteUnits(slot.size));
    return self.loadForC(ptr, arg_ty.abiAlignment(zcu).min(alignment), arg_ty);
}

/// Types that are passed in up to two registers, or in memory.
fn airCVaArgX86_64SysV(self: *FuncGen, list: Builder.Value, arg_ty: Type) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const arg_size = arg_ty.abiSize(zcu);
    const ptr_size = Type.ptrAbiSize(target);
    const ptr_align = Type.ptrAbiAlignment(target).toLlvm();

    // The fields of `std.lang.VaListX86_64`.
    const gp_offset_ptr = list;
    const fp_offset_ptr = try self.ptraddConst(list, 4);
    const overflow_arg_area_ptr = try self.ptraddConst(list, 8);
    const reg_save_area_ptr = try self.ptraddConst(list, 8 + ptr_size);
    const memory_slot: VaArgSlot = .{ .size = 8, .alignment = arg_ty.abiAlignment(zcu) };

    var soft_float_registers = try X86_64SoftFloatRegisters.init(o, arg_ty, .arg);
    const classes = if (soft_float_registers != null and soft_float_registers.?.len == 0)
        x86_64_abi.Class.stack
    else
        x86_64_abi.classifySystemV(arg_ty, zcu, target, .arg);
    var gp_count: u32 = 0;
    var fp_count: u32 = 0;
    // As a variadic argument, a larger vector is never passed in a register.
    if (classes[0] == .integer_per_element) return self.failCVaArg(arg_ty);
    const in_memory = arg_ty.isVector(zcu) and arg_size > 16 or for (classes) |class| switch (class) {
        .integer => gp_count += 1,
        .sse, .float, .float_combine => fp_count += 1,
        .sseup, .none => {},
        .memory, .x87, .x87up => break true,
        else => unreachable,
    } else false;
    if (in_memory) return self.loadVaArgSlot(overflow_arg_area_ptr, arg_ty, memory_slot);
    if (soft_float_registers) |registers| if (registers.used.fpr > 0) {
        // Clang counts the registers for floats, so we have to do it too. LLVM counts the ones that it uses.
        gp_count = 0;
        fp_count = registers.used.fpr;
    } else {
        soft_float_registers = null;
    };
    // Without registers for vectors, each element is passed on its own.
    if (fp_count > 0 and arg_ty.isVector(zcu) and !hasX86VectorRegisters(arg_ty, zcu)) return self.failCVaArg(arg_ty);

    const gp_offset = try self.wip.load(.normal, .i32, gp_offset_ptr, .fromByteUnits(4), "");
    const fp_offset = try self.wip.load(.normal, .i32, fp_offset_ptr, .fromByteUnits(4), "");
    const new_gp_offset = try self.wip.bin(.add, gp_offset, try o.builder.intValue(.i32, 8 * gp_count), "");
    const new_fp_offset = try self.wip.bin(.add, fp_offset, try o.builder.intValue(.i32, 16 * fp_count), "");
    const gp_fits = try self.wip.icmp(.ule, new_gp_offset, try o.builder.intValue(.i32, 6 * 8), "");
    const fp_fits = try self.wip.icmp(.ule, new_fp_offset, try o.builder.intValue(.i32, 6 * 8 + 8 * 16), "");
    const fits = if (soft_float_registers != null and arg_ty.isRuntimeFloat())
        Builder.Value.true // Clang does not put a scalar in memory, but LLVM can do it.
    else if (gp_count == 0) fp_fits else if (fp_count == 0) gp_fits else try self.wip.bin(.@"and", gp_fits, fp_fits, "");

    const registers_block = try self.wip.block(1, "VaArgRegisters");
    const memory_block = try self.wip.block(1, "VaArgMemory");
    const done_block = try self.wip.block(2, "VaArgDone");
    _ = try self.wip.brCond(fits, registers_block, memory_block, .none);

    self.wip.cursor = .{ .block = registers_block };
    const reg_save_area = try self.wip.load(.normal, .ptr, reg_save_area_ptr, ptr_align, "");
    const gp_ptr = try self.wip.gep(.inbounds, .i8, reg_save_area, &.{gp_offset}, "");
    const fp_ptr = try self.wip.gep(.inbounds, .i8, reg_save_area, &.{fp_offset}, "");
    const registers_ptr = try self.buildAlloca(
        try o.builder.arrayType(@divCeil(@max(arg_size, 16), 8), .i64),
        arg_ty.abiAlignment(zcu).max(.@"16").toLlvm(),
    );
    var gp_index: u64 = 0;
    var fp_index: u64 = 0;
    if (soft_float_registers) |registers| {
        for (registers.types[0..registers.len], registers.offsets[0..registers.len]) |llvm_ty, offset| {
            const val = try self.wip.vaArg(list, llvm_ty, "");
            _ = try self.wip.store(.normal, val, try self.ptraddConst(registers_ptr, offset), .fromByteUnits(4));
        }
    } else for (classes, 0..) |class, i| {
        const src_ptr = switch (class) {
            .integer => src_ptr: {
                defer gp_index += 1;
                break :src_ptr try self.ptraddConst(gp_ptr, 8 * gp_index);
            },
            .sse, .float, .float_combine => src_ptr: {
                defer fp_index += 1;
                break :src_ptr try self.ptraddConst(fp_ptr, 16 * fp_index);
            },
            .sseup => try self.ptraddConst(fp_ptr, 16 * (fp_index - 1) + 8),
            .none => continue,
            else => unreachable,
        };
        const eightbyte = try self.wip.load(.normal, .i64, src_ptr, .fromByteUnits(8), "");
        _ = try self.wip.store(.normal, eightbyte, try self.ptraddConst(registers_ptr, 8 * i), .fromByteUnits(8));
    }
    if (gp_count > 0) _ = try self.wip.store(.normal, new_gp_offset, gp_offset_ptr, .fromByteUnits(4));
    if (fp_count > 0) _ = try self.wip.store(.normal, new_fp_offset, fp_offset_ptr, .fromByteUnits(4));
    _ = try self.wip.br(done_block);

    self.wip.cursor = .{ .block = memory_block };
    const memory_ptr = try self.nextVaArgSlot(overflow_arg_area_ptr, arg_size, memory_slot);
    _ = try self.wip.br(done_block);

    self.wip.cursor = .{ .block = done_block };
    const arg_ptr = try self.wip.phi(.ptr, "");
    arg_ptr.finish(&.{ registers_ptr, memory_ptr }, &.{ registers_block, memory_block }, &self.wip);
    return self.load(arg_ptr.toValue(), .none, arg_ty, .normal);
}

fn airCVaArgPowerpc(self: *FuncGen, list: Builder.Value, arg_ty: Type) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const is_indirect = isAggregate(arg_ty, zcu);
    // LLVM passes each element of a vector on its own.
    const is_split = arg_ty.isVector(zcu) and arg_ty.vectorLen(zcu) > 1;
    const size = if (is_indirect) 4 else arg_ty.abiSize(zcu);
    if (is_split or size > 8 or (!is_indirect and isByRef(arg_ty, zcu))) return self.failCVaArg(arg_ty);
    const float_bits: u16 = if (is_indirect or !arg_ty.scalarType(zcu).isRuntimeFloat() or target.abi.float() == .soft)
        0
    else
        arg_ty.scalarType(zcu).floatBits(target);

    // The fields of `std.lang.VaListPowerPc`.
    const is_fpr = float_bits >= 32;
    const count_ptr = try self.ptraddConst(list, @intFromBool(is_fpr));
    const overflow_arg_area_ptr = try self.ptraddConst(list, 4);
    const reg_save_area_ptr = try self.ptraddConst(list, 8);

    const is_pair = !is_fpr and size > 4;
    var count = try self.wip.load(.normal, .i8, count_ptr, .fromByteUnits(1), "");
    if (is_pair) {
        // The first register has an odd number.
        count = try self.wip.bin(.add, count, try o.builder.intValue(.i8, 1), "");
        count = try self.wip.bin(.@"and", count, try o.builder.intValue(.i8, 0xfe), "");
    }
    const max_count = try o.builder.intValue(.i8, 8);
    const fits = try self.wip.icmp(.ult, count, max_count, "");

    const registers_block = try self.wip.block(1, "VaArgRegisters");
    const memory_block = try self.wip.block(1, "VaArgMemory");
    const done_block = try self.wip.block(2, "VaArgDone");
    _ = try self.wip.brCond(fits, registers_block, memory_block, .none);

    self.wip.cursor = .{ .block = registers_block };
    const reg_save_area = try self.wip.load(.normal, .ptr, reg_save_area_ptr, .fromByteUnits(4), "");
    const index = try self.wip.cast(.zext, count, .i32, "");
    var registers_ptr = if (is_fpr)
        try self.ptraddScaled(try self.ptraddConst(reg_save_area, 8 * 4), index, 8)
    else
        try self.ptraddScaled(reg_save_area, index, 4);
    const new_count = try self.wip.bin(.add, count, try o.builder.intValue(.i8, 1 + @as(u8, @intFromBool(is_pair))), "");
    _ = try self.wip.store(.normal, new_count, count_ptr, .fromByteUnits(1));
    if (float_bits == 32) {
        // The registers have an `f64`.
        const double = try self.wip.load(.normal, .double, registers_ptr, .fromByteUnits(8), "");
        registers_ptr = try self.buildAlloca(.float, .fromByteUnits(4));
        _ = try self.wip.store(.normal, try self.wip.cast(.fptrunc, double, .float, ""), registers_ptr, .fromByteUnits(4));
    } else if (size < 4 and target.cpu.arch.endian() == .big) {
        registers_ptr = try self.ptraddConst(registers_ptr, 4 - size);
    }
    _ = try self.wip.br(done_block);

    self.wip.cursor = .{ .block = memory_block };
    _ = try self.wip.store(.normal, max_count, count_ptr, .fromByteUnits(1));
    const memory_ptr = try self.nextVaArgSlot(overflow_arg_area_ptr, size, .{
        .size = 4,
        .alignment = if (size > 4) .@"8" else .@"4",
        .is_right_adjusted = true,
    });
    _ = try self.wip.br(done_block);

    self.wip.cursor = .{ .block = done_block };
    const ptr = try self.wip.phi(.ptr, "");
    ptr.finish(&.{ registers_ptr, memory_ptr }, &.{ registers_block, memory_block }, &self.wip);
    if (is_indirect) {
        const arg_ptr = try self.wip.load(.normal, .ptr, ptr.toValue(), .fromByteUnits(4), "");
        return self.load(arg_ptr, .none, arg_ty, .normal);
    }
    return self.load(ptr.toValue(), arg_ty.abiAlignment(zcu).min(.@"4"), arg_ty, .normal);
}

fn airCVaArgHexagon(self: *FuncGen, list: Builder.Value, arg_ty: Type) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const size = arg_ty.abiSize(zcu);
    const is_scalar = !isAggregate(arg_ty, zcu) and !arg_ty.isVector(zcu);
    if (!zcu.getTarget().abi.isMusl()) {
        // This is another ABI, with a list that is a pointer.
        const is_simple = is_scalar or (isSingleElementVector(arg_ty, zcu) and size >= 4);
        if (!is_simple or isByRef(arg_ty, zcu)) return self.failCVaArg(arg_ty);
        return self.wip.vaArg(list, try o.lowerType(arg_ty, .as_value), "");
    }
    const overflow_area_ptr = try self.ptraddConst(list, 8);
    if (arg_ty.isVector(zcu)) {
        // These are not passed as they are in memory.
        const elem_ty = arg_ty.childType(zcu);
        const len = arg_ty.vectorLen(zcu);
        if (len > 1 and (size < 4 or isBoolVector(arg_ty, zcu) or
            (elem_ty.isRuntimeFloat() and elem_ty.abiSize(zcu) < 8) or
            (size > 8 and !std.math.isPowerOfTwo(len)))) return self.failCVaArg(arg_ty);
    } else if (size > 8 and !arg_ty.isAbiInt(zcu)) {
        // Clang passes these without padding, but expects it.
        if (size % 4 != 0) return self.failCVaArg(arg_ty);
        return self.loadVaArgSlot(overflow_area_ptr, arg_ty, .{ .size = 4, .alignment = arg_ty.abiAlignment(zcu) });
    }

    // Larger vectors and integers are passed in parts.
    const part_ty: Builder.Type, const part_size: u64 = if (size <= 4) .{ .i32, 4 } else .{ .i64, 8 };
    const part_align: Builder.Alignment = .fromByteUnits(part_size);
    const parts_len = @divCeil(size, part_size);
    const parts_ptr = try self.buildAlloca(
        try o.builder.arrayType(parts_len, part_ty),
        arg_ty.abiAlignment(zcu).toLlvm().max(part_align),
    );
    for (0..@intCast(parts_len)) |i| {
        const ptr = try self.nextVaArgHexagon(list, part_size);
        const part = try self.wip.load(.normal, part_ty, ptr, part_align, "");
        _ = try self.wip.store(.normal, part, try self.ptraddConst(parts_ptr, i * part_size), part_align);
    }
    return self.load(parts_ptr, .none, arg_ty, .normal);
}

/// Returns the address of the next argument with 4 or 8 bytes.
fn nextVaArgHexagon(self: *FuncGen, list: Builder.Value, size: u64) Allocator.Error!Builder.Value {
    // The fields of `std.lang.VaListHexagon`.
    const current_saved_reg_area_ptr = list;
    const saved_reg_area_end_ptr = try self.ptraddConst(list, 4);
    const overflow_area_ptr = try self.ptraddConst(list, 8);
    const slot: VaArgSlot = .{ .size = 4, .alignment = .fromByteUnits(size) };

    const register_ptr = try self.nextVaArgSlot(current_saved_reg_area_ptr, size, slot);
    const next_ptr = try self.ptraddConst(register_ptr, size);
    const end_ptr = try self.wip.load(.normal, .ptr, saved_reg_area_end_ptr, .fromByteUnits(4), "");
    const fits = try self.wip.icmp(.ule, next_ptr, end_ptr, "");
    const start_block = self.wip.cursor.block;

    const memory_block = try self.wip.block(1, "VaArgMemory");
    const done_block = try self.wip.block(2, "VaArgDone");
    _ = try self.wip.brCond(fits, done_block, memory_block, .none);

    self.wip.cursor = .{ .block = memory_block };
    const memory_ptr = try self.nextVaArgSlot(overflow_area_ptr, size, slot);
    _ = try self.wip.br(done_block);

    self.wip.cursor = .{ .block = done_block };
    const ptr = try self.wip.phi(.ptr, "");
    ptr.finish(&.{ register_ptr, memory_ptr }, &.{ start_block, memory_block }, &self.wip);
    return ptr.toValue();
}

/// AAPCS64 SysV (non-Darwin, non-Windows; little- and big-endian aarch64).
/// LLVM asserts on the `va_arg` IR instruction for this target ("automatic
/// va_arg instruction only works on Darwin" — AArch64ISelLowering.cpp). Lower
/// manually, mirroring clang's `EmitAAPCSVAArg`. See ziglang/zig#14096,
/// ctaggart/zig#251, ctaggart/zig#281, ctaggart/zig#282.
fn airCVaArgAapcsAarch64(
    self: *FuncGen,
    list: Builder.Value,
    arg_ty: Type,
) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const class = aarch64_c_abi.classifyType(arg_ty, zcu);
    const tag = arg_ty.zigTypeTag(zcu);
    const is_small_vector = intTypeOfSmallVector(target.cCallingConvention().?, arg_ty, zcu) != null;
    const arg_size = if (is_small_vector) 4 else arg_ty.abiSize(zcu);
    const arg_align_bytes: u64 = arg_ty.abiAlignment(zcu).toByteUnits() orelse 1;
    const is_hard_float = target.abi.float() == .hard;
    const is_be = target.cpu.arch == .aarch64_be;

    const is_aggregate = switch (tag) {
        .@"struct", .@"union", .array => true,
        else => false,
    };

    var is_fpr = false;
    var is_indirect = false;
    var is_hfa = false;
    var num_regs: u32 = 1;
    var hfa_base_ty: ?Type = null;
    switch (class) {
        .memory => is_indirect = true,
        .byval => switch (tag) {
            .float, .vector => {
                if (!is_hard_float) return self.todo(
                    "aarch64 AAPCS @cVaArg soft-float float/vector (see ctaggart/zig#282); got type '{f}'",
                    .{arg_ty.fmt(zcu)},
                );
                is_fpr = !is_small_vector;
            },
            .int, .@"enum", .bool, .error_set => {
                if (arg_size > 16) return self.todo(
                    "aarch64 AAPCS @cVaArg integer > 16 bytes (see ctaggart/zig#282); got type '{f}'",
                    .{arg_ty.fmt(zcu)},
                );
            },
            .pointer, .optional => {},
            else => return self.todo(
                "aarch64 AAPCS @cVaArg unsupported scalar type '{f}' (see ctaggart/zig#282)",
                .{arg_ty.fmt(zcu)},
            ),
        },
        .integer => {}, // composite <= 8B, 1 GP slot
        .double_integer => {}, // composite <= 16B, 2 GP slots
        .float_array => |n| {
            if (!is_hard_float) return self.todo(
                "aarch64 AAPCS @cVaArg soft-float HFA (see ctaggart/zig#282); got type '{f}'",
                .{arg_ty.fmt(zcu)},
            );
            // In memory, a call does not pass the padding, and never aligns to more than 16 bytes. `va_arg` of
            // clang expects both.
            const floats = codegen.homogeneousFloats(arg_ty, zcu).?;
            if (arg_align_bytes > 16 or floats.count * floats.ty.abiSize(zcu) != arg_size) return self.failCVaArg(arg_ty);
            is_fpr = true;
            is_hfa = true;
            num_regs = n;
            if (n > 1) hfa_base_ty = floats.ty;
        },
    }

    const ptr_align: Builder.Alignment = comptime .fromByteUnits(8);
    const i32_align: Builder.Alignment = comptime .fromByteUnits(4);

    // reg_size = bytes consumed in the register save area.
    const reg_size_bytes: i32 = if (is_indirect) 8 else if (is_fpr) @intCast(16 * num_regs) else blk: {
        const s: i32 = @intCast(arg_size);
        break :blk (s + 7) & ~@as(i32, 7);
    };

    // Struct field offsets in VaListAarch64 and slot size for BE adjust.
    const reg_offs_struct_off: i32 = if (is_fpr) 28 else 24;
    const reg_top_struct_off: i32 = if (is_fpr) 16 else 8;
    const slot_size_bytes: i32 = if (is_fpr) 16 else 8;

    // Load reg_offs (gr_offs or vr_offs).
    const reg_offs_ptr = try self.wip.gep(
        .inbounds,
        .i8,
        list,
        &.{try o.builder.intValue(.i32, reg_offs_struct_off)},
        "vaarg.reg_offs_ptr",
    );
    const reg_offs = try self.wip.load(.normal, .i32, reg_offs_ptr, i32_align, "vaarg.reg_offs");
    const zero_i32 = try o.builder.intValue(.i32, 0);
    // using_stack = reg_offs >= 0. Short-circuit straight to OnStack in
    // that case to avoid overflowing reg_offs (matches clang's guard).
    const using_stack = try self.wip.icmp(.sge, reg_offs, zero_i32, "vaarg.using_stack");

    const maybe_reg_block = try self.wip.block(1, "VaArgMaybeReg");
    const in_reg_block = try self.wip.block(1, "VaArgInReg");
    const on_stack_block = try self.wip.block(2, "VaArgOnStack");
    const done_block = try self.wip.block(2, "VaArgDone");

    _ = try self.wip.brCond(using_stack, on_stack_block, maybe_reg_block, .none);

    // ------ maybe_reg: align reg_offs, advance by reg_size, test inregs
    self.wip.cursor = .{ .block = maybe_reg_block };
    var aligned_reg_offs = reg_offs;
    if (!is_fpr and !is_indirect and arg_align_bytes > 8) {
        const align_m1 = try o.builder.intValue(.i32, @as(i32, @intCast(arg_align_bytes)) - 1);
        const neg_align = try o.builder.intValue(.i32, -@as(i32, @intCast(arg_align_bytes)));
        const added = try self.wip.bin(.add, reg_offs, align_m1, "vaarg.align_off");
        aligned_reg_offs = try self.wip.bin(.@"and", added, neg_align, "vaarg.aligned_off");
    }
    const reg_size_v = try o.builder.intValue(.i32, reg_size_bytes);
    const new_reg_offs = try self.wip.bin(.add, aligned_reg_offs, reg_size_v, "vaarg.new_reg_offs");
    _ = try self.wip.store(.normal, new_reg_offs, reg_offs_ptr, i32_align);
    const in_regs = try self.wip.icmp(.sle, new_reg_offs, zero_i32, "vaarg.in_regs");
    _ = try self.wip.brCond(in_regs, in_reg_block, on_stack_block, .none);

    // ------ in_reg: base_addr = reg_top + aligned_reg_offs
    self.wip.cursor = .{ .block = in_reg_block };
    const reg_top_ptr = try self.wip.gep(
        .inbounds,
        .i8,
        list,
        &.{try o.builder.intValue(.i32, reg_top_struct_off)},
        "vaarg.reg_top_ptr",
    );
    const reg_top = try self.wip.load(.normal, .ptr, reg_top_ptr, ptr_align, "vaarg.reg_top");
    const off_i64 = try self.wip.cast(.sext, aligned_reg_offs, .i64, "vaarg.off64");
    const reg_base_addr = try self.wip.gep(.inbounds, .i8, reg_top, &.{off_i64}, "vaarg.reg_base");

    var reg_addr = reg_base_addr;
    if (hfa_base_ty) |base_ty| {
        // HFA N>1: elements are stored 16 B apart in the save area (each
        // occupies one q-register); load each into a contiguous temp.
        const base_llvm_ty = try o.lowerType(base_ty, .as_value);
        const base_size_bytes: u64 = base_ty.abiSize(zcu);
        const base_align_bytes: u64 = base_ty.abiAlignment(zcu).toByteUnits() orelse 1;
        const agg_align_bytes = @max(arg_align_bytes, base_align_bytes);
        const agg_align: Builder.Alignment = .fromByteUnits(agg_align_bytes);
        const be_off: i32 = if (is_be and base_size_bytes < 16) @intCast(16 - base_size_bytes) else 0;

        const tmp = try self.buildAlloca(try o.lowerType(arg_ty, .in_memory), agg_align);
        var i: u32 = 0;
        while (i < num_regs) : (i += 1) {
            const src_off: i32 = @intCast(16 * i + @as(u32, @intCast(be_off)));
            const src_addr = try self.wip.gep(
                .inbounds,
                .i8,
                reg_base_addr,
                &.{try o.builder.intValue(.i64, src_off)},
                "vaarg.hfa_src",
            );
            const elem = try self.wip.load(.normal, base_llvm_ty, src_addr, .fromByteUnits(@max(base_align_bytes, 1)), "vaarg.hfa_elem");
            const dst_addr = try self.wip.gep(
                .inbounds,
                .i8,
                tmp,
                &.{try o.builder.intValue(.i64, @as(i32, @intCast(i * base_size_bytes)))},
                "vaarg.hfa_dst",
            );
            _ = try self.wip.store(.normal, elem, dst_addr, .fromByteUnits(@max(base_align_bytes, 1)));
        }
        reg_addr = tmp;
    } else if (is_be and !is_indirect and arg_size < slot_size_bytes and
        (!is_aggregate or is_hfa))
    {
        const delta: i32 = @intCast(@as(i64, @intCast(slot_size_bytes)) - @as(i64, @intCast(arg_size)));
        reg_addr = try self.wip.gep(
            .inbounds,
            .i8,
            reg_base_addr,
            &.{try o.builder.intValue(.i64, delta)},
            "vaarg.reg_be",
        );
    }
    _ = try self.wip.br(done_block);
    const in_reg_exit_block = self.wip.cursor.block;

    // ------ on_stack: realign stack, advance by stack_size, BE-adjust
    self.wip.cursor = .{ .block = on_stack_block };
    const stack_ptr = try self.wip.load(.normal, .ptr, list, ptr_align, "vaarg.stack");
    var aligned_stack = stack_ptr;
    if (!is_indirect and arg_align_bytes > 8) {
        const as_int = try self.wip.cast(.ptrtoint, stack_ptr, .i64, "vaarg.stack_i");
        const align_m1 = try o.builder.intValue(.i64, @as(i64, @intCast(arg_align_bytes - 1)));
        const neg_align = try o.builder.intValue(.i64, -@as(i64, @intCast(arg_align_bytes)));
        const added = try self.wip.bin(.add, as_int, align_m1, "vaarg.stack_add");
        const anded = try self.wip.bin(.@"and", added, neg_align, "vaarg.stack_aligned_i");
        aligned_stack = try self.wip.cast(.inttoptr, anded, .ptr, "vaarg.stack_aligned");
    }
    const stack_size_bytes: i32 = if (is_indirect) 8 else blk: {
        const s: i32 = @intCast(arg_size);
        break :blk (s + 7) & ~@as(i32, 7);
    };
    const stack_adv = try o.builder.intValue(.i64, stack_size_bytes);
    const new_stack = try self.wip.gep(.inbounds, .i8, aligned_stack, &.{stack_adv}, "vaarg.new_stack");
    _ = try self.wip.store(.normal, new_stack, list, ptr_align);
    var stack_addr = aligned_stack;
    if (is_be and !is_aggregate and arg_size < 8 and !is_indirect) {
        const delta: i32 = @intCast(8 - arg_size);
        stack_addr = try self.wip.gep(
            .inbounds,
            .i8,
            aligned_stack,
            &.{try o.builder.intValue(.i64, delta)},
            "vaarg.stack_be",
        );
    }
    _ = try self.wip.br(done_block);
    const on_stack_exit_block = self.wip.cursor.block;

    // ------ done: phi and final load
    self.wip.cursor = .{ .block = done_block };
    const addr_phi = try self.wip.phi(.ptr, "vaarg.addr");
    addr_phi.finish(
        &.{ reg_addr, stack_addr },
        &.{ in_reg_exit_block, on_stack_exit_block },
        &self.wip,
    );
    if (is_indirect) {
        const arg_ptr = try self.wip.load(.normal, .ptr, addr_phi.toValue(), ptr_align, "vaarg.indirect_ptr");
        return self.loadForC(arg_ptr, .none, arg_ty);
    }
    return self.loadForC(addr_phi.toValue(), .none, arg_ty);
}

/// s390x ELF: LLVM's SystemZ backend does not implement ISD::VAARG selection,
/// so the `va_arg` IR instruction aborts with "Cannot select". Lower manually,
/// mirroring clang's `SystemZABIInfo::EmitVAArg`. See ctaggart/zig#504.
fn airCVaArgS390x(
    self: *FuncGen,
    list: Builder.Value,
    arg_ty: Type,
) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const arg_size = arg_ty.abiSize(zcu);
    const class = s390x_c_abi.classifyType(arg_ty, .arg, zcu);
    if (class == .vector) {
        // LLVM passes each element on its own.
        if (isBoolVector(arg_ty, zcu) or (arg_size <= 8 and !arg_ty.childType(zcu).isRuntimeFloat() and
            !std.math.isPowerOfTwo(arg_ty.vectorLen(zcu)))) return self.failCVaArg(arg_ty);
        const overflow_arg_area_ptr = try self.ptraddConst(list, 16);
        return self.loadVaArgSlot(overflow_arg_area_ptr, arg_ty, .{ .size = 8, .alignment = .@"8" });
    }
    const is_fpr = class == .double_or_float;
    const is_indirect = class == .pointer;

    const padded_size: u64 = 8;
    const mem_padding: u64 = if (is_indirect) 0 else padded_size - arg_size;
    const reg_padding: u64 = if (is_indirect or is_fpr) 0 else padded_size - arg_size;

    const max_regs: u64 = if (is_fpr) 4 else 5;
    const reg_count_field_offset: i32 = if (is_fpr) 8 else 0;
    const reg_save_index: u64 = if (is_fpr) 16 else 2;

    const ptr_align: Builder.Alignment = comptime .fromByteUnits(8);
    const i64_ty: Builder.Type = .i64;

    const reg_count_ptr = try self.wip.gep(
        .inbounds,
        .i8,
        list,
        &.{try o.builder.intValue(.i32, reg_count_field_offset)},
        "vaarg.reg_count_ptr",
    );
    const reg_count = try self.wip.load(.normal, i64_ty, reg_count_ptr, ptr_align, "vaarg.reg_count");
    const max_regs_v = try o.builder.intValue(i64_ty, max_regs);
    const in_regs = try self.wip.icmp(.ult, reg_count, max_regs_v, "vaarg.in_regs");

    const in_reg_block = try self.wip.block(1, "VaArgInReg");
    const in_mem_block = try self.wip.block(1, "VaArgInMem");
    const done_block = try self.wip.block(2, "VaArgDone");

    _ = try self.wip.brCond(in_regs, in_reg_block, in_mem_block, .none);

    // ---- InReg: load from register save area ----
    self.wip.cursor = .{ .block = in_reg_block };
    const padded_size_v = try o.builder.intValue(i64_ty, padded_size);
    const scaled = try self.wip.bin(.mul, reg_count, padded_size_v, "vaarg.scaled");
    const reg_base_v = try o.builder.intValue(i64_ty, reg_save_index * padded_size + reg_padding);
    const reg_offset = try self.wip.bin(.add, scaled, reg_base_v, "vaarg.reg_off");

    const reg_save_area_ptr = try self.wip.gep(
        .inbounds,
        .i8,
        list,
        &.{try o.builder.intValue(.i32, 24)},
        "vaarg.rsa_ptr",
    );
    const reg_save_area = try self.wip.load(.normal, .ptr, reg_save_area_ptr, ptr_align, "vaarg.rsa");
    const reg_addr = try self.wip.gep(.inbounds, .i8, reg_save_area, &.{reg_offset}, "vaarg.reg_addr");

    const one_i64 = try o.builder.intValue(i64_ty, 1);
    const new_count = try self.wip.bin(.add, reg_count, one_i64, "vaarg.new_reg_count");
    _ = try self.wip.store(.normal, new_count, reg_count_ptr, ptr_align);

    const in_reg_exit = self.wip.cursor.block;
    _ = try self.wip.br(done_block);

    // ---- InMem: load from overflow area ----
    self.wip.cursor = .{ .block = in_mem_block };
    const overflow_ptr = try self.wip.gep(
        .inbounds,
        .i8,
        list,
        &.{try o.builder.intValue(.i32, 16)},
        "vaarg.oaa_ptr",
    );
    const overflow_area = try self.wip.load(.normal, .ptr, overflow_ptr, ptr_align, "vaarg.oaa");
    const mem_addr = if (mem_padding > 0)
        try self.wip.gep(.inbounds, .i8, overflow_area, &.{try o.builder.intValue(i64_ty, mem_padding)}, "vaarg.mem_addr")
    else
        overflow_area;

    const new_overflow = try self.wip.gep(.inbounds, .i8, overflow_area, &.{padded_size_v}, "vaarg.new_oaa");
    _ = try self.wip.store(.normal, new_overflow, overflow_ptr, ptr_align);

    const in_mem_exit = self.wip.cursor.block;
    _ = try self.wip.br(done_block);

    // ---- Done: phi between reg and mem addresses ----
    self.wip.cursor = .{ .block = done_block };
    const addr_phi = try self.wip.phi(.ptr, "vaarg.addr");
    addr_phi.finish(
        &.{ reg_addr, mem_addr },
        &.{ in_reg_exit, in_mem_exit },
        &self.wip,
    );

    if (is_indirect) {
        const real_ptr = try self.wip.load(.normal, .ptr, addr_phi.toValue(), ptr_align, "vaarg.indirect");
        return self.loadForC(real_ptr, .none, arg_ty);
    }
    return self.load(addr_phi.toValue(), .none, arg_ty, .normal);
}

fn airCVaCopy(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const src_list = try self.resolveInst(ty_op.operand);
    const va_list_ty = ty_op.ty;

    const dest_list = try self.buildZigAlloca(va_list_ty, .none);

    _ = try self.wip.callIntrinsic(.normal, .none, .va_copy, &.{dest_list.typeOfWip(&self.wip)}, &.{ dest_list, src_list }, "");
    return if (isByRef(va_list_ty, zcu))
        dest_list
    else
        try self.load(dest_list, .none, va_list_ty, .normal);
}

fn airCVaEnd(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const src_list = try self.resolveInst(un_op);

    _ = try self.wip.callIntrinsic(.normal, .none, .va_end, &.{src_list.typeOfWip(&self.wip)}, &.{src_list}, "");
    return .none;
}

fn airCVaStart(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const va_list_ty = self.typeOfIndex(inst);

    const dest_list = try self.buildZigAlloca(va_list_ty, .none);

    _ = try self.wip.callIntrinsic(.normal, .none, .va_start, &.{dest_list.typeOfWip(&self.wip)}, &.{dest_list}, "");

    const fn_info = zcu.typeToFunc(.fromInterned(ip.getNav(self.nav_index).resolved.?.type)).?;
    if (zcu.getTarget().cpu.has(.x86, .soft_float) and (fn_info.cc == .x86_64_sysv or fn_info.cc == .x86_64_x32)) {
        // LLVM has no registers for the named floats, but clang counts them, see `airCVaArgX86_64SysV`.
        const ret_strat = try fnReturnStrat(o, fn_info.cc, fn_info.is_var_args, .fromInterned(fn_info.return_type));
        var it = iterateParamTypes(o, fn_info.cc, fn_info.is_var_args, fn_info.param_types.get(ip), .fromInterned(fn_info.return_type), ret_strat);
        while (try it.next()) |_| {}
        const fp_offset = 6 * 8 + 16 * (8 - it.llvm_free_regs.fpr);
        _ = try self.wip.store(.normal, try o.builder.intValue(.i32, fp_offset), try self.ptraddConst(dest_list, 4), .fromByteUnits(4));
    }

    return if (isByRef(va_list_ty, zcu))
        dest_list
    else
        try self.load(dest_list, .none, va_list_ty, .normal);
}

fn airCmp(
    self: *FuncGen,
    inst: Air.Inst.Index,
    op: math.CompareOperator,
    fast: Builder.FastMathKind,
) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const operand_ty = self.typeOf(bin_op.lhs);

    return self.cmp(fast, op, operand_ty, lhs, rhs);
}

fn airCmpVector(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.VectorCmp, ty_pl.payload).data;

    const lhs = try self.resolveInst(extra.lhs);
    const rhs = try self.resolveInst(extra.rhs);
    const vec_ty = self.typeOf(extra.lhs);
    const cmp_op = extra.compareOperator();

    return self.cmp(fast, cmp_op, vec_ty, lhs, rhs);
}

fn airCmpLteErrorsLen(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const errors_len_ptr = try o.getErrorsLen();
    const errors_len_val = try self.load(errors_len_ptr.toValue(&o.builder), .none, .anyerror, .normal);
    return self.wip.icmp(.ule, operand, errors_len_val, "");
}

fn cmp(
    self: *FuncGen,
    fast: Builder.FastMathKind,
    op: math.CompareOperator,
    operand_ty: Type,
    lhs: Builder.Value,
    rhs: Builder.Value,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const scalar_ty = operand_ty.scalarType(zcu);
    const int_ty = switch (scalar_ty.zigTypeTag(zcu)) {
        .int, .bool, .pointer, .error_set => scalar_ty,
        .optional => blk: {
            const payload_ty = scalar_ty.optionalChild(zcu);
            if (!payload_ty.hasRuntimeBits(zcu) or
                scalar_ty.optionalReprIsPayload(zcu))
            {
                break :blk scalar_ty;
            }
            // We need to emit instructions to check for equality/inequality
            // of optionals that are not pointers.
            const lhs_non_null = try self.optCmpNull(.ne, scalar_ty, lhs, .normal);
            const rhs_non_null = try self.optCmpNull(.ne, scalar_ty, rhs, .normal);
            const llvm_i2 = try o.builder.intType(2);
            const lhs_non_null_i2 = try self.wip.cast(.zext, lhs_non_null, llvm_i2, "");
            const rhs_non_null_i2 = try self.wip.cast(.zext, rhs_non_null, llvm_i2, "");
            const lhs_shifted = try self.wip.bin(.shl, lhs_non_null_i2, try o.builder.intValue(llvm_i2, 1), "");
            const lhs_rhs_ored = try self.wip.bin(.@"or", lhs_shifted, rhs_non_null_i2, "");
            const both_null_block = try self.wip.block(1, "BothNull");
            const mixed_block = try self.wip.block(1, "Mixed");
            const both_pl_block = try self.wip.block(1, "BothNonNull");
            const end_block = try self.wip.block(3, "End");
            var wip_switch = try self.wip.@"switch"(lhs_rhs_ored, mixed_block, 2, .none);
            defer wip_switch.finish(&self.wip);
            try wip_switch.addCase(
                try o.builder.intConst(llvm_i2, 0b00),
                both_null_block,
                &self.wip,
            );
            try wip_switch.addCase(
                try o.builder.intConst(llvm_i2, 0b11),
                both_pl_block,
                &self.wip,
            );

            self.wip.cursor = .{ .block = both_null_block };
            _ = try self.wip.br(end_block);

            self.wip.cursor = .{ .block = mixed_block };
            _ = try self.wip.br(end_block);

            self.wip.cursor = .{ .block = both_pl_block };
            const lhs_payload = try self.optPayloadHandle(lhs, scalar_ty, true);
            const rhs_payload = try self.optPayloadHandle(rhs, scalar_ty, true);
            const payload_cmp = try self.cmp(fast, op, payload_ty, lhs_payload, rhs_payload);
            _ = try self.wip.br(end_block);
            const both_pl_block_end = self.wip.cursor.block;

            self.wip.cursor = .{ .block = end_block };
            const llvm_i1_0 = Builder.Value.false;
            const llvm_i1_1 = Builder.Value.true;
            const incoming_values: [3]Builder.Value = .{
                switch (op) {
                    .eq => llvm_i1_1,
                    .neq => llvm_i1_0,
                    else => unreachable,
                },
                switch (op) {
                    .eq => llvm_i1_0,
                    .neq => llvm_i1_1,
                    else => unreachable,
                },
                payload_cmp,
            };

            const phi = try self.wip.phi(.i1, "");
            phi.finish(
                &incoming_values,
                &.{ both_null_block, mixed_block, both_pl_block_end },
                &self.wip,
            );
            return phi.toValue();
        },
        .float => return self.buildFloatCmp(fast, op, operand_ty, .{ lhs, rhs }),
        .@"enum", .@"struct", .@"union" => scalar_ty.backingIntType(zcu),
        else => unreachable,
    };
    const is_signed = int_ty.isSignedInt(zcu);
    const cond: Builder.IntegerCondition = switch (op) {
        .eq => .eq,
        .neq => .ne,
        .lt => if (is_signed) .slt else .ult,
        .lte => if (is_signed) .sle else .ule,
        .gt => if (is_signed) .sgt else .ugt,
        .gte => if (is_signed) .sge else .uge,
    };
    return self.wip.icmp(cond, lhs, rhs, "");
}

fn lowerBlock(
    self: *FuncGen,
    inst: Air.Inst.Index,
    maybe_inline_func: ?InternPool.Index,
    body: []const Air.Inst.Index,
) TodoError!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const inst_ty = self.typeOfIndex(inst);

    if (inst_ty.isNoReturn(zcu)) {
        try self.genBodyDebugScope(maybe_inline_func, body, .none);
        return .none;
    }

    const have_block_result = inst_ty.hasRuntimeBits(zcu);

    var breaks: BreakList = if (have_block_result) .{ .list = .{} } else .{ .len = 0 };
    defer if (have_block_result) breaks.list.deinit(self.gpa);

    const parent_bb = try self.wip.block(0, "Block");
    try self.blocks.putNoClobber(self.gpa, inst, .{
        .parent_bb = parent_bb,
        .breaks = &breaks,
    });
    defer assert(self.blocks.remove(inst));

    try self.genBodyDebugScope(maybe_inline_func, body, .none);

    self.wip.cursor = .{ .block = parent_bb };

    // Create a phi node only if the block returns a value.
    if (have_block_result) {
        const llvm_ty: Builder.Type = switch (isByRef(inst_ty, zcu)) {
            true => .ptr,
            false => try o.lowerType(inst_ty, .as_value),
        };
        parent_bb.ptr(&self.wip).incoming = @intCast(breaks.list.len);
        const phi = try self.wip.phi(llvm_ty, "");
        phi.finish(breaks.list.items(.val), breaks.list.items(.bb), &self.wip);
        return phi.toValue();
    } else {
        parent_bb.ptr(&self.wip).incoming = @intCast(breaks.len);
        return .none;
    }
}

fn airBr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    const zcu = self.object.zcu;
    const branch = self.air.instructions.items(.data)[@backingInt(inst)].br;
    const block = self.blocks.get(branch.block_inst).?;

    // Add the values to the lists only if the break provides a value.
    const operand_ty = self.typeOf(branch.operand);
    if (operand_ty.hasRuntimeBits(zcu)) {
        const val = try self.resolveInst(branch.operand);

        // For the phi node, we need the basic blocks and the values of the
        // break instructions.
        try block.breaks.list.append(self.gpa, .{ .bb = self.wip.cursor.block, .val = val });
    } else block.breaks.len += 1;
    _ = try self.wip.br(block.parent_bb);
}

fn airRepeat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    const repeat = self.air.instructions.items(.data)[@backingInt(inst)].repeat;
    const loop_bb = self.loops.get(repeat.loop_inst).?;
    loop_bb.ptr(&self.wip).incoming += 1;
    _ = try self.wip.br(loop_bb);
}

fn lowerSwitchDispatch(
    self: *FuncGen,
    switch_inst: Air.Inst.Index,
    cond_ref: Air.Inst.Ref,
    dispatch_info: SwitchDispatchInfo,
) Allocator.Error!void {
    const o = self.object;
    const zcu = o.zcu;
    const cond_ty = self.typeOf(cond_ref);
    const switch_br = self.air.unwrapSwitch(switch_inst);

    if (cond_ref.toInterned()) |cond_ip_index| comptime_known: {
        const cond_val: Value = .fromInterned(cond_ip_index);
        if (cond_val.isUndef(zcu)) break :comptime_known;
        if (cond_ty.zigTypeTag(zcu) == .pointer and
            (cond_val.getUnsignedInt(zcu) == null or switch_br.hasAddressItems(zcu))) break :comptime_known;
        // Comptime-known dispatch. Iterate the cases to find the correct
        // one, and branch to the corresponding element of `case_blocks`.
        var it = switch_br.iterateCases();
        const target_case_idx = target: while (it.next()) |case| {
            for (case.items) |item| {
                const val = Value.fromInterned(item.toInterned().?);
                if (cond_val.compareHetero(.eq, val, zcu)) break :target case.idx;
            }
            for (case.ranges) |range| {
                const low = Value.fromInterned(range[0].toInterned().?);
                const high = Value.fromInterned(range[1].toInterned().?);
                if (cond_val.compareHetero(.gte, low, zcu) and
                    cond_val.compareHetero(.lte, high, zcu))
                {
                    break :target case.idx;
                }
            }
        } else dispatch_info.case_blocks.len - 1;
        const target_block = dispatch_info.case_blocks[target_case_idx];
        target_block.ptr(&self.wip).incoming += 1;
        _ = try self.wip.br(target_block);
        return;
    }

    // Runtime-known dispatch. This is also used for an undefined operand, and for addresses that only the linker knows.
    const cond = try self.resolveInst(cond_ref);

    if (switch_br.hasAddressItems(zcu)) {
        // The cases of an LLVM `switch` have to be integer constants, which addresses are not.
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            assert(case.ranges.len == 0);
            const case_block = dispatch_info.case_blocks[case.idx];
            for (case.items) |item| {
                const is_item = try self.cmp(.normal, .eq, cond_ty, cond, try self.resolveInst(item));
                const next_block = try self.wip.block(1, "NextItem");
                _ = try self.wip.brCond(is_item, case_block, next_block, switch (switch_br.getHint(case.idx)) {
                    .none, .cold => .none,
                    .unpredictable => .unpredictable,
                    .likely => .then_likely,
                    .unlikely => .else_likely,
                });
                case_block.ptr(&self.wip).incoming += 1;
                self.wip.cursor = .{ .block = next_block };
            }
        }
        const else_block = dispatch_info.case_blocks[dispatch_info.case_blocks.len - 1];
        else_block.ptr(&self.wip).incoming += 1;
        _ = try self.wip.br(else_block);
        return;
    }

    if (dispatch_info.jmp_table) |jmp_table| {
        // We should use the constructed jump table.
        // First, check the bounds to branch to the `else` case if needed.
        const inbounds = try self.wip.bin(
            .@"and",
            try self.cmp(.normal, .gte, cond_ty, cond, jmp_table.min.toValue()),
            try self.cmp(.normal, .lte, cond_ty, cond, jmp_table.max.toValue()),
            "",
        );
        const jmp_table_block = try self.wip.block(1, "Then");
        const else_block = dispatch_info.case_blocks[dispatch_info.case_blocks.len - 1];
        else_block.ptr(&self.wip).incoming += 1;
        _ = try self.wip.brCond(inbounds, jmp_table_block, else_block, switch (jmp_table.in_bounds_hint) {
            .none => .none,
            .unpredictable => .unpredictable,
            .likely => .then_likely,
            .unlikely => .else_likely,
        });

        self.wip.cursor = .{ .block = jmp_table_block };

        // Figure out the list of blocks we might branch to.
        // This includes all case blocks, but it might not include the `else` block if
        // the table is dense.
        const target_blocks_len = dispatch_info.case_blocks.len - @intFromBool(!jmp_table.table_includes_else);
        const target_blocks = dispatch_info.case_blocks[0..target_blocks_len];

        // Make sure to cast the index to a usize so it's not treated as negative!
        const table_index = try self.wip.conv(
            .unsigned,
            try self.wip.bin(.@"sub nuw", cond, jmp_table.min.toValue(), ""),
            .unsigned,
            try o.lowerType(.usize, .as_value),
            "",
        );
        const target_ptr_ptr = try self.ptraddScaled(
            jmp_table.table.toValue(),
            table_index,
            Type.usize.abiSize(zcu),
        );
        const target_ptr = try self.wip.load(.normal, .ptr, target_ptr_ptr, .default, "");

        // Do the branch!
        _ = try self.wip.indirectbr(target_ptr, target_blocks);

        // Mark all target blocks as having one more incoming branch.
        for (target_blocks) |case_block| {
            case_block.ptr(&self.wip).incoming += 1;
        }

        return;
    }

    // We must lower to an actual LLVM `switch` instruction.
    // The switch prongs will correspond to our scalar cases. Ranges will
    // be handled by conditional branches in the `else` prong.

    const llvm_usize = try o.lowerType(.usize, .as_value);
    const cond_int = if (cond_ty.zigTypeTag(zcu) == .pointer)
        try self.wip.cast(.ptrtoint, cond, llvm_usize, "")
    else
        cond;

    const llvm_cases_len, const last_range_case = info: {
        var llvm_cases_len: u32 = 0;
        var last_range_case: ?u32 = null;
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            if (case.ranges.len > 0) last_range_case = case.idx;
            llvm_cases_len += @intCast(case.items.len);
        }
        break :info .{ llvm_cases_len, last_range_case };
    };

    // The `else` of the LLVM `switch` is the actual `else` prong only
    // if there are no ranges. Otherwise, the `else` will have a
    // conditional chain before the "true" `else` prong.
    const llvm_else_block = if (last_range_case == null)
        dispatch_info.case_blocks[dispatch_info.case_blocks.len - 1]
    else
        try self.wip.block(0, "RangeTest");

    llvm_else_block.ptr(&self.wip).incoming += 1;

    var wip_switch = try self.wip.@"switch"(cond_int, llvm_else_block, llvm_cases_len, dispatch_info.switch_weights);
    defer wip_switch.finish(&self.wip);

    // Construct the actual cases. Set the cursor to the `else` block so
    // we can construct ranges at the same time as scalar cases.
    self.wip.cursor = .{ .block = llvm_else_block };

    var it = switch_br.iterateCases();
    while (it.next()) |case| {
        const case_block = dispatch_info.case_blocks[case.idx];

        for (case.items) |item| {
            // LLVM needs an integer constant here, and does not fold a cast from a pointer to one.
            const llvm_item = if (cond_ty.zigTypeTag(zcu) == .pointer)
                try o.builder.intConst(llvm_usize, Value.fromInterned(item.toInterned().?).toUnsignedInt(zcu))
            else
                (try self.resolveInst(item)).toConst().?;
            try wip_switch.addCase(llvm_item, case_block, &self.wip);
        }
        case_block.ptr(&self.wip).incoming += @intCast(case.items.len);

        if (case.ranges.len == 0) continue;

        // Add a conditional for the ranges, directing to the relevant bb.
        // We don't need to consider `cold` branch hints since that information is stored
        // in the target bb body, but we do care about likely/unlikely/unpredictable.

        const hint = switch_br.getHint(case.idx);

        var range_cond: ?Builder.Value = null;
        for (case.ranges) |range| {
            const llvm_min = try self.resolveInst(range[0]);
            const llvm_max = try self.resolveInst(range[1]);
            const cond_part = try self.wip.bin(
                .@"and",
                try self.cmp(.normal, .gte, cond_ty, cond, llvm_min),
                try self.cmp(.normal, .lte, cond_ty, cond, llvm_max),
                "",
            );
            if (range_cond) |prev| {
                range_cond = try self.wip.bin(.@"or", prev, cond_part, "");
            } else range_cond = cond_part;
        }

        // If the check fails, we either branch to the "true" `else` case,
        // or to the next range condition.
        const range_else_block = if (case.idx == last_range_case.?)
            dispatch_info.case_blocks[dispatch_info.case_blocks.len - 1]
        else
            try self.wip.block(0, "RangeTest");

        _ = try self.wip.brCond(range_cond.?, case_block, range_else_block, switch (hint) {
            .none, .cold => .none,
            .unpredictable => .unpredictable,
            .likely => .then_likely,
            .unlikely => .else_likely,
        });
        case_block.ptr(&self.wip).incoming += 1;
        range_else_block.ptr(&self.wip).incoming += 1;

        // Construct the next range conditional (if any) in the false branch.
        self.wip.cursor = .{ .block = range_else_block };
    }
}

fn airSwitchDispatch(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    const br = self.air.instructions.items(.data)[@backingInt(inst)].br;
    const dispatch_info = self.switch_dispatch_info.get(br.block_inst).?;
    return self.lowerSwitchDispatch(br.block_inst, br.operand, dispatch_info);
}

fn airCondBr(self: *FuncGen, inst: Air.Inst.Index) TodoError!void {
    const cond_br = self.air.unwrapCondBr(inst);
    const cond = try self.resolveInst(cond_br.condition);
    const then_body = cond_br.then_body;
    const else_body = cond_br.else_body;

    const Hint = enum {
        none,
        unpredictable,
        then_likely,
        else_likely,
        then_cold,
        else_cold,
    };
    const hint: Hint = switch (cond_br.branch_hints.true) {
        .none => switch (cond_br.branch_hints.false) {
            .none => .none,
            .likely => .else_likely,
            .unlikely => .then_likely,
            .cold => .else_cold,
            .unpredictable => .unpredictable,
        },
        .likely => switch (cond_br.branch_hints.false) {
            .none => .then_likely,
            .likely => .unpredictable,
            .unlikely => .then_likely,
            .cold => .else_cold,
            .unpredictable => .unpredictable,
        },
        .unlikely => switch (cond_br.branch_hints.false) {
            .none => .else_likely,
            .likely => .else_likely,
            .unlikely => .unpredictable,
            .cold => .else_cold,
            .unpredictable => .unpredictable,
        },
        .cold => .then_cold,
        .unpredictable => .unpredictable,
    };

    const then_block = try self.wip.block(1, "Then");
    const else_block = try self.wip.block(1, "Else");
    _ = try self.wip.brCond(cond, then_block, else_block, switch (hint) {
        .none, .then_cold, .else_cold => .none,
        .unpredictable => .unpredictable,
        .then_likely => .then_likely,
        .else_likely => .else_likely,
    });

    self.wip.cursor = .{ .block = then_block };
    if (hint == .then_cold) _ = try self.wip.callIntrinsicAssumeCold();
    try self.genBodyDebugScope(null, then_body, cond_br.branch_hints.then_cov);

    self.wip.cursor = .{ .block = else_block };
    if (hint == .else_cold) _ = try self.wip.callIntrinsicAssumeCold();
    try self.genBodyDebugScope(null, else_body, cond_br.branch_hints.else_cov);

    // No need to reset the insert cursor since this instruction is noreturn.
}

fn airTry(self: *FuncGen, inst: Air.Inst.Index, err_cold: bool) TodoError!Builder.Value {
    const unwrapped_try = self.air.unwrapTry(inst);
    const err_union = try self.resolveInst(unwrapped_try.error_union);
    const body = unwrapped_try.else_body;
    const err_union_ty = self.typeOf(unwrapped_try.error_union);
    const is_unused = self.liveness.isUnused(inst);
    return lowerTry(self, err_union, body, err_union_ty, false, .none, is_unused, err_cold);
}

fn airTryPtr(self: *FuncGen, inst: Air.Inst.Index, err_cold: bool) TodoError!Builder.Value {
    const zcu = self.object.zcu;
    const unwrapped_try = self.air.unwrapTryPtr(inst);
    const err_union_ptr = try self.resolveInst(unwrapped_try.error_union_ptr);
    const body = unwrapped_try.else_body;
    const err_union_ptr_ty = self.typeOf(unwrapped_try.error_union_ptr);
    const err_union_ty = err_union_ptr_ty.childType(zcu);
    const is_unused = self.liveness.isUnused(inst);

    self.maybeMarkAllowZeroAccess(self.typeOf(unwrapped_try.error_union_ptr).ptrInfo(zcu));

    return lowerTry(self, err_union_ptr, body, err_union_ty, true, err_union_ptr_ty.ptrAlignment(zcu), is_unused, err_cold);
}

fn lowerTry(
    fg: *FuncGen,
    err_union: Builder.Value,
    body: []const Air.Inst.Index,
    err_union_ty: Type,
    operand_is_ptr: bool,
    operand_ptr_align: InternPool.Alignment,
    is_unused: bool,
    err_cold: bool,
) TodoError!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const payload_has_bits = payload_ty.hasRuntimeBits(zcu);

    const operand_align: InternPool.Alignment = if (operand_is_ptr) operand_ptr_align else err_union_ty.abiAlignment(zcu);

    if (!err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
        const loaded = loaded: {
            if (payload_has_bits) {
                assert(isByRef(err_union_ty, zcu)); // error unions are by-ref unless the payload has no bits
            } else if (!operand_is_ptr) {
                break :loaded err_union;
            }

            const offset = codegen.errUnionErrorOffset(payload_ty, zcu);
            const err_field_ptr = try fg.ptraddConst(err_union, offset);
            break :loaded try fg.load(
                err_field_ptr,
                operand_align.offset(offset),
                .anyerror,
                if (err_union_ty.isVolatilePtr(zcu)) .@"volatile" else .normal,
            );
        };
        const zero = try o.builder.intValue(try o.errorIntType(.as_value), 0);
        const is_err = try fg.wip.icmp(.ne, loaded, zero, "");

        const return_block = try fg.wip.block(1, "TryRet");
        const continue_block = try fg.wip.block(1, "TryCont");
        _ = try fg.wip.brCond(is_err, return_block, continue_block, if (err_cold) .none else .else_likely);

        fg.wip.cursor = .{ .block = return_block };
        if (err_cold) _ = try fg.wip.callIntrinsicAssumeCold();
        try fg.genBodyDebugScope(null, body, .poi);

        fg.wip.cursor = .{ .block = continue_block };
    }
    if (is_unused) return .none;

    if (!operand_is_ptr) {
        assert(payload_has_bits); // otherwise the result should be comptime-known
        assert(isByRef(err_union_ty, zcu)); // error unions are by-ref unless the payload has no bits
    }

    const offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
    const payload_ptr = try fg.ptraddConst(err_union, offset);
    if (operand_is_ptr) {
        return payload_ptr;
    } else {
        return fg.load(payload_ptr, operand_align.offset(offset), payload_ty, .normal);
    }
}

fn airSwitchBr(self: *FuncGen, inst: Air.Inst.Index, is_dispatch_loop: bool) TodoError!void {
    const o = self.object;
    const zcu = o.zcu;

    const switch_br = self.air.unwrapSwitch(inst);

    // For `loop_switch_br`, we need these BBs prepared ahead of time to generate dispatches.
    // For `switch_br`, they allow us to sometimes generate better IR by sharing a BB between
    // scalar and range cases in the same prong.
    // +1 for `else` case. This is not the same as the LLVM `else` prong, as that may first contain
    // conditionals to handle ranges.
    const case_blocks = try self.gpa.alloc(Builder.Function.Block.Index, switch_br.cases_len + 1);
    defer self.gpa.free(case_blocks);
    // We set incoming as 0 for now, and increment it as we construct dispatches.
    for (case_blocks[0 .. case_blocks.len - 1]) |*b| b.* = try self.wip.block(0, "Case");
    case_blocks[case_blocks.len - 1] = try self.wip.block(0, "Default");

    // There's a special case here to manually generate a jump table in some cases.
    //
    // Labeled switch in Zig is intended to follow the "direct threading" pattern. We would ideally use a jump
    // table, and each `continue` has its own indirect `jmp`, to allow the branch predictor to more accurately
    // use data patterns to predict future dispatches. The problem, however, is that LLVM emits fascinatingly
    // bad asm for this. Not only does it not share the jump table -- which we really need it to do to prevent
    // destroying the cache -- but it also actually generates slightly different jump tables for each case,
    // and *a separate conditional branch beforehand* to handle dispatching back to the case we're currently
    // within(!!).
    //
    // This asm is really, really, not what we want. As such, we will construct the jump table manually where
    // appropriate (the values are dense and relatively few), and use it when lowering dispatches.

    const jmp_table: ?SwitchDispatchInfo.JmpTable = jmp_table: {
        if (!is_dispatch_loop) break :jmp_table null;

        // Workaround for:
        // * https://github.com/llvm/llvm-project/blob/56905dab7da50bccfcceaeb496b206ff476127e1/llvm/lib/MC/WasmObjectWriter.cpp#L560
        // * https://github.com/llvm/llvm-project/blob/56905dab7da50bccfcceaeb496b206ff476127e1/llvm/test/MC/WebAssembly/blockaddress.ll
        if (zcu.comp.getTarget().cpu.arch.isWasm()) break :jmp_table null;

        // On a 64-bit target, 1024 pointers in our jump table is about 8K of pointers. This seems just
        // about acceptable - it won't fill L1d cache on most CPUs.
        const max_table_len = 1024;

        const cond_ty = self.typeOf(switch_br.operand);
        switch (cond_ty.zigTypeTag(zcu)) {
            .bool, .pointer => break :jmp_table null,
            .@"enum", .int, .error_set, .@"struct", .@"union" => {},
            else => unreachable,
        }

        if (cond_ty.intInfo(zcu).signedness == .signed) break :jmp_table null;

        // Don't worry about the size of the type -- it's irrelevant, because the prong values could be fairly dense.
        // If they are, then we will construct a jump table.
        const min, const max = self.switchCaseItemRange(switch_br) orelse break :jmp_table null;
        const min_int = min.getUnsignedInt(zcu) orelse break :jmp_table null;
        const max_int = max.getUnsignedInt(zcu) orelse break :jmp_table null;
        const table_len = max_int - min_int + 1;
        if (table_len > max_table_len) break :jmp_table null;

        const table_elems = try self.gpa.alloc(Builder.Constant, @intCast(table_len));
        defer self.gpa.free(table_elems);

        // Set them all to the `else` branch, then iterate over the AIR switch
        // and replace all values which correspond to other prongs.
        @memset(table_elems, try o.builder.blockAddrConst(
            self.wip.function,
            case_blocks[case_blocks.len - 1],
        ));
        var item_count: u32 = 0;
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            const case_block = case_blocks[case.idx];
            const case_block_addr = try o.builder.blockAddrConst(
                self.wip.function,
                case_block,
            );
            for (case.items) |item| {
                const val = Value.fromInterned(item.toInterned().?);
                const table_idx = val.toUnsignedInt(zcu) - min_int;
                table_elems[@intCast(table_idx)] = case_block_addr;
                item_count += 1;
            }
            for (case.ranges) |range| {
                const low = Value.fromInterned(range[0].toInterned().?);
                const high = Value.fromInterned(range[1].toInterned().?);
                const low_idx = low.toUnsignedInt(zcu) - min_int;
                const high_idx = high.toUnsignedInt(zcu) - min_int;
                @memset(table_elems[@intCast(low_idx)..@intCast(high_idx + 1)], case_block_addr);
                item_count += @intCast(high_idx + 1 - low_idx);
            }
        }

        const table_llvm_ty = try o.builder.arrayType(table_elems.len, .ptr);
        const table_val = try o.builder.arrayConst(table_llvm_ty, table_elems);

        const table_variable = try o.builder.addVariable(
            try o.builder.strtabStringFmt("__jmptab_{d}", .{@backingInt(inst)}),
            table_llvm_ty,
            .default,
        );
        try table_variable.setInitializer(table_val, &o.builder);
        const table_global = table_variable.ptrConst(&o.builder).global;
        table_global.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        table_global.setUnnamedAddr(.unnamed_addr, &o.builder);

        const table_includes_else = item_count != table_len;

        break :jmp_table .{
            .min = try o.lowerValue(min.toIntern(), .as_value),
            .max = try o.lowerValue(max.toIntern(), .as_value),
            .in_bounds_hint = if (table_includes_else) .none else switch (switch_br.getElseHint()) {
                .none, .cold => .none,
                .unpredictable => .unpredictable,
                .likely => .likely,
                .unlikely => .unlikely,
            },
            .table = table_global.toConst(),
            .table_includes_else = table_includes_else,
        };
    };

    const weights: Builder.Function.Instruction.BrCond.Weights = weights: {
        if (jmp_table != null) break :weights .none; // not used

        // First pass. If any weights are `.unpredictable`, unpredictable.
        // If all are `.none` or `.cold`, none.
        var any_likely = false;
        for (0..switch_br.cases_len) |case_idx| {
            switch (switch_br.getHint(@intCast(case_idx))) {
                .none, .cold => {},
                .likely, .unlikely => any_likely = true,
                .unpredictable => break :weights .unpredictable,
            }
        }
        switch (switch_br.getElseHint()) {
            .none, .cold => {},
            .likely, .unlikely => any_likely = true,
            .unpredictable => break :weights .unpredictable,
        }
        if (!any_likely) break :weights .none;

        const llvm_cases_len = llvm_cases_len: {
            var len: u32 = 0;
            var it = switch_br.iterateCases();
            while (it.next()) |case| len += @intCast(case.items.len);
            break :llvm_cases_len len;
        };

        var weights = try self.gpa.alloc(Builder.Metadata, 1 + llvm_cases_len + 1);
        defer self.gpa.free(weights);
        var weight_idx: usize = 0;

        const branch_weights_str = try o.builder.metadataString("branch_weights");
        weights[weight_idx] = branch_weights_str.toMetadata();
        weight_idx += 1;

        const else_weight: u32 = switch (switch_br.getElseHint()) {
            .unpredictable => unreachable,
            .none, .cold => 1000,
            .likely => 2000,
            .unlikely => 1,
        };
        weights[weight_idx] = try o.builder.metadataConstant(try o.builder.intConst(.i32, else_weight));
        weight_idx += 1;

        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            const weight_val: u32 = switch (switch_br.getHint(case.idx)) {
                .unpredictable => unreachable,
                .none, .cold => 1000,
                .likely => 2000,
                .unlikely => 1,
            };
            const weight_meta = try o.builder.metadataConstant(try o.builder.intConst(.i32, weight_val));
            @memset(weights[weight_idx..][0..case.items.len], weight_meta);
            weight_idx += case.items.len;
        }

        assert(weight_idx == weights.len);
        break :weights .fromMetadata(try o.builder.metadataTuple(weights));
    };

    const dispatch_info: SwitchDispatchInfo = .{
        .case_blocks = case_blocks,
        .switch_weights = weights,
        .jmp_table = jmp_table,
    };

    if (is_dispatch_loop) {
        try self.switch_dispatch_info.putNoClobber(self.gpa, inst, dispatch_info);
    }
    defer if (is_dispatch_loop) {
        assert(self.switch_dispatch_info.remove(inst));
    };

    // Generate the initial dispatch.
    // If this is a simple `switch_br`, this is the only dispatch.
    try self.lowerSwitchDispatch(inst, switch_br.operand, dispatch_info);

    // Iterate the cases and generate their bodies.
    var it = switch_br.iterateCases();
    while (it.next()) |case| {
        const case_block = case_blocks[case.idx];
        self.wip.cursor = .{ .block = case_block };
        if (switch_br.getHint(case.idx) == .cold) _ = try self.wip.callIntrinsicAssumeCold();
        try self.genBodyDebugScope(null, case.body, .none);
    }
    self.wip.cursor = .{ .block = case_blocks[case_blocks.len - 1] };
    const else_body = it.elseBody();
    if (switch_br.getElseHint() == .cold) _ = try self.wip.callIntrinsicAssumeCold();
    if (else_body.len > 0) {
        try self.genBodyDebugScope(null, it.elseBody(), .none);
    } else {
        _ = try self.wip.@"unreachable"();
    }
}

fn switchCaseItemRange(self: *FuncGen, switch_br: Air.UnwrappedSwitch) ?[2]Value {
    const zcu = self.object.zcu;
    var it = switch_br.iterateCases();
    var min: ?Value = null;
    var max: ?Value = null;
    while (it.next()) |case| {
        for (case.items) |item| {
            const val = Value.fromInterned(item.toInterned().?);
            const low = if (min) |m| val.compareHetero(.lt, m, zcu) else true;
            const high = if (max) |m| val.compareHetero(.gt, m, zcu) else true;
            if (low) min = val;
            if (high) max = val;
        }
        for (case.ranges) |range| {
            const vals: [2]Value = .{
                Value.fromInterned(range[0].toInterned().?),
                Value.fromInterned(range[1].toInterned().?),
            };
            const low = if (min) |m| vals[0].compareHetero(.lt, m, zcu) else true;
            const high = if (max) |m| vals[1].compareHetero(.gt, m, zcu) else true;
            if (low) min = vals[0];
            if (high) max = vals[1];
        }
    }
    if (min == null) {
        assert(max == null);
        return null;
    }
    return .{ min.?, max.? };
}

fn airLoop(self: *FuncGen, inst: Air.Inst.Index) TodoError!void {
    const block = self.air.unwrapBlock(inst);
    const body = block.body;
    const loop_block = try self.wip.block(1, "Loop"); // `airRepeat` will increment incoming each time
    _ = try self.wip.br(loop_block);

    try self.loops.putNoClobber(self.gpa, inst, loop_block);
    defer assert(self.loops.remove(inst));

    self.wip.cursor = .{ .block = loop_block };
    try self.genBodyDebugScope(null, body, .none);
}

fn airArrayToSlice(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = self.typeOf(ty_op.operand);
    const array_ty = operand_ty.childType(zcu);
    const llvm_usize = try o.lowerType(.usize, .as_value);
    const len = try o.builder.intValue(llvm_usize, array_ty.arrayLen(zcu));
    const slice_llvm_ty = try o.lowerType(self.typeOfIndex(inst), .as_value);
    const operand = try self.resolveInst(ty_op.operand);
    return self.wip.buildAggregate(slice_llvm_ty, &.{ operand, len }, "");
}

fn airArrayToVector(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const array_ty = fg.typeOf(ty_op.operand);
    const vector_ty = fg.typeOfIndex(inst);
    const elem_ty = vector_ty.childType(zcu);
    const operand = try fg.resolveInst(ty_op.operand);

    assert(array_ty.arrayLen(zcu) == vector_ty.vectorLen(zcu));
    assert(array_ty.childType(zcu).toIntern() == elem_ty.toIntern());
    assert(isByRef(array_ty, zcu)); // the operand is runtime-known, so the array has runtime bits

    // A by-ref vector is lowered as `[n x T]` with the same element representation as the array,
    // so the operand is already the result.
    if (isByRef(vector_ty, zcu)) return operand;

    if (isSingleElementVector(vector_ty, zcu)) return fg.load(operand, .none, elem_ty, .normal);

    // LLVM lays `<n x T>` out as `n` consecutive `T`s, just like `[n]T`, so long as `T` is
    // accessed as the same type it is used as; then this is one load.
    if ((try o.lowerType(elem_ty, .memory_access)) == (try o.lowerType(elem_ty, .as_value)) and
        // f80 has an unusual in-memory representation with padding bytes, so is
        // not eligible for this optimization
        !(elem_ty.isRuntimeFloat() and elem_ty.floatBits(zcu.getTarget()) == 80))
    {
        return fg.load(operand, array_ty.abiAlignment(zcu), vector_ty, .normal);
    }

    const llvm_usize = try o.lowerType(.usize, .as_value);
    const elem_size = elem_ty.abiSize(zcu);
    var vector = try o.builder.poisonValue(try o.lowerType(vector_ty, .as_value));
    for (0..@intCast(vector_ty.vectorLen(zcu))) |elem_index| {
        const elem_ptr = try fg.ptraddScaled(
            operand,
            try o.builder.intValue(llvm_usize, elem_index),
            elem_size,
        );
        const elem = try fg.load(elem_ptr, .none, elem_ty, .normal);
        vector = try fg.wip.insertElement(vector, elem, try o.builder.intValue(.i32, elem_index), "");
    }
    return vector;
}

fn airFloatFromInt(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try fg.resolveInst(ty_op.operand);
    const operand_ty = fg.typeOf(ty_op.operand);
    const operand_scalar_ty = operand_ty.scalarType(zcu);
    const operand_scalar_info = operand_scalar_ty.intInfo(zcu);

    const dest_ty = fg.typeOfIndex(inst);
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const target = zcu.getTarget();

    if (intrinsicsAllowed(.compiler_rt, dest_scalar_ty, target) and llvmConvertsInt(operand_scalar_info, target))
        return fg.wip.conv(.fromStdLang(operand_scalar_info.signedness), operand, .unneeded, try o.lowerType(dest_ty, .as_value), "");

    const rt_int_ty = compilerRtPromoteInt(operand_scalar_info) orelse
        return fg.buildBigIntConversion(.float_from_int, operand, operand_ty, dest_ty);
    const vector_len = elementCount(operand_ty, zcu);
    const rt_llvm_int_ty = try o.lowerType(rt_int_ty, .as_value);
    const extended = try fg.wip.conv(
        .fromStdLang(operand_scalar_info.signedness),
        operand,
        .fromStdLang(operand_scalar_info.signedness),
        if (vector_len) |len|
            try o.builder.vectorType(.normal, len, rt_llvm_int_ty)
        else
            rt_llvm_int_ty,
        "",
    );
    const fn_name = try o.builder.strtabStringFmt("__float{s}{s}i{s}f", .{
        switch (operand_scalar_info.signedness) {
            .signed => "",
            .unsigned => "un",
        },
        compilerRtIntAbbrev(rt_int_ty.intInfo(zcu).bits),
        compilerRtFloatAbbrev(target, dest_scalar_ty.floatBits(target)),
    });
    return fg.buildElementwiseCall(fn_name, .{
        .cc = target.cCallingConvention().?,
        .param_types = &.{rt_int_ty.toIntern()},
        .return_type = dest_scalar_ty.toIntern(),
    }, &.{extended}, vector_len);
}

fn airIntFromFloat(
    fg: *FuncGen,
    inst: Air.Inst.Index,
    fast: Builder.FastMathKind,
) Allocator.Error!Builder.Value {
    _ = fast;

    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const operand = try fg.resolveInst(ty_op.operand);
    const operand_ty = fg.typeOf(ty_op.operand);
    const operand_scalar_ty = operand_ty.scalarType(zcu);

    const dest_ty = fg.typeOfIndex(inst);
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const dest_llvm_ty = try o.lowerType(dest_ty, .as_value);
    const dest_scalar_info = dest_scalar_ty.intInfo(zcu);

    if (intrinsicsAllowed(.compiler_rt, operand_scalar_ty, target) and llvmConvertsInt(dest_scalar_info, target)) {
        // TODO set fast math flag
        return fg.wip.conv(.unneeded, operand, .fromStdLang(dest_scalar_info.signedness), dest_llvm_ty, "");
    }

    const rt_int_ty = compilerRtPromoteInt(dest_scalar_info) orelse
        return fg.buildBigIntConversion(.int_from_float, operand, operand_ty, dest_ty);
    const fn_name = try o.builder.strtabStringFmt("__fix{s}{s}f{s}i", .{
        switch (dest_scalar_info.signedness) {
            .signed => "",
            .unsigned => "uns",
        },
        compilerRtFloatAbbrev(target, operand_scalar_ty.floatBits(target)),
        compilerRtIntAbbrev(rt_int_ty.intInfo(zcu).bits),
    });
    const result = try fg.buildElementwiseCall(fn_name, .{
        .cc = target.cCallingConvention().?,
        .param_types = &.{operand_scalar_ty.toIntern()},
        .return_type = rt_int_ty.toIntern(),
    }, &.{operand}, elementCount(operand_ty, zcu));
    return fg.wip.cast(.trunc, result, try o.lowerType(dest_ty, .as_value), "");
}

/// Whether to let LLVM convert between floats and integers of this size. With more than 128 bits, LLVM
/// crashes for most CPUs, and for x86 its results are wrong if the integer is too large for the float.
/// GPUs have no compiler_rt.
fn llvmConvertsInt(int_info: InternPool.Key.IntType, target: *const std.Target) bool {
    return int_info.bits <= 128 or switch (target.cpu.arch) {
        .amdgcn, .nvptx, .nvptx64 => true,
        else => false,
    };
}

/// Converts between floats and integers with more than 128 bits. The functions of compiler_rt for that
/// take a pointer to the integer, and its number of bits.
fn buildBigIntConversion(
    fg: *FuncGen,
    op: enum { float_from_int, int_from_float },
    operand: Builder.Value,
    operand_ty: Type,
    dest_ty: Type,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const operand_scalar_ty = operand_ty.scalarType(zcu);
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const int_ty, const float_ty = switch (op) {
        .float_from_int => .{ operand_scalar_ty, dest_scalar_ty },
        .int_from_float => .{ dest_scalar_ty, operand_scalar_ty },
    };
    const int_info = int_ty.intInfo(zcu);
    const float_abbrev = compilerRtFloatAbbrev(target, float_ty.floatBits(target));
    const fn_name = switch (op) {
        .float_from_int => try o.builder.strtabStringFmt("__float{s}ei{s}f", .{
            switch (int_info.signedness) {
                .signed => "",
                .unsigned => "un",
            },
            float_abbrev,
        }),
        .int_from_float => try o.builder.strtabStringFmt("__fix{s}{s}fei", .{
            switch (int_info.signedness) {
                .signed => "",
                .unsigned => "uns",
            },
            float_abbrev,
        }),
    };
    const fn_info: Object.FuncInfo = .{
        .cc = target.cCallingConvention().?,
        .param_types = switch (op) {
            .float_from_int => &.{ .manyptr_const_u8_type, .usize_type },
            .int_from_float => &.{ .manyptr_u8_type, .usize_type, float_ty.toIntern() },
        },
        .return_type = switch (op) {
            .float_from_int => float_ty.toIntern(),
            .int_from_float => .void_type,
        },
    };
    const llvm_fn = try o.getLibcFunction(fg.pt, fn_name, fn_info);

    // These functions read whole `u32`s, also the bits that the integer does not use.
    const memory_bits: u24 = @intCast(std.mem.alignForward(u64, int_ty.abiSize(zcu), 4) * 8);
    const memory_llvm_ty = try o.builder.intType(memory_bits);
    const alignment = int_ty.abiAlignment(zcu).toLlvm();
    const int_ptr = try fg.buildAlloca(memory_llvm_ty, alignment);
    const bits = try o.builder.intValue(
        try o.lowerType(.usize, .as_value),
        if (memory_bits == int_ty.abiSize(zcu) * 8) int_info.bits else memory_bits,
    );

    const vector_len = elementCount(operand_ty, zcu);
    const dest_is_by_ref = isByRef(dest_ty, zcu);
    var result: Builder.Value = if (dest_is_by_ref)
        try fg.buildZigAlloca(dest_ty, .none)
    else if (vector_len != null)
        try o.builder.poisonValue(try o.lowerType(dest_ty, .as_value))
    else
        .none;
    for (0..vector_len orelse 1) |i| {
        const index = try o.builder.intValue(.i32, i);
        const elem = if (isByRef(operand_ty, zcu)) elem: {
            const elem_ptr = try fg.ptraddConst(operand, i * operand_scalar_ty.abiSize(zcu));
            break :elem try fg.load(elem_ptr, .none, operand_scalar_ty, .normal);
        } else if (vector_len != null) try fg.wip.extractElement(operand, index, "") else operand;

        const result_elem = switch (op) {
            .float_from_int => result_elem: {
                const signedness: Builder.Function.Instruction.Cast.Signedness = .fromStdLang(int_info.signedness);
                const extended = try fg.wip.conv(signedness, elem, signedness, memory_llvm_ty, "");
                _ = try fg.wip.store(.normal, extended, int_ptr, alignment);
                break :result_elem try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, &.{ int_ptr, bits });
            },
            .int_from_float => result_elem: {
                _ = try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, &.{ int_ptr, bits, elem });
                const loaded = try fg.wip.load(.normal, memory_llvm_ty, int_ptr, alignment, "");
                break :result_elem try fg.wip.conv(.unneeded, loaded, .unneeded, try o.lowerType(int_ty, .as_value), "");
            },
        };

        if (dest_is_by_ref) {
            const elem_ptr = try fg.ptraddConst(result, i * dest_scalar_ty.abiSize(zcu));
            try fg.store(elem_ptr, .none, result_elem, dest_scalar_ty, .normal);
        } else if (vector_len != null) {
            result = try fg.wip.insertElement(result, result_elem, index, "");
        } else {
            result = result_elem;
        }
    }
    return result;
}

fn sliceOrArrayPtr(fg: *FuncGen, ptr: Builder.Value, ty: Type) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;
    return if (ty.isSlice(zcu)) fg.wip.extractValue(ptr, &.{0}, "") else ptr;
}

fn sliceOrArrayLenInBytes(fg: *FuncGen, ptr: Builder.Value, ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const llvm_usize = try o.lowerType(.usize, .as_value);
    switch (ty.ptrSize(zcu)) {
        .slice => {
            const len = try fg.wip.extractValue(ptr, &.{1}, "");
            const elem_ty = ty.childType(zcu);
            const abi_size = elem_ty.abiSize(zcu);
            if (abi_size == 1) return len;
            const abi_size_llvm_val = try o.builder.intValue(llvm_usize, abi_size);
            return fg.wip.bin(.@"mul nuw", len, abi_size_llvm_val, "");
        },
        .one => {
            const array_ty = ty.childType(zcu);
            const elem_ty = array_ty.childType(zcu);
            const abi_size = elem_ty.abiSize(zcu);
            return o.builder.intValue(llvm_usize, array_ty.arrayLen(zcu) * abi_size);
        },
        .many, .c => unreachable,
    }
}

fn airSliceField(self: *FuncGen, inst: Air.Inst.Index, index: u32) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    return self.wip.extractValue(operand, &.{index}, "");
}

fn airPtrSliceFieldPtr(self: *FuncGen, inst: Air.Inst.Index, index: u1) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const slice_ptr = try self.resolveInst(ty_op.operand);
    return self.ptraddConst(slice_ptr, index * Type.usize.abiSize(zcu));
}

fn airSliceElemVal(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const slice_ty = self.typeOf(bin_op.lhs);
    const slice = try self.resolveInst(bin_op.lhs);
    const index = try self.resolveInst(bin_op.rhs);
    const slice_info = slice_ty.ptrInfo(zcu);
    assert(slice_info.flags.size == .slice);
    const elem_ty: Type = .fromInterned(slice_info.child);
    const base_ptr = try self.wip.extractValue(slice, &.{0}, "");
    const ptr = try self.ptraddScaled(base_ptr, index, elem_ty.abiSize(zcu));
    const elem_align = slice_ty.ptrAlignment(zcu).min(elem_ty.abiAlignment(zcu));
    const access_kind: Builder.MemoryAccessKind = if (slice_info.flags.is_volatile) .@"volatile" else .normal;
    self.maybeMarkAllowZeroAccess(slice_info);
    return self.load(ptr, elem_align, elem_ty, access_kind);
}

fn airSliceElemPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = self.air.extraData(Air.Bin, ty_pl.payload).data;
    const slice_ty = self.typeOf(bin_op.lhs);

    const slice = try self.resolveInst(bin_op.lhs);
    const index = try self.resolveInst(bin_op.rhs);
    const base_ptr = try self.wip.extractValue(slice, &.{0}, "");
    return self.ptraddScaled(base_ptr, index, slice_ty.childType(zcu).abiSize(zcu));
}

fn airArrayElemVal(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;

    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const array_ty = self.typeOf(bin_op.lhs);
    const array_llvm_val = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const elem_ty = array_ty.childType(zcu);
    if (isByRef(array_ty, zcu)) {
        const elem_ptr = try self.ptraddScaled(array_llvm_val, rhs, elem_ty.abiSize(zcu));
        return self.load(elem_ptr, .none, elem_ty, .normal);
    }

    // This branch can be reached for vectors, which are always by-value.
    return self.extractVectorElem(array_ty, array_llvm_val, rhs, "");
}

fn airLegalizeVecElemVal(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;

    const bin_op = fg.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const vec_ty = fg.typeOf(bin_op.lhs);

    const vec = try fg.resolveInst(bin_op.lhs);
    const index = try fg.resolveInst(bin_op.rhs);

    if (isByRef(vec_ty, zcu)) {
        const elem_ty = vec_ty.childType(zcu);
        const elem_ptr = try fg.ptraddScaled(vec, index, elem_ty.abiSize(zcu));
        return fg.load(elem_ptr, elem_ty.abiAlignment(zcu), elem_ty, .normal);
    } else {
        return fg.extractVectorElem(vec_ty, vec, index, "");
    }
}
fn airLegalizeVecStoreElem(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;

    const pl_op = fg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = fg.air.extraData(Air.Bin, pl_op.payload).data;

    const ptr_ty = fg.typeOf(pl_op.operand);
    const vec_ty = ptr_ty.childType(zcu);

    const ptr_align = ptr_ty.ptrAlignment(zcu);

    const vec_ptr = try fg.resolveInst(pl_op.operand);
    const index = try fg.resolveInst(extra.lhs);
    const elem = try fg.resolveInst(extra.rhs);

    if (isByRef(vec_ty, zcu)) {
        const elem_ty = vec_ty.childType(zcu);
        const elem_ptr = try fg.ptraddScaled(vec_ptr, index, elem_ty.abiSize(zcu));
        try fg.store(elem_ptr, ptr_align.min(elem_ty.abiAlignment(zcu)), elem, elem_ty, .normal);
    } else if (isSingleElementVector(vec_ty, zcu)) {
        try fg.store(vec_ptr, ptr_align, elem, vec_ty, .normal);
    } else {
        const old_vec = try fg.load(vec_ptr, ptr_align, vec_ty, .normal);
        const new_vec = try fg.wip.insertElement(old_vec, elem, index, "");
        try fg.store(vec_ptr, ptr_align, new_vec, vec_ty, .normal);
    }

    return .none;
}

fn airPtrElemVal(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ptr_ty = self.typeOf(bin_op.lhs);
    const elem_ty = ptr_ty.indexableElem(zcu);
    const base_ptr = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    self.maybeMarkAllowZeroAccess(ptr_ty.ptrInfo(zcu));

    return self.load(
        try self.ptraddScaled(base_ptr, rhs, elem_ty.abiSize(zcu)),
        ptr_ty.ptrAlignment(zcu).min(elem_ty.abiAlignment(zcu)),
        elem_ty,
        if (ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal,
    );
}

fn airPtrElemPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = self.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_ty = self.typeOf(bin_op.lhs);
    const elem_ty = ptr_ty.indexableElem(zcu);
    assert(elem_ty.hasRuntimeBits(zcu));

    const base_ptr = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    return self.ptraddScaled(base_ptr, rhs, elem_ty.abiSize(zcu));
}

fn airStructFieldPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_field = self.air.extraData(Air.StructField, ty_pl.payload).data;
    const struct_ptr = try self.resolveInst(struct_field.struct_operand);
    const struct_ptr_ty = self.typeOf(struct_field.struct_operand);
    return self.fieldPtr(struct_ptr, struct_ptr_ty, struct_field.field_index);
}

fn airStructFieldPtrIndex(
    self: *FuncGen,
    inst: Air.Inst.Index,
    field_index: u32,
) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const struct_ptr = try self.resolveInst(ty_op.operand);
    const struct_ptr_ty = self.typeOf(ty_op.operand);
    return self.fieldPtr(struct_ptr, struct_ptr_ty, field_index);
}

fn airAggFieldVal(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_field = self.air.extraData(Air.StructField, ty_pl.payload).data;
    const struct_ty = self.typeOf(struct_field.struct_operand);
    const struct_llvm_val = try self.resolveInst(struct_field.struct_operand);
    const field_index = struct_field.field_index;
    const field_ty = struct_ty.fieldType(field_index, zcu);
    assert(field_ty.hasRuntimeBits(zcu));

    if (!isByRef(struct_ty, zcu)) {
        // All auto/extern struct/union types are by-ref, unless they have no runtime bits, in which
        // case we shouldn't be seeing this instruction to begin with. Therefore we must be dealing
        // with a `packed struct` or `packed union`.
        assert(struct_ty.containerLayout(zcu) == .@"packed");
        const field_int_val: Builder.Value = switch (struct_ty.zigTypeTag(zcu)) {
            .@"struct" => field_int_val: {
                const llvm_field_int_ty = try o.builder.intType(@intCast(field_ty.bitSize(zcu)));
                const bit_offset = zcu.structPackedFieldBitOffset(
                    zcu.intern_pool.loadStructType(struct_ty.toIntern()),
                    field_index,
                );
                const shift_bits = try o.builder.intValue(struct_llvm_val.typeOfWip(&self.wip), bit_offset);
                const shifted = try self.wip.bin(.lshr, struct_llvm_val, shift_bits, "");
                break :field_int_val try self.wip.cast(.trunc, shifted, llvm_field_int_ty, "");
            },
            .@"union" => struct_llvm_val,
            else => unreachable,
        };
        switch (field_ty.zigTypeTag(zcu)) {
            else => unreachable, // not packable
            .void => unreachable, // opv bug in sema
            .int, .bool, .@"enum", .@"struct", .@"union" => {
                // Represented as integers, so already done
                return field_int_val;
            },
            .float => {
                if (isByRef(field_ty, zcu)) return self.softFloatFromBits(field_int_val, field_ty);
                // bitcast int->float
                return self.wip.cast(.bitcast, field_int_val, try o.lowerType(field_ty, .as_value), "");
            },
        }
    }

    const offset: u64 = switch (struct_ty.zigTypeTag(zcu)) {
        .@"struct" => struct_ty.structFieldOffset(field_index, zcu),
        .@"union" => struct_ty.unionGetLayout(zcu).payloadOffset(),
        else => unreachable,
    };

    const struct_ptr_align = struct_ty.abiAlignment(zcu);
    const field_ptr = try self.ptraddConst(struct_llvm_val, offset);
    const field_ptr_align = struct_ptr_align.offset(offset);

    return self.load(field_ptr, field_ptr_align, field_ty, .normal);
}

fn airFieldParentPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.FieldParentPtr, ty_pl.payload).data;

    const field_ptr = try self.resolveInst(extra.field_ptr);

    const parent_ty = ty_pl.ty.childType(zcu);
    const field_offset = parent_ty.structFieldOffset(extra.field_index, zcu);
    if (field_offset == 0) return field_ptr;

    const res_ty = try o.lowerType(ty_pl.ty, .as_value);
    const llvm_usize = try o.lowerType(.usize, .as_value);

    const field_ptr_int = try self.wip.cast(.ptrtoint, field_ptr, llvm_usize, "");
    const base_ptr_int = try self.wip.bin(
        .@"sub nuw",
        field_ptr_int,
        try o.builder.intValue(llvm_usize, field_offset),
        "",
    );
    return self.wip.cast(.inttoptr, base_ptr_int, res_ty, "");
}

fn airNot(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);

    return self.wip.not(operand, "");
}

fn airUnreach(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    _ = inst;
    _ = try self.wip.@"unreachable"();
}

fn airDbgStmt(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const dbg_stmt = self.air.instructions.items(.data)[@backingInt(inst)].dbg_stmt;
    self.prev_dbg_line = @intCast(self.base_line + dbg_stmt.line + 1);
    self.prev_dbg_column = @intCast(dbg_stmt.column + 1);

    self.wip.debug_location = .{ .location = .{
        .line = self.prev_dbg_line,
        .column = self.prev_dbg_column,
        .scope = self.scope.toOptional(),
        .inlined_at = self.inlined_at,
    } };

    return .none;
}

fn airDbgEmptyStmt(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    _ = self;
    _ = inst;
    return .none;
}

fn airDbgVarPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const pt = self.pt;
    const zcu = o.zcu;
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const operand = try self.resolveInst(pl_op.operand);
    const name: Air.NullTerminatedString = @fromBackingInt(@intCast(pl_op.payload));
    const ptr_ty = self.typeOf(pl_op.operand);

    const name_slice = name.toSlice(self.air);
    const debug_local_var = try o.builder.debugLocalVar(
        if (name_slice.len > 0) try o.builder.metadataString(name_slice) else null,
        self.file,
        self.scope,
        self.prev_dbg_line,
        try o.getDebugType(pt, ptr_ty.childType(zcu)),
    );

    _ = try self.wip.callIntrinsic(
        .normal,
        .none,
        .@"dbg.declare",
        &.{},
        &.{
            (try self.wip.debugValue(operand)).toValue(),
            debug_local_var.toValue(),
            (try o.builder.debugExpression(&.{})).toValue(),
        },
        "",
    );

    return .none;
}

fn airDbgVarVal(self: *FuncGen, inst: Air.Inst.Index, is_arg: bool) Allocator.Error!Builder.Value {
    const o = self.object;
    const pt = self.pt;
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const operand = try self.resolveInst(pl_op.operand);
    const operand_ty = self.typeOf(pl_op.operand);
    const name: Air.NullTerminatedString = @fromBackingInt(@intCast(pl_op.payload));
    const name_slice = name.toSlice(self.air);
    const metadata_name = if (name_slice.len > 0) try o.builder.metadataString(name_slice) else null;
    const debug_local_var = if (is_arg) try o.builder.debugParameter(
        metadata_name,
        self.file,
        self.scope,
        self.prev_dbg_line,
        try o.getDebugType(pt, operand_ty),
        arg_no: {
            self.arg_inline_index += 1;
            break :arg_no self.arg_inline_index;
        },
    ) else try o.builder.debugLocalVar(
        metadata_name,
        self.file,
        self.scope,
        self.prev_dbg_line,
        try o.getDebugType(pt, operand_ty),
    );

    const zcu = o.zcu;
    const owner_mod = self.ownerModule();
    if (isByRef(operand_ty, zcu)) {
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.declare",
            &.{},
            &.{
                (try self.wip.debugValue(operand)).toValue(),
                debug_local_var.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    } else if (owner_mod.optimize_mode == .debug and !self.is_naked) {
        // We avoid taking this path for naked functions because there's no guarantee that such
        // functions even have a valid stack pointer, making the `alloca` + `store` unsafe.

        const alloca = try self.buildZigAlloca(operand_ty, .none);
        try self.store(alloca, .none, operand, operand_ty, .normal);
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.declare",
            &.{},
            &.{
                (try self.wip.debugValue(alloca)).toValue(),
                debug_local_var.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    } else {
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.value",
            &.{},
            &.{
                (try self.wip.debugValue(operand)).toValue(),
                debug_local_var.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    }
    return .none;
}

fn airAssembly(self: *FuncGen, inst: Air.Inst.Index) TodoError!Builder.Value {
    // Eventually, the Zig compiler needs to be reworked to have inline
    // assembly go through the same parsing code regardless of backend, and
    // have LLVM-flavored inline assembly be *output* from that assembler.
    // We don't have such an assembler implemented yet though. For now,
    // this implementation feeds the inline assembly code directly to LLVM.

    const o = self.object;
    const unwrapped_asm = self.air.unwrapAsm(inst);
    const is_volatile = unwrapped_asm.is_volatile;
    const gpa = self.gpa;

    const outputs = unwrapped_asm.outputs;
    const inputs = unwrapped_asm.inputs;

    var llvm_constraints: std.ArrayList(u8) = .empty;
    defer llvm_constraints.deinit(gpa);

    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // The exact number of return / parameter values depends on which output values
    // are passed by reference as indirect outputs (determined below).
    const max_return_count = outputs.len;
    const llvm_ret_types = try arena.alloc(Builder.Type, max_return_count);
    const llvm_ret_indirect = try arena.alloc(bool, max_return_count);
    const llvm_rw_vals = try arena.alloc(Builder.Value, max_return_count);

    const max_param_count = max_return_count + inputs.len + outputs.len;
    const llvm_param_types = try arena.alloc(Builder.Type, max_param_count);
    const llvm_param_values = try arena.alloc(Builder.Value, max_param_count);
    // This stores whether we need to add an elementtype attribute and
    // if so, the element type itself.
    const llvm_param_attrs = try arena.alloc(Builder.Type, max_param_count);
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const target = zcu.getTarget();

    var llvm_ret_i: usize = 0;
    var llvm_param_i: usize = 0;
    var total_i: usize = 0;

    var name_map: std.array_hash_map.String(u16) = .empty;
    try name_map.ensureUnusedCapacity(arena, max_param_count);

    var it = unwrapped_asm.iterateOutputs();
    while (it.next()) |output| {
        const constraint = output.constraint;
        const name = output.name;

        try llvm_constraints.ensureUnusedCapacity(gpa, 3);
        if (total_i != 0) {
            llvm_constraints.appendAssumeCapacity(',');
        }
        llvm_constraints.appendAssumeCapacity('=');

        if (output.operand != .none) {
            const output_inst = try self.resolveInst(output.operand);
            const output_ty = self.typeOf(output.operand);
            assert(output_ty.zigTypeTag(zcu) == .pointer);
            const elem_llvm_ty = try o.lowerType(output_ty.childType(zcu), .as_value);

            switch (constraint[0]) {
                '=' => {},
                '+' => llvm_rw_vals[output.index] = output_inst,
                else => return self.todo("unsupported output constraint on output type '{c}'", .{
                    constraint[0],
                }),
            }

            self.maybeMarkAllowZeroAccess(output_ty.ptrInfo(zcu));

            // Pass any non-return outputs indirectly, if the constraint accepts a memory location
            llvm_ret_indirect[output.index] = constraintAllowsMemory(constraint);
            if (llvm_ret_indirect[output.index]) {
                // Pass the result by reference as an indirect output (e.g. "=*m")
                llvm_constraints.appendAssumeCapacity('*');

                llvm_param_values[llvm_param_i] = output_inst;
                llvm_param_types[llvm_param_i] = output_inst.typeOfWip(&self.wip);
                llvm_param_attrs[llvm_param_i] = elem_llvm_ty;
                llvm_param_i += 1;
            } else {
                // Pass the result directly (e.g. "=r")
                llvm_ret_types[llvm_ret_i] = elem_llvm_ty;
                llvm_ret_i += 1;
            }
        } else {
            switch (constraint[0]) {
                '=' => {},
                else => return self.todo("unsupported output constraint on result type '{s}'", .{
                    constraint,
                }),
            }

            llvm_ret_indirect[output.index] = false;

            const ret_ty = self.typeOfIndex(inst);
            llvm_ret_types[llvm_ret_i] = try o.lowerType(ret_ty, .as_value);
            llvm_ret_i += 1;
        }

        // LLVM uses commas internally to separate different constraints,
        // alternative constraints are achieved with pipes.
        // We still allow the user to use commas in a way that is similar
        // to GCC's inline assembly.
        // http://llvm.org/docs/LangRef.html#constraint-codes
        var i: usize = 1;
        while (i < constraint.len) : (i += 1) switch (constraint[i]) {
            ',' => try llvm_constraints.append(gpa, '|'),
            '*' => {}, // Indirect outputs are handled above
            '{' => i += try appendRegister(gpa, &llvm_constraints, constraint[i..], target),
            else => |byte| try llvm_constraints.append(gpa, byte),
        };

        if (!std.mem.eql(u8, name, "_")) {
            const gop = name_map.getOrPutAssumeCapacity(name);
            if (gop.found_existing) return self.todo("duplicate asm output name '{s}'", .{name});
            gop.value_ptr.* = @intCast(total_i);
        }
        total_i += 1;
    }

    it = unwrapped_asm.iterateInputs();
    while (it.next()) |input| {
        const constraint = input.constraint;
        const name = input.name;

        const arg_llvm_value = try self.resolveInst(input.operand);
        const arg_ty = self.typeOf(input.operand);
        const is_by_ref = isByRef(arg_ty, zcu);
        if (is_by_ref) {
            if (constraintAllowsMemory(constraint)) {
                llvm_param_values[llvm_param_i] = arg_llvm_value;
                llvm_param_types[llvm_param_i] = arg_llvm_value.typeOfWip(&self.wip);
            } else {
                const alignment = arg_ty.abiAlignment(zcu).toLlvm();
                const arg_llvm_ty = try o.lowerType(arg_ty, .as_value);
                const load_inst = try self.wip.load(.normal, arg_llvm_ty, arg_llvm_value, alignment, "");
                llvm_param_values[llvm_param_i] = load_inst;
                llvm_param_types[llvm_param_i] = arg_llvm_ty;
            }
        } else {
            if (constraintAllowsRegister(constraint)) {
                llvm_param_values[llvm_param_i] = arg_llvm_value;
                llvm_param_types[llvm_param_i] = arg_llvm_value.typeOfWip(&self.wip);
            } else {
                const alignment = arg_ty.abiAlignment(zcu).toLlvm();
                const arg_ptr = try self.buildAlloca(arg_llvm_value.typeOfWip(&self.wip), alignment);
                try self.store(arg_ptr, .none, arg_llvm_value, arg_ty, .normal);
                llvm_param_values[llvm_param_i] = arg_ptr;
                llvm_param_types[llvm_param_i] = arg_ptr.typeOfWip(&self.wip);
            }
        }

        if (total_i != 0) try llvm_constraints.append(gpa, ',');
        // LLVM puts a constant for `r,m` into a constant pool, which WebAssembly does not have.
        const only_register = target.cpu.arch.isWasm() and !is_by_ref and constraintAllowsRegister(constraint);
        var i: usize = 0;
        while (i < constraint.len) : (i += 1) switch (constraint[i]) {
            ',' => try llvm_constraints.append(gpa, '|'),
            '{' => i += try appendRegister(gpa, &llvm_constraints, constraint[i..], target),
            'm' => try llvm_constraints.append(gpa, if (only_register) 'r' else 'm'),
            else => |byte| try llvm_constraints.append(gpa, byte),
        };

        if (!std.mem.eql(u8, name, "_")) {
            const gop = name_map.getOrPutAssumeCapacity(name);
            if (gop.found_existing) return self.todo("duplicate asm input name '{s}'", .{name});
            gop.value_ptr.* = @intCast(total_i);
        }

        // In the case of indirect inputs, LLVM requires the callsite to have
        // an elementtype(<ty>) attribute.
        llvm_param_attrs[llvm_param_i] = if (constraint[0] == '*') blk: {
            if (!is_by_ref) self.maybeMarkAllowZeroAccess(arg_ty.ptrInfo(zcu));

            break :blk try o.lowerType(if (is_by_ref) arg_ty else arg_ty.childType(zcu), .as_value);
        } else .none;

        llvm_param_i += 1;
        total_i += 1;
    }

    it = unwrapped_asm.iterateOutputs();
    while (it.next()) |output| {
        const constraint = output.constraint;

        if (constraint[0] != '+') continue;

        const rw_ty = self.typeOf(output.operand);
        const llvm_elem_ty = try o.lowerType(rw_ty.childType(zcu), .as_value);
        if (llvm_ret_indirect[output.index]) {
            llvm_param_values[llvm_param_i] = llvm_rw_vals[output.index];
            llvm_param_types[llvm_param_i] = llvm_rw_vals[output.index].typeOfWip(&self.wip);
        } else {
            const access_kind: Builder.MemoryAccessKind = if (rw_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;
            const loaded = try self.load(llvm_rw_vals[output.index], .none, rw_ty.childType(zcu), access_kind);
            llvm_param_values[llvm_param_i] = loaded;
            llvm_param_types[llvm_param_i] = llvm_elem_ty;
        }

        try llvm_constraints.print(gpa, ",{d}", .{output.index});

        // In the case of indirect inputs, LLVM requires the callsite to have
        // an elementtype(<ty>) attribute.
        llvm_param_attrs[llvm_param_i] = if (llvm_ret_indirect[output.index]) llvm_elem_ty else .none;

        llvm_param_i += 1;
        total_i += 1;
    }

    if (total_i != 0) try llvm_constraints.append(gpa, ',');
    const clobbers_val: Value = .fromInterned(unwrapped_asm.clobbers);
    const clobbers_ty = clobbers_val.typeOf(zcu);
    var clobbers_bigint_buf: Value.BigIntSpace = undefined;
    const clobbers_bigint = clobbers_val.toBigInt(&clobbers_bigint_buf, zcu);
    for (0..clobbers_ty.structFieldCount(zcu)) |field_index| {
        assert(clobbers_ty.fieldType(field_index, zcu).toIntern() == .bool_type);
        const limb_bits = @bitSizeOf(std.math.big.Limb);
        if (field_index / limb_bits >= clobbers_bigint.limbs.len) continue; // field is false
        switch (@as(u1, @truncate(clobbers_bigint.limbs[field_index / limb_bits] >> @intCast(field_index % limb_bits)))) {
            0 => continue, // field is false
            1 => {}, // field is true
        }
        const name = clobbers_ty.structFieldName(field_index, zcu).toSlice(ip).?;
        total_i += try appendConstraints(gpa, &llvm_constraints, name, target);
    }

    // We have finished scanning through all inputs/outputs, so the number of
    // parameters and return values is known.
    const param_count = llvm_param_i;
    const return_count = llvm_ret_i;

    // For some targets, Clang unconditionally adds some clobbers to all inline assembly.
    // While this is probably not strictly necessary, if we don't follow Clang's lead
    // here then we may risk tripping LLVM bugs since anything not used by Clang tends
    // to be buggy and regress often.
    switch (target.cpu.arch) {
        .x86_64, .x86 => {
            try llvm_constraints.appendSlice(gpa, "~{dirflag},~{fpsr},~{flags},");
            total_i += 3;
        },
        .mips, .mipsel, .mips64, .mips64el => {
            try llvm_constraints.appendSlice(gpa, "~{$1},");
            total_i += 1;
        },
        else => {},
    }

    if (std.mem.endsWith(u8, llvm_constraints.items, ",")) llvm_constraints.items.len -= 1;

    const asm_source = unwrapped_asm.source;

    // hackety hacks until stage2 has proper inline asm in the frontend.
    var rendered_template = std.array_list.Managed(u8).init(gpa);
    defer rendered_template.deinit();

    const State = enum { start, percent, input, modifier };

    var state: State = .start;

    var name_start: usize = undefined;
    var modifier_start: usize = undefined;
    for (asm_source, 0..) |byte, i| {
        switch (state) {
            .start => switch (byte) {
                '%' => state = .percent,
                '$' => try rendered_template.appendSlice("$$"),
                else => try rendered_template.append(byte),
            },
            .percent => switch (byte) {
                '%' => {
                    try rendered_template.append('%');
                    state = .start;
                },
                '[' => {
                    try rendered_template.append('$');
                    try rendered_template.append('{');
                    name_start = i + 1;
                    state = .input;
                },
                '=' => {
                    try rendered_template.appendSlice("${:uid}");
                    state = .start;
                },
                else => {
                    try rendered_template.append('%');
                    try rendered_template.append(byte);
                    state = .start;
                },
            },
            .input => switch (byte) {
                ']', ':' => {
                    const name = asm_source[name_start..i];

                    const index = name_map.get(name) orelse {
                        // we should validate the assembly in Sema; by now it is too late
                        return self.todo("unknown input or output name: '{s}'", .{name});
                    };
                    try rendered_template.print("{d}", .{index});
                    if (byte == ':') {
                        try rendered_template.append(':');
                        modifier_start = i + 1;
                        state = .modifier;
                    } else {
                        try rendered_template.append('}');
                        state = .start;
                    }
                },
                else => {},
            },
            .modifier => switch (byte) {
                ']' => {
                    try rendered_template.appendSlice(asm_source[modifier_start..i]);
                    try rendered_template.append('}');
                    state = .start;
                },
                else => {},
            },
        }
    }

    var attributes: Builder.FunctionAttributes.Wip = .{};
    defer attributes.deinit(&o.builder);
    for (llvm_param_attrs[0..param_count], 0..) |llvm_elem_ty, i| if (llvm_elem_ty != .none)
        try attributes.addParamAttr(i, .{ .elementtype = llvm_elem_ty }, &o.builder);

    const ret_llvm_ty = switch (return_count) {
        0 => .void,
        1 => llvm_ret_types[0],
        else => try o.builder.structType(.normal, llvm_ret_types),
    };
    const llvm_fn_ty = try o.builder.fnType(ret_llvm_ty, llvm_param_types[0..param_count], .normal);
    const call = try self.wip.callAsm(
        try attributes.finish(&o.builder),
        llvm_fn_ty,
        .{ .sideeffect = is_volatile },
        try o.builder.string(rendered_template.items),
        try o.builder.string(llvm_constraints.items),
        llvm_param_values[0..param_count],
        "",
    );

    var ret_val = call;
    llvm_ret_i = 0;
    for (outputs, 0..) |output, i| {
        if (llvm_ret_indirect[i]) continue;

        const output_value = if (return_count > 1)
            try self.wip.extractValue(call, &[_]u32{@intCast(llvm_ret_i)}, "")
        else
            call;

        if (output != .none) {
            const output_ptr = try self.resolveInst(output);
            const output_ptr_ty = self.typeOf(output);
            try self.store(
                output_ptr,
                output_ptr_ty.ptrAlignment(zcu),
                output_value,
                output_ptr_ty.childType(zcu),
                if (output_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal,
            );
        } else {
            ret_val = output_value;
        }
        llvm_ret_i += 1;
    }

    return ret_val;
}

fn airIsNonNull(
    self: *FuncGen,
    inst: Air.Inst.Index,
    operand_is_ptr: bool,
    cond: Builder.IntegerCondition,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const operand_ty = self.typeOf(un_op);
    const optional_ty = if (operand_is_ptr) operand_ty.childType(zcu) else operand_ty;
    const payload_ty = optional_ty.optionalChild(zcu);

    const access_kind: Builder.MemoryAccessKind =
        if (operand_is_ptr and operand_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    if (operand_is_ptr) self.maybeMarkAllowZeroAccess(operand_ty.ptrInfo(zcu));

    if (optional_ty.optionalReprIsPayload(zcu)) {
        const loaded = if (operand_is_ptr)
            try self.load(operand, operand_ty.ptrAlignment(zcu), optional_ty, access_kind)
        else
            operand;
        if (payload_ty.isSlice(zcu)) {
            const slice_ptr = try self.wip.extractValue(loaded, &.{0}, "");
            const ptr_ty = try o.builder.ptrType(llvm.toLlvmAddressSpace(
                payload_ty.ptrAddressSpace(zcu),
                zcu.getTarget(),
            ));
            return self.wip.icmp(cond, slice_ptr, try o.builder.nullValue(ptr_ty), "");
        }
        return self.wip.icmp(cond, loaded, try o.builder.zeroInitValue(try o.lowerType(optional_ty, .as_value)), "");
    }

    comptime assert(optional_layout_version == 3);

    if (!payload_ty.hasRuntimeBits(zcu)) {
        const loaded = if (operand_is_ptr)
            try self.load(operand, operand_ty.ptrAlignment(zcu), optional_ty, access_kind)
        else
            operand;
        return self.wip.icmp(cond, loaded, try o.builder.intValue(.i8, 0), "");
    }

    return self.optCmpNull(cond, optional_ty, operand, access_kind);
}

fn airIsErr(
    self: *FuncGen,
    inst: Air.Inst.Index,
    cond: Builder.IntegerCondition,
    operand_is_ptr: bool,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const operand_ty = self.typeOf(un_op);
    const err_union_ty = if (operand_is_ptr) operand_ty.childType(zcu) else operand_ty;
    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const zero_err = try o.builder.intValue(try o.errorIntType(.as_value), 0);

    const access_kind: Builder.MemoryAccessKind =
        if (operand_is_ptr and operand_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    if (err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
        return switch (cond) {
            .eq => .true, // 0 == 0
            .ne => .false, // 0 != 0
            else => unreachable,
        };
    }

    if (operand_is_ptr) self.maybeMarkAllowZeroAccess(operand_ty.ptrInfo(zcu));

    if (!payload_ty.hasRuntimeBits(zcu)) {
        const loaded = if (operand_is_ptr)
            try self.load(operand, operand_ty.ptrAlignment(zcu), err_union_ty, access_kind)
        else
            operand;
        return self.wip.icmp(cond, loaded, zero_err, "");
    }
    assert(isByRef(err_union_ty, zcu)); // error unions with runtime bits are always by-ref

    const err_align = if (operand_is_ptr)
        operand_ty.ptrAlignment(zcu).minStrict(Type.anyerror.abiAlignment(zcu))
    else
        .none;
    const err_field_ptr = try self.ptraddConst(operand, codegen.errUnionErrorOffset(payload_ty, zcu));
    const loaded = try self.load(err_field_ptr, err_align, .anyerror, access_kind);
    return self.wip.icmp(cond, loaded, zero_err, "");
}

fn airOptionalPayloadPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    // If `Type.optionalReprIsPayload`, then the address should be the same. Otherwise, optional
    // layouts always put the payload at offset 0, so... the address should still be the same.
    return operand;
}

fn airOptionalPayloadPtrSet(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    comptime assert(optional_layout_version == 3);

    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const optional_ptr_ty = self.typeOf(ty_op.operand);
    const optional_ty = optional_ptr_ty.childType(zcu);
    const payload_ty = optional_ty.optionalChild(zcu);

    const access_kind: Builder.MemoryAccessKind =
        if (optional_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    if (!payload_ty.hasRuntimeBits(zcu)) {
        self.maybeMarkAllowZeroAccess(optional_ptr_ty.ptrInfo(zcu));

        // We have a pointer to a i8. We need to set it to 1 and then return the same pointer.
        // Default alignment store because align of the non null bit is 1 anyway.
        try self.store(operand, .@"1", .true, .bool, access_kind);
        return operand;
    }
    if (optional_ty.optionalReprIsPayload(zcu)) {
        // The payload and the optional are the same value.
        // Setting to non-null will be done when the payload is set.
        return operand;
    }

    // First set the non-null bit. It's always immediately after the payload (no padding) because it
    // has alignment 1.
    const non_null_ptr = try self.ptraddConst(operand, payload_ty.abiSize(zcu));

    self.maybeMarkAllowZeroAccess(optional_ptr_ty.ptrInfo(zcu));

    // Default alignment store because align of the non null bit is 1 anyway.
    try self.store(non_null_ptr, .@"1", .true, .bool, access_kind);

    // Then return the payload pointer (only if it's used).
    if (self.liveness.isUnused(inst)) return .none;

    return operand; // payload is at offset 0
}

fn airOptionalPayload(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const optional_ty = self.typeOf(ty_op.operand);
    const payload_ty = self.typeOfIndex(inst);
    if (!payload_ty.hasRuntimeBits(zcu)) return .none;

    if (optional_ty.optionalReprIsPayload(zcu)) {
        // Payload value is the same as the optional value.
        return operand;
    }

    return self.optPayloadHandle(operand, optional_ty, false);
}

fn airErrUnionPayload(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try fg.resolveInst(ty_op.operand);
    const err_union_ty = fg.typeOf(ty_op.operand);
    const payload_ty = fg.typeOfIndex(inst);

    assert(payload_ty.hasRuntimeBits(zcu));
    assert(isByRef(err_union_ty, zcu)); // error unions are by-ref unless the payload lacks runtime bits

    const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
    const payload_ptr = try fg.ptraddConst(operand, payload_offset);
    return fg.load(payload_ptr, err_union_ty.abiAlignment(zcu).offset(payload_offset), payload_ty, .normal);
}

fn airErrUnionPayloadPtr(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try fg.resolveInst(ty_op.operand);
    const payload_ty = fg.typeOfIndex(inst).childType(zcu);
    return fg.ptraddConst(operand, codegen.errUnionPayloadOffset(payload_ty, zcu));
}

fn airErrUnionErr(
    self: *FuncGen,
    inst: Air.Inst.Index,
    operand_is_ptr: bool,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const operand_ty = self.typeOf(ty_op.operand);
    const err_union_ty = if (operand_is_ptr) operand_ty.childType(zcu) else operand_ty;

    const access_kind: Builder.MemoryAccessKind =
        if (operand_is_ptr and operand_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    const payload_ty = err_union_ty.errorUnionPayload(zcu);

    if (payload_ty.hasRuntimeBits(zcu)) {
        assert(isByRef(err_union_ty, zcu)); // error unions are by-ref unless the payload lacks runtime bits
    } else if (!operand_is_ptr) {
        return operand;
    }

    if (operand_is_ptr) self.maybeMarkAllowZeroAccess(operand_ty.ptrInfo(zcu));

    const ptr_align = if (operand_is_ptr) operand_ty.ptrAlignment(zcu) else err_union_ty.abiAlignment(zcu);

    const err_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
    const err_align = ptr_align.offset(err_offset);
    const err_ptr = try self.ptraddConst(operand, err_offset);

    return self.load(err_ptr, err_align, .anyerror, access_kind);
}

fn airErrUnionPayloadPtrSet(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const err_union_ptr_ty = self.typeOf(ty_op.operand);
    const err_union_ty = err_union_ptr_ty.childType(zcu);
    const err_union_ptr_align = err_union_ptr_ty.ptrAlignment(zcu);

    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const non_error_val = try o.builder.intValue(try o.errorIntType(.as_value), 0);

    const access_kind: Builder.MemoryAccessKind =
        if (err_union_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    self.maybeMarkAllowZeroAccess(err_union_ptr_ty.ptrInfo(zcu));

    {
        // First set the non-error value.
        const error_off = codegen.errUnionErrorOffset(payload_ty, zcu);
        const error_ptr = try self.ptraddConst(operand, error_off);
        try self.store(error_ptr, err_union_ptr_align.offset(error_off), non_error_val, .anyerror, access_kind);
    }

    // Then return the payload pointer (only if it is used).
    if (self.liveness.isUnused(inst)) return .none;
    return self.ptraddConst(operand, codegen.errUnionPayloadOffset(payload_ty, zcu));
}

fn airErrReturnTrace(self: *FuncGen, _: Air.Inst.Index) Allocator.Error!Builder.Value {
    assert(self.err_ret_trace != .none);
    return self.err_ret_trace;
}

fn airSetErrReturnTrace(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    self.err_ret_trace = try self.resolveInst(un_op);
    return .none;
}

fn airSaveErrReturnTraceIndex(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;

    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_ty = ty_pl.ty;
    const field_index = ty_pl.payload;

    assert(self.err_ret_trace != .none);

    const field_ty = struct_ty.fieldType(field_index, zcu);
    const field_offset = struct_ty.structFieldOffset(field_index, zcu);
    const field_align = struct_ty.abiAlignment(zcu).offset(field_offset);
    const field_ptr = try self.ptraddConst(self.err_ret_trace, field_offset);
    return self.load(field_ptr, field_align, field_ty, .normal);
}

fn airWrapOptional(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const payload_ty = self.typeOf(ty_op.operand);
    comptime assert(optional_layout_version == 3);
    assert(payload_ty.hasRuntimeBits(zcu));
    const operand = try self.resolveInst(ty_op.operand);
    const optional_ty = self.typeOfIndex(inst);
    if (optional_ty.optionalReprIsPayload(zcu)) return operand;
    assert(isByRef(optional_ty, zcu)); // optionals with runtime bits are by-ref unless `optionalReprIsPayload`
    const optional_ptr = try self.buildZigAlloca(optional_ty, .none);

    const payload_ptr = optional_ptr; // payload always at offset 0
    try self.store(payload_ptr, .none, operand, payload_ty, .normal);

    // Non-null bit immediately after payload (no padding because the bit has alignment 1).
    const non_null_ptr = try self.ptraddConst(optional_ptr, payload_ty.abiSize(zcu));
    try self.store(non_null_ptr, .none, .true, .bool, .normal);

    return optional_ptr;
}

fn airWrapErrUnionPayload(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const err_un_ty = self.typeOfIndex(inst);
    const operand = try self.resolveInst(ty_op.operand);
    const payload_ty = self.typeOf(ty_op.operand);
    assert(payload_ty.hasRuntimeBits(zcu));
    assert(isByRef(err_un_ty, zcu)); // error unions with runtime bits are always by-ref
    const ok_err_code = try o.builder.intValue(try o.errorIntType(.as_value), 0);

    const result_ptr = try self.buildZigAlloca(err_un_ty, .none);

    const err_ptr = try self.ptraddConst(result_ptr, codegen.errUnionErrorOffset(payload_ty, zcu));
    try self.store(err_ptr, .none, ok_err_code, .anyerror, .normal);

    const payload_ptr = try self.ptraddConst(result_ptr, codegen.errUnionPayloadOffset(payload_ty, zcu));
    try self.store(payload_ptr, .none, operand, payload_ty, .normal);

    return result_ptr;
}

fn airWrapErrUnionErr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const err_un_ty = self.typeOfIndex(inst);
    const payload_ty = err_un_ty.errorUnionPayload(zcu);
    const operand = try self.resolveInst(ty_op.operand);
    if (!payload_ty.hasRuntimeBits(zcu)) return operand;
    assert(isByRef(err_un_ty, zcu)); // error unions with runtime bits are always by-ref

    const result_ptr = try self.buildZigAlloca(err_un_ty, .none);

    const err_ptr = try self.ptraddConst(result_ptr, codegen.errUnionErrorOffset(payload_ty, zcu));
    try self.store(err_ptr, .none, operand, .anyerror, .normal);

    const payload_ptr = try self.ptraddConst(result_ptr, codegen.errUnionPayloadOffset(payload_ty, zcu));
    // TODO store undef to payload_ptr
    _ = payload_ptr;

    return result_ptr;
}

fn airWasmMemorySize(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const index = pl_op.payload;
    const llvm_usize = try o.lowerType(.usize, .as_value);
    return self.wip.callIntrinsic(.normal, .none, .@"wasm.memory.size", &.{llvm_usize}, &.{
        try o.builder.intValue(.i32, index),
    }, "");
}

fn airWasmMemoryGrow(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const index = pl_op.payload;
    const llvm_isize = try o.lowerType(.isize, .as_value);
    return self.wip.callIntrinsic(.normal, .none, .@"wasm.memory.grow", &.{llvm_isize}, &.{
        try o.builder.intValue(.i32, index), try self.resolveInst(pl_op.operand),
    }, "");
}

fn airRuntimeNavPtr(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const ty_nav = fg.air.instructions.items(.data)[@backingInt(inst)].ty_nav;
    const llvm_ptr = try o.lowerNavRef(ty_nav.nav);
    return llvm_ptr.toValue();
}

fn airMin(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isAnyFloat()) return self.buildFloatOp(.fmin, .normal, inst_ty, 2, .{ lhs, rhs });
    return self.wip.callIntrinsic(
        .normal,
        .none,
        if (scalar_ty.isSignedInt(zcu)) .smin else .umin,
        &.{try o.lowerType(inst_ty, .as_value)},
        &.{ lhs, rhs },
        "",
    );
}

fn airMax(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isAnyFloat()) return self.buildFloatOp(.fmax, .normal, inst_ty, 2, .{ lhs, rhs });
    return self.wip.callIntrinsic(
        .normal,
        .none,
        if (scalar_ty.isSignedInt(zcu)) .smax else .umax,
        &.{try o.lowerType(inst_ty, .as_value)},
        &.{ lhs, rhs },
        "",
    );
}

fn airSlice(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = self.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr = try self.resolveInst(bin_op.lhs);
    const len = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    return self.wip.buildAggregate(try self.object.lowerType(inst_ty, .as_value), &.{ ptr, len }, "");
}

fn airAdd(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isAnyFloat()) return self.buildFloatOp(.add, fast, inst_ty, 2, .{ lhs, rhs });
    return self.wip.bin(if (scalar_ty.isSignedInt(zcu)) .@"add nsw" else .@"add nuw", lhs, rhs, "");
}

fn airSafeArithmetic(
    fg: *FuncGen,
    inst: Air.Inst.Index,
    signed_intrinsic: Builder.Intrinsic,
    unsigned_intrinsic: Builder.Intrinsic,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;

    const bin_op = fg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try fg.resolveInst(bin_op.lhs);
    const rhs = try fg.resolveInst(bin_op.rhs);
    const inst_ty = fg.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    const intrinsic = if (scalar_ty.isSignedInt(zcu)) signed_intrinsic else unsigned_intrinsic;
    const llvm_inst_ty = try o.lowerType(inst_ty, .as_value);
    const results =
        try fg.wip.callIntrinsic(.normal, .none, intrinsic, &.{llvm_inst_ty}, &.{ lhs, rhs }, "");

    const overflow_bits = try fg.wip.extractValue(results, &.{1}, "");
    const overflow_bit = if (elementCount(inst_ty, zcu)) |len| try fg.reduceBools(.Or, overflow_bits, len) else overflow_bits;

    const fail_block = try fg.wip.block(1, "OverflowFail");
    const ok_block = try fg.wip.block(1, "OverflowOk");
    _ = try fg.wip.brCond(overflow_bit, fail_block, ok_block, .none);

    fg.wip.cursor = .{ .block = fail_block };
    try fg.buildSimplePanic(.integer_overflow);

    fg.wip.cursor = .{ .block = ok_block };
    return fg.wip.extractValue(results, &.{0}, "");
}

fn airAddWrap(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    return self.wip.bin(.add, lhs, rhs, "");
}

fn airAddSat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);
    assert(scalar_ty.zigTypeTag(zcu) == .int);
    return self.wip.callIntrinsic(
        .normal,
        .none,
        if (scalar_ty.isSignedInt(zcu)) .@"sadd.sat" else .@"uadd.sat",
        &.{try o.lowerType(inst_ty, .as_value)},
        &.{ lhs, rhs },
        "",
    );
}

fn airSub(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isAnyFloat()) return self.buildFloatOp(.sub, fast, inst_ty, 2, .{ lhs, rhs });
    return self.wip.bin(if (scalar_ty.isSignedInt(zcu)) .@"sub nsw" else .@"sub nuw", lhs, rhs, "");
}

fn airSubWrap(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    return self.wip.bin(.sub, lhs, rhs, "");
}

fn airSubSat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);
    assert(scalar_ty.zigTypeTag(zcu) == .int);
    return self.wip.callIntrinsic(
        .normal,
        .none,
        if (scalar_ty.isSignedInt(zcu)) .@"ssub.sat" else .@"usub.sat",
        &.{try o.lowerType(inst_ty, .as_value)},
        &.{ lhs, rhs },
        "",
    );
}

fn airMul(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isAnyFloat()) return self.buildFloatOp(.mul, fast, inst_ty, 2, .{ lhs, rhs });
    return self.wip.bin(if (scalar_ty.isSignedInt(zcu)) .@"mul nsw" else .@"mul nuw", lhs, rhs, "");
}

fn airMulWrap(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    return self.wip.bin(.mul, lhs, rhs, "");
}

fn airMulSat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);
    assert(scalar_ty.zigTypeTag(zcu) == .int);
    return self.wip.callIntrinsic(
        .normal,
        .none,
        if (scalar_ty.isSignedInt(zcu)) .@"smul.fix.sat" else .@"umul.fix.sat",
        &.{try o.lowerType(inst_ty, .as_value)},
        &.{ lhs, rhs, .@"0" },
        "",
    );
}

fn airDivFloat(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);

    return self.buildFloatOp(.div, fast, inst_ty, 2, .{ lhs, rhs });
}

fn airDivTrunc(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat()) {
        const result = try self.buildFloatOp(.div, fast, inst_ty, 2, .{ lhs, rhs });
        return self.buildFloatOp(.trunc, fast, inst_ty, 1, .{result});
    }
    return self.wip.bin(if (scalar_ty.isSignedInt(zcu)) .sdiv else .udiv, lhs, rhs, "");
}

fn airDivFloor(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat()) {
        const result = try self.buildFloatOp(.div, fast, inst_ty, 2, .{ lhs, rhs });
        return self.buildFloatOp(.floor, fast, inst_ty, 1, .{result});
    }
    if (scalar_ty.isSignedInt(zcu)) {
        const scalar_llvm_ty = try o.lowerType(scalar_ty, .as_value);
        const inst_llvm_ty = try o.lowerType(inst_ty, .as_value);

        const ExpectedContents = [std.math.big.int.calcTwosCompLimbCount(256)]std.math.big.Limb;
        var bfa_buf: ExpectedContents = undefined;
        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), self.gpa);
        const allocator = bfa.allocator();

        const scalar_bits = scalar_ty.intInfo(zcu).bits;
        var smin_big_int: std.math.big.int.Mutable = .{
            .limbs = try allocator.alloc(
                std.math.big.Limb,
                std.math.big.int.calcTwosCompLimbCount(scalar_bits),
            ),
            .len = undefined,
            .positive = undefined,
        };
        defer allocator.free(smin_big_int.limbs);
        smin_big_int.setTwosCompIntLimit(.min, .signed, scalar_bits);
        const smin = try o.builder.splatValue(inst_llvm_ty, try o.builder.bigIntConst(
            scalar_llvm_ty,
            smin_big_int.toConst(),
        ));

        const div = try self.wip.bin(.sdiv, lhs, rhs, "divFloor.div");
        const rem = try self.wip.bin(.srem, lhs, rhs, "divFloor.rem");
        const rhs_sign = try self.wip.bin(.@"and", rhs, smin, "divFloor.rhs_sign");
        const rem_xor_rhs_sign = try self.wip.bin(.xor, rem, rhs_sign, "divFloor.rem_xor_rhs_sign");
        const need_correction = try self.wip.icmp(.ugt, rem_xor_rhs_sign, smin, "divFloor.need_correction");
        const correction = try self.wip.cast(.sext, need_correction, inst_llvm_ty, "divFloor.correction");
        return self.wip.bin(.@"add nsw", div, correction, "divFloor");
    }
    return self.wip.bin(.udiv, lhs, rhs, "");
}

fn airDivCeil(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat()) {
        const result = try self.buildFloatOp(.div, fast, inst_ty, 2, .{ lhs, rhs });
        return self.buildFloatOp(.ceil, fast, inst_ty, 1, .{result});
    }
    if (scalar_ty.isSignedInt(zcu)) {
        const scalar_llvm_ty = try o.lowerType(scalar_ty, .as_value);
        const inst_llvm_ty = try o.lowerType(inst_ty, .as_value);

        const ExpectedContents = [std.math.big.int.calcTwosCompLimbCount(256)]std.math.big.Limb;
        var bfa_buf: ExpectedContents = undefined;
        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), self.gpa);
        const allocator = bfa.allocator();

        const scalar_bits = scalar_ty.intInfo(zcu).bits;
        var smin_big_int: std.math.big.int.Mutable = .{
            .limbs = try allocator.alloc(
                std.math.big.Limb,
                std.math.big.int.calcTwosCompLimbCount(scalar_bits),
            ),
            .len = undefined,
            .positive = undefined,
        };
        defer allocator.free(smin_big_int.limbs);
        smin_big_int.setTwosCompIntLimit(.min, .signed, scalar_bits);
        const smin = try o.builder.splatValue(inst_llvm_ty, try o.builder.bigIntConst(
            scalar_llvm_ty,
            smin_big_int.toConst(),
        ));

        const zero = try o.builder.splatValue(
            inst_llvm_ty,
            try o.builder.intConst(scalar_llvm_ty, 0),
        );

        const div = try self.wip.bin(.sdiv, lhs, rhs, "divCeil.div");
        const rem = try self.wip.bin(.srem, lhs, rhs, "divCeil.rem");

        const rhs_sign = try self.wip.bin(.@"and", rhs, smin, "divCeil.rhs_sign");
        const rem_xor_rhs_sign = try self.wip.bin(.xor, rem, rhs_sign, "divCeil.rem_xor_rhs_sign");

        const need_correction = try self.wip.icmp(.sgt, rem_xor_rhs_sign, zero, "divCeil.need_correction");

        const correction = try self.wip.cast(.zext, need_correction, inst_llvm_ty, "divCeil.correction");
        return self.wip.bin(.@"add nsw", div, correction, "divCeil");
    } else {
        const scalar_llvm_ty = try o.lowerType(scalar_ty, .as_value);
        const inst_llvm_ty = try o.lowerType(inst_ty, .as_value);

        const zero = try o.builder.splatValue(
            inst_llvm_ty,
            try o.builder.intConst(scalar_llvm_ty, 0),
        );

        const div = try self.wip.bin(.udiv, lhs, rhs, "divCeil.div");
        const rem = try self.wip.bin(.urem, lhs, rhs, "divCeil.rem");

        const rem_nonzero = try self.wip.icmp(.ne, rem, zero, "divCeil.rem_nonzero");
        const correction = try self.wip.cast(.zext, rem_nonzero, inst_llvm_ty, "divCeil.correction");

        return self.wip.bin(.@"add nuw", div, correction, "divCeil");
    }
}

fn airDivExact(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat()) return self.buildFloatOp(.div, fast, inst_ty, 2, .{ lhs, rhs });
    return self.wip.bin(
        if (scalar_ty.isSignedInt(zcu)) .@"sdiv exact" else .@"udiv exact",
        lhs,
        rhs,
        "",
    );
}

fn airRem(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat())
        return self.buildFloatOp(.fmod, fast, inst_ty, 2, .{ lhs, rhs });
    return self.wip.bin(if (scalar_ty.isSignedInt(zcu))
        .srem
    else
        .urem, lhs, rhs, "");
}

fn airMod(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    const inst_ty = self.typeOfIndex(inst);
    const scalar_ty = inst_ty.scalarType(zcu);

    if (scalar_ty.isRuntimeFloat()) {
        // See `floatModBlockPayload` of `Air.Legalize`.
        const rem = try self.buildFloatOp(.fmod, fast, inst_ty, 2, .{ lhs, rhs });
        const zero = if (isByRef(inst_ty, zcu)) zero: {
            const zero = try o.builder.zeroInitConst(try o.lowerType(inst_ty, .in_memory));
            break :zero try o.lowerConstRef(zero, inst_ty.abiAlignment(zcu).toLlvm());
        } else try o.builder.zeroInitConst(try o.lowerType(inst_ty, .as_value));
        const lhs_negative = try self.buildFloatCmp(fast, .lt, inst_ty, .{ lhs, zero.toValue() });
        const rhs_negative = try self.buildFloatCmp(fast, .lt, inst_ty, .{ rhs, zero.toValue() });
        const lhs_nonzero = try self.buildFloatCmp(fast, .neq, inst_ty, .{ lhs, zero.toValue() });
        const signs_differ = try self.wip.bin(.xor, lhs_negative, rhs_negative, "");
        const adjust = try self.wip.bin(.@"and", signs_differ, lhs_nonzero, "");

        // With fast-math flags, LLVM would replace `sum - rhs` by `rem`, which has the wrong sign.
        const sum = try self.buildFloatOp(.add, .normal, inst_ty, 2, .{ rem, rhs });
        const is_rhs = try self.buildFloatCmp(.normal, .eq, inst_ty, .{ sum, rhs });
        const wrapped = try self.buildFloatOp(.sub, .normal, inst_ty, 2, .{ sum, rhs });
        const adjusted = try self.selectFloats(fast, is_rhs, wrapped, sum, inst_ty);
        return self.selectFloats(fast, adjust, adjusted, rem, inst_ty);
    }
    if (scalar_ty.isSignedInt(zcu)) {
        const ExpectedContents = [std.math.big.int.calcTwosCompLimbCount(256)]std.math.big.Limb;
        var bfa_buf: ExpectedContents = undefined;
        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), self.gpa);
        const allocator = bfa.allocator();

        const inst_llvm_ty = try o.lowerType(inst_ty, .as_value);
        const scalar_bits = scalar_ty.intInfo(zcu).bits;
        var smin_big_int: std.math.big.int.Mutable = .{
            .limbs = try allocator.alloc(
                std.math.big.Limb,
                std.math.big.int.calcTwosCompLimbCount(scalar_bits),
            ),
            .len = undefined,
            .positive = undefined,
        };
        defer allocator.free(smin_big_int.limbs);
        smin_big_int.setTwosCompIntLimit(.min, .signed, scalar_bits);
        const smin = try o.builder.splatValue(inst_llvm_ty, try o.builder.bigIntConst(
            try o.lowerType(scalar_ty, .as_value),
            smin_big_int.toConst(),
        ));

        const rem = try self.wip.bin(.srem, lhs, rhs, "mod.rem");
        const rhs_sign = try self.wip.bin(.@"and", rhs, smin, "mod.rhs_sign");
        const rem_xor_rhs_sign = try self.wip.bin(.xor, rem, rhs_sign, "mod.rem_xor_rhs_sign");
        const need_correction = try self.wip.icmp(.ugt, rem_xor_rhs_sign, smin, "mod.need_correction");
        const zero = try o.builder.zeroInitValue(inst_llvm_ty);
        const correction = try self.wip.select(.normal, need_correction, rhs, zero, "mod.correction");
        return self.wip.bin(.@"add nsw", correction, rem, "mod");
    }
    return self.wip.bin(.urem, lhs, rhs, "");
}

fn airPtrAdd(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = self.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_or_slice = try self.resolveInst(bin_op.lhs);
    const index = try self.resolveInst(bin_op.rhs);
    const ptr_ty = self.typeOf(bin_op.lhs);
    const elem_ty = ptr_ty.indexableElem(zcu);
    const ptr = switch (ptr_ty.ptrSize(zcu)) {
        .one, .many, .c => ptr_or_slice,
        .slice => try self.wip.extractValue(ptr_or_slice, &.{0}, ""),
    };
    return self.ptraddScaled(ptr, index, elem_ty.abiSize(zcu));
}

fn airPtrSub(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = self.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_or_slice = try self.resolveInst(bin_op.lhs);
    const llvm_usize_ty = try o.lowerType(.usize, .as_value);
    const ptr_ty = self.typeOf(bin_op.lhs);
    const elem_ty = ptr_ty.indexableElem(zcu);
    const ptr = switch (ptr_ty.ptrSize(zcu)) {
        .one, .many, .c => ptr_or_slice,
        .slice => try self.wip.extractValue(ptr_or_slice, &.{0}, ""),
    };
    const scale_val = try o.builder.intValue(llvm_usize_ty, -@as(i65, elem_ty.abiSize(zcu)));
    const positive_index = try self.resolveInst(bin_op.rhs);
    const negative_offset = try self.wip.bin(.@"mul nsw", positive_index, scale_val, "");
    return self.wip.gep(.inbounds, .i8, ptr, &.{negative_offset}, "");
}

fn airOverflow(
    self: *FuncGen,
    inst: Air.Inst.Index,
    signed_intrinsic: Builder.Intrinsic,
    unsigned_intrinsic: Builder.Intrinsic,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.Bin, ty_pl.payload).data;

    const lhs = try self.resolveInst(extra.lhs);
    const rhs = try self.resolveInst(extra.rhs);

    const lhs_ty = self.typeOf(extra.lhs);
    const scalar_ty = lhs_ty.scalarType(zcu);
    const inst_ty = self.typeOfIndex(inst);
    assert(isByRef(inst_ty, zcu)); // auto structs are by-ref

    const intrinsic = if (scalar_ty.isSignedInt(zcu)) signed_intrinsic else unsigned_intrinsic;
    const llvm_lhs_ty = try o.lowerType(lhs_ty, .as_value);
    const results =
        try self.wip.callIntrinsic(.normal, .none, intrinsic, &.{llvm_lhs_ty}, &.{ lhs, rhs }, "");

    const result_val = try self.wip.extractValue(results, &.{0}, "");
    const overflow_bit = try self.wip.extractValue(results, &.{1}, "");

    const result_alignment = inst_ty.abiAlignment(zcu);
    const alloca_inst = try self.buildZigAlloca(inst_ty, .none);

    {
        // Store to 'result: IntType' field
        const field_off = inst_ty.structFieldOffset(0, zcu);
        const field_ptr = try self.ptraddConst(alloca_inst, field_off);
        try self.store(field_ptr, result_alignment.offset(field_off), result_val, lhs_ty, .normal);
    }

    {
        // Store to 'overflow: u1' field
        const field_off = inst_ty.structFieldOffset(1, zcu);
        const field_ptr = try self.ptraddConst(alloca_inst, field_off);
        try self.store(field_ptr, result_alignment.offset(field_off), overflow_bit, inst_ty.fieldType(1, zcu), .normal);
    }

    return alloca_inst;
}

fn buildElementwiseCall(
    fg: *FuncGen,
    fn_name: Builder.StrtabString,
    fn_info: Object.FuncInfo,
    arg_values: []const Builder.Value,
    vector_len: ?u32,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const llvm_fn = try fg.object.getLibcFunction(fg.pt, fn_name, fn_info);

    const iterations = vector_len orelse 1;
    const ret_ty: Type = .fromInterned(fn_info.return_type);
    const ret_is_by_ref = isByRef(ret_ty, zcu);
    if (iterations > 1 and (fn_info.return_type == .void_type or ret_is_by_ref) and
        for (fn_info.param_types) |param_type| {
            if (!isByRef(.fromInterned(param_type), zcu)) break false;
        } else true)
    {
        const entry_block = fg.wip.cursor.block;
        const loop_block = try fg.wip.block(2, "elementwise.loop");
        const done_block = try fg.wip.block(1, "elementwise.done");

        const result_ptr = if (fn_info.return_type == .void_type) .none else result_ptr: {
            const ret_llvm_ty = try o.lowerType(ret_ty, .in_memory);
            break :result_ptr try fg.buildAlloca(
                if (vector_len) |len| try o.builder.arrayType(len, ret_llvm_ty) else ret_llvm_ty,
                ret_ty.abiAlignment(zcu).toLlvm(),
            );
        };
        _ = try fg.wip.br(loop_block);

        fg.wip.cursor = .{ .block = loop_block };
        const index = try fg.wip.phi(.i32, "elementwise.index");

        var arg_elems_buf: [3]Builder.Value = undefined;
        const arg_elems = arg_elems_buf[0..arg_values.len];
        for (arg_elems, fn_info.param_types, arg_values) |*arg_elem, param_type, arg_value| {
            const arg_elem_ptr = try fg.ptraddScaled(arg_value, index.toValue(), Type.fromInterned(param_type).abiSize(zcu));
            arg_elem.* = try fg.load(arg_elem_ptr, .none, .fromInterned(param_type), .normal);
        }
        const result_elem = try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, arg_elems);
        if (fn_info.return_type == .void_type) {
            assert(result_elem == .none);
        } else if (result_elem != .none) {
            const result_elem_ptr = try fg.ptraddScaled(result_ptr, index.toValue(), ret_ty.abiSize(zcu));
            try fg.store(result_elem_ptr, .none, result_elem, ret_ty, .normal);
        }

        const next_index = try fg.wip.bin(.@"add nuw", index.toValue(), try o.builder.intValue(.i32, 1), "elementwise.next_index");
        index.finish(&.{ try o.builder.intValue(.i32, 0), next_index }, &.{ entry_block, loop_block }, &fg.wip);
        const is_done = try fg.wip.icmp(.eq, next_index, try o.builder.intValue(.i32, iterations), "elementwise.is_done");
        _ = try fg.wip.brCond(is_done, done_block, loop_block, .none);

        fg.wip.cursor = .{ .block = done_block };
        return result_ptr;
    }

    var result = if (fn_info.return_type == .void_type) .none else if (ret_is_by_ref) result: {
        const ret_llvm_ty = try o.lowerType(ret_ty, .in_memory);
        break :result try fg.buildAlloca(
            if (vector_len) |len| try o.builder.arrayType(len, ret_llvm_ty) else ret_llvm_ty,
            ret_ty.abiAlignment(zcu).toLlvm(),
        );
    } else if (vector_len) |len| try o.builder.poisonValue(
        try o.builder.vectorType(.normal, len, try o.lowerType(ret_ty, .as_value)),
    ) else .none;
    for (0..iterations) |index| {
        const index_value = try o.builder.intValue(.i32, index);
        var arg_elems_buf: [3]Builder.Value = undefined;
        const arg_elems = arg_elems_buf[0..arg_values.len];
        for (arg_elems, fn_info.param_types, arg_values) |*arg_elem_value, param_type, arg_value| {
            const arg_ty: Type = .fromInterned(param_type);
            if (isByRef(arg_ty, zcu)) {
                const arg_elem_ptr = try fg.ptraddConst(arg_value, index * arg_ty.abiSize(zcu));
                arg_elem_value.* = try fg.load(arg_elem_ptr, .none, .fromInterned(param_type), .normal);
            } else if (vector_len) |_| {
                arg_elem_value.* = try fg.wip.extractElement(arg_value, index_value, "elementwise.arg_elem");
            } else arg_elem_value.* = arg_value;
        }
        const result_elem = try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, arg_elems);
        if (fn_info.return_type == .void_type) {
            assert(result_elem == .none);
        } else if (ret_is_by_ref) {
            const result_elem_ptr = try fg.ptraddConst(result, index * ret_ty.abiSize(zcu));
            try fg.store(result_elem_ptr, .none, result_elem, ret_ty, .normal);
        } else if (vector_len) |_| {
            result = try fg.wip.insertElement(result, result_elem, index_value, "elementwise.result");
        } else {
            assert(result == .none);
            result = result_elem;
        }
    }
    return result;
}

/// Creates a floating point comparison by lowering to the appropriate
/// hardware instruction or softfloat routine for the target
fn buildFloatCmp(
    fg: *FuncGen,
    fast: Builder.FastMathKind,
    pred: math.CompareOperator,
    ty: Type,
    params: [2]Builder.Value,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const scalar_ty = ty.scalarType(zcu);

    if (intrinsicsAllowed(.compiler_rt, scalar_ty, target)) {
        const cond: Builder.FloatCondition = switch (pred) {
            .eq => .oeq,
            .neq => .une,
            .lt => .olt,
            .lte => .ole,
            .gt => .ogt,
            .gte => .oge,
        };
        return fg.wip.fcmp(fast, cond, params[0], params[1], "");
    }

    const fn_name = try o.builder.strtabStringFmt("__{s}{s}f2", .{
        switch (pred) {
            .neq => "ne",
            .eq => "eq",
            .lt => "lt",
            .lte => "le",
            .gt => "gt",
            .gte => "ge",
        },
        compilerRtFloatAbbrev(target, scalar_ty.floatBits(target)),
    });
    const result = try fg.buildElementwiseCall(fn_name, .{
        .cc = target.cCallingConvention().?,
        .param_types = &.{ scalar_ty.toIntern(), scalar_ty.toIntern() },
        .return_type = .i32_type,
    }, &params, elementCount(ty, zcu));
    return fg.wip.icmp(switch (pred) {
        .eq => .eq,
        .neq => .ne,
        .lt => .slt,
        .lte => .sle,
        .gt => .sgt,
        .gte => .sge,
    }, result, try o.builder.splatValue(result.typeOfWip(&fg.wip), .@"0"), "");
}

const FloatOp = enum {
    add,
    ceil,
    cos,
    div,
    exp,
    exp2,
    fabs,
    floor,
    fma,
    fmax,
    fmin,
    fmod,
    log,
    log10,
    log2,
    mul,
    neg,
    round,
    sin,
    sqrt,
    sub,
    tan,
    trunc,
};

/// Creates a floating point operation (add, sub, fma, sqrt, exp, etc.)
/// by lowering to the appropriate hardware instruction or softfloat
/// routine for the target
fn buildFloatOp(
    fg: *FuncGen,
    comptime op: FloatOp,
    fast: Builder.FastMathKind,
    ty: Type,
    comptime params_len: usize,
    params: [params_len]Builder.Value,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    const scalar_ty = ty.scalarType(zcu);

    switch (op) {
        // Some operations are dedicated LLVM instructions, not available as intrinsics
        .neg => if (intrinsicsAllowed(.compiler_rt, scalar_ty, target)) return fg.wip.un(.fneg, params[0], ""),
        .add, .sub, .mul, .div, .fmod => if (intrinsicsAllowed(switch (op) {
            else => unreachable,
            .add, .sub, .mul, .div => .compiler_rt,
            .fmod => .libc,
        }, scalar_ty, target)) return fg.wip.bin(switch (fast) {
            .normal => switch (op) {
                .add => .fadd,
                .sub => .fsub,
                .mul => .fmul,
                .div => .fdiv,
                .fmod => .frem,
                else => unreachable,
            },
            .fast => switch (op) {
                .add => .@"fadd fast",
                .sub => .@"fsub fast",
                .mul => .@"fmul fast",
                .div => .@"fdiv fast",
                .fmod => .@"frem fast",
                else => unreachable,
            },
        }, params[0], params[1], ""),
        .fma,
        .fmax,
        .fmin,
        .ceil,
        .cos,
        .exp,
        .exp2,
        .fabs,
        .floor,
        .log,
        .log10,
        .log2,
        .round,
        .sin,
        .sqrt,
        .tan,
        .trunc,
        => if (intrinsicsAllowed(.libc, scalar_ty, target)) return fg.wip.callIntrinsic(fast, .none, switch (op) {
            .fma => .fma,
            .fmax => .maxnum,
            .fmin => .minnum,
            .ceil => .ceil,
            .cos => .cos,
            .exp => .exp,
            .exp2 => .exp2,
            .fabs => .fabs,
            .floor => .floor,
            .log => .log,
            .log10 => .log10,
            .log2 => .log2,
            .round => .round,
            .sin => .sin,
            .sqrt => .sqrt,
            .tan => .tan,
            .trunc => .trunc,
            else => unreachable,
        }, &.{try o.lowerType(ty, .as_value)}, &params, ""),
    }

    const float_bits = scalar_ty.floatBits(target);
    const fn_name = switch (op) {
        // In these cases we can generate a softfloat operation by modifying the sign bit using a bitwise operation.
        .neg, .fabs => if (isByRef(scalar_ty, zcu)) {
            const is_vector = ty.toIntern() != scalar_ty.toIntern();
            const result_ptr = try fg.buildZigAlloca(ty, .none);
            const entry_block = fg.wip.cursor.block;
            const loop_block, const done_block, const llvm_usize_ty, const offset, const elem, const result_elem = if (is_vector) loop: {
                const loop_block = try fg.wip.block(2, "neg_fabs.loop");
                const done_block = try fg.wip.block(1, "neg_fabs.done");
                _ = try fg.wip.br(loop_block);

                fg.wip.cursor = .{ .block = loop_block };
                const llvm_usize_ty = try o.lowerType(.usize, .as_value);
                const offset = try fg.wip.phi(llvm_usize_ty, "neg_fabs.offset");
                break :loop .{
                    loop_block,
                    done_block,
                    llvm_usize_ty,
                    offset,
                    try fg.ptraddScaled(params[0], offset.toValue(), 1),
                    try fg.ptraddScaled(result_ptr, offset.toValue(), 1),
                };
            } else .{ undefined, undefined, undefined, undefined, params[0], result_ptr };
            switch (scalar_ty.floatBits(target)) {
                else => unreachable,
                80 => {
                    const f80_layout = o.softF80Layout(.{}) catch unreachable;
                    const mantissa = try fg.load(
                        try fg.ptraddConst(elem, f80_layout.mantissa_offset),
                        f80_layout.alignment.offset(f80_layout.mantissa_offset),
                        .u64,
                        .normal,
                    );
                    const exponent = try fg.load(
                        try fg.ptraddConst(elem, f80_layout.exponent_offset),
                        f80_layout.alignment.offset(f80_layout.exponent_offset),
                        .u16,
                        .normal,
                    );
                    const exponent_sign_bit: u16 = 1 << (16 - 1);
                    const updated_exponent = try fg.wip.bin(switch (op) {
                        else => unreachable,
                        .neg => .xor,
                        .fabs => .@"and",
                    }, exponent, try o.builder.intValue(.i16, switch (op) {
                        else => unreachable,
                        .neg => exponent_sign_bit,
                        .fabs => exponent_sign_bit - 1,
                    }), "neg_fabs.updated_exponent");
                    try fg.store(
                        try fg.ptraddConst(result_elem, f80_layout.mantissa_offset),
                        f80_layout.alignment.offset(f80_layout.mantissa_offset),
                        mantissa,
                        .u64,
                        .normal,
                    );
                    try fg.store(
                        try fg.ptraddConst(result_elem, f80_layout.exponent_offset),
                        f80_layout.alignment.offset(f80_layout.exponent_offset),
                        updated_exponent,
                        .u16,
                        .normal,
                    );
                },
                128 => {
                    const f128_layout = o.softF128Layout(.{}) catch unreachable;
                    const lo = try fg.load(
                        try fg.ptraddConst(elem, f128_layout.lo_offset),
                        f128_layout.alignment.offset(f128_layout.lo_offset),
                        .u64,
                        .normal,
                    );
                    const hi = try fg.load(
                        try fg.ptraddConst(elem, f128_layout.hi_offset),
                        f128_layout.alignment.offset(f128_layout.hi_offset),
                        .u64,
                        .normal,
                    );
                    const hi_sign_bit: u64 = 1 << (64 - 1);
                    const updated_hi = try fg.wip.bin(switch (op) {
                        else => unreachable,
                        .neg => .xor,
                        .fabs => .@"and",
                    }, hi, try o.builder.intValue(.i64, switch (op) {
                        else => unreachable,
                        .neg => hi_sign_bit,
                        .fabs => hi_sign_bit - 1,
                    }), "neg_fabs.updated_hi");
                    try fg.store(
                        try fg.ptraddConst(result_elem, f128_layout.lo_offset),
                        f128_layout.alignment.offset(f128_layout.lo_offset),
                        lo,
                        .u64,
                        .normal,
                    );
                    try fg.store(
                        try fg.ptraddConst(result_elem, f128_layout.hi_offset),
                        f128_layout.alignment.offset(f128_layout.hi_offset),
                        updated_hi,
                        .u64,
                        .normal,
                    );
                },
            }
            if (is_vector) {
                const next_offset = try fg.wip.bin(.@"add nuw", offset.toValue(), try o.builder.intValue(llvm_usize_ty, scalar_ty.abiSize(zcu)), "neg_fabs.next_offset");
                offset.finish(&.{ try o.builder.intValue(llvm_usize_ty, 0), next_offset }, &.{ entry_block, loop_block }, &fg.wip);
                const is_done = try fg.wip.icmp(.eq, next_offset, try o.builder.intValue(llvm_usize_ty, ty.abiSize(zcu)), "neg_fabs.is_done");
                _ = try fg.wip.brCond(is_done, done_block, loop_block, .none);

                fg.wip.cursor = .{ .block = done_block };
            }
            return result_ptr;
        } else {
            const int_ty = try o.builder.intType(@intCast(float_bits));
            const cast_ty = if (elementCount(ty, zcu)) |len| try o.builder.vectorType(.normal, len, int_ty) else int_ty;
            const sign_bit = @as(u128, 1) << @intCast(float_bits - 1);
            const bitwise_rhs = try o.builder.splatValue(cast_ty, try o.builder.intConst(int_ty, switch (op) {
                else => unreachable,
                .neg => sign_bit,
                .fabs => sign_bit - 1,
            }));
            const bitcasted_operand = try fg.wip.cast(.bitcast, params[0], cast_ty, "");
            const result = try fg.wip.bin(switch (op) {
                else => unreachable,
                .neg => .xor,
                .fabs => .@"and",
            }, bitcasted_operand, bitwise_rhs, "");
            const llvm_ty = try o.lowerType(ty, .as_value);
            return fg.wip.cast(.bitcast, result, llvm_ty, "");
        },
        .add, .sub, .div, .mul => try o.builder.strtabStringFmt("__{s}{s}f3", .{
            @tagName(op), compilerRtFloatAbbrev(target, float_bits),
        }),
        .ceil,
        .cos,
        .exp,
        .exp2,
        .floor,
        .fma,
        .fmax,
        .fmin,
        .fmod,
        .log,
        .log10,
        .log2,
        .round,
        .sin,
        .sqrt,
        .tan,
        .trunc,
        => try o.builder.strtabStringFmt("{s}{s}{s}", .{
            libcFloatPrefix(float_bits), @tagName(op), libcFloatSuffix(float_bits),
        }),
    };
    return fg.buildElementwiseCall(fn_name, .{
        .cc = target.cCallingConvention().?,
        .param_types = &@as([params_len]InternPool.Index, @splat(scalar_ty.toIntern())),
        .return_type = scalar_ty.toIntern(),
    }, &params, elementCount(ty, zcu));
}

/// Creates a floating point cast operation by lowering to the specified softfloat routine.
fn buildFloatCastCall(
    fg: *FuncGen,
    dest_ty: Type,
    fn_name: Builder.StrtabString,
    operand_ty: Type,
    operand: Builder.Value,
) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;
    return fg.buildElementwiseCall(fn_name, .{
        .cc = zcu.getTarget().cCallingConvention().?,
        .param_types = &.{operand_ty.scalarType(zcu).toIntern()},
        .return_type = dest_ty.scalarType(zcu).toIntern(),
    }, &.{operand}, elementCount(operand_ty, zcu));
}

fn airMulAdd(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = self.air.extraData(Air.Bin, pl_op.payload).data;

    const mulend1 = try self.resolveInst(extra.lhs);
    const mulend2 = try self.resolveInst(extra.rhs);
    const addend = try self.resolveInst(pl_op.operand);

    const ty = self.typeOfIndex(inst);
    return self.buildFloatOp(.fma, .normal, ty, 3, .{ mulend1, mulend2, addend });
}

fn airShlWithOverflow(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.Bin, ty_pl.payload).data;

    const lhs = try self.resolveInst(extra.lhs);
    const rhs = try self.resolveInst(extra.rhs);

    const lhs_ty = self.typeOf(extra.lhs);
    if (lhs_ty.isVector(zcu) and !self.typeOf(extra.rhs).isVector(zcu)) {
        // `Sema` does not currently emit this pattern---instead it is specific to `Air.Legalize`
        // features which we do not use. Therefore this branch is currently impossible.
        unreachable;
    }

    const lhs_scalar_ty = lhs_ty.scalarType(zcu);

    const dest_ty = self.typeOfIndex(inst);
    assert(isByRef(dest_ty, zcu)); // auto structs are by-ref

    const casted_rhs = try self.wip.conv(.unsigned, rhs, .unsigned, try o.lowerType(lhs_ty, .as_value), "");

    const result = try self.wip.bin(.shl, lhs, casted_rhs, "");
    const reconstructed = try self.wip.bin(if (lhs_scalar_ty.isSignedInt(zcu))
        .ashr
    else
        .lshr, result, casted_rhs, "");

    const overflow_bit = try self.wip.icmp(.ne, lhs, reconstructed, "");

    const result_alignment = dest_ty.abiAlignment(zcu);
    const alloca_inst = try self.buildZigAlloca(dest_ty, .none);

    {
        // Store to 'result: IntType' field
        const field_off = dest_ty.structFieldOffset(0, zcu);
        const field_ptr = try self.ptraddConst(alloca_inst, field_off);
        try self.store(field_ptr, result_alignment.offset(field_off), result, lhs_ty, .normal);
    }

    {
        // Store to 'overflow: u1' field
        const field_off = dest_ty.structFieldOffset(1, zcu);
        const field_ptr = try self.ptraddConst(alloca_inst, field_off);
        try self.store(field_ptr, result_alignment.offset(field_off), overflow_bit, dest_ty.fieldType(1, zcu), .normal);
    }

    return alloca_inst;
}

fn airAnd(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    return self.wip.bin(.@"and", lhs, rhs, "");
}

fn airOr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    return self.wip.bin(.@"or", lhs, rhs, "");
}

fn airXor(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);
    return self.wip.bin(.xor, lhs, rhs, "");
}

fn airShlExact(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    const lhs_ty = self.typeOf(bin_op.lhs);
    if (lhs_ty.isVector(zcu) and !self.typeOf(bin_op.rhs).isVector(zcu)) {
        // `Sema` does not currently emit this pattern---instead it is specific to `Air.Legalize`
        // features which we do not use. Therefore this branch is currently impossible.
        unreachable;
    }
    const lhs_scalar_ty = lhs_ty.scalarType(zcu);

    const casted_rhs = try self.wip.conv(.unsigned, rhs, .unsigned, try o.lowerType(lhs_ty, .as_value), "");
    return self.wip.bin(if (lhs_scalar_ty.isSignedInt(zcu))
        .@"shl nsw"
    else
        .@"shl nuw", lhs, casted_rhs, "");
}

fn airShl(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    const lhs_ty = self.typeOf(bin_op.lhs);
    if (lhs_ty.isVector(zcu) and !self.typeOf(bin_op.rhs).isVector(zcu)) {
        // `Sema` does not currently emit this pattern---instead it is specific to `Air.Legalize`
        // features which we do not use. Therefore this branch is currently impossible.
        unreachable;
    }
    const casted_rhs = try self.wip.conv(.unsigned, rhs, .unsigned, try o.lowerType(lhs_ty, .as_value), "");
    return self.wip.bin(.shl, lhs, casted_rhs, "");
}

fn airShlSat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    const lhs_ty = self.typeOf(bin_op.lhs);
    const lhs_info = lhs_ty.intInfo(zcu);
    const llvm_lhs_ty = try o.lowerType(lhs_ty, .as_value);
    const llvm_lhs_scalar_ty = try o.lowerType(lhs_ty.scalarType(zcu), .as_value);

    const rhs_ty = self.typeOf(bin_op.rhs);
    if (lhs_ty.isVector(zcu) and !rhs_ty.isVector(zcu)) {
        // `Sema` does not currently emit this pattern---instead it is specific to `Air.Legalize`
        // features which we do not use. Therefore this branch is currently impossible.
        unreachable;
    }
    const rhs_info = rhs_ty.intInfo(zcu);
    assert(rhs_info.signedness == .unsigned);
    const llvm_rhs_ty = try o.lowerType(rhs_ty, .as_value);
    const llvm_rhs_scalar_ty = try o.lowerType(rhs_ty.scalarType(zcu), .as_value);

    const result = try self.wip.callIntrinsic(
        .normal,
        .none,
        switch (lhs_info.signedness) {
            .signed => .@"sshl.sat",
            .unsigned => .@"ushl.sat",
        },
        &.{llvm_lhs_ty},
        &.{ lhs, try self.wip.conv(.unsigned, rhs, .unsigned, llvm_lhs_ty, "") },
        "",
    );

    // LLVM langref says "If b is (statically or dynamically) equal to or
    // larger than the integer bit width of the arguments, the result is a
    // poison value."
    // However Zig semantics says that saturating shift left can never produce
    // undefined; instead it saturates.
    if (rhs_info.bits <= math.log2_int(u16, lhs_info.bits)) return result;
    const bits = try o.builder.splatValue(
        llvm_rhs_ty,
        try o.builder.intConst(llvm_rhs_scalar_ty, lhs_info.bits),
    );
    const in_range = try self.wip.icmp(.ult, rhs, bits, "");
    const lhs_sat = lhs_sat: switch (lhs_info.signedness) {
        .signed => {
            const zero = try o.builder.splatValue(
                llvm_lhs_ty,
                try o.builder.intConst(llvm_lhs_scalar_ty, 0),
            );
            const smin = try o.builder.splatValue(
                llvm_lhs_ty,
                try minIntConst(&o.builder, lhs_ty, llvm_lhs_ty, zcu),
            );
            const smax = try o.builder.splatValue(
                llvm_lhs_ty,
                try maxIntConst(&o.builder, lhs_ty, llvm_lhs_ty, zcu),
            );
            const lhs_lt_zero = try self.wip.icmp(.slt, lhs, zero, "");
            const slimit = try self.wip.select(.normal, lhs_lt_zero, smin, smax, "");
            const lhs_eq_zero = try self.wip.icmp(.eq, lhs, zero, "");
            break :lhs_sat try self.wip.select(.normal, lhs_eq_zero, zero, slimit, "");
        },
        .unsigned => {
            const zero = try o.builder.splatValue(
                llvm_lhs_ty,
                try o.builder.intConst(llvm_lhs_scalar_ty, 0),
            );
            const umax = try o.builder.splatValue(
                llvm_lhs_ty,
                try o.builder.intConst(llvm_lhs_scalar_ty, -1),
            );
            const lhs_eq_zero = try self.wip.icmp(.eq, lhs, zero, "");
            break :lhs_sat try self.wip.select(.normal, lhs_eq_zero, zero, umax, "");
        },
    };
    return self.wip.select(.normal, in_range, result, lhs_sat, "");
}

fn airShr(self: *FuncGen, inst: Air.Inst.Index, is_exact: bool) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;

    const lhs = try self.resolveInst(bin_op.lhs);
    const rhs = try self.resolveInst(bin_op.rhs);

    const lhs_ty = self.typeOf(bin_op.lhs);
    if (lhs_ty.isVector(zcu) and !self.typeOf(bin_op.rhs).isVector(zcu)) {
        // `Sema` does not currently emit this pattern---instead it is specific to `Air.Legalize`
        // features which we do not use. Therefore this branch is currently impossible.
        unreachable;
    }
    const lhs_scalar_ty = lhs_ty.scalarType(zcu);

    const casted_rhs = try self.wip.conv(.unsigned, rhs, .unsigned, try o.lowerType(lhs_ty, .as_value), "");
    const is_signed_int = lhs_scalar_ty.isSignedInt(zcu);

    return self.wip.bin(if (is_exact)
        if (is_signed_int) .@"ashr exact" else .@"lshr exact"
    else if (is_signed_int) .ashr else .lshr, lhs, casted_rhs, "");
}

fn airAbs(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const operand_ty = self.typeOf(ty_op.operand);
    const scalar_ty = operand_ty.scalarType(zcu);

    switch (scalar_ty.zigTypeTag(zcu)) {
        .int => return self.wip.callIntrinsic(
            .normal,
            .none,
            .abs,
            &.{try o.lowerType(operand_ty, .as_value)},
            &.{ operand, .false },
            "",
        ),
        .float => return self.buildFloatOp(.fabs, .normal, operand_ty, 1, .{operand}),
        else => unreachable,
    }
}

fn airIntCast(fg: *FuncGen, inst: Air.Inst.Index, safety: bool) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const dest_ty = fg.typeOfIndex(inst);
    const dest_llvm_ty = try o.lowerType(dest_ty, .as_value);
    const operand = try fg.resolveInst(ty_op.operand);
    const operand_ty = fg.typeOf(ty_op.operand);
    const operand_info = operand_ty.intInfo(zcu);
    const dest_info = dest_ty.intInfo(zcu);

    const dest_is_enum = dest_ty.zigTypeTag(zcu) == .@"enum";

    bounds_check: {
        const dest_scalar = dest_ty.scalarType(zcu);
        const operand_scalar = operand_ty.scalarType(zcu);

        const have_min_check, const have_max_check = c: {
            const dest_pos_bits = dest_info.bits - @intFromBool(dest_info.signedness == .signed);
            const operand_pos_bits = operand_info.bits - @intFromBool(operand_info.signedness == .signed);

            const dest_allows_neg = dest_info.signedness == .signed and dest_info.bits > 0;
            const operand_maybe_neg = operand_info.signedness == .signed and operand_info.bits > 0;

            break :c .{
                operand_maybe_neg and (!dest_allows_neg or dest_info.bits < operand_info.bits),
                dest_pos_bits < operand_pos_bits,
            };
        };

        if (!have_min_check and !have_max_check) break :bounds_check;

        const operand_llvm_ty = try o.lowerType(operand_ty, .as_value);
        const operand_scalar_llvm_ty = try o.lowerType(operand_scalar, .as_value);

        const is_vector = elementCount(operand_ty, zcu) != null;
        assert(operand_ty.isVector(zcu) == dest_ty.isVector(zcu));

        const panic_id: Zcu.SimplePanicId = if (dest_is_enum) .invalid_enum_value else .integer_out_of_bounds;

        if (have_min_check) {
            const min_const_scalar = try minIntConst(&o.builder, dest_scalar, operand_scalar_llvm_ty, zcu);
            const min_val = if (is_vector) try o.builder.splatValue(operand_llvm_ty, min_const_scalar) else min_const_scalar.toValue();
            const ok_maybe_vec = try fg.cmp(.normal, .gte, operand_ty, operand, min_val);
            const ok = if (is_vector) try fg.reduceBools(.And, ok_maybe_vec, operand_ty.vectorLen(zcu)) else ok_maybe_vec;
            if (safety) {
                const fail_block = try fg.wip.block(1, "IntMinFail");
                const ok_block = try fg.wip.block(1, "IntMinOk");
                _ = try fg.wip.brCond(ok, ok_block, fail_block, .none);
                fg.wip.cursor = .{ .block = fail_block };
                try fg.buildSimplePanic(panic_id);
                fg.wip.cursor = .{ .block = ok_block };
            } else {
                _ = try fg.wip.callIntrinsic(.normal, .none, .assume, &.{}, &.{ok}, "");
            }
        }

        if (have_max_check) {
            const max_const_scalar = try maxIntConst(&o.builder, dest_scalar, operand_scalar_llvm_ty, zcu);
            const max_val = if (is_vector) try o.builder.splatValue(operand_llvm_ty, max_const_scalar) else max_const_scalar.toValue();
            const ok_maybe_vec = try fg.cmp(.normal, .lte, operand_ty, operand, max_val);
            const ok = if (is_vector) try fg.reduceBools(.And, ok_maybe_vec, operand_ty.vectorLen(zcu)) else ok_maybe_vec;
            if (safety) {
                const fail_block = try fg.wip.block(1, "IntMaxFail");
                const ok_block = try fg.wip.block(1, "IntMaxOk");
                _ = try fg.wip.brCond(ok, ok_block, fail_block, .none);
                fg.wip.cursor = .{ .block = fail_block };
                try fg.buildSimplePanic(panic_id);
                fg.wip.cursor = .{ .block = ok_block };
            } else {
                _ = try fg.wip.callIntrinsic(.normal, .none, .assume, &.{}, &.{ok}, "");
            }
        }
    }

    const result = try fg.wip.conv(
        .fromStdLang(operand_info.signedness),
        operand,
        .fromStdLang(dest_info.signedness),
        dest_llvm_ty,
        "",
    );

    if (safety and dest_is_enum and !dest_ty.isNonexhaustiveEnum(zcu)) {
        const llvm_fn = try o.getIsNamedEnumValueFunction(dest_ty);
        const is_valid_enum_val = try fg.wip.call(
            .normal,
            .fastcc,
            .none,
            llvm_fn.typeOf(&o.builder),
            llvm_fn.toValue(&o.builder),
            &.{result},
            "",
        );
        const fail_block = try fg.wip.block(1, "ValidEnumFail");
        const ok_block = try fg.wip.block(1, "ValidEnumOk");
        _ = try fg.wip.brCond(is_valid_enum_val, ok_block, fail_block, .none);
        fg.wip.cursor = .{ .block = fail_block };
        try fg.buildSimplePanic(.invalid_enum_value);
        fg.wip.cursor = .{ .block = ok_block };
    }

    return result;
}

fn airTrunc(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const dest_llvm_ty = try self.object.lowerType(self.typeOfIndex(inst), .as_value);
    return self.wip.cast(.trunc, operand, dest_llvm_ty, "");
}

fn airFptrunc(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const operand_ty = self.typeOf(ty_op.operand);
    const operand_scalar_ty = operand_ty.scalarType(zcu);
    const dest_ty = self.typeOfIndex(inst);
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const target = zcu.getTarget();

    if (intrinsicsAllowed(.compiler_rt, dest_scalar_ty, target) and
        intrinsicsAllowed(.compiler_rt, operand_scalar_ty, target))
        return self.wip.cast(.fptrunc, operand, try o.lowerType(dest_ty, .as_value), "");
    const dest_bits = dest_scalar_ty.floatBits(target);
    const src_bits = operand_scalar_ty.floatBits(target);
    const fn_name = try o.builder.strtabStringFmt("__trunc{s}f{s}f2", .{
        compilerRtFloatAbbrev(target, src_bits), compilerRtFloatAbbrev(target, dest_bits),
    });
    return self.buildFloatCastCall(dest_ty, fn_name, operand_ty, operand);
}

fn airFpext(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const operand_ty = self.typeOf(ty_op.operand);
    const operand_scalar_ty = operand_ty.scalarType(zcu);
    const dest_ty = self.typeOfIndex(inst);
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const target = zcu.getTarget();

    if (intrinsicsAllowed(.compiler_rt, dest_scalar_ty, target) and
        intrinsicsAllowed(.compiler_rt, operand_scalar_ty, target))
        return self.wip.cast(.fpext, operand, try o.lowerType(dest_ty, .as_value), "");
    const dest_bits = dest_scalar_ty.floatBits(target);
    const src_bits = operand_scalar_ty.floatBits(target);
    const fn_name = try o.builder.strtabStringFmt("__extend{s}f{s}f2", .{
        compilerRtFloatAbbrev(target, src_bits), compilerRtFloatAbbrev(target, dest_bits),
    });
    return self.buildFloatCastCall(dest_ty, fn_name, operand_ty, operand);
}

fn airBitCast(fg: *FuncGen, inst: Air.Inst.Index, safety: bool) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;

    const air_datas = fg.air.instructions.items(.data);
    var operand_ref = air_datas[@backingInt(inst)].ty_op.operand;
    // LLVM would make one cast out of two in a row, which can be one that `bitCast` avoids.
    while (operand_ref.toIndex()) |operand_inst| switch (fg.air.instructions.items(.tag)[@backingInt(operand_inst)]) {
        .bit_cast, .bit_cast_safe => operand_ref = air_datas[@backingInt(operand_inst)].ty_op.operand,
        else => break,
    };
    const operand_ty = fg.typeOf(operand_ref);
    const dest_ty = fg.typeOfIndex(inst);
    var operand = try fg.resolveInst(operand_ref);

    // We have the following `Air.Legalize` features enabled:
    //
    // * `.scalarize_bit_cast_array`
    // * `.scalarize_bit_cast_vector_non_elementwise` (big-endian only)
    //
    // That means that on big-endian, the `bit_cast` instructions we might see are limited to the following:
    //
    // * bool/int/float <-> bool/int/float
    // * `@Vector(n, A)` <-> `@Vector(n, B)`
    //
    // While on little-endian, the `bit_cast` instructions we might see can be any of the following:
    //
    // * bool/int/float/`@Vector(n, A)` <-> bool/int/float/`@Vector(m, B)`

    if (isByRef(operand_ty, zcu)) {
        if (isByRef(dest_ty, zcu)) {
            const target = zcu.getTarget();
            // Converting between equivalent floats with the same repr.
            if (dest_ty.scalarType(zcu).floatBits(target) == operand_ty.scalarType(zcu).floatBits(target)) return operand;
        }
        operand = try fg.bitsFromSoftFloat(operand, operand_ty);
    }

    if (isByRef(dest_ty, zcu)) return fg.softFloatFromBits(operand, dest_ty);

    const llvm_dest_ty = try o.lowerType(dest_ty, .as_value);
    const result = if (hasWrongBits(operand_ty, zcu) or hasWrongBits(dest_ty, zcu)) result: {
        if (operand.typeOfWip(&fg.wip) == llvm_dest_ty) break :result operand;
        const int_ty = try o.builder.intType(@intCast(dest_ty.bitSize(zcu)));
        const as_int = if (operand_ty.isVector(zcu)) try fg.vectorToInt(operand, operand_ty, int_ty) else operand;
        break :result if (dest_ty.isVector(zcu)) try fg.intToVector(as_int, int_ty, dest_ty) else as_int;
    } else try fg.bitCast(operand, llvm_dest_ty);
    if (safety and dest_ty.zigTypeTag(zcu) == .@"enum" and !dest_ty.isNonexhaustiveEnum(zcu)) {
        const llvm_fn = try o.getIsNamedEnumValueFunction(dest_ty);
        const is_valid_enum_val = try fg.wip.call(
            .normal,
            .fastcc,
            .none,
            llvm_fn.typeOf(&o.builder),
            llvm_fn.toValue(&o.builder),
            &.{result},
            "",
        );
        const fail_block = try fg.wip.block(1, "ValidEnumFail");
        const ok_block = try fg.wip.block(1, "ValidEnumOk");
        _ = try fg.wip.brCond(is_valid_enum_val, ok_block, fail_block, .none);
        fg.wip.cursor = .{ .block = fail_block };
        try fg.buildSimplePanic(.invalid_enum_value);
        fg.wip.cursor = .{ .block = ok_block };
    }
    return result;
}

/// Same as a `bitcast`, but LLVM 22 takes elements from the wrong bits in casts between two vectors if neither element
/// size is a multiple of the other one, such as `<2 x i160>` to `<5 x i64>`. InstCombine and constant folding do that.
/// A cast through an integer does not help, because LLVM makes one cast out of two. It also makes such a cast out of a
/// shift and a truncation, if a part of an integer is used that was a vector before: `<2 x i160>` to `i320` to `i64`.
///
/// So for these casts, this calculates the result from the elements. They only exist on little-endian, because
/// `Air.Legalize` scalarizes casts between types with different lengths on big-endian.
fn bitCast(fg: *FuncGen, operand: Builder.Value, dest_ty: Builder.Type) Allocator.Error!Builder.Value {
    const builder = &fg.object.builder;
    const operand_ty = operand.typeOfWip(&fg.wip);
    const operand_bits: u64 = operand_ty.scalarBits(builder);
    const dest_bits: u64 = dest_ty.scalarBits(builder);
    const is_right = if (!operand_ty.isVector(builder))
        true
    else if (dest_ty.isVector(builder))
        operand_bits % dest_bits == 0 or dest_bits % operand_bits == 0
    else if (!dest_ty.isInteger(builder))
        true
    else for (2..@intCast(dest_bits)) |part_bits| {
        if (dest_bits % part_bits == 0 and operand_bits % part_bits != 0 and part_bits % operand_bits != 0) break false;
    } else true;
    if (is_right) return fg.wip.cast(.bitcast, operand, dest_ty, "");
    assert(fg.object.zcu.getTarget().cpu.arch.endian() == .little);

    const ints = try fg.castToInts(operand);
    if (!dest_ty.isVector(builder)) return fg.extractBits(ints, 0, dest_bits);
    const dest_int_ty = try builder.intType(@intCast(dest_bits));
    var dest = try builder.poisonValue(try dest_ty.changeScalar(dest_int_ty, builder));
    for (0..dest_ty.vectorLen(builder)) |index| {
        const elem = try fg.extractBits(ints, index * dest_bits, dest_bits);
        dest = try fg.wip.insertElement(dest, elem, try builder.intValue(.i32, index), "");
    }
    return fg.wip.cast(.bitcast, dest, dest_ty, "");
}

/// Casts a float to an integer, or a vector of floats to a vector of integers.
fn castToInts(fg: *FuncGen, operand: Builder.Value) Allocator.Error!Builder.Value {
    const builder = &fg.object.builder;
    const operand_ty = operand.typeOfWip(&fg.wip);
    const int_ty = try builder.intType(operand_ty.scalarBits(builder));
    return fg.wip.cast(.bitcast, operand, try operand_ty.changeScalar(int_ty, builder), "");
}

/// Returns `len` bits of an integer, or of a vector of integers that has the lowest bits in the first element, as an
/// integer. See `bitCast`.
fn extractBits(fg: *FuncGen, ints: Builder.Value, offset: u64, len: u64) Allocator.Error!Builder.Value {
    const builder = &fg.object.builder;
    const ints_ty = ints.typeOfWip(&fg.wip);
    const elem_ty = ints_ty.scalarType(builder);
    const elem_bits: u64 = elem_ty.scalarBits(builder);
    const result_ty = try builder.intType(@intCast(len));
    const first: usize = @intCast(offset / elem_bits);
    const end: usize = @intCast(@divCeil(offset + len, elem_bits));

    if (offset % elem_bits == 0 and len % elem_bits == 0 and end - first > 1) {
        // See `bitCast`.
        assert(fg.object.zcu.getTarget().cpu.arch.endian() == .little);
        if (std.math.isPowerOfTwo(len)) {
            // No part of these can be wrong.
            const mask = try fg.gpa.alloc(Builder.Constant, end - first);
            defer fg.gpa.free(mask);
            for (mask, first..) |*mask_elem, index| mask_elem.* = try builder.intConst(.i32, index);
            const mask_ty = try builder.vectorType(.normal, @intCast(mask.len), .i32);
            // `Builder` looks up the type of the result, so it must exist.
            _ = try ints_ty.changeLength(@intCast(mask.len), builder);
            const elems = try fg.wip.shuffleVector(
                ints,
                try builder.poisonValue(ints_ty),
                try builder.vectorValue(mask_ty, mask),
                "",
            );
            return fg.wip.cast(.bitcast, elems, result_ty, "");
        }
        // LLVM makes one cast out of all elements with shifts, but not out of parts with a power of two bits.
        var int: Builder.Value = .none;
        var int_len: u64 = 0;
        while (int_len < len) {
            const part_len = std.math.floorPowerOfTwo(u64, len - int_len);
            var part = try fg.wip.cast(.zext, try fg.extractBits(ints, offset + int_len, part_len), result_ty, "");
            if (int_len != 0) {
                part = try fg.wip.bin(.@"shl nuw", part, try builder.intValue(result_ty, int_len), "");
                part = try fg.wip.bin(.@"or", int, part, "");
            }
            int = part;
            int_len += part_len;
        }
        return int;
    }

    // If the last element has more bits than the result needs, its shift would lose them. AggressiveInstCombine ignores
    // that if it makes one load out of the loads of all elements, and then the result has these bits. It only does that
    // for elements with a power of two bits, so put all bits of these together first.
    const is_wide = len > elem_bits and std.math.isPowerOfTwo(elem_bits);
    const int_offset = if (is_wide) first * elem_bits else offset;
    const int_ty = if (is_wide) try builder.intType(@intCast((end - first) * elem_bits)) else result_ty;
    var int: Builder.Value = .none;
    for (first..end) |index| {
        const elem_offset = index * elem_bits;
        var part = if (ints_ty.isVector(builder))
            try fg.wip.extractElement(ints, try builder.intValue(.i32, index), "")
        else
            ints;
        if (elem_offset < int_offset)
            part = try fg.wip.bin(.lshr, part, try builder.intValue(elem_ty, int_offset - elem_offset), "");
        part = try fg.wip.conv(.unsigned, part, .unneeded, int_ty, "");
        if (elem_offset > int_offset)
            part = try fg.wip.bin(.shl, part, try builder.intValue(int_ty, elem_offset - int_offset), "");
        int = if (int == .none) part else try fg.wip.bin(.@"or", int, part, "");
    }
    if (offset != int_offset) int = try fg.wip.bin(.lshr, int, try builder.intValue(int_ty, offset - int_offset), "");
    return fg.wip.conv(.unsigned, int, .unneeded, result_ty, "");
}

/// Returns the bits of an `f80` or `f128` that is by-ref, or of a vector of them, as integers.
fn bitsFromSoftFloat(fg: *FuncGen, operand: Builder.Value, operand_ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    assert(isByRef(operand_ty, zcu));
    const operand_scalar_ty = operand_ty.scalarType(zcu);
    const scalar_bits = operand_scalar_ty.floatBits(zcu.getTarget());
    const len = elementCount(operand_ty, zcu);

    const operand_scalar_size = operand_scalar_ty.abiSize(zcu);
    var result = if (len) |l|
        try o.builder.poisonValue(try o.builder.vectorType(.normal, l, try o.intType(scalar_bits, .as_value)))
    else
        undefined;
    for (0..len orelse 1) |index| {
        const result_elem = result_elem: switch (scalar_bits) {
            else => unreachable,
            80 => {
                const f80_layout = o.softF80Layout(.{}) catch unreachable;
                const mantissa = try fg.load(
                    try fg.ptraddConst(operand, operand_scalar_size * index + f80_layout.mantissa_offset),
                    f80_layout.alignment.offset(f80_layout.mantissa_offset),
                    .u64,
                    .normal,
                );
                const exponent = try fg.load(
                    try fg.ptraddConst(operand, operand_scalar_size * index + f80_layout.exponent_offset),
                    f80_layout.alignment.offset(f80_layout.exponent_offset),
                    .u16,
                    .normal,
                );
                const casted_mantissa = try fg.wip.cast(.zext, mantissa, .i80, "bitCast.casted_mantissa");
                const casted_exponent = try fg.wip.cast(.zext, exponent, .i80, "bitCast.casted_exponent");
                const shifted_exponent = try fg.wip.bin(.@"shl nuw", casted_exponent, try o.builder.intValue(.i80, 64), "bitCast.shifted_exponent");
                break :result_elem try fg.wip.bin(.@"or", casted_mantissa, shifted_exponent, "bitCast.result_elem");
            },
            128 => {
                const f128_layout = o.softF128Layout(.{}) catch unreachable;
                const lo = try fg.load(
                    try fg.ptraddConst(operand, operand_scalar_size * index + f128_layout.lo_offset),
                    f128_layout.alignment.offset(f128_layout.lo_offset),
                    .u64,
                    .normal,
                );
                const hi = try fg.load(
                    try fg.ptraddConst(operand, operand_scalar_size * index + f128_layout.hi_offset),
                    f128_layout.alignment.offset(f128_layout.hi_offset),
                    .u64,
                    .normal,
                );
                const casted_lo = try fg.wip.cast(.zext, lo, .i128, "bitCast.casted_lo");
                const casted_hi = try fg.wip.cast(.zext, hi, .i128, "bitCast.casted_hi");
                const shifted_hi = try fg.wip.bin(.@"shl nuw", casted_hi, try o.builder.intValue(.i128, 64), "bitCast.shifted_hi");
                break :result_elem try fg.wip.bin(.@"or", casted_lo, shifted_hi, "bitCast.result_elem");
            },
        };
        result = if (len) |_|
            try fg.wip.insertElement(result, result_elem, try o.builder.intValue(.i32, index), "elementwise.result")
        else
            result_elem;
    }
    return result;
}

/// The opposite of `bitsFromSoftFloat`. `operand` can have any type with the size of all bits.
fn softFloatFromBits(fg: *FuncGen, operand: Builder.Value, dest_ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    assert(isByRef(dest_ty, zcu));
    const dest_scalar_ty = dest_ty.scalarType(zcu);
    const scalar_bits = dest_scalar_ty.floatBits(zcu.getTarget());

    // These parts are taken directly from `operand`, because LLVM would make one cast out of two, see `bitCast`.
    const ints = try fg.castToInts(operand);
    const dest_scalar_size = dest_scalar_ty.abiSize(zcu);
    const result_ptr = try fg.buildZigAlloca(dest_ty, .none);
    for (0..elementCount(dest_ty, zcu) orelse 1) |index| {
        const offset = index * scalar_bits;
        switch (scalar_bits) {
            else => unreachable,
            80 => {
                const f80_layout = o.softF80Layout(.{}) catch unreachable;
                const mantissa = try fg.extractBits(ints, offset, 64);
                const exponent = try fg.extractBits(ints, offset + 64, 16);
                try fg.store(
                    try fg.ptraddConst(result_ptr, dest_scalar_size * index + f80_layout.mantissa_offset),
                    f80_layout.alignment.offset(f80_layout.mantissa_offset),
                    mantissa,
                    .u64,
                    .normal,
                );
                try fg.store(
                    try fg.ptraddConst(result_ptr, dest_scalar_size * index + f80_layout.exponent_offset),
                    f80_layout.alignment.offset(f80_layout.exponent_offset),
                    exponent,
                    .u16,
                    .normal,
                );
            },
            128 => {
                const f128_layout = o.softF128Layout(.{}) catch unreachable;
                const lo = try fg.extractBits(ints, offset, 64);
                const hi = try fg.extractBits(ints, offset + 64, 64);
                try fg.store(
                    try fg.ptraddConst(result_ptr, dest_scalar_size * index + f128_layout.lo_offset),
                    f128_layout.alignment.offset(f128_layout.lo_offset),
                    lo,
                    .u64,
                    .normal,
                );
                try fg.store(
                    try fg.ptraddConst(result_ptr, dest_scalar_size * index + f128_layout.hi_offset),
                    f128_layout.alignment.offset(f128_layout.hi_offset),
                    hi,
                    .u64,
                    .normal,
                );
            },
        }
    }
    return result_ptr;
}

fn airNopCast(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = fg.typeOf(ty_op.operand);
    const dest_ty = fg.typeOfIndex(inst);
    assert(isByRef(operand_ty, zcu) == isByRef(dest_ty, zcu));
    assert(operand_ty.abiSize(zcu) == dest_ty.abiSize(zcu));
    return fg.resolveInst(ty_op.operand);
}

fn airPtrFromInt(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = fg.typeOf(ty_op.operand);
    const dest_ty = fg.typeOfIndex(inst);
    assert(operand_ty.scalarType(zcu).toIntern() == .usize_type);
    assert(dest_ty.scalarType(zcu).isPtrAtRuntime(zcu));

    const operand = try fg.resolveInst(ty_op.operand);
    const llvm_dest_ty = try o.lowerType(dest_ty, .as_value);
    return fg.wip.cast(.inttoptr, operand, llvm_dest_ty, "");
}

fn airIntFromPtr(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = fg.typeOf(ty_op.operand);
    const dest_ty = fg.typeOfIndex(inst);
    assert(operand_ty.scalarType(zcu).isPtrAtRuntime(zcu));
    assert(dest_ty.scalarType(zcu).toIntern() == .usize_type);

    const operand = try fg.resolveInst(ty_op.operand);
    const llvm_dest_ty = try o.lowerType(dest_ty, .as_value);
    return fg.wip.cast(.ptrtoint, operand, llvm_dest_ty, "");
}

fn airUnionFromEnum(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const enum_ty = fg.typeOf(ty_op.operand);
    const union_ty = fg.typeOfIndex(inst);
    const enum_val = try fg.resolveInst(ty_op.operand);
    const union_ptr = try fg.buildZigAlloca(union_ty, .none);
    try fg.store(union_ptr, .none, enum_val, enum_ty, .normal);
    return union_ptr;
}

fn airArg(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const pt = self.pt;
    const zcu = o.zcu;
    const arg_val = self.args[self.arg_index];
    self.arg_index += 1;

    // llvm does not support debug info for naked function arguments
    if (self.is_naked) return arg_val;

    const inst_ty = self.typeOfIndex(inst);

    const func = zcu.funcInfo(zcu.navValue(self.nav_index).toIntern());
    const func_zir = func.zir_body_inst.resolveFull(&zcu.intern_pool).?;
    const file = zcu.fileByIndex(func_zir.file);

    const mod = file.mod.?;
    if (mod.strip) return arg_val;
    const arg = self.air.instructions.items(.data)[@backingInt(inst)].arg;
    const zir = &file.zir.?;
    const name = zir.nullTerminatedString(zir.getParamName(zir.getParamBody(func_zir.inst)[arg.zir_param_index]).?);

    const lbrace_line = zcu.navSrcLine(func.owner_nav) + func.lbrace_line + 1;
    const lbrace_col = func.lbrace_column + 1;

    const debug_parameter = try o.builder.debugParameter(
        if (name.len > 0) try o.builder.metadataString(name) else null,
        self.file,
        self.scope,
        lbrace_line,
        try o.getDebugType(pt, inst_ty),
        self.arg_index,
    );

    const old_location = self.wip.debug_location;
    self.wip.debug_location = .{ .location = .{
        .line = lbrace_line,
        .column = lbrace_col,
        .scope = self.scope.toOptional(),
        .inlined_at = .none,
    } };

    if (isByRef(inst_ty, zcu)) {
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.declare",
            &.{},
            &.{
                (try self.wip.debugValue(arg_val)).toValue(),
                debug_parameter.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    } else if (mod.optimize_mode == .debug) {
        const alloca = try self.buildZigAlloca(inst_ty, .none);
        try self.store(alloca, .none, arg_val, inst_ty, .normal);
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.declare",
            &.{},
            &.{
                (try self.wip.debugValue(alloca)).toValue(),
                debug_parameter.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    } else {
        _ = try self.wip.callIntrinsic(
            .normal,
            .none,
            .@"dbg.value",
            &.{},
            &.{
                (try self.wip.debugValue(arg_val)).toValue(),
                debug_parameter.toValue(),
                (try o.builder.debugExpression(&.{})).toValue(),
            },
            "",
        );
    }

    self.wip.debug_location = old_location;
    return arg_val;
}

fn airAlloc(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ptr_ty = self.typeOfIndex(inst);
    const ptr_align = ptr_ty.ptrAlignment(zcu);
    const elem_ty = ptr_ty.childType(zcu);
    if (!elem_ty.hasRuntimeBits(zcu)) {
        return (try o.lowerPtrToVoid(ptr_align.toLlvm(), ptr_ty.ptrAddressSpace(zcu))).toValue();
    }
    return self.buildZigAlloca(elem_ty, ptr_align);
}

fn airRetPtr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    if (self.ret_ptr != .none) return self.ret_ptr;
    const o = self.object;
    const zcu = o.zcu;
    const ptr_ty = self.typeOfIndex(inst);
    const ptr_align = ptr_ty.ptrAlignment(zcu);
    const elem_ty = ptr_ty.childType(zcu);
    if (!elem_ty.hasRuntimeBits(zcu)) {
        return (try o.lowerPtrToVoid(ptr_align.toLlvm(), ptr_ty.ptrAddressSpace(zcu))).toValue();
    }
    return self.buildZigAlloca(elem_ty, ptr_align);
}

fn buildZigAlloca(fg: *FuncGen, ty: Type, @"align": InternPool.Alignment) Allocator.Error!Builder.Value {
    const o = fg.object;
    const resolved_align: InternPool.Alignment = switch (@"align") {
        .none => ty.abiAlignment(o.zcu),
        else => |a| a,
    };
    return fg.buildAlloca(try o.lowerType(ty, .in_memory), resolved_align.toLlvm());
}

/// Unlike `WipFunction.alloca`, this puts the alloca instruction at the top of the function.
fn buildAlloca(
    fg: *FuncGen,
    llvm_ty: Builder.Type,
    alignment: Builder.Alignment,
) Allocator.Error!Builder.Value {
    const wip = &fg.wip;

    const alloca = blk: {
        const prev_cursor = wip.cursor;
        const prev_debug_location = wip.debug_location;
        defer {
            wip.cursor = prev_cursor;
            if (wip.cursor.block == .entry) wip.cursor.instruction += 1;
            wip.debug_location = prev_debug_location;
        }

        wip.cursor = .{ .block = .entry };
        wip.debug_location = .no_location;
        const address_space = llvmAllocaAddressSpace(fg.object.zcu.getTarget());
        break :blk try wip.alloca(.normal, llvm_ty, .none, alignment, address_space, "");
    };

    // The pointer returned from this function should have the generic address space,
    // if this isn't the case then cast it to the generic address space.
    return fg.wip.conv(.unneeded, alloca, .unneeded, .ptr, "");
}

fn airStore(fg: *FuncGen, inst: Air.Inst.Index, safety: bool) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const bin_op = fg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ptr = try fg.resolveInst(bin_op.lhs);
    const ptr_ty = fg.typeOf(bin_op.lhs);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const ptr_alignment = ptr_ty.ptrAlignment(zcu);

    const elem_ty = fg.typeOf(bin_op.rhs);
    assert(elem_ty.hasRuntimeBits(zcu));

    fg.maybeMarkAllowZeroAccess(ptr_info);

    const access_kind: Builder.MemoryAccessKind = switch (ptr_info.flags.is_volatile) {
        true => .@"volatile",
        false => .normal,
    };

    const val_is_undef = if (bin_op.rhs.toInterned()) |i| Value.fromInterned(i).isUndef(zcu) else false;
    if (val_is_undef and !fg.needMemsetWorkaround(elem_ty.abiSize(zcu))) {
        const owner_mod = fg.ownerModule();

        // Even if safety is disabled, we still emit a memset to undefined since it conveys
        // extra information to LLVM, and LLVM will optimize it out. Safety makes the difference
        // between using 0xaa or actual undefined for the fill byte.
        //
        // However, for Debug builds specifically, we avoid emitting the memset because LLVM
        // will neither use the information nor get rid of the memset, thus leaving an
        // unexpected call in the user's code. This is problematic if the code in question is
        // not ready to correctly make calls yet, such as in our early PIE startup code, or in
        // the early stages of a dynamic linker, etc.
        if (!safety and owner_mod.optimize_mode == .debug) {
            return .none;
        }

        const needs_bitmask = (ptr_info.packed_offset.host_size != 0);
        if (needs_bitmask) {
            // TODO: only some bits are to be undef, we cannot write with a simple memset.
            // meanwhile, ignore the write rather than stomping over valid bits.
            // https://github.com/ziglang/zig/issues/15337
            return .none;
        }

        const len = try o.builder.intValue(try o.lowerType(.usize, .as_value), elem_ty.abiSize(zcu));
        _ = try fg.wip.callMemSet(
            ptr,
            ptr_alignment.toLlvm(),
            if (safety) try o.builder.intValue(.i8, 0xaa) else try o.builder.undefValue(.i8),
            len,
            access_kind,
            fg.disable_intrinsics,
        );
        if (safety and owner_mod.valgrind) {
            try fg.valgrindMarkUndef(ptr, len);
        }
        return .none;
    }

    const elem = try fg.resolveInst(bin_op.rhs);

    if (ptr_info.flags.vector_index != .none) {
        if (isByRef(elem_ty, zcu)) {
            const offset = @backingInt(ptr_info.flags.vector_index) * elem_ty.abiSize(zcu);
            const elem_ptr = try fg.ptraddConst(ptr, offset);
            try fg.store(elem_ptr, ptr_alignment.offset(offset), elem, elem_ty, access_kind);
        } else {
            // Accepted proposal https://github.com/ziglang/zig/issues/24061 will eliminate this usage of `pt`.
            const vec_ty = try fg.pt.vectorType(.{
                .len = ptr_info.packed_offset.host_size,
                .child = elem_ty.toIntern(),
            });

            if (isSingleElementVector(vec_ty, zcu)) {
                try fg.store(ptr, ptr_alignment, elem, vec_ty, access_kind);
                return .none;
            }

            const loaded_vector = try fg.load(ptr, ptr_alignment, vec_ty, access_kind);
            const index_val = try o.builder.intValue(.i32, ptr_info.flags.vector_index);
            const modified_vector = try fg.wip.insertElement(loaded_vector, elem, index_val, "");

            try fg.store(ptr, ptr_alignment, modified_vector, vec_ty, access_kind);
        }

        return .none;
    }

    if (ptr_info.packed_offset.host_size != 0) {
        // Accepted proposal https://github.com/ziglang/zig/issues/24061 will eliminate this usage of `pt`.
        const backing_int_ty = try fg.pt.intType(.unsigned, @intCast(ptr_info.packed_offset.host_size * 8));
        const llvm_backing_int_ty = try o.lowerType(backing_int_ty, .as_value);

        const backing_int_val = try fg.load(ptr, ptr_alignment, backing_int_ty, access_kind);

        const elem_bits = ptr_ty.childType(zcu).bitSize(zcu);
        const shift_amt = try o.builder.intConst(llvm_backing_int_ty, ptr_info.packed_offset.bit_offset);

        // Convert to equally-sized integer type in order to perform the bit
        // operations on the value to store
        const new_val_bits_type = try o.builder.intType(@intCast(elem_bits));
        const new_val_bits = if (elem_ty.isPtrAtRuntime(zcu))
            try fg.wip.cast(.ptrtoint, elem, new_val_bits_type, "")
        else if (isByRef(elem_ty, zcu))
            try fg.bitsFromSoftFloat(elem, elem_ty)
        else
            try fg.wip.cast(.bitcast, elem, new_val_bits_type, "");

        const mask_val = blk: {
            const zext = try fg.wip.cast(
                .zext,
                try o.builder.intValue(new_val_bits_type, -1),
                llvm_backing_int_ty,
                "",
            );
            const shl = try fg.wip.bin(.shl, zext, shift_amt.toValue(), "");
            break :blk try fg.wip.bin(
                .xor,
                shl,
                try o.builder.intValue(llvm_backing_int_ty, -1),
                "",
            );
        };

        const masked_backing_int_val = try fg.wip.bin(.@"and", backing_int_val, mask_val, "");
        const extended_new_val = try fg.wip.cast(.zext, new_val_bits, llvm_backing_int_ty, "");
        const shifted_new_val = try fg.wip.bin(.shl, extended_new_val, shift_amt.toValue(), "");
        const new_backing_int_val = try fg.wip.bin(.@"or", shifted_new_val, masked_backing_int_val, "");

        try fg.store(ptr, ptr_alignment, new_backing_int_val, backing_int_ty, access_kind);
        return .none;
    }

    try fg.store(ptr, ptr_alignment, elem, elem_ty, access_kind);
    return .none;
}

fn airLoad(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ty_op = fg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const ptr_ty = fg.typeOf(ty_op.operand);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const ptr = try fg.resolveInst(ty_op.operand);
    const elem_ty = ptr_ty.childType(zcu);
    const ptr_align = ptr_ty.ptrAlignment(zcu);

    fg.maybeMarkAllowZeroAccess(ptr_info);

    const access_kind: Builder.MemoryAccessKind =
        if (ptr_info.flags.is_volatile) .@"volatile" else .normal;

    if (ptr_info.flags.vector_index != .none) {
        if (isByRef(elem_ty, zcu)) {
            const elem_size = elem_ty.abiSize(zcu);
            const offset = @backingInt(ptr_info.flags.vector_index) * elem_size;
            const elem_ptr = try fg.ptraddConst(ptr, offset);
            return fg.load(elem_ptr, ptr_align.offset(offset), elem_ty, access_kind);
        } else {
            // Accepted proposal https://github.com/ziglang/zig/issues/24061 will eliminate this usage of `pt`.
            const vec_ty = try fg.pt.vectorType(.{
                .len = ptr_info.packed_offset.host_size,
                .child = elem_ty.toIntern(),
            });
            const vector_val = try fg.load(ptr, ptr_align, vec_ty, access_kind);
            const index_val = try o.builder.intValue(.i32, ptr_info.flags.vector_index);
            return fg.extractVectorElem(vec_ty, vector_val, index_val, "");
        }
    }

    if (ptr_info.packed_offset.host_size == 0) {
        return fg.load(ptr, ptr_align, elem_ty, access_kind);
    }

    // Accepted proposal https://github.com/ziglang/zig/issues/24061 will eliminate this usage of `pt`.
    const backing_int_ty = try fg.pt.intType(.unsigned, @intCast(ptr_info.packed_offset.host_size * 8));
    const llvm_backing_int_ty = try o.lowerType(backing_int_ty, .as_value);

    const backing_int_val = try fg.load(ptr, ptr_align, backing_int_ty, access_kind);

    const elem_bits = ptr_ty.childType(zcu).bitSize(zcu);
    const shift_amt = try o.builder.intValue(llvm_backing_int_ty, ptr_info.packed_offset.bit_offset);
    const shifted_value = try fg.wip.bin(.lshr, backing_int_val, shift_amt, "");

    if (isByRef(elem_ty, zcu)) {
        const bits = try fg.wip.cast(.trunc, shifted_value, try o.builder.intType(@intCast(elem_bits)), "");
        return fg.softFloatFromBits(bits, elem_ty);
    }

    const elem_llvm_ty = try o.lowerType(elem_ty, .as_value);

    if (elem_ty.zigTypeTag(zcu) == .float or elem_ty.zigTypeTag(zcu) == .vector) {
        const same_size_int = try o.builder.intType(@intCast(elem_bits));
        const truncated_int = try fg.wip.cast(.trunc, shifted_value, same_size_int, "");
        return fg.wip.cast(.bitcast, truncated_int, elem_llvm_ty, "");
    }

    if (elem_ty.isPtrAtRuntime(zcu)) {
        const same_size_int = try o.builder.intType(@intCast(elem_bits));
        const truncated_int = try fg.wip.cast(.trunc, shifted_value, same_size_int, "");
        return fg.wip.cast(.inttoptr, truncated_int, elem_llvm_ty, "");
    }

    return fg.wip.cast(.trunc, shifted_value, elem_llvm_ty, "");
}

fn airTrap(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!void {
    _ = inst;
    const target = self.object.zcu.getTarget();
    if ((target.cpu.arch == .mips or target.cpu.arch == .mipsel) and
        target.cpu.has(.mips, .notraps))
    {
        // Emit a MIPS `break` instruction followed by an infinite loop (to fulfil the noreturn)
        // since this CPU does not support trap instructions.
        const o = self.object;
        _ = try self.wip.callAsm(
            .none,
            try o.builder.fnType(.void, &.{}, .normal),
            .{ .sideeffect = true },
            try o.builder.string("break\n0:\nj 0b\nnop"),
            try o.builder.string("~{memory}"),
            &.{},
            "",
        );
    } else {
        _ = try self.wip.callIntrinsic(.normal, .none, .trap, &.{}, &.{}, "");
    }
    _ = try self.wip.@"unreachable"();
}

fn airBreakpoint(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    _ = inst;
    _ = try self.wip.callIntrinsic(.normal, .none, .debugtrap, &.{}, &.{}, "");
    return .none;
}

fn airRetAddr(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    _ = inst;
    const o = self.object;
    const llvm_usize = try o.lowerType(.usize, .as_value);
    if (!target_util.supportsReturnAddress(self.object.zcu.getTarget(), self.ownerModule().optimize_mode)) {
        // https://github.com/ziglang/zig/issues/11946
        return o.builder.intValue(llvm_usize, 0);
    }
    const result = try self.wip.callIntrinsic(.normal, .none, .returnaddress, &.{}, &.{.@"0"}, "");
    return self.wip.cast(.ptrtoint, result, llvm_usize, "");
}

fn airFrameAddress(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    _ = inst;
    const result = try self.wip.callIntrinsic(.normal, .none, .frameaddress, &.{.ptr}, &.{.@"0"}, "");
    return self.wip.cast(.ptrtoint, result, try self.object.lowerType(.usize, .as_value), "");
}

fn airCmpxchg(
    self: *FuncGen,
    inst: Air.Inst.Index,
    kind: Builder.Function.Instruction.CmpXchg.Kind,
) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.Cmpxchg, ty_pl.payload).data;
    const ptr = try self.resolveInst(extra.ptr);
    const ptr_ty = self.typeOf(extra.ptr);
    var expected_value = try self.resolveInst(extra.expected_value);
    var new_value = try self.resolveInst(extra.new_value);
    const operand_ty = ptr_ty.childType(zcu);
    const llvm_operand_ty = try o.lowerType(operand_ty, .as_value);
    const llvm_abi_ty = try self.getAtomicAbiType(operand_ty, false);
    if (llvm_abi_ty != .none) {
        // operand needs widening and truncating
        expected_value = try self.toAtomicAbiType(expected_value, operand_ty, llvm_abi_ty);
        new_value = try self.toAtomicAbiType(new_value, operand_ty, llvm_abi_ty);
    }

    self.maybeMarkAllowZeroAccess(ptr_ty.ptrInfo(zcu));

    // The padding in memory can have any value: the bits above the fields of a packed struct can be undefined, and
    // the memory can have been written as another type, like an `f80`. If only the padding is different, try again
    // with the one that memory has.
    const ignores_padding = llvm_abi_ty != .none;
    const entry_block = self.wip.cursor.block;
    const loop_block = if (ignores_padding) try self.wip.block(2, "CmpxchgLoop") else undefined;
    const done_block = if (ignores_padding) try self.wip.block(1, "CmpxchgDone") else undefined;
    const compare_phi = if (ignores_padding) phi: {
        _ = try self.wip.br(loop_block);
        self.wip.cursor = .{ .block = loop_block };
        break :phi try self.wip.phi(llvm_abi_ty, "");
    } else undefined;

    const result = try self.wip.cmpxchg(
        kind,
        if (ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal,
        ptr,
        if (ignores_padding) compare_phi.toValue() else expected_value,
        new_value,
        self.sync_scope,
        toLlvmAtomicOrdering(extra.successOrder()),
        toLlvmAtomicOrdering(extra.failureOrder()),
        ptr_ty.ptrAlignment(zcu).toLlvm(),
        "",
    );

    const optional_ty = self.typeOfIndex(inst);

    const actual_value = try self.wip.extractValue(result, &.{0}, "");
    const payload = if (llvm_abi_ty != .none)
        try self.wip.cast(.trunc, actual_value, llvm_operand_ty, "")
    else
        actual_value;
    const success_bit = try self.wip.extractValue(result, &.{1}, "");

    if (ignores_padding) {
        compare_phi.finish(&.{ expected_value, actual_value }, &.{ entry_block, loop_block }, &self.wip);
        const same_fields = try self.wip.icmp(.eq, payload, try self.resolveInst(extra.expected_value), "");
        const is_done = try self.wip.bin(.@"or", success_bit, try self.wip.not(same_fields, ""), "");
        _ = try self.wip.brCond(is_done, done_block, loop_block, .none);
        self.wip.cursor = .{ .block = done_block };
    }

    if (optional_ty.optionalReprIsPayload(zcu)) {
        const zero = try o.builder.zeroInitValue(payload.typeOfWip(&self.wip));
        return self.wip.select(.normal, success_bit, zero, payload, "");
    }

    assert(!isByRef(operand_ty, zcu)); // can only cmpxchg non-by-ref types
    assert(isByRef(optional_ty, zcu)); // all optionals are by-ref

    comptime assert(optional_layout_version == 3);

    const non_null_bit = try self.wip.not(success_bit, "");

    const payload_align = operand_ty.abiAlignment(zcu);
    const alloca_inst = try self.buildZigAlloca(optional_ty, .none);

    // Payload is always the first field at offset 0, so address is `alloca_inst`
    try self.store(alloca_inst, .none, payload, operand_ty, .normal);

    // Non-null bit is after payload with no padding because it has alignment 1
    const non_null_ptr = try self.ptraddConst(alloca_inst, operand_ty.abiSize(zcu));
    try self.store(non_null_ptr, payload_align, non_null_bit, .bool, .normal);

    return alloca_inst;
}

fn airAtomicRmw(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = self.air.extraData(Air.AtomicRmw, pl_op.payload).data;
    const ptr = try self.resolveInst(pl_op.operand);
    const ptr_ty = self.typeOf(pl_op.operand);
    const operand_ty = ptr_ty.childType(zcu);
    const operand = try self.resolveInst(extra.operand);
    const is_signed_int = operand_ty.isSignedInt(zcu);
    const is_float = operand_ty.isRuntimeFloat();
    const op = toLlvmAtomicRmwBinOp(extra.op(), is_signed_int, is_float);
    const ordering = toLlvmAtomicOrdering(extra.ordering());
    const llvm_abi_ty = try self.getAtomicAbiType(operand_ty, op == .xchg);

    const access_kind: Builder.MemoryAccessKind =
        if (ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;
    const ptr_alignment = ptr_ty.ptrAlignment(zcu).toLlvm();

    self.maybeMarkAllowZeroAccess(ptr_ty.ptrInfo(zcu));

    const needs_loop = switch (extra.op()) {
        .Xchg, .And, .Or, .Xor => false,
        // These would change the padding of an integer, or compare it.
        .Add, .Sub, .Nand, .Max, .Min => llvm_abi_ty != .none or
            (is_float and !intrinsicsAllowed(.libc, operand_ty, zcu.getTarget())),
    };
    if (needs_loop) {
        return self.buildAtomicRmwLoop(extra.op(), access_kind, ptr, ptr_alignment, operand, operand_ty, ordering);
    }

    if (llvm_abi_ty != .none) {
        // operand needs widening and truncating or bitcasting.
        return self.fromAtomicAbiType(try self.wip.atomicrmw(
            access_kind,
            op,
            ptr,
            try self.toAtomicAbiType(operand, operand_ty, llvm_abi_ty),
            self.sync_scope,
            ordering,
            ptr_alignment,
            "",
        ), operand_ty);
    }

    // If we are storing a pointer we need to convert to and from a plain old integer.
    const non_ptr_operand = switch (operand_ty.zigTypeTag(zcu)) {
        .pointer => try self.wip.cast(.ptrtoint, operand, try o.lowerType(.usize, .as_value), ""),
        else => operand,
    };

    const raw_result = try self.wip.atomicrmw(
        access_kind,
        op,
        ptr,
        non_ptr_operand,
        self.sync_scope,
        ordering,
        ptr_alignment,
        "",
    );

    // ...and then convert the result back.
    switch (operand_ty.zigTypeTag(zcu)) {
        .pointer => return self.wip.cast(.inttoptr, raw_result, try o.lowerType(operand_ty, .as_value), ""),
        else => return raw_result,
    }
}

/// For integers with padding, and for floats that LLVM cannot calculate with on this target, so `atomicrmw`
/// doesn't support them.
///
/// The padding in memory can have any value, so this compares all bits that memory has. It stores the padding
/// like `store`.
fn buildAtomicRmwLoop(
    fg: *FuncGen,
    op: std.lang.AtomicRmwOp,
    access_kind: Builder.MemoryAccessKind,
    ptr: Builder.Value,
    ptr_alignment: Builder.Alignment,
    operand: Builder.Value,
    ty: Type,
    ordering: Builder.AtomicOrdering,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const llvm_abi_ty = try fg.getAtomicAbiType(ty, true);
    const first = try fg.wip.loadAtomic(access_kind, llvm_abi_ty, ptr, fg.sync_scope, .monotonic, ptr_alignment, "");
    const entry_block = fg.wip.cursor.block;
    const loop_block = try fg.wip.block(2, "AtomicRmwLoop");
    const done_block = try fg.wip.block(1, "AtomicRmwDone");
    _ = try fg.wip.br(loop_block);

    fg.wip.cursor = .{ .block = loop_block };
    const expected = try fg.wip.phi(llvm_abi_ty, "");
    const old = try fg.fromAtomicAbiType(expected.toValue(), ty);
    const new = if (ty.isRuntimeFloat()) switch (op) {
        .Add => try fg.buildFloatOp(.add, .normal, ty, 2, .{ old, operand }),
        .Sub => try fg.buildFloatOp(.sub, .normal, ty, 2, .{ old, operand }),
        .Max => try fg.buildFloatOp(.fmax, .normal, ty, 2, .{ old, operand }),
        .Min => try fg.buildFloatOp(.fmin, .normal, ty, 2, .{ old, operand }),
        .Xchg, .And, .Nand, .Or, .Xor => unreachable,
    } else switch (op) {
        .Add => try fg.wip.bin(.add, old, operand, ""),
        .Sub => try fg.wip.bin(.sub, old, operand, ""),
        .Nand => try fg.wip.not(try fg.wip.bin(.@"and", old, operand, ""), ""),
        .Max, .Min => try fg.wip.callIntrinsic(
            .normal,
            .none,
            switch (ty.intInfo(zcu).signedness) {
                .signed => if (op == .Max) .smax else .smin,
                .unsigned => if (op == .Max) .umax else .umin,
            },
            &.{try o.lowerType(ty, .as_value)},
            &.{ old, operand },
            "",
        ),
        .Xchg, .And, .Or, .Xor => unreachable,
    };
    const result = try fg.wip.cmpxchg(
        .weak,
        access_kind,
        ptr,
        expected.toValue(),
        try fg.toAtomicAbiType(new, ty, llvm_abi_ty),
        fg.sync_scope,
        ordering,
        .monotonic,
        ptr_alignment,
        "",
    );
    const actual = try fg.wip.extractValue(result, &.{0}, "");
    const success_bit = try fg.wip.extractValue(result, &.{1}, "");
    expected.finish(&.{ first, actual }, &.{ entry_block, fg.wip.cursor.block }, &fg.wip);
    _ = try fg.wip.brCond(success_bit, done_block, loop_block, .none);

    fg.wip.cursor = .{ .block = done_block };
    return old;
}

fn airAtomicLoad(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const atomic_load = self.air.instructions.items(.data)[@backingInt(inst)].atomic_load;
    const ptr = try self.resolveInst(atomic_load.ptr);
    const ptr_ty = self.typeOf(atomic_load.ptr);
    const info = ptr_ty.ptrInfo(zcu);
    const elem_ty = Type.fromInterned(info.child);
    if (!elem_ty.hasRuntimeBits(zcu)) return .none;
    const ordering = toLlvmAtomicOrdering(atomic_load.order);
    const llvm_abi_ty = try self.getAtomicAbiType(elem_ty, false);
    const ptr_alignment = (if (info.flags.alignment != .none)
        @as(InternPool.Alignment, info.flags.alignment)
    else
        Type.fromInterned(info.child).abiAlignment(zcu)).toLlvm();
    const access_kind: Builder.MemoryAccessKind =
        if (info.flags.is_volatile) .@"volatile" else .normal;

    self.maybeMarkAllowZeroAccess(info);

    if (llvm_abi_ty != .none) {
        // operand needs widening and truncating
        const loaded = try self.wip.loadAtomic(
            access_kind,
            llvm_abi_ty,
            ptr,
            self.sync_scope,
            ordering,
            ptr_alignment,
            "",
        );
        return self.fromAtomicAbiType(loaded, elem_ty);
    }
    return self.wip.loadAtomic(
        access_kind,
        try o.lowerType(elem_ty, .as_value),
        ptr,
        self.sync_scope,
        ordering,
        ptr_alignment,
        "",
    );
}

fn airAtomicStore(
    self: *FuncGen,
    inst: Air.Inst.Index,
    ordering: Builder.AtomicOrdering,
) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ptr_ty = self.typeOf(bin_op.lhs);
    const operand_ty = ptr_ty.childType(zcu);
    if (!operand_ty.hasRuntimeBits(zcu)) return .none;
    const ptr = try self.resolveInst(bin_op.lhs);
    var element = try self.resolveInst(bin_op.rhs);
    const llvm_abi_ty = try self.getAtomicAbiType(operand_ty, false);

    if (llvm_abi_ty != .none) {
        // operand needs widening
        element = try self.toAtomicAbiType(element, operand_ty, llvm_abi_ty);
    }

    self.maybeMarkAllowZeroAccess(ptr_ty.ptrInfo(zcu));

    _ = try self.wip.storeAtomic(
        if (ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal,
        element,
        ptr,
        self.sync_scope,
        ordering,
        ptr_ty.ptrAlignment(zcu).toLlvm(),
    );

    return .none;
}

fn airMemset(self: *FuncGen, inst: Air.Inst.Index, safety: bool) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dest_slice = try self.resolveInst(bin_op.lhs);
    const ptr_ty = self.typeOf(bin_op.lhs);
    const elem_ty = self.typeOf(bin_op.rhs);
    const dest_ptr_align = ptr_ty.ptrAlignment(zcu);
    const dest_ptr = try self.sliceOrArrayPtr(dest_slice, ptr_ty);
    const access_kind: Builder.MemoryAccessKind =
        if (ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    self.maybeMarkAllowZeroAccess(ptr_ty.ptrInfo(zcu));

    const allow_byte_memset = !self.needMemsetWorkaround(switch (ptr_ty.ptrSize(zcu)) {
        .one => ptr_ty.childType(zcu).abiSize(zcu),
        .slice => null,
        .many, .c => unreachable,
    });
    const len_bytes = try self.sliceOrArrayLenInBytes(dest_slice, ptr_ty);

    try self.lowerMemset(
        dest_ptr,
        dest_ptr_align,
        bin_op.rhs,
        elem_ty,
        len_bytes,
        access_kind,
        safety,
        allow_byte_memset,
    );
    return .none;
}

fn lowerMemset(
    self: *FuncGen,
    dest_ptr: Builder.Value,
    dest_ptr_align: InternPool.Alignment,
    elem_ref: Air.Inst.Ref,
    elem_ty: Type,
    len_bytes: Builder.Value,
    access_kind: Builder.MemoryAccessKind,
    safety: bool,
    allow_byte_memset: bool,
) Allocator.Error!void {
    const o = self.object;
    const zcu = o.zcu;

    if (allow_byte_memset) if (elem_ref.toInterned()) |elem_ip_index| {
        const elem_val: Value = .fromInterned(elem_ip_index);
        if (elem_val.isUndef(zcu)) {
            // Even if safety is disabled, we still emit a memset to undefined since it conveys
            // extra information to LLVM. However, safety makes the difference between using
            // 0xaa or actual undefined for the fill byte.
            const fill_byte = if (safety)
                try o.builder.intValue(.i8, 0xaa)
            else
                try o.builder.undefValue(.i8);
            _ = try self.wip.callMemSet(
                dest_ptr,
                dest_ptr_align.toLlvm(),
                fill_byte,
                len_bytes,
                access_kind,
                self.disable_intrinsics,
            );
            const owner_mod = self.ownerModule();
            if (safety and owner_mod.valgrind) {
                try self.valgrindMarkUndef(dest_ptr, len_bytes);
            }
            return;
        }

        // Test if the element value is compile-time known to be a
        // repeating byte pattern, for example, `@as(u64, 0)` has a
        // repeating byte pattern of 0 bytes. In such case, the memset
        // intrinsic can be used.
        if (try elem_val.hasRepeatedByteRepr(zcu)) |byte_val| {
            const fill_byte = try o.builder.intValue(.i8, byte_val);
            _ = try self.wip.callMemSet(
                dest_ptr,
                dest_ptr_align.toLlvm(),
                fill_byte,
                len_bytes,
                access_kind,
                self.disable_intrinsics,
            );
            return;
        }
    };

    const value = try self.resolveInst(elem_ref);
    const elem_abi_size = elem_ty.abiSize(zcu);

    intrinsic: {
        if (!allow_byte_memset) break :intrinsic;
        if (elem_abi_size != 1) break :intrinsic;
        // To use LLVM's intrinsic, we need to convert the operand to a raw 8-bit integer value.
        const fill_byte: Builder.Value = byte: {
            if (isByRef(elem_ty, zcu)) {
                break :byte try self.load(value, elem_ty.abiAlignment(zcu), .u8, .normal);
            }
            if (elem_ty.isAbiInt(zcu)) {
                const info = elem_ty.intInfo(zcu);
                break :byte try self.wip.conv(.fromStdLang(info.signedness), value, .fromStdLang(info.signedness), .i8, "");
            }
            if (elem_ty.toIntern() == .bool_type) {
                break :byte try self.wip.cast(.zext, value, .i8, "");
            }
            break :intrinsic;
        };
        // Great, we can use the intrinsic!
        _ = try self.wip.callMemSet(
            dest_ptr,
            dest_ptr_align.toLlvm(),
            fill_byte,
            len_bytes,
            access_kind,
            self.disable_intrinsics,
        );
        return;
    }

    // non-byte-sized element. lower with a loop. something like this:

    // entry:
    //   ...
    //   %end_ptr = getelementptr %ptr, %len
    //   br %loop
    // loop:
    //   %it_ptr = phi body %next_ptr, entry %ptr
    //   %end = cmp eq %it_ptr, %end_ptr
    //   br %end, %body, %end
    // body:
    //   store %it_ptr, %value
    //   %next_ptr = getelementptr %it_ptr, 1
    //   br %loop
    // end:
    //   ...
    const entry_block = self.wip.cursor.block;
    const loop_block = try self.wip.block(2, "InlineMemsetLoop");
    const body_block = try self.wip.block(1, "InlineMemsetBody");
    const end_block = try self.wip.block(1, "InlineMemsetEnd");

    const end_ptr = try self.ptraddScaled(dest_ptr, len_bytes, 1);
    _ = try self.wip.br(loop_block);

    self.wip.cursor = .{ .block = loop_block };
    const it_ptr = try self.wip.phi(.ptr, "");
    const end = try self.wip.icmp(.ne, it_ptr.toValue(), end_ptr, "");
    _ = try self.wip.brCond(end, body_block, end_block, .none);

    self.wip.cursor = .{ .block = body_block };
    const elem_abi_align = elem_ty.abiAlignment(zcu);
    const it_ptr_align: InternPool.Alignment = dest_ptr_align.min(elem_abi_align);
    try self.store(it_ptr.toValue(), it_ptr_align, value, elem_ty, access_kind);
    const next_ptr = try self.ptraddConst(it_ptr.toValue(), elem_abi_size);
    _ = try self.wip.br(loop_block);

    self.wip.cursor = .{ .block = end_block };
    it_ptr.finish(&.{ next_ptr, dest_ptr }, &.{ body_block, entry_block }, &self.wip);
    return;
}

fn airMemcpy(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dest_slice = try self.resolveInst(bin_op.lhs);
    const dest_ptr_ty = self.typeOf(bin_op.lhs);
    const src_slice = try self.resolveInst(bin_op.rhs);
    const src_ptr_ty = self.typeOf(bin_op.rhs);
    const src_ptr = try self.sliceOrArrayPtr(src_slice, src_ptr_ty);
    const len = try self.sliceOrArrayLenInBytes(dest_slice, dest_ptr_ty);
    const dest_ptr = try self.sliceOrArrayPtr(dest_slice, dest_ptr_ty);
    const access_kind: Builder.MemoryAccessKind = if (src_ptr_ty.isVolatilePtr(zcu) or
        dest_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    self.maybeMarkAllowZeroAccess(dest_ptr_ty.ptrInfo(zcu));
    self.maybeMarkAllowZeroAccess(src_ptr_ty.ptrInfo(zcu));

    _ = try self.wip.callMemCpy(
        dest_ptr,
        dest_ptr_ty.ptrAlignment(zcu).toLlvm(),
        src_ptr,
        src_ptr_ty.ptrAlignment(zcu).toLlvm(),
        len,
        access_kind,
        self.disable_intrinsics,
    );
    return .none;
}

fn airMemmove(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dest_slice = try self.resolveInst(bin_op.lhs);
    const dest_ptr_ty = self.typeOf(bin_op.lhs);
    const src_slice = try self.resolveInst(bin_op.rhs);
    const src_ptr_ty = self.typeOf(bin_op.rhs);
    const src_ptr = try self.sliceOrArrayPtr(src_slice, src_ptr_ty);
    const len = try self.sliceOrArrayLenInBytes(dest_slice, dest_ptr_ty);
    const dest_ptr = try self.sliceOrArrayPtr(dest_slice, dest_ptr_ty);
    const access_kind: Builder.MemoryAccessKind = if (src_ptr_ty.isVolatilePtr(zcu) or
        dest_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    _ = try self.wip.callMemMove(
        dest_ptr,
        dest_ptr_ty.ptrAlignment(zcu).toLlvm(),
        src_ptr,
        src_ptr_ty.ptrAlignment(zcu).toLlvm(),
        len,
        access_kind,
    );
    return .none;
}

fn airSetUnionTag(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const bin_op = self.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const un_ptr_ty = self.typeOf(bin_op.lhs);
    const un_ty = un_ptr_ty.childType(zcu);
    const layout = un_ty.unionGetLayout(zcu);

    if (layout.tag_size == 0) return .none; // TODO: stop Sema emitting this

    const access_kind: Builder.MemoryAccessKind =
        if (un_ptr_ty.isVolatilePtr(zcu)) .@"volatile" else .normal;

    self.maybeMarkAllowZeroAccess(un_ptr_ty.ptrInfo(zcu));

    const union_ptr = try self.resolveInst(bin_op.lhs);
    const new_tag = try self.resolveInst(bin_op.rhs);
    const tag_ty = self.typeOf(bin_op.rhs);
    const union_ptr_align = un_ptr_ty.ptrAlignment(zcu);
    const tag_field_ptr = try self.ptraddConst(union_ptr, layout.tagOffset());
    const tag_ptr_align = union_ptr_align.offset(layout.tagOffset());
    try self.store(tag_field_ptr, tag_ptr_align, new_tag, tag_ty, access_kind);
    return .none;
}

fn airGetUnionTag(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const un_ty = self.typeOf(ty_op.operand);
    const layout = un_ty.unionGetLayout(zcu);
    assert(layout.tag_size != 0);
    const operand = try self.resolveInst(ty_op.operand);
    assert(isByRef(un_ty, zcu));
    const tag_field_ptr = try self.ptraddConst(operand, layout.tagOffset());
    return self.load(tag_field_ptr, .none, un_ty.unionTagTypeRuntime(zcu).?, .normal);
}

fn airUnaryOp(self: *FuncGen, inst: Air.Inst.Index, comptime op: FloatOp) Allocator.Error!Builder.Value {
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const operand_ty = self.typeOf(un_op);

    return self.buildFloatOp(op, .normal, operand_ty, 1, .{operand});
}

fn airNeg(self: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const operand_ty = self.typeOf(un_op);

    return self.buildFloatOp(.neg, fast, operand_ty, 1, .{operand});
}

fn airClzCtz(self: *FuncGen, inst: Air.Inst.Index, intrinsic: Builder.Intrinsic) Allocator.Error!Builder.Value {
    const o = self.object;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const inst_ty = self.typeOfIndex(inst);
    const operand_ty = self.typeOf(ty_op.operand);
    const operand = try self.resolveInst(ty_op.operand);

    const result = try self.wip.callIntrinsic(
        .normal,
        .none,
        intrinsic,
        &.{try o.lowerType(operand_ty, .as_value)},
        &.{ operand, .false },
        "",
    );
    return self.wip.conv(.unsigned, result, .unsigned, try o.lowerType(inst_ty, .as_value), "");
}

fn airBitOp(self: *FuncGen, inst: Air.Inst.Index, intrinsic: Builder.Intrinsic) Allocator.Error!Builder.Value {
    const o = self.object;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const inst_ty = self.typeOfIndex(inst);
    const operand_ty = self.typeOf(ty_op.operand);
    const operand = try self.resolveInst(ty_op.operand);

    const result = try self.wip.callIntrinsic(
        .normal,
        .none,
        intrinsic,
        &.{try o.lowerType(operand_ty, .as_value)},
        &.{operand},
        "",
    );
    return self.wip.conv(.unsigned, result, .unsigned, try o.lowerType(inst_ty, .as_value), "");
}

fn airByteSwap(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = self.typeOf(ty_op.operand);
    var bits = operand_ty.intInfo(zcu).bits;
    assert(bits % 8 == 0);

    const inst_ty = self.typeOfIndex(inst);
    var operand = try self.resolveInst(ty_op.operand);
    var llvm_operand_ty = try o.lowerType(operand_ty, .as_value);

    if (bits % 16 == 8) {
        // If not an even byte-multiple, we need zero-extend + shift-left 1 byte
        // The truncated result at the end will be the correct bswap
        const scalar_ty = try o.builder.intType(@intCast(bits + 8));
        llvm_operand_ty = if (elementCount(operand_ty, zcu)) |len| try o.builder.vectorType(.normal, len, scalar_ty) else scalar_ty;

        const shift_amt =
            try o.builder.splatValue(llvm_operand_ty, try o.builder.intConst(scalar_ty, 8));
        const extended = try self.wip.cast(.zext, operand, llvm_operand_ty, "");
        operand = try self.wip.bin(.shl, extended, shift_amt, "");

        bits = bits + 8;
    }

    const result =
        try self.wip.callIntrinsic(.normal, .none, .bswap, &.{llvm_operand_ty}, &.{operand}, "");
    return self.wip.conv(.unsigned, result, .unsigned, try o.lowerType(inst_ty, .as_value), "");
}

fn airErrorSetHasValue(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = try self.resolveInst(ty_op.operand);
    const error_set_ty = ty_op.ty;

    const names = error_set_ty.errorSetNames(zcu);
    const valid_block = try self.wip.block(@intCast(names.len), "Valid");
    const invalid_block = try self.wip.block(1, "Invalid");
    const end_block = try self.wip.block(2, "End");
    var wip_switch = try self.wip.@"switch"(operand, invalid_block, @intCast(names.len), .none);
    defer wip_switch.finish(&self.wip);

    for (0..names.len) |name_index| {
        const err_int = ip.getErrorValueIfExists(names.get(ip)[name_index]).?;
        const this_tag_int_value = try o.builder.intConst(try o.errorIntType(.as_value), err_int);
        try wip_switch.addCase(this_tag_int_value, valid_block, &self.wip);
    }
    self.wip.cursor = .{ .block = valid_block };
    _ = try self.wip.br(end_block);

    self.wip.cursor = .{ .block = invalid_block };
    _ = try self.wip.br(end_block);

    self.wip.cursor = .{ .block = end_block };
    const phi = try self.wip.phi(.i1, "");
    phi.finish(&.{ .true, .false }, &.{ valid_block, invalid_block }, &self.wip);
    return phi.toValue();
}

fn airIsNamedEnumValue(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const enum_ty = self.typeOf(un_op);

    const llvm_fn = try o.getIsNamedEnumValueFunction(enum_ty);
    return self.wip.call(
        .normal,
        .fastcc,
        .none,
        llvm_fn.typeOf(&o.builder),
        llvm_fn.toValue(&o.builder),
        &.{operand},
        "",
    );
}

fn airTagName(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const enum_ty = self.typeOf(un_op);

    const llvm_fn = try o.getEnumTagNameFunction(enum_ty);
    return self.wip.call(
        .normal,
        .fastcc,
        .none,
        llvm_fn.typeOf(&o.builder),
        llvm_fn.toValue(&o.builder),
        &.{operand},
        "",
    );
}

fn airErrorName(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const un_op = self.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = try self.resolveInst(un_op);
    const slice_ty = self.typeOfIndex(inst);

    // If operand is small (e.g. `u8`), then signedness becomes a problem -- GEP always treats the index as signed.
    const operand_usize = try self.wip.conv(.unsigned, operand, .unsigned, try o.lowerType(.usize, .as_value), "");

    const error_name_table_ptr = try o.getErrorNameTable();
    const error_name_ptr = try self.ptraddScaled(error_name_table_ptr.toValue(&o.builder), operand_usize, slice_ty.abiSize(zcu));
    return self.load(error_name_ptr, .none, slice_ty, .normal);
}

fn airSplat(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const result_ty = self.typeOfIndex(inst);
    switch (result_ty.zigTypeTag(zcu)) {
        .vector => {
            const scalar = try self.resolveInst(ty_op.operand);
            if (isSingleElementVector(result_ty, zcu)) return scalar;
            if (isByRef(result_ty, zcu)) {
                const result_ptr = try self.buildZigAlloca(result_ty, .none);
                for (0..result_ty.vectorLen(zcu)) |i| {
                    const elem_ptr = try self.vectorElemPtr(result_ptr, result_ty, i);
                    try self.store(elem_ptr, .none, scalar, result_ty.childType(zcu), .normal);
                }
                return result_ptr;
            }
            return self.wip.splatVector(try o.lowerType(result_ty, .as_value), scalar, "");
        },
        .array => {
            assert(isByRef(result_ty, zcu));

            const result_ptr = try self.buildZigAlloca(result_ty, .none);
            const array_info = result_ty.arrayInfo(zcu);
            const elem_size = array_info.elem_type.abiSize(zcu);
            const len_bytes = array_info.len * elem_size;
            const len_bytes_llvm = try o.builder.intValue(try o.lowerType(.usize, .as_value), len_bytes);

            try self.lowerMemset(
                result_ptr,
                result_ty.abiAlignment(zcu),
                ty_op.operand,
                array_info.elem_type,
                len_bytes_llvm,
                .normal,
                false,
                !self.needMemsetWorkaround(len_bytes),
            );

            if (array_info.sentinel) |sent_val| {
                const sent_ptr = try self.ptraddConst(result_ptr, len_bytes);
                const sent_elem = try self.resolveValue(sent_val);
                try self.store(sent_ptr, .none, sent_elem.toValue(), array_info.elem_type, .normal);
            }

            return result_ptr;
        },
        else => unreachable,
    }
}

fn airSelect(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = self.air.extraData(Air.Bin, pl_op.payload).data;
    const pred = try self.resolveInst(pl_op.operand);
    const a = try self.resolveInst(extra.lhs);
    const b = try self.resolveInst(extra.rhs);

    const result_ty = self.typeOfIndex(inst);
    if (isByRef(result_ty, self.object.zcu)) return self.selectByRef(pred, a, b, result_ty);

    return self.wip.select(.normal, pred, a, b, "");
}

/// Selects floats, or the elements of vectors of floats.
fn selectFloats(
    self: *FuncGen,
    fast: Builder.FastMathKind,
    pred: Builder.Value,
    a: Builder.Value,
    b: Builder.Value,
    ty: Type,
) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    if (!isByRef(ty, zcu)) return self.wip.select(fast, pred, a, b, "");
    if (elementCount(ty, zcu) != null) return self.selectByRef(pred, a, b, ty);
    return self.wip.select(.normal, pred, a, b, "");
}

/// Selects the elements of vectors that are by-ref.
fn selectByRef(self: *FuncGen, pred: Builder.Value, a: Builder.Value, b: Builder.Value, vector_ty: Type) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const elem_ty = vector_ty.childType(zcu);
    const elem_align = elem_ty.abiAlignment(zcu).toLlvm();
    // Not a `select` of the pointers, because an element of `pred` can be undefined. Bytes, because
    // only the padding can be undefined.
    const llvm_elem_ty = try o.builder.vectorType(.normal, @intCast(elem_ty.abiSize(zcu)), .i8);
    const result_ptr = try self.buildZigAlloca(vector_ty, .none);
    const len = vector_ty.vectorLen(zcu);
    for (0..len) |i| {
        const elem = try self.wip.select(
            .normal,
            if (len == 1) pred else try self.wip.extractElement(pred, try o.builder.intValue(.i32, i), ""),
            try self.wip.load(.normal, llvm_elem_ty, try self.vectorElemPtr(a, vector_ty, i), elem_align, ""),
            try self.wip.load(.normal, llvm_elem_ty, try self.vectorElemPtr(b, vector_ty, i), elem_align, ""),
            "",
        );
        _ = try self.wip.store(.normal, elem, try self.vectorElemPtr(result_ptr, vector_ty, i), elem_align);
    }
    return result_ptr;
}

/// Returns a pointer to an element of a vector that is by-ref, because LLVM does not support its
/// elements on this target.
fn vectorElemPtr(fg: *FuncGen, vector: Builder.Value, vector_ty: Type, index: u64) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;
    assert(isByRef(vector_ty, zcu));
    return fg.ptraddConst(vector, index * vector_ty.childType(zcu).abiSize(zcu));
}

fn airShuffleOne(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const gpa = zcu.gpa;

    const unwrapped = fg.air.unwrapShuffleOne(zcu, inst);

    const mask = unwrapped.mask;
    const operand_ty = fg.typeOf(unwrapped.operand);
    if (isByRef(unwrapped.result_ty, zcu)) {
        const operand = try fg.resolveInst(unwrapped.operand);
        const result_ptr = try fg.buildZigAlloca(unwrapped.result_ty, .none);
        for (mask, 0..) |mask_elem, i| {
            const elem = switch (mask_elem.unwrap()) {
                .elem => |idx| try fg.vectorElemPtr(operand, operand_ty, idx),
                .value => |val| if (Value.fromInterned(val).isUndef(zcu)) continue else (try fg.resolveValue(.fromInterned(val))).toValue(),
            };
            const elem_ptr = try fg.vectorElemPtr(result_ptr, unwrapped.result_ty, i);
            try fg.store(elem_ptr, .none, elem, unwrapped.result_ty.childType(zcu), .normal);
        }
        return result_ptr;
    }
    if (isSingleElementVector(unwrapped.result_ty, zcu)) return switch (mask[0].unwrap()) {
        .elem => |idx| fg.extractVectorElem(
            operand_ty,
            try fg.resolveInst(unwrapped.operand),
            try o.builder.intValue(.i32, idx),
            "",
        ),
        .value => |val| (try o.lowerValue(val, .as_value)).toValue(),
    };
    const operand = try fg.resolveVector(unwrapped.operand);
    const llvm_operand_ty = operand.typeOfWip(&fg.wip);
    const llvm_result_ty = try o.lowerType(unwrapped.result_ty, .as_value);
    const llvm_elem_ty = try o.lowerType(unwrapped.result_ty.childType(zcu), .as_value);
    const llvm_poison_elem = try o.builder.poisonConst(llvm_elem_ty);
    const llvm_poison_mask_elem = try o.builder.poisonConst(.i32);
    const llvm_mask_ty = try o.builder.vectorType(.normal, @intCast(mask.len), .i32);

    // LLVM requires that the two input vectors have the same length, so lowering isn't trivial.
    // And, in the words of jacobly0: "llvm sucks at shuffles so we do have to hold its hand at
    // least a bit". So, there are two cases here.
    //
    // If the operand length equals the mask length, we do just the one `shufflevector`, where
    // the second operand is a constant vector with comptime-known elements at the right indices
    // and poison values elsewhere (in the indices which won't be selected).
    //
    // Otherwise, we lower to *two* `shufflevector` instructions. The first shuffles the runtime
    // operand with an all-undef vector to extract and correctly position all of the runtime
    // elements. We also make a constant vector with all of the comptime elements correctly
    // positioned. Then, our second instruction selects elements from those "runtime-or-poison"
    // and "comptime-or-poison" vectors to compute the result.
    //
    // Elements of the result that are undefined in Zig must be undef, not poison, because a single
    // poison element is enough to make a bitcast of the vector to an integer poison.

    // This buffer is used primarily for the mask constants.
    const llvm_elem_buf = try gpa.alloc(Builder.Constant, mask.len);
    defer gpa.free(llvm_elem_buf);

    // ...but first, we'll collect all of the comptime-known values.
    var any_defined_comptime_value = false;
    for (mask, llvm_elem_buf) |mask_elem, *llvm_elem| {
        llvm_elem.* = switch (mask_elem.unwrap()) {
            .elem => llvm_poison_elem,
            .value => |val| elem: {
                if (!Value.fromInterned(val).isUndef(zcu)) any_defined_comptime_value = true;
                break :elem try o.lowerValue(val, .as_value);
            },
        };
    }
    // This vector is like the result, but runtime elements are replaced with poison.
    const comptime_and_poison = try o.builder.vectorValue(llvm_result_ty, llvm_elem_buf);

    if (operand_ty.vectorLen(zcu) == mask.len) {
        // input length equals mask/output length, so we lower to one instruction
        for (mask, llvm_elem_buf, 0..) |mask_elem, *llvm_elem, elem_idx| {
            llvm_elem.* = switch (mask_elem.unwrap()) {
                .elem => |idx| try o.builder.intConst(.i32, idx),
                .value => try o.builder.intConst(.i32, mask.len + elem_idx),
            };
        }
        return fg.wip.shuffleVector(
            operand,
            comptime_and_poison,
            try o.builder.vectorValue(llvm_mask_ty, llvm_elem_buf),
            "",
        );
    }

    for (mask, llvm_elem_buf) |mask_elem, *llvm_elem| {
        llvm_elem.* = switch (mask_elem.unwrap()) {
            .elem => |idx| try o.builder.intConst(.i32, idx),
            .value => |val| if (Value.fromInterned(val).isUndef(zcu)) mask_val: {
                // The first element of the undef vector below.
                break :mask_val try o.builder.intConst(.i32, operand_ty.vectorLen(zcu));
            } else llvm_poison_mask_elem,
        };
    }
    // This vector is like our result, but all defined comptime-known elements are poison.
    const runtime_and_poison = try fg.wip.shuffleVector(
        operand,
        try o.builder.undefValue(llvm_operand_ty),
        try o.builder.vectorValue(llvm_mask_ty, llvm_elem_buf),
        "",
    );

    if (!any_defined_comptime_value) {
        // `comptime_and_poison` has nothing that we need; a second shuffle would be a nop.
        return runtime_and_poison;
    }

    // In this second shuffle, the inputs, the mask, and the output all have the same length.
    for (mask, llvm_elem_buf, 0..) |mask_elem, *llvm_elem, elem_idx| {
        llvm_elem.* = switch (mask_elem.unwrap()) {
            .elem => try o.builder.intConst(.i32, elem_idx),
            .value => |val| if (!Value.fromInterned(val).isUndef(zcu)) mask_val: {
                break :mask_val try o.builder.intConst(.i32, mask.len + elem_idx);
            } else try o.builder.intConst(.i32, elem_idx),
        };
    }
    // Merge the runtime and comptime elements with the mask we just built.
    return fg.wip.shuffleVector(
        runtime_and_poison,
        comptime_and_poison,
        try o.builder.vectorValue(llvm_mask_ty, llvm_elem_buf),
        "",
    );
}

fn airShuffleTwo(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const gpa = zcu.gpa;

    const unwrapped = fg.air.unwrapShuffleTwo(zcu, inst);

    const mask = unwrapped.mask;
    if (isByRef(unwrapped.result_ty, zcu)) {
        const operand_a = try fg.resolveInst(unwrapped.operand_a);
        const operand_b = try fg.resolveInst(unwrapped.operand_b);
        const result_ptr = try fg.buildZigAlloca(unwrapped.result_ty, .none);
        for (mask, 0..) |mask_elem, i| {
            const elem = switch (mask_elem.unwrap()) {
                .a_elem => |idx| try fg.vectorElemPtr(operand_a, fg.typeOf(unwrapped.operand_a), idx),
                .b_elem => |idx| try fg.vectorElemPtr(operand_b, fg.typeOf(unwrapped.operand_b), idx),
                .undef => continue,
            };
            const elem_ptr = try fg.vectorElemPtr(result_ptr, unwrapped.result_ty, i);
            try fg.store(elem_ptr, .none, elem, unwrapped.result_ty.childType(zcu), .normal);
        }
        return result_ptr;
    }
    const llvm_elem_ty = try o.lowerType(unwrapped.result_ty.childType(zcu), .as_value);
    if (isSingleElementVector(unwrapped.result_ty, zcu)) {
        const operand, const idx = switch (mask[0].unwrap()) {
            .a_elem => |idx| .{ unwrapped.operand_a, idx },
            .b_elem => |idx| .{ unwrapped.operand_b, idx },
            .undef => return o.builder.undefValue(llvm_elem_ty),
        };
        return fg.extractVectorElem(
            fg.typeOf(operand),
            try fg.resolveInst(operand),
            try o.builder.intValue(.i32, idx),
            "",
        );
    }
    const llvm_mask_ty = try o.builder.vectorType(.normal, @intCast(mask.len), .i32);
    const llvm_poison_mask_elem = try o.builder.poisonConst(.i32);

    // This is kind of simpler than in `airShuffleOne`. We extend the shorter vector to the
    // length of the longer one with an initial `shufflevector` if necessary, and then do the
    // actual computation with a second `shufflevector`.

    const operand_a_len = fg.typeOf(unwrapped.operand_a).vectorLen(zcu);
    const operand_b_len = fg.typeOf(unwrapped.operand_b).vectorLen(zcu);
    const operand_len: u32 = @max(operand_a_len, operand_b_len);

    // If we need to extend an operand, this is the type that mask will have.
    const llvm_operand_mask_ty = try o.builder.vectorType(.normal, operand_len, .i32);

    const llvm_elem_buf = try gpa.alloc(Builder.Constant, @max(mask.len, operand_len));
    defer gpa.free(llvm_elem_buf);

    const operand_a: Builder.Value = extend: {
        const raw = try fg.resolveVector(unwrapped.operand_a);
        if (operand_a_len == operand_len) break :extend raw;
        // Extend with a `shufflevector`, with a mask `<0, 1, ..., n, poison, poison, ..., poison>`
        const mask_elems = llvm_elem_buf[0..operand_len];
        for (mask_elems[0..operand_a_len], 0..) |*llvm_elem, elem_idx| {
            llvm_elem.* = try o.builder.intConst(.i32, elem_idx);
        }
        @memset(mask_elems[operand_a_len..], llvm_poison_mask_elem);
        const llvm_this_operand_ty = try o.builder.vectorType(.normal, operand_a_len, llvm_elem_ty);
        break :extend try fg.wip.shuffleVector(
            raw,
            try o.builder.poisonValue(llvm_this_operand_ty),
            try o.builder.vectorValue(llvm_operand_mask_ty, mask_elems),
            "",
        );
    };
    const operand_b: Builder.Value = extend: {
        const raw = try fg.resolveVector(unwrapped.operand_b);
        if (operand_b_len == operand_len) break :extend raw;
        // Extend with a `shufflevector`, with a mask `<0, 1, ..., n, poison, poison, ..., poison>`
        const mask_elems = llvm_elem_buf[0..operand_len];
        for (mask_elems[0..operand_b_len], 0..) |*llvm_elem, elem_idx| {
            llvm_elem.* = try o.builder.intConst(.i32, elem_idx);
        }
        @memset(mask_elems[operand_b_len..], llvm_poison_mask_elem);
        const llvm_this_operand_ty = try o.builder.vectorType(.normal, operand_b_len, llvm_elem_ty);
        break :extend try fg.wip.shuffleVector(
            raw,
            try o.builder.poisonValue(llvm_this_operand_ty),
            try o.builder.vectorValue(llvm_operand_mask_ty, mask_elems),
            "",
        );
    };

    // `operand_a` and `operand_b` now have the same length (we've extended the shorter one with
    // an initial shuffle if necessary). Now for the easy bit.

    const mask_elems = llvm_elem_buf[0..mask.len];
    var any_undef = false;
    for (mask, mask_elems) |mask_elem, *llvm_mask_elem| {
        llvm_mask_elem.* = switch (mask_elem.unwrap()) {
            .a_elem => |idx| try o.builder.intConst(.i32, idx),
            .b_elem => |idx| try o.builder.intConst(.i32, operand_len + idx),
            .undef => mask_val: {
                any_undef = true;
                break :mask_val llvm_poison_mask_elem;
            },
        };
    }
    const result = try fg.wip.shuffleVector(
        operand_a,
        operand_b,
        try o.builder.vectorValue(llvm_mask_ty, mask_elems),
        "",
    );
    if (!any_undef) return result;

    // Replace the poison elements with undef, for the same reason as in `airShuffleOne`.
    for (mask, mask_elems, 0..) |mask_elem, *llvm_mask_elem, elem_idx| {
        llvm_mask_elem.* = try o.builder.intConst(.i32, if (mask_elem.unwrap() == .undef) mask.len else elem_idx);
    }
    return fg.wip.shuffleVector(
        result,
        try o.builder.undefValue(try o.lowerType(unwrapped.result_ty, .as_value)),
        try o.builder.vectorValue(llvm_mask_ty, mask_elems),
        "",
    );
}

fn airReduce(fg: *FuncGen, inst: Air.Inst.Index, fast: Builder.FastMathKind) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();

    const reduce = fg.air.instructions.items(.data)[@backingInt(inst)].reduce;
    const operand = try fg.resolveInst(reduce.operand);
    const operand_ty = fg.typeOf(reduce.operand);
    const scalar_ty = fg.typeOfIndex(inst);

    if (operand_ty.vectorLen(zcu) == 1) return operand;

    if (hasWrongBits(operand_ty, zcu)) return fg.reduceWrongBits(reduce.operation, operand, operand_ty);

    switch (reduce.operation) {
        .And, .Or, .Xor => return fg.wip.callIntrinsic(.normal, .none, switch (reduce.operation) {
            .And => .@"vector.reduce.and",
            .Or => .@"vector.reduce.or",
            .Xor => .@"vector.reduce.xor",
            else => unreachable,
        }, &.{try o.lowerType(operand_ty, .as_value)}, &.{operand}, ""),
        .Min, .Max => switch (scalar_ty.zigTypeTag(zcu)) {
            .int => return fg.wip.callIntrinsic(.normal, .none, switch (reduce.operation) {
                .Min => if (scalar_ty.isSignedInt(zcu))
                    .@"vector.reduce.smin"
                else
                    .@"vector.reduce.umin",
                .Max => if (scalar_ty.isSignedInt(zcu))
                    .@"vector.reduce.smax"
                else
                    .@"vector.reduce.umax",
                else => unreachable,
            }, &.{try o.lowerType(operand_ty, .as_value)}, &.{operand}, ""),
            .float => if (intrinsicsAllowed(.libc, scalar_ty, target))
                return fg.wip.callIntrinsic(fast, .none, switch (reduce.operation) {
                    .Min => .@"vector.reduce.fmin",
                    .Max => .@"vector.reduce.fmax",
                    else => unreachable,
                }, &.{try o.lowerType(operand_ty, .as_value)}, &.{operand}, ""),
            else => unreachable,
        },
        .Add, .Mul => switch (scalar_ty.zigTypeTag(zcu)) {
            .int => return fg.wip.callIntrinsic(.normal, .none, switch (reduce.operation) {
                .Add => .@"vector.reduce.add",
                .Mul => .@"vector.reduce.mul",
                else => unreachable,
            }, &.{try o.lowerType(operand_ty, .as_value)}, &.{operand}, ""),
            .float => if (intrinsicsAllowed(.compiler_rt, scalar_ty, target))
                return fg.wip.callIntrinsic(fast, .none, switch (reduce.operation) {
                    .Add => .@"vector.reduce.fadd",
                    .Mul => .@"vector.reduce.fmul",
                    else => unreachable,
                }, &.{try o.lowerType(operand_ty, .as_value)}, &.{ switch (reduce.operation) {
                    .Add => try o.builder.fpValue(try o.lowerType(scalar_ty, .as_value), -0.0),
                    .Mul => try o.builder.fpValue(try o.lowerType(scalar_ty, .as_value), 1.0),
                    else => unreachable,
                }, operand }, ""),
            else => unreachable,
        },
    }

    // Reduction could not be performed with intrinsics.
    // Use a manual loop over a softfloat call instead.
    const float_bits = scalar_ty.floatBits(target);
    const fn_name = switch (reduce.operation) {
        .Min => try o.builder.strtabStringFmt("{s}fmin{s}", .{
            libcFloatPrefix(float_bits), libcFloatSuffix(float_bits),
        }),
        .Max => try o.builder.strtabStringFmt("{s}fmax{s}", .{
            libcFloatPrefix(float_bits), libcFloatSuffix(float_bits),
        }),
        .Add => try o.builder.strtabStringFmt("__add{s}f3", .{
            compilerRtFloatAbbrev(target, float_bits),
        }),
        .Mul => try o.builder.strtabStringFmt("__mul{s}f3", .{
            compilerRtFloatAbbrev(target, float_bits),
        }),
        else => unreachable,
    };
    const fn_info: Object.FuncInfo = .{
        .cc = target.cCallingConvention().?,
        .param_types = &.{ scalar_ty.toIntern(), scalar_ty.toIntern() },
        .return_type = scalar_ty.toIntern(),
    };
    const llvm_fn = try fg.object.getLibcFunction(fg.pt, fn_name, fn_info);
    const init = switch (float_bits) {
        else => unreachable,
        16 => try o.f16Const(switch (reduce.operation) {
            else => unreachable,
            .Min, .Max => std.math.nan(f16),
            .Add => -0.0,
            .Mul => 1.0,
        }),
        32 => try o.f32Const(switch (reduce.operation) {
            else => unreachable,
            .Min, .Max => std.math.nan(f32),
            .Add => -0.0,
            .Mul => 1.0,
        }),
        64 => try o.f64Const(switch (reduce.operation) {
            else => unreachable,
            .Min, .Max => std.math.nan(f64),
            .Add => -0.0,
            .Mul => 1.0,
        }),
        80 => try o.f80Const(switch (reduce.operation) {
            else => unreachable,
            .Min, .Max => std.math.nan(f80),
            .Add => -0.0,
            .Mul => 1.0,
        }),
        128 => try o.f128Const(switch (reduce.operation) {
            else => unreachable,
            .Min, .Max => std.math.nan(f128),
            .Add => -0.0,
            .Mul => 1.0,
        }),
    };
    const iterations = operand_ty.vectorLen(zcu);
    const is_by_ref = isByRef(operand_ty, zcu);
    if (is_by_ref) {
        const init_ref = try o.lowerConstRef(init, scalar_ty.abiAlignment(zcu).toLlvm());

        const entry_block = fg.wip.cursor.block;
        const loop_block = try fg.wip.block(2, "reduce.loop");
        const done_block = try fg.wip.block(1, "reduce.loop");

        _ = try fg.wip.br(loop_block);

        fg.wip.cursor = .{ .block = loop_block };
        const index = try fg.wip.phi(.i32, "reduce.index");
        const result = try fg.wip.phi(.ptr, "reduce.result");

        const rhs_elem_ptr = try fg.ptraddScaled(operand, index.toValue(), scalar_ty.abiSize(zcu));
        const rhs_elem = try fg.load(rhs_elem_ptr, .none, scalar_ty, .normal);
        const next_result = try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, &.{ result.toValue(), rhs_elem });

        const next_index = try fg.wip.bin(.@"add nuw", index.toValue(), try o.builder.intValue(.i32, 1), "reduce.next_index");
        index.finish(&.{ try o.builder.intValue(.i32, 0), next_index }, &.{ entry_block, loop_block }, &fg.wip);
        result.finish(&.{ init_ref.toValue(), next_result }, &.{ entry_block, loop_block }, &fg.wip);
        const is_done = try fg.wip.icmp(.eq, next_index, try o.builder.intValue(.i32, iterations), "reduce.is_done");
        _ = try fg.wip.brCond(is_done, done_block, loop_block, .none);

        fg.wip.cursor = .{ .block = done_block };
        return next_result;
    }
    var result = init.toValue();
    for (0..iterations) |index| {
        const index_value = try o.builder.intValue(.i32, index);
        const rhs_elem = try fg.wip.extractElement(operand, index_value, "reduce.rhs_elem");
        result = try fg.buildCall(.{}, llvm_fn.typeOf(&o.builder), llvm_fn.toValue(&o.builder), fn_info, fn_info.param_types, &.{ result, rhs_elem });
    }
    return result;
}

fn airAggregateInit(fg: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const ty_pl = fg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const result_ty = fg.typeOfIndex(inst);
    const len: usize = @intCast(result_ty.arrayLen(zcu));
    const elements: []const Air.Inst.Ref = @ptrCast(fg.air.extra.items[ty_pl.payload..][0..len]);

    switch (result_ty.zigTypeTag(zcu)) {
        .vector => if (isByRef(result_ty, zcu)) {
            const elem_ty = result_ty.childType(zcu);
            const elem_size = elem_ty.abiSize(zcu);
            const result_ptr = try fg.buildZigAlloca(result_ty, .none);
            for (elements, 0..) |elem, elem_index| {
                const elem_ptr = try fg.ptraddConst(result_ptr, elem_index * elem_size);
                const llvm_elem = try fg.resolveInst(elem);
                try fg.store(elem_ptr, .none, llvm_elem, elem_ty, .normal);
            }
            return result_ptr;
        } else if (isSingleElementVector(result_ty, zcu)) {
            return fg.resolveInst(elements[0]);
        } else {
            const llvm_result_ty = try o.lowerType(result_ty, .as_value);
            var vector = try o.builder.poisonValue(llvm_result_ty);
            for (elements, 0..) |elem, elem_index| {
                const elem_index_val = try o.builder.intValue(.i32, elem_index);
                const llvm_elem = try fg.resolveInst(elem);
                vector = try fg.wip.insertElement(vector, llvm_elem, elem_index_val, "");
            }
            return vector;
        },
        .@"struct" => switch (result_ty.containerLayout(zcu)) {
            .@"packed" => {
                const struct_type = ip.loadStructType(result_ty.toIntern());
                const backing_int_ty: Type = .fromInterned(struct_type.packed_backing_int_type);
                const big_bits = backing_int_ty.bitSize(zcu);
                const int_ty = try o.builder.intType(@intCast(big_bits));
                comptime assert(Type.packed_struct_layout_version == 2);
                var running_int = try o.builder.intValue(int_ty, 0);
                var running_bits: u16 = 0;
                for (elements, struct_type.field_types.get(ip)) |elem, field_ty| {
                    if (!Type.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;

                    const non_int_val = try fg.resolveInst(elem);
                    const ty_bit_size: u16 = @intCast(Type.fromInterned(field_ty).bitSize(zcu));
                    const small_int_ty = try o.builder.intType(ty_bit_size);
                    const small_int_val = if (Type.fromInterned(field_ty).isPtrAtRuntime(zcu))
                        try fg.wip.cast(.ptrtoint, non_int_val, small_int_ty, "")
                    else if (isByRef(.fromInterned(field_ty), zcu))
                        try fg.bitsFromSoftFloat(non_int_val, .fromInterned(field_ty))
                    else
                        try fg.wip.cast(.bitcast, non_int_val, small_int_ty, "");
                    const shift_rhs = try o.builder.intValue(int_ty, running_bits);
                    const extended_int_val =
                        try fg.wip.conv(.unsigned, small_int_val, .unsigned, int_ty, "");
                    const shifted = try fg.wip.bin(.shl, extended_int_val, shift_rhs, "");
                    running_int = try fg.wip.bin(.@"or", running_int, shifted, "");
                    running_bits += ty_bit_size;
                }
                return running_int;
            },
            .auto, .@"extern" => {
                assert(isByRef(result_ty, zcu));
                // TODO in debug builds init to undef so that the padding will be 0xaa
                // even if we fully populate the fields.
                const struct_align = result_ty.abiAlignment(zcu);
                const alloca_inst = try fg.buildZigAlloca(result_ty, .none);

                for (elements, 0..) |elem, field_index| {
                    if (result_ty.structFieldIsComptime(field_index, zcu)) continue;
                    const field_ty = result_ty.fieldType(field_index, zcu);
                    if (!field_ty.hasRuntimeBits(zcu)) continue;
                    const offset = result_ty.structFieldOffset(field_index, zcu);
                    const field_ptr = try fg.ptraddConst(alloca_inst, offset);
                    const field_ptr_align = struct_align.offset(offset);

                    const llvm_field_val = try fg.resolveInst(elem);

                    try fg.store(field_ptr, field_ptr_align, llvm_field_val, field_ty, .normal);
                }

                return alloca_inst;
            },
        },
        .array => {
            assert(isByRef(result_ty, zcu));

            const alloca_inst = try fg.buildZigAlloca(result_ty, .none);

            const array_info = result_ty.arrayInfo(zcu);

            const elem_size = array_info.elem_type.abiSize(zcu);

            for (elements, 0..) |elem, i| {
                const elem_ptr = try fg.ptraddConst(alloca_inst, elem_size * i);
                const llvm_elem = try fg.resolveInst(elem);
                try fg.store(elem_ptr, .none, llvm_elem, array_info.elem_type, .normal);
            }
            if (array_info.sentinel) |sent_val| {
                const elem_ptr = try fg.ptraddConst(alloca_inst, elem_size * array_info.len);
                const llvm_elem = try fg.resolveValue(sent_val);
                try fg.store(elem_ptr, .none, llvm_elem.toValue(), array_info.elem_type, .normal);
            }

            return alloca_inst;
        },
        else => unreachable,
    }
}

fn airUnionInit(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const zcu = o.zcu;
    const ip = &zcu.intern_pool;
    const ty_pl = self.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = self.air.extraData(Air.UnionInit, ty_pl.payload).data;
    const union_ty = self.typeOfIndex(inst);
    const union_obj = zcu.typeToUnion(union_ty).?;

    assert(union_obj.layout != .@"packed");

    const layout = Type.getUnionLayout(union_obj, zcu);

    assert(layout.payload_size != 0); // otherwise the value would be comptime-known
    assert(isByRef(union_ty, zcu));

    const result_ptr = try self.buildZigAlloca(union_ty, layout.abi_align);
    const llvm_payload = try self.resolveInst(extra.init);
    const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[extra.field_index]);
    assert(field_ty.hasRuntimeBits(zcu));

    {
        const payload_ptr = try self.ptraddConst(result_ptr, layout.payloadOffset());
        try self.store(payload_ptr, layout.payload_align, llvm_payload, field_ty, .normal);
    }

    if (layout.tag_size != 0) {
        const tag_ty: Type = .fromInterned(union_obj.enum_tag_type);
        const loaded_enum = ip.loadEnumType(tag_ty.toIntern());
        const llvm_tag_val = switch (loaded_enum.field_values.getOrNone(ip, extra.field_index)) {
            .none => try o.builder.intConst(
                try o.lowerType(.fromInterned(union_obj.enum_tag_type), .as_value),
                extra.field_index, // auto-numbered
            ),
            else => |tag_val_ip| try o.lowerValue(tag_val_ip, .as_value),
        };
        const tag_ptr = try self.ptraddConst(result_ptr, layout.tagOffset());
        try self.store(tag_ptr, layout.tag_align, llvm_tag_val.toValue(), tag_ty, .normal);
    }

    return result_ptr;
}

fn airPrefetch(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const o = self.object;
    const prefetch = self.air.instructions.items(.data)[@backingInt(inst)].prefetch;

    comptime assert(@backingInt(std.lang.PrefetchOptions.Rw.read) == 0);
    comptime assert(@backingInt(std.lang.PrefetchOptions.Rw.write) == 1);

    comptime assert(prefetch.locality >= 0);
    comptime assert(prefetch.locality <= 3);

    comptime assert(@backingInt(std.lang.PrefetchOptions.Cache.instruction) == 0);
    comptime assert(@backingInt(std.lang.PrefetchOptions.Cache.data) == 1);

    // LLVM fails during codegen of instruction cache prefetchs for these architectures.
    // This is an LLVM bug as the prefetch intrinsic should be a noop if not supported
    // by the target.
    // To work around this, don't emit llvm.prefetch in this case.
    // See https://bugs.llvm.org/show_bug.cgi?id=21037
    const zcu = self.object.zcu;
    const target = zcu.getTarget();
    switch (prefetch.cache) {
        .instruction => switch (target.cpu.arch) {
            .x86_64,
            .x86,
            .powerpc,
            .powerpcle,
            .powerpc64,
            .powerpc64le,
            => return .none,
            .arm, .armeb, .thumb, .thumbeb => {
                switch (prefetch.rw) {
                    .write => return .none,
                    else => {},
                }
            },
            else => {},
        },
        .data => {},
    }

    _ = try self.wip.callIntrinsic(.normal, .none, .prefetch, &.{.ptr}, &.{
        try self.sliceOrArrayPtr(try self.resolveInst(prefetch.ptr), self.typeOf(prefetch.ptr)),
        try o.builder.intValue(.i32, prefetch.rw),
        try o.builder.intValue(.i32, prefetch.locality),
        try o.builder.intValue(.i32, prefetch.cache),
    }, "");
    return .none;
}

fn airAddrSpaceCast(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const ty_op = self.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const inst_ty = self.typeOfIndex(inst);
    const operand = try self.resolveInst(ty_op.operand);
    return self.wip.cast(.addrspacecast, operand, try self.object.lowerType(inst_ty, .as_value), "");
}

fn workIntrinsic(
    self: *FuncGen,
    dimension: u32,
    default: u32,
    comptime basename: []const u8,
) Allocator.Error!Builder.Value {
    return self.wip.callIntrinsic(.normal, .none, switch (dimension) {
        0 => @field(Builder.Intrinsic, basename ++ ".x"),
        1 => @field(Builder.Intrinsic, basename ++ ".y"),
        2 => @field(Builder.Intrinsic, basename ++ ".z"),
        else => return self.object.builder.intValue(.i32, default),
    }, &.{}, &.{}, "");
}

fn airWorkItemId(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const target = self.object.zcu.getTarget();

    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;

    return switch (target.cpu.arch) {
        .amdgcn => self.workIntrinsic(dimension, 0, "amdgcn.workitem.id"),
        .nvptx, .nvptx64 => self.workIntrinsic(dimension, 0, "nvvm.read.ptx.sreg.tid"),
        else => unreachable,
    };
}

fn airWorkGroupSize(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const target = self.object.zcu.getTarget();

    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;

    switch (target.cpu.arch) {
        .amdgcn => {
            if (dimension >= 3) return .@"1";

            // Fetch the dispatch pointer, which points to this structure:
            // https://github.com/RadeonOpenCompute/ROCR-Runtime/blob/adae6c61e10d371f7cbc3d0e94ae2c070cab18a4/src/inc/hsa.h#L2913
            const dispatch_ptr =
                try self.wip.callIntrinsic(.normal, .none, .@"amdgcn.dispatch.ptr", &.{}, &.{}, "");

            // Load the work_group_* member from the struct as u16.
            // Just treat the dispatch pointer as an array of u16 to keep things simple.
            const workgroup_size_ptr = try self.ptraddConst(dispatch_ptr, (2 + dimension) * 2);
            const workgroup_size = try self.load(workgroup_size_ptr, .@"2", .u16, .normal);
            return try self.wip.cast(.zext, workgroup_size, .i32, "");
        },
        .nvptx, .nvptx64 => {
            return self.workIntrinsic(dimension, 1, "nvvm.read.ptx.sreg.ntid");
        },
        else => unreachable,
    }
}

fn airWorkGroupId(self: *FuncGen, inst: Air.Inst.Index) Allocator.Error!Builder.Value {
    const target = self.object.zcu.getTarget();

    const pl_op = self.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;

    return switch (target.cpu.arch) {
        .amdgcn => self.workIntrinsic(dimension, 0, "amdgcn.workgroup.id"),
        .nvptx, .nvptx64 => self.workIntrinsic(dimension, 0, "nvvm.read.ptx.sreg.ctaid"),
        else => unreachable,
    };
}

/// Assumes that `Type.optionalReprIsPayload` is `false` for `opt_ty` and that the payload has bits.
fn optCmpNull(
    self: *FuncGen,
    cond: Builder.IntegerCondition,
    opt_ty: Type,
    opt_ptr: Builder.Value,
    access_kind: Builder.MemoryAccessKind,
) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    assert(isByRef(opt_ty, zcu));
    comptime assert(optional_layout_version == 3);
    // Non-null bit is always after the payload, with no padding because it has alignment 1.
    const non_null_ptr = try self.ptraddConst(opt_ptr, opt_ty.optionalChild(zcu).abiSize(zcu));
    const non_null = try self.load(non_null_ptr, .@"1", .bool, access_kind);
    return self.wip.icmp(cond, non_null, .false, "");
}

/// Assumes that `Type.optionalReprIsPayload` is `false` for `opt_ty` and that the payload has bits.
fn optPayloadHandle(
    fg: *FuncGen,
    opt_ptr: Builder.Value,
    opt_ty: Type,
    can_elide_load: bool,
) Allocator.Error!Builder.Value {
    const zcu = fg.object.zcu;
    assert(isByRef(opt_ty, zcu));
    const payload_ty = opt_ty.optionalChild(zcu);

    // Payload is first field so always at the same address as the optional itself.
    const payload_ptr = opt_ptr;

    if (can_elide_load and isByRef(payload_ty, zcu)) return payload_ptr;

    return fg.load(payload_ptr, .none, payload_ty, .normal);
}

fn fieldPtr(
    self: *FuncGen,
    aggregate_ptr: Builder.Value,
    aggregate_ptr_ty: Type,
    field_index: u32,
) Allocator.Error!Builder.Value {
    const zcu = self.object.zcu;
    const aggregate_ty = aggregate_ptr_ty.childType(zcu);
    if (aggregate_ty.containerLayout(zcu) == .@"packed") {
        // A pointer to a bitpack field is equivalent to a pointer to the whole bitpack; the
        // bit offset is represented in the pointer *type*.
        return aggregate_ptr;
    }
    const offset: u64 = switch (aggregate_ty.zigTypeTag(zcu)) {
        .@"struct" => aggregate_ty.structFieldOffset(field_index, zcu),
        .@"union" => aggregate_ty.unionGetLayout(zcu).payloadOffset(),
        else => unreachable,
    };
    return self.ptraddConst(aggregate_ptr, offset);
}

/// Non-atomic, non-bitpacked load of type `load_ty` from pointer `ptr`.
///
/// `ptr` has alignment `ptr_align`, or `load_ty.abiAlignment(zcu)` if `ptr_align` is `.none`.
///
/// If `load_ty` is a by-ref type, then the value is copied to a new alloca with a memcpy, and a
/// pointer to that alloca is returned.
fn load(
    fg: *FuncGen,
    ptr: Builder.Value,
    ptr_align: InternPool.Alignment,
    load_ty: Type,
    access_kind: Builder.MemoryAccessKind,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;

    const abi_align = load_ty.abiAlignment(zcu);
    const abi_size = load_ty.abiSize(zcu);

    const llvm_ptr_align: Builder.Alignment = switch (ptr_align) {
        .none => abi_align.toLlvm(),
        else => |a| a.toLlvm(),
    };

    if (isByRef(load_ty, zcu)) {
        const llvm_usize_ty = try o.lowerType(.usize, .as_value);
        const result_ptr = try fg.buildZigAlloca(load_ty, .none);
        _ = try fg.wip.callMemCpy(
            result_ptr,
            abi_align.toLlvm(),
            ptr,
            llvm_ptr_align,
            try o.builder.intValue(llvm_usize_ty, abi_size),
            access_kind,
            fg.disable_intrinsics,
        );
        return result_ptr;
    }

    if (try vectorAccessInts(o, load_ty)) |ints| return fg.loadInts(ints, ptr, llvm_ptr_align, load_ty, access_kind);

    const llvm_access_ty = try o.lowerType(load_ty, .memory_access);
    const llvm_value_ty = try o.lowerType(load_ty, .as_value);

    if (llvm_access_ty != llvm_value_ty) {
        const signedness = paddedIntSignedness(load_ty, zcu);
        // `load_ty` is an integer type with padding bits. In theory, we shouldn't need any special
        // handling for these, as LLVM's documented semantics are a valid implementation of Zig's
        // semantics. However:
        //
        // * LLVM's lowering for these integer types generally leads to poor codegen, as integers
        //   are only extended to the next byte, instead of to the next "natural" integer type.
        //
        // * Clang never emits loads or stores of these types, so LLVM's support for them is rather
        //   flaky---we have encountered several LLVM bugs caused by incorrect handling of them.
        //
        // Therefore, we handle these memory accesses specially: in this case we will actually load
        // the next-largest "natural" integer type and then truncate to `load_ty`.
        const loaded = try fg.wip.load(access_kind, llvm_access_ty, ptr, llvm_ptr_align, "");
        // For packed structs, current Zig semantics don't really allow us to make the padding bits
        // well-defined. This should be solved once https://github.com/ziglang/zig/issues/24061 is
        // implemented, but until then, do a normal trunc for packed types. The bits above the
        // elements of a vector are not well-defined either.
        return fg.wip.cast(switch (load_ty.zigTypeTag(zcu)) {
            .@"struct", .@"union", .vector => .trunc,
            // Only 10 of the 16 bytes of an `f80` are stored. An integer at the same address, such as another field
            // of a packed union, can have any bits after them.
            else => if (load_ty.bitSize(zcu) == 80) .trunc else switch (signedness) {
                .unsigned => .@"trunc nuw",
                .signed => .@"trunc nsw",
            },
        }, loaded, llvm_value_ty, "");
    }

    // `load_ty` is a simple by-val type which requires no special handling.
    return fg.wip.load(access_kind, llvm_value_ty, ptr, llvm_ptr_align, "");
}

/// LLVM packs the elements of a vector in memory. If they don't fill whole bytes, its loads and stores
/// of vectors have bugs: a load like `<6 x i12>` is wrong for every target, and on aarch64 without
/// optimization a store like `<2 x i5>` is too. Clang never emits these.
///
/// Elements of 1, 2 and 4 bits are only affected on big-endian: there, optimizations turn a store and a
/// load like `<7 x i1>` into a `bitcast` that `intToVector` avoids. For hexagon, see `hasWrongLoads`.
///
/// So we access such a vector as an integer with the size of the whole vector, and convert it with
/// `intToVector` and `vectorToInt`. Returns null for all other vectors and types.
///
/// A poison element makes the whole integer poison, so elements that are undefined in Zig must be undef.
fn vectorAccessInts(o: *Object, ty: Type) Allocator.Error!?VectorInts {
    const zcu = o.zcu;
    if (elementCount(ty, zcu) == null) return null;
    const elem_bits = ty.childType(zcu).bitSize(zcu);
    if (elem_bits % 8 == 0) return null;
    const value_bits = ty.bitSize(zcu);
    const endian = zcu.getTarget().cpu.arch.endian();
    if (std.math.isPowerOfTwo(elem_bits) and (endian == .little or value_bits % 8 == 0) and !hasWrongLoads(ty, zcu)) return null;
    const memory_bits = ty.abiSize(zcu) * 8;
    // LLVM has no larger integers.
    if (memory_bits >= 1 << 23) return null;
    return .{
        .value = try o.builder.intType(@intCast(value_bits)),
        .memory = try o.builder.intType(@intCast(memory_bits)),
        .shift = switch (endian) {
            .little => 0,
            .big => @intCast(memory_bits - std.mem.alignForward(u64, value_bits, 8)),
        },
    };
}

/// LLVM has many bugs with these vectors on hexagon, see below. It also passes and returns most of them in memory,
/// with the same bugs, and tail calls don't work then. So we pass them as integers.
fn isHexagonBitVector(ty: Type, zcu: *const Zcu) bool {
    return zcu.getTarget().cpu.arch == .hexagon and elementCount(ty, zcu) != null and ty.childType(zcu).bitSize(zcu) == 1;
}

/// On hexagon, LLVM loads, stores, casts and reduces vectors of 2 to 4 single bits with the wrong bits, because
/// their elements have more than one bit each in a register.
fn hasWrongBits(ty: Type, zcu: *const Zcu) bool {
    return isHexagonBitVector(ty, zcu) and ty.vectorLen(zcu) <= 4;
}

/// Whether loads of `ty` are wrong on hexagon: also with more than 4 single bits if they don't fill whole bytes,
/// because the last element can get bits of the padding then.
fn hasWrongLoads(ty: Type, zcu: *const Zcu) bool {
    return isHexagonBitVector(ty, zcu) and ty.vectorLen(zcu) % 8 != 0;
}

/// `@reduce` of a vector for which `hasWrongBits` is true. LLVM casts it to an integer for its own reductions.
fn reduceWrongBits(fg: *FuncGen, op: std.lang.ReduceOp, vector: Builder.Value, vector_ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const elem_ty = vector_ty.childType(zcu);
    const int_ty = try o.builder.intType(@intCast(vector_ty.vectorLen(zcu)));
    const int = try fg.vectorToInt(vector, vector_ty, int_ty);
    // The value of a single bit is 0 or -1 if it is signed.
    const is_signed = elem_ty.zigTypeTag(zcu) == .int and elem_ty.isSignedInt(zcu);
    return switch (op) {
        .And, .Mul => fg.wip.icmp(.eq, int, try o.builder.intValue(int_ty, -1), ""),
        .Or => fg.wip.icmp(.ne, int, try o.builder.intValue(int_ty, 0), ""),
        .Min => fg.reduceWrongBits(if (is_signed) .Or else .And, vector, vector_ty),
        .Max => fg.reduceWrongBits(if (is_signed) .And else .Or, vector, vector_ty),
        .Xor, .Add => fg.wip.cast(.trunc, try fg.wip.callIntrinsic(.normal, .none, .ctpop, &.{int_ty}, &.{int}, ""), .i1, ""),
    };
}

/// Whether all or any elements of an LLVM vector of `i1` are true.
fn reduceBools(fg: *FuncGen, op: enum { And, Or }, vector: Builder.Value, len: u32) Allocator.Error!Builder.Value {
    const vector_ty = try fg.pt.vectorType(.{ .len = len, .child = .bool_type });
    if (hasWrongBits(vector_ty, fg.object.zcu)) return fg.reduceWrongBits(switch (op) {
        .And => .And,
        .Or => .Or,
    }, vector, vector_ty);
    return fg.wip.callIntrinsic(.normal, .none, switch (op) {
        .And => .@"vector.reduce.and",
        .Or => .@"vector.reduce.or",
    }, &.{vector.typeOfWip(&fg.wip)}, &.{vector}, "");
}

/// The integers for `vectorAccessInts`.
const VectorInts = struct {
    /// Has the bits of all elements.
    value: Builder.Type,
    /// Has padding above these bits, or on big-endian also below them, see `shift`.
    memory: Builder.Type,
    /// Whole bytes of padding come after the elements in memory, so on big-endian they have the low bits.
    shift: u32,
};

fn loadInts(
    fg: *FuncGen,
    ints: VectorInts,
    ptr: Builder.Value,
    ptr_align: Builder.Alignment,
    vector_ty: Type,
    access_kind: Builder.MemoryAccessKind,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    var loaded = try fg.wip.load(access_kind, ints.memory, ptr, ptr_align, "");
    if (ints.shift != 0) loaded = try fg.wip.bin(.lshr, loaded, try o.builder.intValue(ints.memory, ints.shift), "");
    const as_int = try fg.wip.conv(.unsigned, loaded, .unneeded, ints.value, "");
    return if (isSingleElementVector(vector_ty, o.zcu)) as_int else fg.intToVector(as_int, ints.value, vector_ty);
}

fn storeInts(
    fg: *FuncGen,
    ints: VectorInts,
    ptr: Builder.Value,
    ptr_align: Builder.Alignment,
    vector: Builder.Value,
    vector_ty: Type,
    access_kind: Builder.MemoryAccessKind,
) Allocator.Error!void {
    const o = fg.object;
    const as_int = if (isSingleElementVector(vector_ty, o.zcu)) vector else try fg.vectorToInt(vector, vector_ty, ints.value);
    var extended = try fg.wip.conv(.unsigned, as_int, .unneeded, ints.memory, "");
    if (ints.shift != 0) extended = try fg.wip.bin(.@"shl nuw", extended, try o.builder.intValue(ints.memory, ints.shift), "");
    _ = try fg.wip.store(access_kind, extended, ptr, ptr_align);
}

/// Same as a `bitcast`, but LLVM has bugs with that on big-endian if the bits don't fill whole bytes, and on
/// hexagon, see `hasWrongLoads`.
fn intToVector(fg: *FuncGen, int: Builder.Value, int_ty: Builder.Type, vector_ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const llvm_vector_ty = try o.lowerType(vector_ty, .as_value);
    const endian = zcu.getTarget().cpu.arch.endian();
    if (endian == .little and !hasWrongLoads(vector_ty, zcu)) return fg.wip.cast(.bitcast, int, llvm_vector_ty, "");

    const elem_ty = vector_ty.childType(zcu);
    const llvm_elem_ty = try o.lowerType(elem_ty, .as_value);
    const len = vector_ty.vectorLen(zcu);
    var vector = try o.builder.poisonValue(llvm_vector_ty);
    for (0..len) |index| {
        const shift = try o.builder.intValue(int_ty, (if (endian == .big) len - 1 - index else index) * elem_ty.bitSize(zcu));
        const elem = try fg.wip.cast(.trunc, try fg.wip.bin(.lshr, int, shift, ""), llvm_elem_ty, "");
        vector = try fg.wip.insertElement(vector, elem, try o.builder.intValue(.i32, index), "");
    }
    return vector;
}

/// The opposite of `intToVector`.
fn vectorToInt(fg: *FuncGen, vector: Builder.Value, vector_ty: Type, int_ty: Builder.Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const endian = zcu.getTarget().cpu.arch.endian();
    if (endian == .little and !hasWrongLoads(vector_ty, zcu)) return fg.wip.cast(.bitcast, vector, int_ty, "");

    const elem_ty = vector_ty.childType(zcu);
    const len = vector_ty.vectorLen(zcu);
    var int = try o.builder.intValue(int_ty, 0);
    for (0..len) |index| {
        const elem = try fg.wip.extractElement(vector, try o.builder.intValue(.i32, index), "");
        const shift = try o.builder.intValue(int_ty, (if (endian == .big) len - 1 - index else index) * elem_ty.bitSize(zcu));
        int = try fg.wip.bin(.@"or", int, try fg.wip.bin(.@"shl nuw", try fg.wip.cast(.zext, elem, int_ty, ""), shift, ""), "");
    }
    return int;
}

/// The signedness of a by-val type that is stored as an integer with padding bits.
fn paddedIntSignedness(vector_or_scalar_ty: Type, zcu: *const Zcu) std.lang.Signedness {
    const ty = vector_or_scalar_ty.scalarType(zcu);
    return switch (ty.zigTypeTag(zcu)) {
        .bool => .unsigned,
        // These are only by-val as an error. An error has padding bits with some values of `--error-limit`.
        .error_set, .error_union, .optional => .unsigned,
        else => ty.intInfo(zcu).signedness,
    };
}

/// The cast that adds the padding bits of such a type.
fn paddedIntCast(ty: Type, zcu: *const Zcu) Builder.Function.Instruction.Tag {
    return switch (paddedIntSignedness(ty, zcu)) {
        .unsigned => .zext,
        .signed => .sext,
    };
}

/// Non-atomic, non-bitpacked store of `elem` to pointer `ptr`.
///
/// `ptr` has alignment `ptr_align`, or `elem_ty.abiAlignment(zcu)` if `ptr_align` is `.none`.
///
/// If `elem_ty` is a by-ref type, then `elem` is itself a pointer, and a memcpy is emitted.
fn store(
    fg: *FuncGen,
    ptr: Builder.Value,
    ptr_align: InternPool.Alignment,
    elem: Builder.Value,
    elem_ty: Type,
    access_kind: Builder.MemoryAccessKind,
) Allocator.Error!void {
    const o = fg.object;
    const zcu = o.zcu;

    const abi_align = elem_ty.abiAlignment(zcu);
    const abi_size = elem_ty.abiSize(zcu);

    const llvm_ptr_align = switch (ptr_align) {
        .none => abi_align.toLlvm(),
        else => ptr_align.toLlvm(),
    };

    if (isByRef(elem_ty, zcu)) {
        const llvm_usize_ty = try o.lowerType(.usize, .as_value);
        _ = try fg.wip.callMemCpy(
            ptr,
            llvm_ptr_align,
            elem,
            abi_align.toLlvm(),
            try o.builder.intValue(llvm_usize_ty, abi_size),
            access_kind,
            fg.disable_intrinsics,
        );
        return;
    }

    assert(elem.typeOfWip(&fg.wip) == try o.lowerType(elem_ty, .as_value));

    if (try vectorAccessInts(o, elem_ty)) |ints| return fg.storeInts(ints, ptr, llvm_ptr_align, elem, elem_ty, access_kind);

    const llvm_access_ty = try o.lowerType(elem_ty, .memory_access);
    const llvm_value_ty = try o.lowerType(elem_ty, .as_value);

    if (llvm_access_ty != llvm_value_ty) {
        const signedness = paddedIntSignedness(elem_ty, zcu);
        // `elem_ty` is an integer type with padding bits, so we need to handle it specially---see
        // the corresponding comment in `FuncGen.load` for more details.
        const extended = try fg.wip.cast(switch (signedness) {
            .unsigned => .zext,
            .signed => .sext,
        }, elem, llvm_access_ty, "");
        _ = try fg.wip.store(access_kind, extended, ptr, llvm_ptr_align);
        return;
    }

    // `elem_ty` is a simple by-val type which requires no special handling.
    _ = try fg.wip.store(access_kind, elem, ptr, llvm_ptr_align);
}

/// How to access a vector of `bool` in memory with the layout of C, if that is not the layout of `load`
/// and `store`.
///
/// Clang stores less than 8 elements as `<8 x i1>`, with the padding after the elements. On big-endian,
/// the first element is the highest bit, so the padding has the low bits, but LLVM and `store` have it in
/// the upper bits. Clang stores more elements like LLVM.
///
/// Not a load of `<8 x i1>`, because optimizations turn that into a load of fewer elements, which gets
/// other bits. That is a bug of LLVM. Because of it, C functions with such a vector don't work, even if
/// they are called from C.
fn boolVectorIntsForC(o: *Object, ty: Type) Allocator.Error!?VectorInts {
    const zcu = o.zcu;
    if (zcu.getTarget().cpu.arch.endian() == .little) return null;
    if (!ty.isVector(zcu) or ty.childType(zcu).toIntern() != .bool_type) return null;
    const len = ty.vectorLen(zcu);
    if (len >= 8) return null;
    return .{ .value = try o.builder.intType(@intCast(len)), .memory = .i8, .shift = @intCast(8 - len) };
}

/// Same as `load`, but the memory has the layout of C, see `boolVectorIntsForC`.
fn loadForC(fg: *FuncGen, ptr: Builder.Value, ptr_align: InternPool.Alignment, load_ty: Type) Allocator.Error!Builder.Value {
    const ints = try boolVectorIntsForC(fg.object, load_ty) orelse return fg.load(ptr, ptr_align, load_ty, .normal);
    const llvm_ptr_align = if (ptr_align == .none) load_ty.abiAlignment(fg.object.zcu) else ptr_align;
    return fg.loadInts(ints, ptr, llvm_ptr_align.toLlvm(), load_ty, .normal);
}

/// Same as `store`, but the memory gets the layout of C, see `boolVectorIntsForC`.
fn storeForC(fg: *FuncGen, ptr: Builder.Value, ptr_align: InternPool.Alignment, elem: Builder.Value, elem_ty: Type) Allocator.Error!void {
    const ints = try boolVectorIntsForC(fg.object, elem_ty) orelse return fg.store(ptr, ptr_align, elem, elem_ty, .normal);
    const llvm_ptr_align = if (ptr_align == .none) elem_ty.abiAlignment(fg.object.zcu) else ptr_align;
    return fg.storeInts(ints, ptr, llvm_ptr_align.toLlvm(), elem, elem_ty, .normal);
}

/// Changes memory from the layout of `store` to that of `storeForC`.
fn convertForC(fg: *FuncGen, ptr: Builder.Value, ty: Type) Allocator.Error!void {
    if (try boolVectorIntsForC(fg.object, ty) == null) return;
    try fg.storeForC(ptr, .none, try fg.load(ptr, .none, ty, .normal), ty);
}

fn valgrindMarkUndef(fg: *FuncGen, ptr: Builder.Value, len: Builder.Value) Allocator.Error!void {
    const VG_USERREQ__MAKE_MEM_UNDEFINED = 1296236545;
    const o = fg.object;
    const usize_ty = try o.lowerType(.usize, .as_value);
    const zero = try o.builder.intValue(usize_ty, 0);
    const req = try o.builder.intValue(usize_ty, VG_USERREQ__MAKE_MEM_UNDEFINED);
    const ptr_as_usize = try fg.wip.cast(.ptrtoint, ptr, usize_ty, "");
    _ = try valgrindClientRequest(fg, zero, req, ptr_as_usize, len, zero, zero, zero);
}

fn valgrindClientRequest(
    fg: *FuncGen,
    default_value: Builder.Value,
    request: Builder.Value,
    a1: Builder.Value,
    a2: Builder.Value,
    a3: Builder.Value,
    a4: Builder.Value,
    a5: Builder.Value,
) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    const target = zcu.getTarget();
    if (!target_util.hasValgrindSupport(target, .stage2_llvm)) return default_value;

    const llvm_usize = try o.lowerType(.usize, .as_value);
    const usize_align = Type.usize.abiAlignment(zcu).toLlvm();

    const array_llvm_ty = try o.builder.arrayType(6, llvm_usize);
    const array_ptr = if (fg.valgrind_client_request_array == .none) a: {
        const array_ptr = try fg.buildAlloca(array_llvm_ty, usize_align);
        fg.valgrind_client_request_array = array_ptr;
        break :a array_ptr;
    } else fg.valgrind_client_request_array;
    const array_elements = [_]Builder.Value{ request, a1, a2, a3, a4, a5 };
    for (array_elements, 0..) |elem, i| {
        const elem_ptr = try fg.ptraddConst(array_ptr, i * Type.usize.abiSize(zcu));
        try fg.store(elem_ptr, .none, elem, .usize, .normal);
    }

    const arch_specific: struct {
        template: [:0]const u8,
        constraints: [:0]const u8,
    } = switch (target.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb => .{
            .template =
            \\ mov r12, r12, ror #3  ; mov r12, r12, ror #13
            \\ mov r12, r12, ror #29 ; mov r12, r12, ror #19
            \\ orr r10, r10, r10
            ,
            .constraints = "={r3},{r4},{r3},~{cc},~{memory}",
        },
        .aarch64, .aarch64_be => .{
            .template =
            \\ ror x12, x12, #3  ; ror x12, x12, #13
            \\ ror x12, x12, #51 ; ror x12, x12, #61
            \\ orr x10, x10, x10
            ,
            .constraints = "={x3},{x4},{x3},~{cc},~{memory}",
        },
        .mips, .mipsel => .{
            .template =
            \\ srl $$0,  $$0,  13
            \\ srl $$0,  $$0,  29
            \\ srl $$0,  $$0,  3
            \\ srl $$0,  $$0,  19
            \\ or  $$13, $$13, $$13
            ,
            .constraints = "={$11},{$12},{$11},~{memory},~{$1}",
        },
        .mips64, .mips64el => .{
            .template =
            \\ dsll $$0,  $$0,  3    ; dsll $$0, $$0, 13
            \\ dsll $$0,  $$0,  29   ; dsll $$0, $$0, 19
            \\ or   $$13, $$13, $$13
            ,
            .constraints = "={$11},{$12},{$11},~{memory},~{$1}",
        },
        .powerpc, .powerpcle => .{
            .template =
            \\ rlwinm 0, 0, 3,  0, 31 ; rlwinm 0, 0, 13, 0, 31
            \\ rlwinm 0, 0, 29, 0, 31 ; rlwinm 0, 0, 19, 0, 31
            \\ or     1, 1, 1
            ,
            .constraints = "={r3},{r4},{r3},~{cc},~{memory}",
        },
        .powerpc64, .powerpc64le => .{
            .template =
            \\ rotldi 0, 0, 3  ; rotldi 0, 0, 13
            \\ rotldi 0, 0, 61 ; rotldi 0, 0, 51
            \\ or     1, 1, 1
            ,
            .constraints = "={r3},{r4},{r3},~{cc},~{memory}",
        },
        .riscv64 => .{
            .template =
            \\ .option push
            \\ .option norvc
            \\ srli zero, zero, 3
            \\ srli zero, zero, 13
            \\ srli zero, zero, 51
            \\ srli zero, zero, 61
            \\ or   a0,   a0,   a0
            \\ .option pop
            ,
            .constraints = "={a3},{a4},{a3},~{cc},~{memory}",
        },
        .s390x => .{
            .template =
            \\ lr %r15, %r15
            \\ lr %r1,  %r1
            \\ lr %r2,  %r2
            \\ lr %r3,  %r3
            \\ lr %r2,  %r2
            ,
            .constraints = "={r3},{r2},{r3},~{cc},~{memory}",
        },
        .x86 => .{
            .template =
            \\ roll  $$3,  %edi ; roll $$13, %edi
            \\ roll  $$61, %edi ; roll $$51, %edi
            \\ xchgl %ebx, %ebx
            ,
            .constraints = "={edx},{eax},{edx},~{cc},~{memory},~{dirflag},~{fpsr},~{flags}",
        },
        .x86_64 => .{
            .template =
            \\ rolq  $$3,  %rdi ; rolq $$13, %rdi
            \\ rolq  $$61, %rdi ; rolq $$51, %rdi
            \\ xchgq %rbx, %rbx
            ,
            .constraints = "={rdx},{rax},{rdx},~{cc},~{memory},~{dirflag},~{fpsr},~{flags}",
        },
        else => unreachable,
    };

    return fg.wip.callAsm(
        .none,
        try o.builder.fnType(llvm_usize, &.{ llvm_usize, llvm_usize }, .normal),
        .{ .sideeffect = true },
        try o.builder.string(arch_specific.template),
        try o.builder.string(arch_specific.constraints),
        &.{ try fg.wip.cast(.ptrtoint, array_ptr, llvm_usize, ""), default_value },
        "",
    );
}

fn typeOf(fg: *FuncGen, inst: Air.Inst.Ref) Type {
    const zcu = fg.object.zcu;
    return fg.air.typeOf(inst, &zcu.intern_pool);
}

fn typeOfIndex(fg: *FuncGen, inst: Air.Inst.Index) Type {
    const zcu = fg.object.zcu;
    return fg.air.typeOfIndex(inst, &zcu.intern_pool);
}

pub const ParamTypeIterator = struct {
    const Regs = struct {
        gpr: u8 = 0,
        fpr: u8 = 0,

        pub fn tryTake(self: *Regs, taking: Regs) bool {
            if (self.gpr < taking.gpr or self.fpr < taking.fpr) return false;

            self.gpr -= taking.gpr;
            self.fpr -= taking.fpr;

            return true;
        }

        pub fn total(self: Regs) u8 {
            return self.gpr + self.fpr;
        }
    };

    object: *Object,
    cc: std.lang.CallingConvention,
    is_var_args: bool,
    param_types: []const InternPool.Index,
    zig_index: u32,
    llvm_index: u32,
    types_len: u32,
    types_buffer: [10]Builder.Type,
    offsets_buffer: [11]u64,
    byval_attr: ?Object.Byval,
    /// Whether the last returned item is a variadic argument.
    is_variadic: bool,
    /// For x86_64, these are the registers that clang counts, see `llvm_free_regs`.
    free_regs: Regs,
    /// The registers that LLVM really has, for x86_64. Clang does not know them, but it decides with its own number of
    /// registers how it passes a parameter to LLVM.
    llvm_free_regs: Regs,
    /// The number of 8-byte slots that are used, in registers or on the stack. For mips64 and sparc64.
    slots: u64,
    /// How many of the last types of `multiple_llvm_types` have the attribute `inreg`.
    inreg_len: u32,
    has_sret: bool,
    has_err_ret_trace: bool,

    const Lowering = union(enum) {
        no_bits,
        byval,
        byref,
        byref_mut,
        abi_sized_int,
        multiple_llvm_types,
        slice,
        float_array: u8,
        i32_array: u8,
        i64_array: u8,
    };

    pub fn next(it: *ParamTypeIterator) Allocator.Error!?Lowering {
        if (it.zig_index >= it.param_types.len) return null;
        const ty = it.param_types[it.zig_index];
        it.byval_attr = null;
        it.inreg_len = 0;
        return nextInner(it, Type.fromInterned(ty));
    }

    /// `airCall` uses this instead of `next` so that it can take into account variadic functions.
    fn nextCall(it: *ParamTypeIterator, arg_types: []const InternPool.Index) Allocator.Error!?Lowering {
        it.byval_attr = null;
        it.inreg_len = 0;
        if (it.zig_index >= it.param_types.len) {
            if (it.zig_index >= arg_types.len) {
                return null;
            } else {
                it.is_variadic = true;
                return nextInner(it, .fromInterned(arg_types[it.zig_index]));
            }
        } else {
            return nextInner(it, .fromInterned(it.param_types[it.zig_index]));
        }
    }

    fn nextInner(it: *ParamTypeIterator, ty: Type) Allocator.Error!?Lowering {
        const zcu = it.object.zcu;
        ty.assertHasLayout(zcu);
        if (!ty.hasRuntimeBits(zcu)) {
            it.zig_index += 1;
            return .no_bits;
        }
        switch (it.cc) {
            .@"inline" => unreachable,
            .auto => {
                it.zig_index += 1;
                it.llvm_index += 1;

                // Match the c calling convention in some cases to avoid llvm bugs.
                const target = zcu.getTarget();
                if (target.cpu.arch == .x86_64 and ty.isVector(zcu) and ty.childType(zcu).toIntern() == .bool_type) return switch (ty.vectorLen(zcu)) {
                    0 => .no_bits,
                    1...32 => .abi_sized_int,
                    33...64 => {
                        it.types_buffer[0..1].* = .{.double};
                        it.offsets_buffer[0..2].* = .{ 0, 8 };
                        it.types_len = 1;
                        return .multiple_llvm_types;
                    },
                    else => .byval,
                };

                if (isHexagonBitVector(ty, zcu)) return if (ty.abiSize(zcu) <= 8) .abi_sized_int else .byref;

                if (ty.isSlice(zcu) or
                    (ty.zigTypeTag(zcu) == .optional and ty.optionalChild(zcu).isSlice(zcu) and !ty.ptrAllowsZero(zcu)))
                {
                    it.llvm_index += 1;
                    return .slice;
                }
                if (isByRef(ty, zcu)) return .byref;
                return .byval;
            },
            .async => {
                @panic("TODO implement async function lowering in the LLVM backend");
            },
            .aarch64_aapcs, .aarch64_aapcs_darwin, .aarch64_aapcs_win => {
                it.zig_index += 1;
                it.llvm_index += 1;
                if (try it.armVector(ty)) |lowering| return lowering;
                // On Windows, all parameters of a variadic function are passed in registers for integers.
                switch (if (it.cc == .aarch64_aapcs_win and it.is_var_args)
                    aarch64_c_abi.classifyTypeForIntRegisters(ty, zcu)
                else
                    aarch64_c_abi.classifyType(ty, zcu)) {
                    .memory => return .byref_mut,
                    .float_array => |len| return .{ .float_array = len },
                    .byval => return .byval,
                    .integer => {
                        it.types_buffer[0..1].* = .{.i64};
                        it.offsets_buffer[0..2].* = .{ 0, 8 };
                        it.types_len = 1;
                        return .multiple_llvm_types;
                    },
                    .double_integer => {
                        if (it.cc == .aarch64_aapcs_win and it.is_variadic and ty.abiAlignment(zcu).compare(.lte, .@"8")) {
                            // Unlike a register pair, this can be half in a register and half in memory. The ABI
                            // of Windows says so, and `va_arg` of clang expects it, but calls of clang don't do it.
                            it.types_buffer[0..2].* = .{ .i64, .i64 };
                            it.offsets_buffer[0..3].* = .{ 0, 8, 16 };
                            it.types_len = 2;
                            it.llvm_index += 1;
                            return .multiple_llvm_types;
                        }
                        return try it.registerPair(ty, 64);
                    },
                }
            },
            .arm_aapcs, .arm_aapcs_vfp => {
                it.zig_index += 1;
                it.llvm_index += 1;
                if (try it.armVector(ty)) |lowering| return lowering;
                if (it.cc == .arm_aapcs_vfp and !it.is_var_args) if (arm_c_abi.floatCount(ty, zcu)) |len| return .{ .float_array = len };
                switch (arm_c_abi.classifyType(ty, zcu, .arg)) {
                    .memory => {
                        it.byval_attr = .{};
                        return .byref;
                    },
                    .byval => return .byval,
                    .i32_array => |size| return .{ .i32_array = size },
                    .i64_array => |size| return .{ .i64_array = size },
                }
            },
            .hexagon_sysv, .hexagon_sysv_hvx => {
                it.zig_index += 1;
                it.llvm_index += 1;
                const size = ty.abiSize(zcu);
                if (!isAggregate(ty, zcu)) {
                    if (size <= 8) _ = it.takeHexagonRegisters(size);
                    return .byval;
                }
                // For variadic arguments, `va_arg` of clang always expects this, but its calls only do it if there are registers.
                const is_variadic = it.is_variadic and zcu.getTarget().abi.isMusl();
                if (size <= 8 and (it.takeHexagonRegisters(size) or is_variadic or size <= ty.abiAlignment(zcu).toByteUnits().?)) {
                    return .abi_sized_int;
                }
                it.byval_attr = .{};
                return .byref;
            },
            .loongarch32_ilp32, .loongarch64_lp64 => {
                const float_register_bits = if (it.is_variadic) 0 else loongarch_c_abi.floatRegisterBits(zcu.getTarget());
                var class = loongarch_c_abi.classifyType(ty, zcu);
                if (class == .members) {
                    if (!it.is_variadic) if (try it.floatMembers(ty, float_register_bits)) |lowering| return lowering;
                    class = loongarch_c_abi.classifyTypeForGars(ty, zcu);
                }
                it.takeRegisters(ty, float_register_bits);
                it.zig_index += 1;
                if (class == .ignored) return .no_bits;
                it.llvm_index += 1;
                switch (class) {
                    .ignored, .members => unreachable,
                    .gar, .far => return .byval,
                    .memory_gar => {
                        const int_ty: Builder.Type, const size: u64 = if (it.cc == .loongarch32_ilp32) .{ .i32, 4 } else .{ .i64, 8 };
                        it.types_buffer[0..1].* = .{int_ty};
                        it.offsets_buffer[0..2].* = .{ 0, size };
                        it.types_len = 1;
                        return .multiple_llvm_types;
                    },
                    .memory_gar_pair => return try it.registerPair(ty, zcu.getTarget().ptrBitWidth()),
                    .address => return .byref_mut,
                }
            },
            .mips_o32 => {
                it.zig_index += 1;
                it.llvm_index += 1;
                if (isAggregate(ty, zcu) or ty.isVector(zcu)) return it.byvalWithMaxAlignment(ty, .@"8");
                switch (mips_c_abi.classifyType(ty, zcu, .arg)) {
                    .memory => {
                        it.byval_attr = .{};
                        return .byref;
                    },
                    .byval => return .byval,
                    .i32_array => |size| return .{ .i32_array = size },
                }
            },
            .mips64_n64, .mips64_n32 => {
                it.zig_index += 1;
                const in_int_registers = isAggregate(ty, zcu) or ty.isVector(zcu);
                const is_f128 = ty.isRuntimeFloat() and ty.floatBits(zcu.getTarget()) == 128;
                // Clang adds a parameter that skips a slot, and LLVM does the same for `byval`. For `i128`,
                // clang only counts it.
                const is_misaligned = it.slots % 2 != 0 and ty.abiAlignment(zcu).compare(.gte, .@"16");
                const skips_slot = is_misaligned and (in_int_registers or is_f128);
                it.slots += @divCeil(ty.abiSize(zcu), 8) + @intFromBool(is_misaligned);
                if (in_int_registers) {
                    if (try it.mips64Doubles(ty, skips_slot)) |lowering| return lowering;
                    it.llvm_index += 1;
                    return it.byvalWithMaxAlignment(ty, .@"16");
                }
                if (skips_slot) {
                    it.types_buffer[0..2].* = .{ .i64, .fp128 };
                    it.offsets_buffer[0..3].* = .{ 0, 0, 16 };
                    it.types_len = 2;
                    it.llvm_index += 2;
                    return .multiple_llvm_types;
                }
                it.llvm_index += 1;
                return .byval;
            },
            .powerpc64_elf, .powerpc64_elf_v2 => |_, abi| {
                it.zig_index += 1;
                it.llvm_index += 1;
                if (ty.isVector(zcu)) return switch (ty.abiSize(zcu)) {
                    1...15 => .abi_sized_int,
                    16 => .byval,
                    else => .byref,
                };
                if (abi == .powerpc64_elf) return .byval; // TODO
                if (try powerpc64FloatArray(it.object, ty)) |array_ty| {
                    it.types_buffer[0..1].* = .{array_ty};
                    it.offsets_buffer[0..2].* = .{ 0, ty.abiSize(zcu) };
                    it.types_len = 1;
                    return .multiple_llvm_types;
                }
                if (isAggregate(ty, zcu) and ty.abiAlignment(zcu).compare(.gte, .@"16") and ty.abiSize(zcu) <= 64) {
                    // Like `i64_array`, but LLVM aligns the first register.
                    it.types_buffer[0..1].* = .{try it.object.builder.arrayType(@divExact(ty.abiSize(zcu), 16), .i128)};
                    it.offsets_buffer[0..2].* = .{ 0, ty.abiSize(zcu) };
                    it.types_len = 1;
                    return .multiple_llvm_types;
                }
                if (isByRef(ty, zcu)) return switch (ty.abiSize(zcu)) {
                    1...8 => .abi_sized_int,
                    9...64 => |abi_size| .{ .i64_array = @intCast(@divCeil(abi_size, 8)) },
                    else => {
                        if (isAggregate(ty, zcu)) it.byval_attr = .{};
                        return .byref;
                    },
                };
                return .byval; // TODO
            },
            .powerpc_sysv, .powerpc_sysv_altivec => {
                it.zig_index += 1;
                it.llvm_index += 1;
                if (!isAggregate(ty, zcu)) return .byval;
                it.byval_attr = .{};
                return .byref;
            },
            .riscv64_lp64, .riscv32_ilp32 => {
                const float_register_bits = if (it.is_variadic) 0 else riscv_c_abi.floatRegisterBits(zcu.getTarget());
                var class = riscv_c_abi.classifyType(ty, zcu);
                if (class == .fields) {
                    if (!it.is_variadic) if (try it.floatMembers(ty, float_register_bits)) |lowering| return lowering;
                    class = riscv_c_abi.classifyTypeForIntRegisters(ty, zcu);
                }
                it.takeRegisters(ty, float_register_bits);
                it.zig_index += 1;
                it.llvm_index += 1;
                switch (class) {
                    .memory => return .byref_mut,
                    .byval => return .byval,
                    .integer => return .abi_sized_int,
                    .double_integer => return try it.registerPair(ty, zcu.getTarget().ptrBitWidth()),
                    .fields => unreachable,
                }
            },
            .s390x_sysv, .s390x_sysv_vx => {
                it.zig_index += 1;
                switch (s390x_c_abi.classifyType(ty, .arg, zcu)) {
                    .none => return .no_bits,
                    .double_or_float, .vector, .simple => {
                        it.llvm_index += 1;
                        if (isAggregate(ty, zcu)) {
                            // If there is padding after a float, it is passed as a larger one.
                            const size = ty.abiSize(zcu);
                            it.types_buffer[0..1].* = .{switch (size) {
                                2 => .half,
                                4 => .float,
                                8 => .double,
                                else => unreachable,
                            }};
                            it.offsets_buffer[0..2].* = .{ 0, size };
                            it.types_len = 1;
                            return .multiple_llvm_types;
                        }
                        return .byval;
                    },
                    .simple_aggregate => {
                        it.llvm_index += 1;
                        return .abi_sized_int;
                    },
                    .pointer => {
                        it.llvm_index += 1;
                        return .byref_mut;
                    },
                }
            },
            .sparc64_sysv => {
                it.zig_index += 1;
                const size = ty.abiSize(zcu);
                if (size > 16) {
                    it.slots += 1;
                    it.llvm_index += 1;
                    return .byref_mut;
                }
                if (!isAggregate(ty, zcu)) {
                    // Clang does not count the slot of an `f32`, or of a small vector.
                    it.slots += if (ty.isRuntimeFloat() or ty.isVector(zcu)) size / 8 else @divCeil(size, 8);
                    it.llvm_index += 1;
                    return .byval;
                }
                it.types_len = 0;
                if (!it.is_variadic and it.slots % 2 != 0 and ty.abiAlignment(zcu).compare(.gte, .@"16")) {
                    // This parameter skips a slot. The value doesn't matter.
                    it.types_buffer[0] = .i64;
                    it.offsets_buffer[0] = 0;
                    it.types_len = 1;
                }
                const registers: Sparc64Registers = if (it.is_variadic) .initVariadic(ty, zcu) else .init(ty, zcu);
                @memcpy(it.types_buffer[it.types_len..][0..registers.len], registers.types[0..registers.len]);
                @memcpy(it.offsets_buffer[it.types_len..][0..registers.len], registers.offsets[0..registers.len]);
                it.slots += it.types_len + registers.size / 8;
                it.types_len += registers.len;
                it.offsets_buffer[it.types_len] = registers.size;
                it.llvm_index += it.types_len;
                if (registers.has_halves) it.inreg_len = registers.len;
                return .multiple_llvm_types;
            },
            .wasm_mvp => switch (wasm_c_abi.classifyTypeForLlvm(ty, zcu)) {
                .direct => |scalar_ty| {
                    if (isScalar(zcu, ty)) {
                        it.zig_index += 1;
                        it.llvm_index += 1;
                        return .byval;
                    } else {
                        it.types_buffer[0..1].* = .{try it.object.lowerType(scalar_ty, .as_value)};
                        it.offsets_buffer[0..2].* = .{ 0, scalar_ty.abiSize(zcu) };
                        it.types_len = 1;
                        it.zig_index += 1;
                        it.llvm_index += 1;
                        return .multiple_llvm_types;
                    }
                },
                .indirect => {
                    it.zig_index += 1;
                    it.llvm_index += 1;
                    it.byval_attr = .{};
                    return .byref;
                },
            },
            .x86_stdcall => {
                it.zig_index += 1;
                it.llvm_index += 1;

                if (isScalar(zcu, ty)) {
                    return .byval;
                } else {
                    it.byval_attr = .{};
                    return .byref;
                }
            },
            .x86_sysv, .x86_win, .x86_mingw => {
                if (it.cc != .x86_win and ty.isVector(zcu) and ty.vectorLen(zcu) > 1 and
                    ty.bitSize(zcu) == 64 and !ty.childType(zcu).isRuntimeFloat())
                {
                    it.types_buffer[0..1].* = .{.i64};
                    it.offsets_buffer[0..2].* = .{ 0, 8 };
                    it.types_len = 1;
                    it.zig_index += 1;
                    it.llvm_index += 1;
                    return .multiple_llvm_types;
                }
                if (isByRef(ty, zcu)) {
                    var items_buf: [1]codegen.FlattenedItem = undefined;
                    if (codegen.flattenType(&items_buf, ty, zcu, .{
                        .allow_arrays = false,
                    })) |items| one_float: {
                        if (items.len != 1 or items[0].offset != 0) break :one_float;
                        const item_ty = items[0].type orelse break :one_float;
                        if (!item_ty.isRuntimeFloat()) break :one_float;
                        it.types_buffer[0..1].*, it.offsets_buffer[0..2].* =
                            switch (item_ty.floatBits(zcu.getTarget())) {
                                else => unreachable,
                                32 => .{ .{.float}, .{ 0, 4 } },
                                64 => .{ .{.double}, .{ 0, 8 } },
                                16, 80, 128 => break :one_float,
                            };
                        it.types_len = 1;
                        it.zig_index += 1;
                        it.llvm_index += 1;
                        return .multiple_llvm_types;
                    }
                    it.zig_index += 1;
                    it.llvm_index += 1;
                    it.byval_attr = .{ .alignment = .@"4" };
                    return .byref;
                }
                if (ty.isAbiInt(zcu)) switch (ty.intInfo(zcu).bits) {
                    else => unreachable,
                    8, 16, 32, 64 => {
                        it.zig_index += 1;
                        it.llvm_index += 1;
                        return .byval;
                    },
                    128 => {
                        it.types_buffer[0..2].* = .{ .i64, .i64 };
                        it.offsets_buffer[0..3].* = .{ 0, 8, 16 };
                        it.types_len = 2;
                        it.zig_index += 1;
                        it.llvm_index += 2;
                        return .multiple_llvm_types;
                    },
                };
                it.zig_index += 1;
                it.llvm_index += 1;
                return .byval;
            },
            .x86_64_sysv, .x86_64_x32 => return try it.next_x86_64_sysv(ty),
            .x86_64_win => return it.next_x86_64_win(ty),
            // TODO investigate other callconvs
            else => {
                it.zig_index += 1;
                it.llvm_index += 1;
                return .byval;
            },
        }
    }

    /// On ARM and AArch64, clang only passes some vectors directly.
    fn armVector(it: *ParamTypeIterator, ty: Type) Allocator.Error!?Lowering {
        const zcu = it.object.zcu;
        if (!ty.isVector(zcu)) return null;
        const len = ty.vectorLen(zcu);
        const is_arm = it.cc == .arm_aapcs or it.cc == .arm_aapcs_vfp;
        // Android keeps the rules of an old version of clang.
        if (is_arm and zcu.getTarget().abi.isAndroid() and (std.math.isPowerOfTwo(len) or len == 3) and
            ty.childType(zcu).toIntern() != .f16_type) return .byval;
        const size = ty.abiSize(zcu);
        const cast_ty: Builder.Type = intTypeOfSmallVector(it.cc, ty, zcu) orelse cast_ty: {
            if (isLegalArmVector(ty, zcu)) return if (is_arm) .byval else null;
            if (size > 16) return .byref;
            break :cast_ty try it.object.builder.vectorType(.normal, @intCast(@divExact(size, 4)), .i32);
        };
        it.types_buffer[0..1].* = .{cast_ty};
        it.offsets_buffer[0..2].* = .{ 0, @max(size, 4) };
        it.types_len = 1;
        return .multiple_llvm_types;
    }

    fn byvalWithMaxAlignment(it: *ParamTypeIterator, ty: Type, max: InternPool.Alignment) Lowering {
        it.byval_attr = .{ .alignment = if (ty.abiAlignment(it.object.zcu).compareStrict(.gt, max)) max else .none };
        return .byref;
    }

    /// Members of a struct that are an `f64` are passed in registers for floats, and everything else in
    /// registers for integers.
    fn mips64Doubles(it: *ParamTypeIterator, ty: Type, skips_slot: bool) Allocator.Error!?Lowering {
        const zcu = it.object.zcu;
        if (!isAggregate(ty, zcu) or ty.zigTypeTag(zcu) != .@"struct") return null;
        // Only the first 8 slots can be registers.
        var is_double: [8]bool = @splat(false);
        for (0..ty.structFieldCount(zcu)) |field_index| {
            if (ty.fieldType(field_index, zcu).toIntern() != .f64_type) continue;
            const offset = ty.structFieldOffset(field_index, zcu);
            if (offset < 64 and offset % 8 == 0) is_double[@intCast(offset / 8)] = true;
        }
        if (std.mem.findScalar(bool, &is_double, true) == null) return null;

        const slots = @divCeil(ty.abiSize(zcu), 8);
        var slot: u64 = 0;
        it.types_len = 0;
        if (skips_slot) {
            // The value doesn't matter.
            it.types_buffer[0] = .i64;
            it.offsets_buffer[0] = 0;
            it.types_len = 1;
        }
        while (slot < slots) : (it.types_len += 1) {
            const start = slot;
            const double = start < 8 and is_double[@intCast(start)];
            while (slot < slots and double == (slot < 8 and is_double[@intCast(slot)])) slot += 1;
            it.types_buffer[it.types_len] = try it.object.builder.arrayType(slot - start, if (double) .double else .i64);
            it.offsets_buffer[it.types_len] = start * 8;
        }
        it.offsets_buffer[it.types_len] = slots * 8;
        it.llvm_index += it.types_len;
        return .multiple_llvm_types;
    }

    /// Like clang, which passes a small struct as an integer, if there are registers for it.
    fn takeHexagonRegisters(it: *ParamTypeIterator, size: u64) bool {
        const gpr = &it.free_regs.gpr;
        if (size > 4) gpr.* &= ~@as(u8, 1); // The first one has an even number.
        return it.free_regs.tryTake(.{ .gpr = if (size > 4) 2 else 1 });
    }

    /// Counts the registers of everything that `floatMembers` doesn't handle, for RISC-V and LoongArch.
    fn takeRegisters(it: *ParamTypeIterator, ty: Type, float_register_bits: u16) void {
        const zcu = it.object.zcu;
        const target = zcu.getTarget();
        if (ty.isRuntimeFloat() and ty.floatBits(target) <= float_register_bits and it.free_regs.tryTake(.{ .fpr = 1 })) return;
        const register_size = @divExact(target.ptrBitWidth(), 8);
        const size = ty.abiSize(zcu);
        it.free_regs.gpr -|= if (size > register_size and size <= 2 * register_size) 2 else 1;
    }

    /// The members of a struct in up to two registers, see `codegen.floatMembers`. This returns `null` if
    /// there are not enough registers.
    fn floatMembers(it: *ParamTypeIterator, ty: Type, float_register_bits: u16) Allocator.Error!?Lowering {
        const zcu = it.object.zcu;
        var buf: [2]codegen.FlattenedItem = undefined;
        const members = codegen.floatMembers(&buf, ty, zcu, float_register_bits).?;
        var regs: Regs = .{};
        for (members) |member| if (member.type.?.isRuntimeFloat()) {
            regs.fpr += 1;
        } else {
            regs.gpr += 1;
        };
        if (!it.free_regs.tryTake(regs)) return null;
        for (members, it.types_buffer[0..members.len], it.offsets_buffer[0..members.len]) |member, *llvm_ty, *offset| {
            llvm_ty.* = try it.object.lowerType(member.type.?, .as_value);
            offset.* = member.offset;
        }
        it.offsets_buffer[members.len] = ty.abiSize(zcu);
        it.types_len = @intCast(members.len);
        it.zig_index += 1;
        it.llvm_index += it.types_len;
        return .multiple_llvm_types;
    }

    /// Two registers for integers. The first one has an even number, if `ty` has their alignment.
    fn registerPair(it: *ParamTypeIterator, ty: Type, register_bits: u16) Allocator.Error!Lowering {
        if (ty.abiAlignment(it.object.zcu).toByteUnits().? * 8 <= register_bits) {
            return if (register_bits == 64) .{ .i64_array = 2 } else .{ .i32_array = 2 };
        }
        it.types_buffer[0..1].* = .{try it.object.builder.intType(2 * register_bits)};
        it.offsets_buffer[0..2].* = .{ 0, @divExact(2 * register_bits, 8) };
        it.types_len = 1;
        return .multiple_llvm_types;
    }

    fn next_x86_64_win(it: *ParamTypeIterator, ty: Type) Lowering {
        const zcu = it.object.zcu;
        // Like clang, which lets LLVM decide how a vector is passed. This is a pointer for most of them, to
        // memory that is larger and has more alignment than small vectors have in Zig.
        if (ty.isVector(zcu) and !isByRef(ty, zcu)) {
            it.zig_index += 1;
            it.llvm_index += 1;
            return .byval;
        }
        switch (x86_64_abi.classifyWindows(ty, zcu, zcu.getTarget(), .arg)) {
            .integer => {
                if (isScalar(zcu, ty)) {
                    it.zig_index += 1;
                    it.llvm_index += 1;
                    return .byval;
                } else {
                    it.zig_index += 1;
                    it.llvm_index += 1;
                    return .abi_sized_int;
                }
            },
            .sse,
            .bool_vector_mask,
            .integer_per_element,
            .sse_per_element,
            .sse_sse_x87_per_qword,
            .sse_per_xword,
            .sse_per_yword,
            .sse_per_zword,
            => {
                it.zig_index += 1;
                it.llvm_index += 1;
                return .byval;
            },
            .sseup, .x87, .x87up, .none, .float, .float_combine => unreachable,
            .memory => {
                it.zig_index += 1;
                it.llvm_index += 1;
                return .byref_mut;
            },
            .win_i128 => {
                it.zig_index += 1;
                it.llvm_index += 1;
                return .byref;
            },
        }
    }

    fn next_x86_64_sysv(it: *ParamTypeIterator, ty: Type) Allocator.Error!Lowering {
        const o = it.object;
        const zcu = o.zcu;
        const target = zcu.getTarget();
        const is_vector = ty.isVector(zcu);

        var used_regs: ParamTypeIterator.Regs = .{ .gpr = 0, .fpr = 0 };
        const soft_float_registers = try X86_64SoftFloatRegisters.init(o, ty, .arg);
        const classes = if (soft_float_registers != null)
            (if (soft_float_registers.?.len > 0) x86_64_abi.Class.zero_bit else x86_64_abi.Class.stack)
        else if (it.is_variadic and is_vector and ty.abiSize(zcu) > 16)
            x86_64_abi.Class.stack
        else
            x86_64_abi.classifySystemV(ty, zcu, target, .arg);
        const classes_len = std.mem.findScalar(x86_64_abi.Class, classes[0..], .none) orelse classes.len;
        const is_direct_x87_vector = !it.is_variadic and isDirectX87Vector(ty, zcu);
        const early_lowering: ?Lowering = if (is_direct_x87_vector or (soft_float_registers != null and !isByRef(ty, zcu)))
            .byval
        else for (classes[0..classes_len], 0..) |class, index| switch (class) {
            .integer => {
                it.types_buffer[used_regs.total()] = try o.builder.intType(@min(8 * ty.abiSize(zcu) - 64 * index, 64));
                it.offsets_buffer[used_regs.total()] = 8 * index;
                used_regs.gpr += 1;
            },
            .sse => {
                it.types_buffer[used_regs.total()] = .double;
                it.offsets_buffer[used_regs.total()] = 8 * index;
                used_regs.fpr += 1;
            },
            .sseup => {
                if (it.types_buffer[used_regs.total() - 1] == .double) {
                    if (is_vector) {
                        // Each element of a vector of `f128` is in a register of its own. In a variadic function, other
                        // vectors of more than 16 bytes are on the stack.
                        used_regs.fpr = if (it.is_var_args and classes[2] == .sseup)
                            0
                        else
                            @intCast(std.mem.countScalar(x86_64_abi.Class, &classes, .sse));
                        break .byval;
                    }
                    it.types_buffer[used_regs.total() - 1] = .fp128;
                } else {
                    it.types_buffer[used_regs.total()] = .double;
                    it.offsets_buffer[used_regs.total()] = 8 * index;
                    used_regs.fpr += 1;
                }
            },
            .float => {
                it.types_buffer[used_regs.total()] = .float;
                it.offsets_buffer[used_regs.total()] = 8 * index;
                used_regs.fpr += 1;
            },
            .float_combine => {
                it.types_buffer[used_regs.total()] = try it.object.builder.vectorType(.normal, 2, .float);
                it.offsets_buffer[used_regs.total()] = 8 * index;
                used_regs.fpr += 1;
            },
            .x87 => break .byref,
            .memory => {
                // Per x86_64 SysV ABI §3.5.7, arguments of type `va_list` are passed by invisible reference:
                // a pointer in a register, *not* the MEMORY classification which would spill to the caller's
                // stack via LLVM's `byval` attribute. Using `byval` here is an ABI mismatch that causes C
                // callers (which pass a plain pointer in a register) to crash the Zig callee.
                // See https://github.com/ctaggart/zig/issues/243.
                if (zcu.std_lang_decl_values.get(.VaList) == ty.toIntern() or
                    if (zcu.typeToStruct(ty)) |s| std.mem.eql(u8, s.fqn.toSlice(&zcu.intern_pool), "std.lang.VaListX86_64") else false)
                {
                    used_regs.gpr += 1;
                    break .byref_mut;
                }
                break .byref;
            },
            .integer_per_element => {
                used_regs.gpr += @intCast(@min(ty.vectorLen(zcu), it.llvm_free_regs.gpr));
                break .byval;
            },
            .none,
            .x87up,
            // Only produced by `classifyWindows`; see `next_x86_64_win`.
            .win_i128,
            .bool_vector_mask,
            .sse_per_element,
            // Only produced for `ctx == .ret`; this classifies with `.arg`.
            .sse_sse_x87_per_qword,
            .sse_per_xword,
            .sse_per_yword,
            .sse_per_zword,
            => unreachable,
        } else null;

        var len: u32 = used_regs.total();
        if (soft_float_registers) |registers| if (registers.len > 0) {
            used_regs = registers.used;
            len = registers.len;
            it.types_buffer[0..registers.types.len].* = registers.types;
            it.offsets_buffer[0..registers.offsets.len].* = registers.offsets;
        };
        const is_int128 = used_regs.gpr == 2 and x86_64_abi.isInt128SystemV(ty, zcu);
        if (is_int128) {
            it.types_buffer[0] = .i128;
            len = 1;
        }
        it.offsets_buffer[len] = if (soft_float_registers == null) 8 * classes_len else ty.abiSize(zcu);

        // Clang counts one vector register for a vector that is not larger than the registers of the CPU, even if LLVM
        // passes the elements on the stack or in other registers.
        const clang_regs: Regs = if (!is_vector or classes[0] == .integer) used_regs else .{
            .fpr = @intFromBool(is_direct_x87_vector or switch (classes[0]) {
                .memory => false,
                .x87 => ty.vectorLen(zcu) == 1,
                else => true,
            }),
        };
        // `va_arg` only finds an argument that is completely in registers or completely on the stack.
        // With soft float, `airCVaArgX86_64SysV` only looks at the number of floats if there are any.
        const is_soft_float = target.cpu.has(.x86, .soft_float);
        const fits = if (it.is_variadic)
            (it.llvm_free_regs.gpr >= used_regs.gpr or (is_soft_float and used_regs.fpr > 0)) and
                it.llvm_free_regs.fpr >= used_regs.fpr
        else
            it.free_regs.tryTake(clang_regs);

        // If these don't fit, clang passes them in memory.
        const is_indirect = if (is_vector)
            x86_64_abi.isIndirectVectorSystemV(ty, zcu, target)
        else
            early_lowering == null and (isByRef(ty, zcu) or len > 1) and !ty.isRuntimeFloat();
        var lowering: Lowering = if (!fits and is_indirect)
            .byref
        else if (early_lowering) |early|
            early
        else if (len > 1 or isByRef(ty, zcu))
            .multiple_llvm_types
        else single: {
            const reg_ty = it.types_buffer[0];
            const llvm_ty = try o.lowerAbiType(ty, it.cc, .param);
            break :single if (reg_ty == llvm_ty or (reg_ty == .i64 and llvm_ty.isPointer(&o.builder)))
                .byval
            else
                .multiple_llvm_types;
        };
        if (lowering == .byref and !it.is_variadic and it.free_regs.gpr == 0 and ty.abiSize(zcu) <= 8) {
            // Without a free register, clang makes an integer of it. LLVM can still have one, if it was not enough for
            // a 128-bit integer.
            it.types_buffer[0] = try o.builder.intType(@intCast(8 * ty.abiSize(zcu)));
            it.offsets_buffer[0..2].* = .{ 0, ty.abiSize(zcu) };
            used_regs = .{ .gpr = 1 };
            len = 1;
            lowering = .multiple_llvm_types;
        }
        it.types_len = len;

        if (lowering != .byref and (!is_int128 or it.llvm_free_regs.gpr >= 2)) {
            // With soft float, LLVM uses one register for integers for each part and for each element of a vector.
            it.llvm_free_regs.gpr -|= if (!is_soft_float or is_int128)
                used_regs.gpr
            else if (is_vector and lowering == .byval)
                @intCast(@min(ty.vectorLen(zcu) * @divCeil(ty.childType(zcu).abiSize(zcu), 8), 6))
            else
                @intCast(len);
            it.llvm_free_regs.fpr -|= used_regs.fpr;
        }

        it.zig_index += 1;
        it.llvm_index += if (lowering == .multiple_llvm_types) len else 1;

        if (lowering == .byref) it.byval_attr = .{};

        return lowering;
    }

    pub fn sretIndex(it: ParamTypeIterator) ?u32 {
        return if (it.has_sret) 0 else null;
    }

    pub fn errorReturnTraceIndex(it: ParamTypeIterator) ?u32 {
        return if (it.has_err_ret_trace)
            if (it.sretIndex() != null) 1 else 0
        else
            null;
    }
};
pub fn iterateParamTypes(
    object: *Object,
    cc: std.lang.CallingConvention,
    is_var_args: bool,
    param_types: []const InternPool.Index,
    ret_ty: Type,
    ret_strat: FnReturnStrat,
) ParamTypeIterator {
    const has_sret = ret_strat == .sret;
    const has_err_ret_trace = cc == .auto and object.zcu.comp.config.any_error_tracing;
    // This includes a pointer that LLVM adds itself. It never does that for `mem_cast`.
    const has_result_pointer = has_sret or (ret_strat == .by_val and llvmAddsResultPointer(object.zcu, cc, ret_ty));

    return .{
        .object = object,
        .cc = cc,
        .is_var_args = is_var_args,
        .param_types = param_types,
        .zig_index = 0,
        .llvm_index = @as(u32, @intFromBool(has_sret)) + @intFromBool(has_err_ret_trace),
        .types_len = undefined,
        .types_buffer = undefined,
        .offsets_buffer = undefined,
        .byval_attr = null,
        .is_variadic = false,
        .slots = @intFromBool(has_sret),
        .inreg_len = 0,
        .free_regs = switch (cc) {
            .x86_64_sysv, .x86_64_x32 => .{
                // For clang, a vector always fits in registers. If not, LLVM adds the pointer later.
                .gpr = 6 - @as(u8, @intFromBool(has_sret and !ret_ty.isVector(object.zcu))),
                .fpr = 8,
            },
            .riscv64_lp64, .riscv32_ilp32, .loongarch32_ilp32, .loongarch64_lp64 => .{
                .gpr = 8 - @as(u8, @intFromBool(has_result_pointer)),
                .fpr = 8,
            },
            .hexagon_sysv, .hexagon_sysv_hvx => .{ .gpr = 6 },
            else => undefined,
        },
        .llvm_free_regs = .{ .gpr = 6 - @as(u8, @intFromBool(has_result_pointer)), .fpr = 8 },
        .has_sret = has_sret,
        .has_err_ret_trace = has_err_ret_trace,
    };
}

pub const FnReturnStrat = union(enum) {
    /// The function return type is OPV (zero-bit), so the LLVM function return type is `void`.
    void,
    /// An sret parameter is used. The LLVM function return type is `void`.
    sret,
    /// The function's return type directly corresponds to the LLVM function return type.
    ///
    /// The return type is by-val, i.e. `isByRef` returns `false`.
    by_val,
    /// The LLVM function returns the given `Builder.Type` by reinterpreting memory containing the
    /// actual return value. The actual return type may be by-val or by-ref.
    mem_cast: Builder.Type,

    fn forceByVal(o: *Object, ret_ty: Type) Allocator.Error!FnReturnStrat {
        if (!isByRef(ret_ty, o.zcu)) return .by_val;
        return .{ .mem_cast = try o.lowerType(ret_ty, .in_memory) };
    }
};
/// In order to support the C calling convention, some return types need to be lowered
/// completely differently in the function prototype to honor the C ABI, and then
/// be effectively bitcasted to the actual return type.
pub fn fnReturnStrat(o: *Object, cc: std.lang.CallingConvention, is_var_args: bool, ret_ty: Type) Allocator.Error!FnReturnStrat {
    const zcu = o.zcu;
    var strat = try fnReturnStratForAbi(o, cc, is_var_args, ret_ty);
    if (strat != .by_val) return strat;
    if (cc == .auto and isHexagonBitVector(ret_ty, zcu)) {
        const size = ret_ty.abiSize(zcu);
        return if (size > 8) .sret else .{ .mem_cast = try o.builder.intType(@intCast(size * 8)) };
    }
    // LLVM would use memory by itself, in the same way. But then it can't do tail calls, because it does not
    // know that the caller and the callee have the same pointer to that memory.
    if (!fitsInReturnRegisters(zcu, cc, ret_ty) and !llvmAddsResultPointer(zcu, cc, ret_ty)) strat = .sret;
    // If a vector does not fit in registers, LLVM returns it through memory, with the bugs that we avoid
    // in `load` and `store`. This only goes wrong if the length is not a power of two, and not for elements
    // of 1, 2 and 4 bits. Of these vectors, C only has the ones of `bool`.
    const ints = try vectorAccessInts(o, ret_ty) orelse return strat;
    if (std.math.isPowerOfTwo(ret_ty.vectorLen(zcu)) or std.math.isPowerOfTwo(ret_ty.childType(zcu).bitSize(zcu))) return strat;
    const max_size: u64 = switch (zcu.getTarget().cpu.arch) {
        .x86, .riscv32, .riscv32be => 8,
        else => 16,
    };
    return if (ret_ty.abiSize(zcu) > max_size) .sret else .{ .mem_cast = ints.memory };
}

/// Clang always leaves it to LLVM to return such a value in memory. With LTO, LLVM sees C functions and their
/// callers in Zig together. If only the caller had a parameter for the pointer to the result, LLVM would adapt
/// the call to the callee, and pass this pointer as the first argument.
fn llvmAddsResultPointer(zcu: *Zcu, cc: std.lang.CallingConvention, ret_ty: Type) bool {
    return cc != .auto and zcu.comp.config.lto != .none and !fitsInReturnRegisters(zcu, cc, ret_ty);
}

/// Returns whether LLVM returns a value in registers if the return type of the function is the type of the
/// value. For C functions, returns true if that is not known, because then only LLVM can do it like C.
fn fitsInReturnRegisters(zcu: *Zcu, cc: std.lang.CallingConvention, ty: Type) bool {
    switch (zcu.getTarget().cpu.arch) {
        .x86, .x86_64, .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb, .riscv32, .riscv32be, .riscv64, .riscv64be => {},
        else => return true,
    }
    switch (cc) {
        .auto,
        .x86_64_sysv,
        .x86_64_x32,
        .x86_64_win,
        .x86_sysv,
        .x86_win,
        .x86_mingw,
        .x86_stdcall,
        .x86_fastcall,
        .x86_thiscall,
        .aarch64_aapcs,
        .aarch64_aapcs_darwin,
        .aarch64_aapcs_win,
        .arm_aapcs,
        .arm_aapcs_vfp,
        .riscv32_ilp32,
        .riscv64_lp64,
        => {},
        else => return true,
    }
    if (!ty.isVector(zcu)) {
        if (!ty.isRuntimeFloat() and !ty.isAbiInt(zcu)) return true;
        if (ty.bitSize(zcu) <= 64) return true;
    }
    // Each function has the CPU features of its module, so this can depend on the module. But the caller and
    // the callee have to agree.
    for (zcu.module_roots.keys()) |mod| {
        const fits = fitsInReturnRegistersOfTarget(zcu, &mod.resolved_target.result, cc, ty);
        if (fits != (cc == .auto)) return fits;
    }
    return cc == .auto;
}

fn fitsInReturnRegistersOfTarget(zcu: *Zcu, target: *const std.Target, cc: std.lang.CallingConvention, ty: Type) bool {
    const is_vector = ty.isVector(zcu);
    const len: u64 = if (is_vector) ty.vectorLen(zcu) else 1;
    const elem_ty = ty.scalarType(zcu);
    const is_float = elem_ty.isRuntimeFloat();
    const elem_bits: u64 = if (is_float)
        elem_ty.floatBits(target)
    else if (elem_ty.isAbiInt(zcu))
        elem_ty.intInfo(zcu).bits
    else if (elem_ty.toIntern() == .bool_type)
        1
    else
        target.ptrBitWidth();

    switch (target.cpu.arch) {
        .x86 => return fitsInReturnRegistersOfX86(target, cc, is_vector, len, elem_bits, is_float),
        .arm, .armeb, .thumb, .thumbeb => return fitsInReturnRegistersOfArm(target, cc, is_vector, len, elem_bits, is_float),
        .riscv32, .riscv32be, .riscv64, .riscv64be => return fitsInReturnRegistersOfRiscv(target, is_vector, len, elem_bits, is_float),
        else => {},
    }

    const is_x86 = target.cpu.arch == .x86_64;
    const int_regs: u64 = if (is_x86) 3 else 8;
    if (elem_bits > 64 and !is_float) {
        const elem_regs = @divCeil(elem_bits, 64);
        return len * (if (is_vector) std.math.ceilPowerOfTwoAssert(u64, elem_regs) else elem_regs) <= int_regs;
    }

    // With soft float, floats use the registers for integers.
    const is_soft_float = is_x86 and target.cpu.has(.x86, .soft_float);
    const has_vectors = if (is_x86) target.cpu.has(.x86, .sse2) and !is_soft_float else target.cpu.has(.aarch64, .neon);
    const has_x87 = is_x86 and target.cpu.has(.x86, .x87) and !is_soft_float;
    // Without SSE2 or x87, floats have fewer or other registers. For C, only LLVM knows them.
    if (is_x86 and is_float and cc != .auto and !is_soft_float and !(has_vectors and has_x87)) return true;
    if (!has_vectors) return len * @divCeil(elem_bits, 64) <= int_regs;
    if (elem_bits > 64) return len <= @as(u64, switch (elem_bits) {
        80 => if (!has_x87 or target.os.tag == .windows or target.os.tag == .uefi) 0 else 2,
        else => if (is_x86) 2 else 8,
    });

    if (if (is_x86)
        fitsInVectorRegistersOfX86(target, len, elem_bits)
    else
        fitsInVectorRegisters(len, elem_bits, 16, 8, true)) return true;
    // One register for each element.
    if (is_float) return len <= @as(u64, if (!is_x86) 8 else if (!has_x87) 2 else if (cc == .auto) 5 else 4);
    return len <= int_regs;
}

fn fitsInVectorRegistersOfX86(target: *const std.Target, len: u64, elem_bits: u64) bool {
    // LLVM has a type `v64i4`, and splits it instead of making the elements larger.
    if (elem_bits == 4 and len == 64) return false;
    const vector_size: u64 = if (target.cpu.has(.x86, .avx512f) and (elem_bits > 1 or target.cpu.has(.x86, .avx512bw)))
        64
    else if (target.cpu.has(.x86, .avx))
        32
    else
        16;
    return fitsInVectorRegisters(len, elem_bits, vector_size, 4, false);
}

/// Whether LLVM returns a vector in up to `vector_regs` registers of `vector_size` bytes.
fn fitsInVectorRegisters(len: u64, elem_bits: u64, vector_size: u64, vector_regs: u64, has_small_regs: bool) bool {
    const elem_size = std.math.ceilPowerOfTwoAssert(u64, @max(elem_bits, 8)) / 8;
    const has_elem = elem_bits == elem_size * 8;
    const full_size = std.math.ceilPowerOfTwoAssert(u64, len) * elem_size;
    // One vector register. For this, LLVM can add elements or make them larger, but not both.
    const can_add_elems = has_elem and (has_small_regs or len * elem_size > 8);
    if (full_size <= vector_size and (std.math.isPowerOfTwo(len) or can_add_elems)) return true;
    // More vector registers.
    return std.math.isPowerOfTwo(len) and has_elem and full_size <= vector_regs * vector_size;
}

/// The registers for integers that a value needs without other registers. All elements have the same number.
fn returnRegisterCount(is_vector: bool, len: u64, elem_bits: u64, register_bits: u64) u64 {
    const elem_regs = @divCeil(elem_bits, register_bits);
    return len * if (is_vector) std.math.ceilPowerOfTwoAssert(u64, elem_regs) else elem_regs;
}

/// For 32-bit x86.
fn fitsInReturnRegistersOfX86(target: *const std.Target, cc: std.lang.CallingConvention, is_vector: bool, len: u64, elem_bits: u64, is_float: bool) bool {
    const fits_int_regs = returnRegisterCount(is_vector, len, elem_bits, 32) <= 3;
    if (target.cpu.has(.x86, .soft_float)) return fits_int_regs;

    // LLVM turns off everything that needs a feature which is off.
    const has_sse2 = target.cpu.hasAll(.x86, &.{ .sse, .sse2 });
    const has_vectors = has_sse2 or (target.cpu.has(.x86, .sse) and is_float and elem_bits == 32);
    if (has_vectors and len > 1 and elem_bits <= 64 and
        fitsInVectorRegistersOfX86(target, len, elem_bits)) return true;
    if (!is_float) return fits_int_regs;
    // One register for each element: `st(0)` and `st(1)`, or three registers for vectors if it is an `f16`. Zig's
    // own functions use all of them.
    const x87_regs: u64 = if (target.cpu.has(.x86, .x87)) 2 else 0;
    return switch (elem_bits) {
        // Without SSE2, LLVM wants one register for up to 7 elements, and reports an error because it doesn't exist.
        16 => len <= @as(u64, if (has_sse2) 3 else 7),
        32, 64 => if (cc == .auto and has_sse2)
            len <= 3 + x87_regs
        else if (x87_regs > 0)
            len <= x87_regs
        else
            fits_int_regs and (elem_bits == 32 or !has_sse2),
        80 => if (x87_regs > 0) len <= x87_regs else fits_int_regs,
        else => false,
    };
}

fn fitsInReturnRegistersOfArm(target: *const std.Target, cc: std.lang.CallingConvention, is_vector: bool, len: u64, elem_bits: u64, is_float: bool) bool {
    const fits_int_regs = returnRegisterCount(is_vector, len, elem_bits, 32) <= 4;
    const is_soft_float = target.abi.float() == .soft or target.cpu.has(.arm, .soft_float);
    const has_neon = target.cpu.has(.arm, .neon) and !is_soft_float;
    const has_mve = target.cpu.has(.arm, .mve);
    // LLVM never returns a value in the register for predicates.
    if (has_mve and elem_bits == 1) return len == 1;

    const has_float_regs = !is_soft_float and switch (cc) {
        .arm_aapcs => false,
        .auto => target.cpu.has(.arm, .vfp2sp),
        else => target.cpu.has(.arm, .fpregs),
    };
    const has_vectors = has_mve or (has_neon and (!is_float or elem_bits != 16 or target.cpu.has(.arm, .fullfp16)));
    if (has_vectors and is_vector and elem_bits <= 64 and
        fitsInVectorRegisters(len, elem_bits, 16, if (has_float_regs) 4 else 1, has_neon)) return true;
    // One register for each element.
    if (has_float_regs and is_float) return len <= @as(u64, if (elem_bits == 64) 8 else 16);
    if (has_float_regs and has_neon and elem_bits == 64) return len <= 8;
    return fits_int_regs;
}

fn fitsInReturnRegistersOfRiscv(target: *const std.Target, is_vector: bool, len: u64, elem_bits: u64, is_float: bool) bool {
    const register_bits = riscvVectorRegisterBits(target);
    if (is_vector and register_bits >= 64) {
        // There are 16 registers, and a value can have up to 8 of them. LLVM has no larger types than these.
        const max_size = @min(register_bits, 1024);
        if (elem_bits == 1) return len <= max_size or (std.math.isPowerOfTwo(len) and len <= 16 * max_size);
        const has_elem = if (is_float) switch (elem_bits) {
            16 => target.cpu.has(.riscv, .zvfhmin),
            32 => target.cpu.has(.riscv, .zve32f),
            64 => target.cpu.has(.riscv, .zve64d),
            else => false,
        } else elem_bits <= @as(u64, if (target.cpu.has(.riscv, .zve64x)) 64 else 32);
        if (has_elem) {
            const max_values = std.math.clamp(register_bits / 512, 2, 16);
            if (fitsInVectorRegisters(len, elem_bits, max_size, max_values, true)) return true;
            // One register for each element.
            if (elem_bits == 64 and len <= 16) return true;
        }
    }
    if (is_float and elem_bits == 64 and target.cpu.has(.riscv, .d)) return len <= 2;
    return returnRegisterCount(is_vector, len, elem_bits, target.ptrBitWidth()) <= 2;
}

/// The size that each register for vectors has at least, or 0 if there are none.
fn riscvVectorRegisterBits(target: *const std.Target) u64 {
    if (!target.cpu.has(.riscv, .zve32x)) return 0;
    inline for (.{ 65536, 32768, 16384, 8192, 4096, 2048, 1024, 512, 256, 128, 64 }) |bits| {
        if (target.cpu.has(.riscv, @field(std.Target.riscv.Feature, std.fmt.comptimePrint("zvl{d}b", .{bits})))) return bits;
    }
    return 32;
}

fn fnReturnStratForAbi(o: *Object, cc: std.lang.CallingConvention, is_var_args: bool, ret_ty: Type) Allocator.Error!FnReturnStrat {
    const zcu = o.zcu;
    ret_ty.assertHasLayout(zcu);
    if (!ret_ty.hasRuntimeBits(zcu)) return .void;
    // C has no such vectors, so any way to return them is right.
    if (ret_ty.isVector(zcu) and isByRef(ret_ty, zcu)) return .sret;
    return switch (cc) {
        .@"inline" => unreachable,
        .auto => {
            // Match the c calling convention in some cases to avoid llvm bugs.
            const target = zcu.getTarget();
            if (target.cpu.arch == .x86_64 and ret_ty.isVector(zcu) and ret_ty.childType(zcu).toIntern() == .bool_type) return switch (ret_ty.vectorLen(zcu)) {
                0 => .void,
                1...8 => .{ .mem_cast = .i8 },
                9...16 => .{ .mem_cast = .i16 },
                17...32 => .{ .mem_cast = .i32 },
                33...64 => .{ .mem_cast = .double },
                else => .by_val,
            };
            return if (isByRef(ret_ty, zcu)) .sret else .by_val;
        },
        .aarch64_aapcs, .aarch64_aapcs_darwin, .aarch64_aapcs_win => switch (aarch64_c_abi.classifyType(ret_ty, zcu)) {
            .memory => .sret,
            .float_array => |len| .{ .mem_cast = try floatArrayType(o, ret_ty, len) },
            .byval => .forceByVal(o, ret_ty),
            .integer => .{ .mem_cast = .i64 },
            .double_integer => .{ .mem_cast = try o.builder.arrayType(2, .i64) },
        },
        .arm_aapcs, .arm_aapcs_vfp => {
            if (cc == .arm_aapcs_vfp and !is_var_args) if (arm_c_abi.floatCount(ret_ty, zcu)) |len| return .{ .mem_cast = try floatArrayType(o, ret_ty, len) };
            return switch (arm_c_abi.classifyType(ret_ty, zcu, .ret)) {
                .memory, .i64_array => .sret,
                .i32_array => |len| if (len == 1) .{ .mem_cast = .i32 } else .sret,
                .byval => .forceByVal(o, ret_ty),
            };
        },
        .hexagon_sysv, .hexagon_sysv_hvx => if (!isAggregate(ret_ty, zcu))
            .forceByVal(o, ret_ty)
        else if (ret_ty.abiSize(zcu) <= 8)
            .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) }
        else
            .sret,
        .loongarch32_ilp32, .loongarch64_lp64 => switch (loongarch_c_abi.classifyType(ret_ty, zcu)) {
            .ignored => .void,
            .gar, .far => .by_val,
            .members => .{ .mem_cast = (try lowerResultMembers(o, cc, ret_ty)).? },
            .memory_gar => .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) },
            .memory_gar_pair => .{ .mem_cast = try o.builder.arrayType(2, switch (cc) {
                else => unreachable,
                .loongarch32_ilp32 => .i32,
                .loongarch64_lp64 => .i64,
            }) },
            .address => .sret,
        },
        .mips_o32 => if (isAggregate(ret_ty, zcu)) .sret else switch (mips_c_abi.classifyType(ret_ty, zcu, .ret)) {
            .memory, .i32_array => .sret,
            .byval => if (ret_ty.isVector(zcu))
                .{ .mem_cast = try lowerMipsRegisters(o, ret_ty.abiSize(zcu), 4) }
            else
                .forceByVal(o, ret_ty),
        },
        .mips64_n64, .mips64_n32 => if (!isAggregate(ret_ty, zcu) and !ret_ty.isVector(zcu))
            .forceByVal(o, ret_ty)
        else if (ret_ty.abiSize(zcu) > 16)
            .sret
        else
            .{ .mem_cast = try lowerResultMembers(o, cc, ret_ty) orelse try lowerMipsRegisters(o, ret_ty.abiSize(zcu), 8) },
        .powerpc_sysv, .powerpc_sysv_altivec => if (!isAggregate(ret_ty, zcu))
            .forceByVal(o, ret_ty)
        else if (zcu.getTarget().os.tag != .linux and ret_ty.abiSize(zcu) <= 8)
            .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) }
        else
            .sret,
        .powerpc64_elf, .powerpc64_elf_v2 => |_, abi| if (ret_ty.isVector(zcu)) switch (ret_ty.abiSize(zcu)) {
            1...15 => |size| .{ .mem_cast = try o.builder.intType(@intCast(size * 8)) },
            16 => .forceByVal(o, ret_ty),
            else => .sret,
        } else if (abi == .powerpc64_elf)
            .forceByVal(o, ret_ty) // TODO
        else if (try powerpc64FloatArray(o, ret_ty)) |array_ty|
            .{ .mem_cast = array_ty }
        else if (isByRef(ret_ty, zcu)) switch (ret_ty.abiSize(zcu)) {
            1...8 => .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) },
            9...16 => .{ .mem_cast = try o.builder.structType(.normal, &.{ .i64, .i64 }) },
            else => .sret,
        } else .by_val, // TODO
        .riscv64_lp64, .riscv32_ilp32 => switch (riscv_c_abi.classifyType(ret_ty, zcu)) {
            .memory => .sret,
            .integer => .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) },
            .double_integer => {
                const integer: Builder.Type = switch (zcu.getTarget().cpu.arch) {
                    .riscv64, .riscv64be => .i64,
                    .riscv32, .riscv32be => .i32,
                    else => unreachable,
                };
                return .{ .mem_cast = try o.builder.structType(.normal, &.{ integer, integer }) };
            },
            .byval => .forceByVal(o, ret_ty),
            .fields => .{ .mem_cast = (try lowerResultMembers(o, cc, ret_ty)).? },
        },
        .s390x_sysv, .s390x_sysv_vx => switch (s390x_c_abi.classifyType(ret_ty, .ret, zcu)) {
            .none => .void,
            .double_or_float, .vector, .simple => .by_val,
            .simple_aggregate => unreachable,
            .pointer => .sret,
        },
        .sparc64_sysv => {
            if (ret_ty.abiSize(zcu) > 32) return .sret;
            if (!isAggregate(ret_ty, zcu)) return .forceByVal(o, ret_ty);
            const registers: Sparc64Registers = .init(ret_ty, zcu);
            if (registers.len == 1) return .{ .mem_cast = registers.types[0] };
            return .{ .mem_cast = try o.builder.structType(.normal, registers.types[0..registers.len]) };
        },
        .wasm_mvp => switch (wasm_c_abi.classifyTypeForLlvm(ret_ty, zcu)) {
            .direct => |scalar_ty| if (scalar_ty.toIntern() == ret_ty.toIntern()) {
                assert(!isByRef(ret_ty, zcu));
                return .by_val;
            } else .{ .mem_cast = try o.lowerType(scalar_ty, .as_value) },
            .indirect => .sret,
        },
        .x86_stdcall => if (isScalar(zcu, ret_ty)) {
            assert(!isByRef(ret_ty, zcu));
            return .by_val;
        } else .sret,
        .x86_fastcall => fnReturnStrat_x86_fastcall(o, zcu, ret_ty),
        .x86_sysv, .x86_win, .x86_mingw => if (isByRef(ret_ty, zcu)) {
            switch (cc) {
                else => unreachable,
                .x86_sysv => return .sret,
                .x86_win => {},
                .x86_mingw => {
                    var items_buf: [1]codegen.FlattenedItem = undefined;
                    if (codegen.flattenType(&items_buf, ret_ty, zcu, .{})) |items| one_float: {
                        if (items.len != 1 or items[0].offset != 0) break :one_float;
                        const item_ty = items[0].type orelse break :one_float;
                        if (!item_ty.isRuntimeFloat()) break :one_float;
                        return .{ .mem_cast = switch (item_ty.floatBits(zcu.getTarget())) {
                            else => unreachable,
                            16 => .half,
                            32 => .float,
                            64 => .double,
                            80, 128 => break :one_float,
                        } };
                    }
                },
            }
            return switch (ret_ty.abiSize(zcu)) {
                0 => .void,
                1 => .{ .mem_cast = .i8 },
                2 => .{ .mem_cast = .i16 },
                4 => .{ .mem_cast = .i32 },
                8 => .{ .mem_cast = .i64 },
                else => .sret,
            };
        } else if (ret_ty.isAbiInt(zcu) and ret_ty.intInfo(zcu).bits > 64)
            .sret
        else
            .by_val,
        .x86_64_sysv, .x86_64_x32 => fnReturnStrat_x86_64_sysv(o, ret_ty),
        .x86_64_win => fnReturnStrat_x86_64_win(o, ret_ty),
        // TODO investigate other callconvs
        else => .forceByVal(o, ret_ty),
    };
}

/// The members of a struct that is returned in registers for floats, or `null`. In memory, they can have
/// other offsets than in the LLVM type.
fn resultMembers(
    buf: *[2]codegen.FlattenedItem,
    cc: std.lang.CallingConvention,
    ty: Type,
    zcu: *Zcu,
) ?[]codegen.FlattenedItem {
    if (!isAggregate(ty, zcu)) return null;
    const target = zcu.getTarget();
    switch (cc) {
        .riscv64_lp64, .riscv32_ilp32 => return codegen.floatMembers(buf, ty, zcu, riscv_c_abi.floatRegisterBits(target)),
        .loongarch32_ilp32, .loongarch64_lp64 => return codegen.floatMembers(buf, ty, zcu, loongarch_c_abi.floatRegisterBits(target)),
        .mips64_n64, .mips64_n32 => {
            // One or two floats and nothing else.
            if (ty.zigTypeTag(zcu) != .@"struct") return null;
            var len: usize = 0;
            for (0..ty.structFieldCount(zcu)) |field_index| {
                const field_ty = ty.fieldType(field_index, zcu);
                if (field_ty.zigTypeTag(zcu) == .void) continue; // C has no such fields.
                if (len == buf.len or !field_ty.isRuntimeFloat()) return null;
                switch (field_ty.floatBits(target)) {
                    32, 64, 128 => {},
                    else => return null,
                }
                buf[len] = .{ .offset = ty.structFieldOffset(field_index, zcu), .type = field_ty };
                len += 1;
            }
            return buf[0..len];
        },
        else => return null,
    }
}

fn lowerResultMembers(o: *Object, cc: std.lang.CallingConvention, ty: Type) Allocator.Error!?Builder.Type {
    var buf: [2]codegen.FlattenedItem = undefined;
    const members = resultMembers(&buf, cc, ty, o.zcu) orelse return null;
    var types: [2]Builder.Type = undefined;
    for (members, types[0..members.len]) |member, *llvm_ty| llvm_ty.* = try lowerResultMember(o, member.type.?);
    return try o.builder.structType(.normal, types[0..members.len]);
}

fn lowerResultMember(o: *Object, ty: Type) Allocator.Error!Builder.Type {
    if (ty.isRuntimeFloat() and ty.floatBits(o.zcu.getTarget()) == 128) return .fp128;
    return o.lowerType(ty, .as_value);
}

/// Whether C passes the type like a struct. The type for an `f80` or `f128` that C does not have is a struct,
/// see `softF80Layout` and `softF128Layout`.
fn isAggregate(ty: Type, zcu: *const Zcu) bool {
    return switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union" => ty.containerLayout(zcu) != .@"packed",
        .array => true,
        .float => isByRef(ty, zcu),
        else => false,
    };
}

fn floatArrayType(o: *Object, ty: Type, len: u64) Allocator.Error!Builder.Type {
    return o.builder.arrayType(len, try o.lowerType(codegen.homogeneousFloats(ty, o.zcu).?.ty, .memory_access));
}

/// Whether clang passes a vector of more than 4 bytes as it is, on ARM and AArch64.
fn isLegalArmVector(ty: Type, zcu: *const Zcu) bool {
    const target = zcu.getTarget();
    const elem_ty = ty.childType(zcu);
    if (target.cpu.arch.isArm() and !target.cpu.has(.arm, .fullfp16) and
        elem_ty.isRuntimeFloat() and elem_ty.floatBits(target) == 16) return false;
    return std.math.isPowerOfTwo(ty.vectorLen(zcu));
}

/// C passes some small vectors as an integer, with the first element at the lowest address.
fn intTypeOfSmallVector(cc: std.lang.CallingConvention, ty: Type, zcu: *const Zcu) ?Builder.Type {
    if (!ty.isVector(zcu)) return null;
    const size = ty.abiSize(zcu);
    return switch (cc) {
        .aarch64_aapcs,
        .aarch64_aapcs_darwin,
        .aarch64_aapcs_win,
        .arm_aapcs,
        .arm_aapcs_vfp,
        .mips_o32,
        => if (size <= 4) .i32 else null,
        .mips64_n64, .mips64_n32 => if (size <= 8) .i64 else null,
        .powerpc64_elf, .powerpc64_elf_v2 => switch (size) {
            1 => .i8,
            2 => .i16,
            4 => .i32,
            8 => .i64,
            else => null,
        },
        else => null,
    };
}

/// The registers for a struct or union on SPARC V9, like in clang. Floats are in registers for floats. The
/// rest of the memory is in registers for integers.
const Sparc64Registers = struct {
    /// Enough for a result, which can have 32 bytes.
    types: [8]Builder.Type,
    offsets: [8]u64,
    len: u32,
    size: u64,
    /// An `f32` takes half of a slot, and something else can be in the other half. LLVM only does that with the
    /// attribute `inreg`.
    has_halves: bool,

    const empty: Sparc64Registers = .{
        .types = undefined,
        .offsets = undefined,
        .len = 0,
        .size = 0,
        .has_halves = false,
    };

    fn init(ty: Type, zcu: *const Zcu) Sparc64Registers {
        var registers: Sparc64Registers = .empty;
        registers.addFloats(ty, 0, zcu);
        registers.addIntegers(std.mem.alignForward(u64, ty.abiSize(zcu), 8));
        return registers;
    }

    /// `va_arg` only reads the registers for integers, and aligns to 16 bytes, which LLVM only does for `i128`.
    /// Clang uses the same types as for other arguments. Then an `f32` is not where `va_arg` reads it, and a
    /// struct after a `long double` can be in the wrong slot, so C calling C is wrong.
    fn initVariadic(ty: Type, zcu: *const Zcu) Sparc64Registers {
        var registers: Sparc64Registers = .empty;
        if (ty.abiAlignment(zcu).compare(.gte, .@"16"))
            registers.add(.i128, 16)
        else
            registers.addIntegers(std.mem.alignForward(u64, ty.abiSize(zcu), 8));
        return registers;
    }

    fn addFloats(registers: *Sparc64Registers, ty: Type, offset: u64, zcu: *const Zcu) void {
        switch (ty.zigTypeTag(zcu)) {
            .@"struct" => if (ty.containerLayout(zcu) != .@"packed") for (0..ty.structFieldCount(zcu)) |field_index| {
                registers.addFloats(ty.fieldType(field_index, zcu), offset + ty.structFieldOffset(field_index, zcu), zcu);
            },
            .@"union" => if (ty.containerLayout(zcu) != .@"packed") {
                // Clang only looks at the field with the largest alignment, and of these at the largest one.
                var largest_ty: ?Type = null;
                for (0..zcu.typeToUnion(ty).?.field_types.len) |field_index| {
                    const field_ty = ty.fieldType(field_index, zcu);
                    if (largest_ty) |other_ty| switch (memberAlignment(field_ty, zcu).order(memberAlignment(other_ty, zcu))) {
                        .lt => continue,
                        .eq => if (field_ty.abiSize(zcu) <= other_ty.abiSize(zcu)) continue,
                        .gt => {},
                    };
                    largest_ty = field_ty;
                }
                if (largest_ty) |field_ty| registers.addFloats(field_ty, offset, zcu);
            },
            .float => {
                const llvm_ty: Builder.Type, const size: u64 = switch (ty.floatBits(zcu.getTarget())) {
                    32 => .{ .float, 4 },
                    64 => .{ .double, 8 },
                    128 => .{ .fp128, 16 },
                    else => return,
                };
                if (offset % size != 0) return;
                registers.addIntegers(offset);
                registers.add(llvm_ty, size);
                if (size == 4) registers.has_halves = true;
            },
            // Also arrays of floats.
            else => {},
        }
    }

    /// The alignment that a type gets from the scalars in it. Clang compares the fields of a union after it converted
    /// them to types of LLVM, which do not know about `align`. They are packed if a scalar in them can be unaligned.
    fn memberAlignment(ty: Type, zcu: *const Zcu) InternPool.Alignment {
        var result: InternPool.Alignment = .@"1";
        switch (ty.zigTypeTag(zcu)) {
            .@"struct" => if (ty.containerLayout(zcu) != .@"packed") {
                for (0..ty.structFieldCount(zcu)) |field_index| {
                    const alignment = memberAlignment(ty.fieldType(field_index, zcu), zcu);
                    if (!alignment.check(ty.structFieldOffset(field_index, zcu))) return .@"1";
                    result = result.max(alignment);
                }
                return if (result.check(ty.abiSize(zcu))) result else .@"1";
            },
            .@"union" => if (ty.containerLayout(zcu) != .@"packed") {
                for (0..zcu.typeToUnion(ty).?.field_types.len) |field_index| {
                    result = result.max(memberAlignment(ty.fieldType(field_index, zcu), zcu));
                }
                return if (result.check(ty.abiSize(zcu))) result else .@"1";
            },
            .array => return memberAlignment(ty.childType(zcu), zcu),
            else => {},
        }
        return ty.abiAlignment(zcu);
    }

    fn addIntegers(registers: *Sparc64Registers, end: u64) void {
        while (registers.size < end) {
            if (registers.size % 8 == 0 and registers.size + 8 <= end)
                registers.add(.i64, 8)
            else
                registers.add(.i32, 4);
        }
    }

    fn add(registers: *Sparc64Registers, llvm_ty: Builder.Type, size: u64) void {
        registers.types[registers.len] = llvm_ty;
        registers.offsets[registers.len] = registers.size;
        registers.len += 1;
        registers.size += size;
    }
};

/// Small results on MIPS are in the upper bits of a register on big-endian targets. For SPARC V9, see
/// `Sparc64Registers.has_halves`.
pub fn isInRegResult(cc: std.lang.CallingConvention, ret_ty: Type, ret_strat: FnReturnStrat, zcu: *const Zcu) bool {
    return switch (cc) {
        .mips_o32, .mips64_n64, .mips64_n32 => ret_strat == .mem_cast and (isAggregate(ret_ty, zcu) or ret_ty.isVector(zcu)),
        .sparc64_sysv => ret_strat == .mem_cast and isAggregate(ret_ty, zcu) and Sparc64Registers.init(ret_ty, zcu).has_halves,
        else => false,
    };
}

fn lowerMipsRegisters(o: *Object, size: u64, register_size: u8) Allocator.Error!Builder.Type {
    var types: [4]Builder.Type = undefined;
    const len: usize = @intCast(@divCeil(size, register_size));
    for (types[0..len], 0..) |*ty, i| {
        ty.* = try o.builder.intType(@intCast(@min(size - i * register_size, register_size) * 8));
    }
    return o.builder.structType(.normal, types[0..len]);
}

/// A struct of floats of the same type is passed in up to 8 registers for floats.
fn powerpc64FloatArray(o: *Object, ty: Type) Allocator.Error!?Builder.Type {
    const zcu = o.zcu;
    const target = zcu.getTarget();
    if (!isAggregate(ty, zcu) or target.abi.float() == .soft) return null;
    const floats = codegen.homogeneousFloats(ty, zcu) orelse return null;
    if (isByRef(floats.ty, zcu)) return null;
    const registers_per_float: u64 = switch (floats.ty.floatBits(target)) {
        32, 64 => 1,
        128 => 2, // like `long double` in clang
        else => return null,
    };
    if (floats.count * registers_per_float > 8) return null;
    // On big-endian, an array starts at another address, if there is no register for it.
    if (floats.count == 1) return try o.lowerType(floats.ty, .as_value);
    return try floatArrayType(o, ty, floats.count);
}

fn fnReturnStrat_x86_fastcall(o: *Object, zcu: *Zcu, ty: Type) Allocator.Error!FnReturnStrat {
    if (isScalar(zcu, ty)) {
        assert(!isByRef(ty, zcu));
        return .by_val;
    }
    const tag = ty.zigTypeTag(zcu);
    if (tag == .@"struct" or tag == .@"union") {
        const size = ty.abiSize(zcu);
        if (size == 1 or size == 2 or size == 4 or size == 8) {
            return .{ .mem_cast = try o.builder.intType(@intCast(size * 8)) };
        }
    }
    return .sret;
}

fn fnReturnStrat_x86_64_win(o: *Object, ret_ty: Type) Allocator.Error!FnReturnStrat {
    const zcu = o.zcu;
    const class = x86_64_abi.classifyWindows(ret_ty, zcu, zcu.getTarget(), .ret);
    // LLVM also returns the other vectors like C, see `next_x86_64_win`.
    if (class != .memory and ret_ty.isVector(zcu) and !isByRef(ret_ty, zcu)) return .by_val;
    switch (class) {
        .integer => if (isScalar(zcu, ret_ty)) {
            assert(!isByRef(ret_ty, zcu));
            return .by_val;
        } else {
            return .{ .mem_cast = try o.builder.intType(@intCast(ret_ty.abiSize(zcu) * 8)) };
        },
        .win_i128 => return .{ .mem_cast = try o.builder.vectorType(.normal, 2, .i64) },
        .memory => return .sret,

        .sse,
        .bool_vector_mask,
        .integer_per_element,
        .sse_per_element,
        .sse_sse_x87_per_qword,
        .sse_per_xword,
        .sse_per_yword,
        .sse_per_zword,
        => {
            assert(!isByRef(ret_ty, zcu));
            return .by_val;
        },
        .sseup,
        .x87,
        .x87up,
        .none,
        .float,
        .float_combine,
        => unreachable,
    }
}

/// Whether clang passes a vector of `f80` to LLVM as it is, because the CPU has vector registers of this size.
/// LLVM then passes each element on its own on the stack.
fn isDirectX87Vector(ty: Type, zcu: *const Zcu) bool {
    if (!ty.isVector(zcu) or ty.vectorLen(zcu) == 1 or isByRef(ty, zcu)) return false;
    const target = zcu.getTarget();
    const elem_ty = ty.childType(zcu);
    if (!elem_ty.isRuntimeFloat() or elem_ty.floatBits(target) != 80) return false;
    const max_len: u32 = if (target.cpu.has(.x86, .avx512f)) 4 else if (target.cpu.has(.x86, .avx)) 2 else 0;
    return ty.vectorLen(zcu) <= max_len;
}

/// How a float, struct or union is split into registers with soft float. Clang chooses the same types, and
/// counts the same registers, as if the CPU could calculate with floats. LLVM then uses a register for integers
/// for each float, so this can be two registers for eight bytes.
const X86_64SoftFloatRegisters = struct {
    types: [4]Builder.Type,
    offsets: [4]u64,
    /// This is 0 if the value is in memory.
    len: u32,
    /// What clang counts.
    used: ParamTypeIterator.Regs,

    /// Returns `null` for other types and other CPUs.
    fn init(o: *Object, ty: Type, ctx: x86_64_abi.Context) Allocator.Error!?X86_64SoftFloatRegisters {
        const zcu = o.zcu;
        if (!zcu.getTarget().cpu.has(.x86, .soft_float)) return null;
        if (!ty.isRuntimeFloat() and !isAggregate(ty, zcu)) return null;
        var hard_target = zcu.getTarget().*;
        hard_target.cpu.features.removeFeature(@backingInt(std.Target.x86.Feature.soft_float));

        const memory: X86_64SoftFloatRegisters = .{ .types = undefined, .offsets = undefined, .len = 0, .used = .{} };
        var registers = memory;
        for (x86_64_abi.classifySystemV(ty, zcu, &hard_target, ctx), 0..) |class, i| {
            const offset = 8 * i;
            switch (class) {
                .none => break,
                .memory => return memory,
                .sse, .float, .float_combine => {
                    registers.used.fpr += 1;
                    if (hasF32At(ty, offset, zcu) and hasF32At(ty, offset + 4, zcu)) {
                        registers.add(.i32, offset);
                        registers.add(.i32, offset + 4);
                        continue;
                    }
                },
                .sseup => {},
                // C has no `f80` with soft float, but compiler_rt has.
                .integer, .x87, .x87up => registers.used.gpr += 1,
                else => unreachable, // only for vectors
            }
            registers.add(try o.builder.intType(@intCast(@min(8 * (ty.abiSize(zcu) - offset), 64))), offset);
        }
        return registers;
    }

    fn add(registers: *X86_64SoftFloatRegisters, llvm_ty: Builder.Type, offset: u64) void {
        registers.types[registers.len] = llvm_ty;
        registers.offsets[registers.len] = offset;
        registers.len += 1;
    }

    fn hasF32At(ty: Type, offset: u64, zcu: *Zcu) bool {
        if (offset >= ty.abiSize(zcu)) return false;
        switch (ty.zigTypeTag(zcu)) {
            .float => return offset == 0 and ty.floatBits(zcu.getTarget()) == 32,
            .array => {
                const elem_ty = ty.childType(zcu);
                return hasF32At(elem_ty, offset % elem_ty.abiSize(zcu), zcu);
            },
            .@"struct" => for (0..ty.structFieldCount(zcu)) |field_index| {
                const field_offset = ty.structFieldOffset(field_index, zcu);
                if (field_offset > offset) continue;
                if (hasF32At(ty.fieldType(field_index, zcu), offset - field_offset, zcu)) return true;
            },
            .@"union" => {
                // Clang only looks at the field with the largest alignment, and then the largest size.
                var largest_ty = ty.fieldType(0, zcu);
                for (1..zcu.typeToUnion(ty).?.field_types.len) |field_index| {
                    const field_ty = ty.fieldType(field_index, zcu);
                    switch (field_ty.abiAlignment(zcu).order(largest_ty.abiAlignment(zcu))) {
                        .lt => continue,
                        .eq => if (field_ty.abiSize(zcu) <= largest_ty.abiSize(zcu)) continue,
                        .gt => {},
                    }
                    largest_ty = field_ty;
                }
                return hasF32At(largest_ty, offset, zcu);
            },
            else => {},
        }
        return false;
    }
};

fn fnReturnStrat_x86_64_sysv(o: *Object, ret_ty: Type) Allocator.Error!FnReturnStrat {
    const zcu = o.zcu;
    if (try X86_64SoftFloatRegisters.init(o, ret_ty, .ret)) |registers| {
        if (registers.len == 0) return .sret;
        if (!isByRef(ret_ty, zcu)) return .by_val;
        if (registers.len == 1) return .{ .mem_cast = registers.types[0] };
        return .{ .mem_cast = try o.builder.structType(.normal, registers.types[0..registers.len]) };
    }
    const classes = x86_64_abi.classifySystemV(ret_ty, zcu, zcu.getTarget(), .ret);
    var types_buffer: [8]Builder.Type = undefined;
    var types_len: u32 = 0;
    for (classes, 0..) |class, class_index| switch (class) {
        .integer => {
            types_buffer[types_len] = try o.builder.intType(@min(8 * ret_ty.abiSize(zcu) - 64 * class_index, 64));
            types_len += 1;
        },
        .sse => {
            types_buffer[types_len] = .double;
            types_len += 1;
        },
        .sseup => {
            if (types_buffer[types_len - 1] == .double) {
                if (ret_ty.isVector(zcu)) return .by_val;
                types_buffer[types_len - 1] = .fp128;
            } else {
                types_buffer[types_len] = .double;
                types_len += 1;
            }
        },
        .float => {
            types_buffer[types_len] = .float;
            types_len += 1;
        },
        .float_combine => {
            types_buffer[types_len] = try o.builder.vectorType(.normal, 2, .float);
            types_len += 1;
        },
        .x87 => {
            // Two elements of a vector are in `st(0)` and `st(1)`.
            if (ret_ty.isVector(zcu) and classes[2] != .none and !isByRef(ret_ty, zcu)) return .by_val;
            if (types_len > 0 or classes[2] != .none) return .sret;
            types_buffer[types_len] = .x86_fp80;
            types_len += 1;
        },
        .x87up => continue,
        .none => break,
        .memory => return if (ret_ty.isVector(zcu)) .by_val else .sret,
        .win_i128 => unreachable, // windows only
        .bool_vector_mask,
        .integer_per_element,
        .sse_per_element,
        .sse_sse_x87_per_qword,
        .sse_per_xword,
        .sse_per_yword,
        .sse_per_zword,
        => return .by_val,
    };
    if (types_len > 1) return .{ .mem_cast = try o.builder.structType(.normal, types_buffer[0..types_len]) };
    if (!isByRef(ret_ty, zcu)) {
        const llvm_ty = try o.lowerAbiType(ret_ty, zcu.getTarget().cCallingConvention().?, .result);
        if (types_buffer[0] == llvm_ty) return .by_val;
        if (types_buffer[0] == .i64 and llvm_ty.isPointer(&o.builder)) return .by_val;
        if (types_buffer[0] == .double and llvm_ty.isVector(&o.builder) and
            llvm_ty.vectorLen(&o.builder) == 1 and
            llvm_ty.scalarType(&o.builder) == .double) return .by_val;
    }
    return .{ .mem_cast = types_buffer[0] };
}

/// This function deliberately does not handle `_BitInt` because it typically
/// has different ABI than regular integer types, and there is currently no way
/// to determine whether a Zig integer type is meant to represent e.g. `int`
/// or `_BitInt(32)`.
pub fn ccAbiPromoteInt(cc: std.lang.CallingConvention, zcu: *Zcu, ty: Type) ?std.lang.Signedness {
    switch (cc) {
        .auto, .@"inline", .async => return null,
        else => {},
    }

    const target = zcu.getTarget();
    const int_info: std.lang.Type.Int = if (ty.toIntern() == .bool_type)
        .{ .signedness = .unsigned, .bits = 1 }
    else if (ty.isAbiInt(zcu))
        ty.intInfo(zcu)
    else if (ty.isRuntimeFloat()) switch (ty.floatBits(target)) {
        else => unreachable,
        16, 32, 64 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
            .hard => return null,
            .soft => .{ .signedness = .unsigned, .bits = bits },
        },
        80, 128 => return null,
    } else return null;

    assert(int_info.bits == 0 or (int_info.bits == 1 and ty.toIntern() == .bool_type) or std.math.isPowerOfTwo(int_info.bits));

    return switch (target.cpu.arch) {
        .aarch64,
        .aarch64_be,
        => switch (target.os.tag) {
            .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => switch (int_info.bits) {
                1, 8, 16 => int_info.signedness,
                else => null,
            },
            else => null,
        },

        .avr,
        => switch (int_info.bits) {
            1, 8 => int_info.signedness,
            else => null,
        },

        .lanai,
        => null,

        .loongarch64,
        .riscv64,
        .riscv64be,
        => switch (int_info.bits) {
            1, 8, 16 => int_info.signedness,
            32 => .signed,
            else => null,
        },

        .mips,
        .mipsel,
        .mips64,
        .mips64el,
        => switch (int_info.bits) {
            1, 8, 16, 64 => int_info.signedness,
            32 => .signed,
            else => null,
        },

        .powerpc64,
        .powerpc64le,
        .s390x,
        .sparc64,
        .ve,
        => switch (int_info.bits) {
            1, 8, 16, 32 => int_info.signedness,
            else => null,
        },

        else => switch (int_info.bits) {
            1, 8, 16 => int_info.signedness,
            else => null,
        },
    };
}

fn isScalar(zcu: *Zcu, ty: Type) bool {
    return switch (ty.zigTypeTag(zcu)) {
        .void,
        .bool,
        .noreturn,
        .int,
        .float,
        .pointer,
        .optional,
        .error_set,
        .@"enum",
        .@"anyframe",
        .vector,
        => true,

        .@"struct" => ty.containerLayout(zcu) == .@"packed",
        .@"union" => ty.containerLayout(zcu) == .@"packed",
        else => false,
    };
}

/// Whether `ty` is a by-value vector with one element, which is lowered as that element.
///
/// LLVM generates wrong code for shifts, divisions and other operations on `<1 x T>`, if `T` is an
/// integer that the CPU has no registers for. This is `<1 x i5>` for all CPUs, and `<1 x i8>` for
/// some. So `<1 x T>` is only used where a vector is passed with the C ABI.
pub fn isSingleElementVector(ty: Type, zcu: *const Zcu) bool {
    return ty.isVector(zcu) and ty.vectorLen(zcu) == 1 and !isByRef(ty, zcu);
}

/// The number of elements for operations that are done for each one, or `null` if there is only one.
fn elementCount(ty: Type, zcu: *const Zcu) ?u32 {
    if (!ty.isVector(zcu) or ty.vectorLen(zcu) == 1) return null;
    return ty.vectorLen(zcu);
}

/// This is the one source of truth for whether a type is passed around as an LLVM pointer,
/// or as an LLVM value.
pub fn isByRef(ty: Type, zcu: *const Zcu) bool {
    return switch (ty.zigTypeTag(zcu)) {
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
        .int,
        .pointer,
        .error_set,
        .@"fn",
        .@"enum",
        .@"anyframe",
        => false,

        .float, .vector => {
            const target = zcu.getTarget();
            const scalar_ty = ty.scalarType(zcu);
            return if (scalar_ty.isRuntimeFloat()) switch (scalar_ty.floatBits(target)) {
                else => unreachable,
                16, 32, 64 => false,
                80, 128 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => false,
                    .soft => true,
                },
            } else false;
        },

        .array,
        .frame,
        => ty.hasRuntimeBits(zcu),

        .error_union => ty.errorUnionPayload(zcu).hasRuntimeBits(zcu),

        .optional => !ty.optionalReprIsPayload(zcu) and ty.optionalChild(zcu).hasRuntimeBits(zcu),

        .@"struct" => switch (ty.containerLayout(zcu)) {
            .@"packed" => false,
            .auto, .@"extern" => ty.hasRuntimeBits(zcu),
        },
        .@"union" => switch (ty.containerLayout(zcu)) {
            .@"packed" => false,
            else => ty.hasRuntimeBits(zcu),
        },
    };
}

/// If the operand type of an atomic operation is not byte sized we need to
/// widen it before using it and then truncate the result.
/// RMW exchange of floating-point values is bitcasted to same-sized integer
/// types to work around a LLVM deficiency when targeting ARM/AArch64.
fn getAtomicAbiType(fg: *const FuncGen, ty: Type, is_rmw_xchg: bool) Allocator.Error!Builder.Type {
    const zcu = fg.object.zcu;
    switch (ty.zigTypeTag(zcu)) {
        .int, .@"enum", .@"struct", .@"union" => {},
        .float => {
            // The size of an atomic access must be a power of two, and some floats are a struct in LLVM.
            const is_supported = !isByRef(ty, zcu) and ty.floatBits(zcu.getTarget()) != 80;
            if (is_supported and !is_rmw_xchg) return .none;
            return fg.object.builder.intType(@intCast(ty.abiSize(zcu) * 8));
        },
        .bool => return .i8,
        else => return .none,
    }
    const bit_count = ty.bitSize(zcu);
    if (!std.math.isPowerOfTwo(bit_count) or (bit_count % 8) != 0) {
        return fg.object.builder.intType(@intCast(ty.abiSize(zcu) * 8));
    } else {
        return .none;
    }
}

/// Converts a value to the integer type that `getAtomicAbiType` returned for its type.
fn toAtomicAbiType(fg: *FuncGen, val: Builder.Value, ty: Type, llvm_abi_ty: Builder.Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    if (!ty.isRuntimeFloat()) {
        const tag = paddedIntCast(ty, zcu);
        if (tag == .zext and ty.bitSize(zcu) == 96 and zcu.getTarget().cpu.arch.isAarch64() and val.toConst() == null) {
            return fg.zeroExtend96(val, llvm_abi_ty);
        }
        return fg.wip.cast(tag, val, llvm_abi_ty, "");
    }
    const bits = if (isByRef(ty, zcu))
        try fg.bitsFromSoftFloat(val, ty)
    else
        try fg.wip.cast(.bitcast, val, try o.builder.intType(ty.floatBits(zcu.getTarget())), "");
    return fg.wip.conv(.unsigned, bits, .unsigned, llvm_abi_ty, "");
}

/// Extends an `i96` to an `i128` for an atomic operation on aarch64.
///
/// `casp` has its operands in pairs of registers. In the upper one, the zero extension is an instruction like
/// `mov w5, w1`. If `x1` is a copy of the old `x5`, LLVM 22 with optimization thinks that this does nothing and removes
/// it, so the upper 32 bits keep the padding from memory. LLVM does not do that with inline assembly. For all other
/// sizes it uses other instructions. Only functions with LSE have this problem, but LLVM can inline this one into them.
fn zeroExtend96(fg: *FuncGen, val: Builder.Value, llvm_abi_ty: Builder.Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const val_ty = val.typeOfWip(&fg.wip);
    const upper = try fg.wip.cast(.trunc, try fg.wip.bin(.lshr, val, try o.builder.intValue(val_ty, 64), ""), .i32, "");

    var attributes: Builder.FunctionAttributes.Wip = .{};
    defer attributes.deinit(&o.builder);
    try attributes.addFnAttr(.nounwind, &o.builder);
    try attributes.addFnAttr(.{ .memory = .{} }, &o.builder);
    const extended_upper = try fg.wip.callAsm(
        try attributes.finish(&o.builder),
        try o.builder.fnType(.i64, &.{.i32}, .normal),
        .{},
        try o.builder.string("mov ${0:w}, ${1:w}"),
        try o.builder.string("=r,r"),
        &.{upper},
        "",
    );

    const lower = try fg.wip.cast(.zext, try fg.wip.cast(.trunc, val, .i64, ""), llvm_abi_ty, "");
    const shifted_upper = try fg.wip.bin(
        .@"shl nuw",
        try fg.wip.cast(.zext, extended_upper, llvm_abi_ty, ""),
        try o.builder.intValue(llvm_abi_ty, 64),
        "",
    );
    return fg.wip.bin(.@"or", shifted_upper, lower, "");
}

/// The opposite of `toAtomicAbiType`.
fn fromAtomicAbiType(fg: *FuncGen, val: Builder.Value, ty: Type) Allocator.Error!Builder.Value {
    const o = fg.object;
    const zcu = o.zcu;
    if (!ty.isRuntimeFloat()) return fg.wip.cast(.trunc, val, try o.lowerType(ty, .as_value), "");
    const llvm_bits_ty = try o.builder.intType(ty.floatBits(zcu.getTarget()));
    const bits = try fg.wip.conv(.unsigned, val, .unsigned, llvm_bits_ty, "");
    if (isByRef(ty, zcu)) return fg.softFloatFromBits(bits, ty);
    return fg.wip.cast(.bitcast, bits, try o.lowerType(ty, .as_value), "");
}

fn ptraddConst(fg: *FuncGen, ptr: Builder.Value, offset: u64) Allocator.Error!Builder.Value {
    if (offset == 0) return ptr;
    const o = fg.object;
    const llvm_usize_ty = try o.lowerType(.usize, .as_value);
    const offset_val = try o.builder.intValue(llvm_usize_ty, offset);
    return fg.wip.gep(.inbounds, .i8, ptr, &.{offset_val}, "");
}
fn ptraddScaled(fg: *FuncGen, ptr: Builder.Value, index: Builder.Value, scale: u64) Allocator.Error!Builder.Value {
    if (scale == 0) return ptr;
    // Right now LLVM seems to fare a bit worse with an explicit `mul nuw` instruction than it does
    // if we use a bigger type for the GEP, so we'll do that. As I understand it, it has not yet
    // been decided whether the planned `ptradd` instruction will accept a scale or not; if it does
    // not then presumably upstream will improve their handling of explicit `mul nuw` computing the
    // offset.
    const llvm_scale_ty = try fg.object.builder.arrayType(scale, .i8);
    return fg.wip.gep(.inbounds, llvm_scale_ty, ptr, &.{index}, "");
}

fn compilerRtPromoteInt(int_info: InternPool.Key.IntType) ?Type {
    if (int_info.bits <= 32) return switch (int_info.signedness) {
        .signed => .i32,
        .unsigned => .u32,
    };
    if (int_info.bits <= 64) return switch (int_info.signedness) {
        .signed => .i64,
        .unsigned => .u64,
    };
    if (int_info.bits <= 128) return switch (int_info.signedness) {
        .signed => .i128,
        .unsigned => .u128,
    };
    return null;
}

/// Returns true for asm constraint (e.g. "=*m", "=r") if it accepts a memory location
///
/// See also TargetInfo::validateOutputConstraint, AArch64TargetInfo::validateAsmConstraint, etc. in Clang
fn constraintAllowsMemory(constraint: []const u8) bool {
    // TODO: This implementation is woefully incomplete.
    for (constraint) |byte| {
        switch (byte) {
            '=', '*', ',', '&' => {},
            'm', 'o', 'X', 'g' => return true,
            else => {},
        }
    } else return false;
}

/// Returns true for asm constraint (e.g. "=*m", "=r") if it accepts a register
///
/// See also TargetInfo::validateOutputConstraint, AArch64TargetInfo::validateAsmConstraint, etc. in Clang
fn constraintAllowsRegister(constraint: []const u8) bool {
    // TODO: This implementation is woefully incomplete.
    for (constraint) |byte| {
        switch (byte) {
            '=', '*', ',', '&' => {},
            'm', 'o' => {},
            else => return true,
        }
    } else return false;
}

/// Appends zero or more LLVM constraints to `llvm_constraints`, returning how many were added.
fn appendConstraints(
    gpa: Allocator,
    llvm_constraints: *std.ArrayList(u8),
    zig_name: []const u8,
    target: *const std.Target,
) error{OutOfMemory}!usize {
    switch (target.cpu.arch) {
        .mips, .mipsel, .mips64, .mips64el => if (mips_clobber_overrides.get(zig_name)) |llvm_tag| {
            const llvm_name = @tagName(llvm_tag);
            try llvm_constraints.ensureUnusedCapacity(gpa, llvm_name.len + 4);
            llvm_constraints.appendSliceAssumeCapacity("~{");
            llvm_constraints.appendSliceAssumeCapacity(llvm_name);
            llvm_constraints.appendSliceAssumeCapacity("},");
            return 1;
        } else if (std.mem.eql(u8, zig_name, "lr")) {
            try llvm_constraints.appendSlice(gpa, "~{ra},");
            return 1;
        },
        else => {},
    }

    // LLVM ignores a register that the CPU does not have, such as `ymm1` without AVX. But the CPU can
    // have a part of it, which the assembly clobbers too.
    const prefix_len: usize, const llvm_prefix: []const u8 = switch (target.cpu.arch) {
        .x86, .x86_64 => if (std.mem.startsWith(u8, zig_name, "zmm") and !target.cpu.has(.x86, .avx512f))
            .{ 3, if (target.cpu.has(.x86, .avx)) "ymm" else "xmm" }
        else if (std.mem.startsWith(u8, zig_name, "ymm") and !target.cpu.has(.x86, .avx))
            .{ 3, "xmm" }
        else
            .{ 0, "" },
        // LLVM calls the scalar registers `sx0` to `sx63`.
        .ve => if (zig_name.len > 1 and zig_name[0] == 's' and std.ascii.isDigit(zig_name[1])) .{ 1, "sx" } else .{ 0, "" },
        else => .{ 0, "" },
    };

    try llvm_constraints.print(gpa, "~{{{s}{s}}},", .{
        llvm_prefix, llvmRegisterName(zig_name, target)[prefix_len..],
    });
    return 1;
}

/// Appends the register at the start of `constraint`, such as `{x0}`, and returns the length of the name.
fn appendRegister(
    gpa: Allocator,
    llvm_constraints: *std.ArrayList(u8),
    constraint: []const u8,
    target: *const std.Target,
) error{OutOfMemory}!usize {
    const name = std.mem.cutPrefix(u8, std.mem.sliceTo(constraint, '}'), "{").?;
    try llvm_constraints.print(gpa, "{{{s}", .{llvmRegisterName(name, target)});
    return name.len;
}

/// LLVM knows some registers only by one name. It ignores a clobber with another one.
fn llvmRegisterName(name: []const u8, target: *const std.Target) []const u8 {
    const names: []const [2][]const u8 = switch (target.cpu.arch) {
        .aarch64, .aarch64_be => &.{ .{ "x29", "fp" }, .{ "x30", "lr" } },
        .arm, .armeb, .thumb, .thumbeb => &.{ .{ "r13", "sp" }, .{ "r14", "lr" }, .{ "r15", "pc" } },
        else => &.{},
    };
    for (names) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    return name;
}

/// LLVM does not support all relevant intrinsics for all targets, so we
/// may need to manually generate a compiler-rt call using a soft type.
fn intrinsicsAllowed(kind: enum { compiler_rt, libc }, scalar_ty: Type, target: *const std.Target) bool {
    if (!scalar_ty.isRuntimeFloat()) return true;
    const bits = scalar_ty.floatBits(target);
    switch (kind) {
        .compiler_rt => {},
        // Since upstream musl/msvc do not actually define the *f128 functions, llvm decides
        // that it is a much better idea to just emit a call to the entirely wrong function as
        // a fallback.  We wouldn't want any linker errors when trying to perform an operation
        // that isn't actually implemented anywhere, now would we!
        .libc => if (bits == 128 and target.cpu.arch.isX86() and !target.abi.isGnu()) return false,
    }
    return switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
        .hard => true,
        .soft => false,
    };
}

fn toLlvmAtomicOrdering(atomic_order: std.lang.AtomicOrder) Builder.AtomicOrdering {
    return switch (atomic_order) {
        .unordered => .unordered,
        .monotonic => .monotonic,
        .acquire => .acquire,
        .release => .release,
        .acq_rel => .acq_rel,
        .seq_cst => .seq_cst,
    };
}

fn toLlvmAtomicRmwBinOp(
    op: std.lang.AtomicRmwOp,
    is_signed: bool,
    is_float: bool,
) Builder.Function.Instruction.AtomicRmw.Operation {
    return switch (op) {
        .Xchg => .xchg,
        .Add => if (is_float) .fadd else return .add,
        .Sub => if (is_float) .fsub else return .sub,
        .And => .@"and",
        .Nand => .nand,
        .Or => .@"or",
        .Xor => .xor,
        .Max => if (is_float) .fmax else if (is_signed) .max else return .umax,
        .Min => if (is_float) .fmin else if (is_signed) .min else return .umin,
    };
}

fn minIntConst(b: *Builder, min_ty: Type, as_ty: Builder.Type, zcu: *const Zcu) Allocator.Error!Builder.Constant {
    const info = min_ty.intInfo(zcu);
    if (info.signedness == .unsigned) {
        return b.intConst(as_ty, 0);
    }
    if (std.math.cast(u6, info.bits - 1)) |shift| {
        const min_val: i64 = @as(i64, std.math.minInt(i64)) >> (63 - shift);
        return b.intConst(as_ty, min_val);
    }
    var res: std.math.big.int.Managed = try .init(zcu.gpa);
    defer res.deinit();
    try res.setTwosCompIntLimit(.min, info.signedness, info.bits);
    return b.bigIntConst(as_ty, res.toConst());
}

fn maxIntConst(b: *Builder, max_ty: Type, as_ty: Builder.Type, zcu: *const Zcu) Allocator.Error!Builder.Constant {
    const info = max_ty.intInfo(zcu);
    switch (info.bits) {
        0 => return b.intConst(as_ty, 0),
        1 => switch (info.signedness) {
            .signed => return b.intConst(as_ty, 0),
            .unsigned => return b.intConst(as_ty, 1),
        },
        else => {},
    }
    const unsigned_bits = switch (info.signedness) {
        .unsigned => info.bits,
        .signed => info.bits - 1,
    };
    if (std.math.cast(u6, unsigned_bits)) |shift| {
        const max_val: u64 = (@as(u64, 1) << shift) - 1;
        return b.intConst(as_ty, max_val);
    }
    var res: std.math.big.int.Managed = try .init(zcu.gpa);
    defer res.deinit();
    try res.setTwosCompIntLimit(.max, info.signedness, info.bits);
    return b.bigIntConst(as_ty, res.toConst());
}

/// On some targets, local values that are in the generic address space must be generated into a
/// different address, space and then cast back to the generic address space.
/// For example, on GPUs local variable declarations must be generated into the local address space.
/// This function returns the address space local values should be generated into.
fn llvmAllocaAddressSpace(target: *const std.Target) Builder.AddrSpace {
    return switch (target.cpu.arch) {
        // On amdgcn, locals should be generated into the private address space.
        // To make Zig not impossible to use, these are then converted to addresses in the
        // generic address space and treates as regular pointers. This is the way that HIP also does it.
        .amdgcn => Builder.AddrSpace.amdgpu.private,
        else => .default,
    };
}

/// Due to an LLVM bug, calls to `@llvm.memset.inline.*` with large constant length arguments cause
/// LLVM to crash. As a mitigation, this function returns `true` if we should avoid emitting a
/// memset call of the given length.
///
/// Most of our call sites are just setting memory to `undefined`, so can simply skip the memset
/// call if we return `true`.
///
/// Upstream issue: https://github.com/llvm/llvm-project/issues/189161
/// Zig issue: https://codeberg.org/ziglang/zig/issues/31701
fn needMemsetWorkaround(fg: *const FuncGen, maybe_len: ?u64) bool {
    if (!fg.disable_intrinsics) {
        // The bug is limited to `@llvm.memset.inline.*`: normal memset calls are fine.
        return false;
    }
    const len = maybe_len orelse {
        // We don't think the length is constant, but a trivial optimization on LLVM's side could
        // turn it into one and potentially trigger the bug. Therefore, always apply the workaround
        // if the length is not a known constant.
        return true;
    };
    // Empirically, the crash first happens at 1048561 bytes, which is 1 MiB less 15 bytes. To be
    // safe (just in case the limit is target-specific or something like that), let's just set the
    // cap at half of that, i.e. 512 KiB.
    return len > 1024 * 512;
}

const mips_clobber_overrides = std.StaticStringMap(enum {
    @"$msair",
    @"$msacsr",
    @"$msaaccess",
    @"$msasave",
    @"$msamodify",
    @"$msarequest",
    @"$msamap",
    @"$msaunmap",
    @"$f0",
    @"$f1",
    @"$f2",
    @"$f3",
    @"$f4",
    @"$f5",
    @"$f6",
    @"$f7",
    @"$f8",
    @"$f9",
    @"$f10",
    @"$f11",
    @"$f12",
    @"$f13",
    @"$f14",
    @"$f15",
    @"$f16",
    @"$f17",
    @"$f18",
    @"$f19",
    @"$f20",
    @"$f21",
    @"$f22",
    @"$f23",
    @"$f24",
    @"$f25",
    @"$f26",
    @"$f27",
    @"$f28",
    @"$f29",
    @"$f30",
    @"$f31",
    @"$fcc0",
    @"$fcc1",
    @"$fcc2",
    @"$fcc3",
    @"$fcc4",
    @"$fcc5",
    @"$fcc6",
    @"$fcc7",
    @"$w0",
    @"$w1",
    @"$w2",
    @"$w3",
    @"$w4",
    @"$w5",
    @"$w6",
    @"$w7",
    @"$w8",
    @"$w9",
    @"$w10",
    @"$w11",
    @"$w12",
    @"$w13",
    @"$w14",
    @"$w15",
    @"$w16",
    @"$w17",
    @"$w18",
    @"$w19",
    @"$w20",
    @"$w21",
    @"$w22",
    @"$w23",
    @"$w24",
    @"$w25",
    @"$w26",
    @"$w27",
    @"$w28",
    @"$w29",
    @"$w30",
    @"$w31",
    @"$0",
    @"$1",
    @"$2",
    @"$3",
    @"$4",
    @"$5",
    @"$6",
    @"$7",
    @"$8",
    @"$9",
    @"$10",
    @"$11",
    @"$12",
    @"$13",
    @"$14",
    @"$15",
    @"$16",
    @"$17",
    @"$18",
    @"$19",
    @"$20",
    @"$21",
    @"$22",
    @"$23",
    @"$24",
    @"$25",
    @"$26",
    @"$27",
    @"$28",
    @"$29",
    @"$30",
    @"$31",
}).initComptime(.{
    .{ "msa_ir", .@"$msair" },
    .{ "msa_csr", .@"$msacsr" },
    .{ "msa_access", .@"$msaaccess" },
    .{ "msa_save", .@"$msasave" },
    .{ "msa_modify", .@"$msamodify" },
    .{ "msa_request", .@"$msarequest" },
    .{ "msa_map", .@"$msamap" },
    .{ "msa_unmap", .@"$msaunmap" },
    .{ "f0", .@"$f0" },
    .{ "f1", .@"$f1" },
    .{ "f2", .@"$f2" },
    .{ "f3", .@"$f3" },
    .{ "f4", .@"$f4" },
    .{ "f5", .@"$f5" },
    .{ "f6", .@"$f6" },
    .{ "f7", .@"$f7" },
    .{ "f8", .@"$f8" },
    .{ "f9", .@"$f9" },
    .{ "f10", .@"$f10" },
    .{ "f11", .@"$f11" },
    .{ "f12", .@"$f12" },
    .{ "f13", .@"$f13" },
    .{ "f14", .@"$f14" },
    .{ "f15", .@"$f15" },
    .{ "f16", .@"$f16" },
    .{ "f17", .@"$f17" },
    .{ "f18", .@"$f18" },
    .{ "f19", .@"$f19" },
    .{ "f20", .@"$f20" },
    .{ "f21", .@"$f21" },
    .{ "f22", .@"$f22" },
    .{ "f23", .@"$f23" },
    .{ "f24", .@"$f24" },
    .{ "f25", .@"$f25" },
    .{ "f26", .@"$f26" },
    .{ "f27", .@"$f27" },
    .{ "f28", .@"$f28" },
    .{ "f29", .@"$f29" },
    .{ "f30", .@"$f30" },
    .{ "f31", .@"$f31" },
    .{ "fcc0", .@"$fcc0" },
    .{ "fcc1", .@"$fcc1" },
    .{ "fcc2", .@"$fcc2" },
    .{ "fcc3", .@"$fcc3" },
    .{ "fcc4", .@"$fcc4" },
    .{ "fcc5", .@"$fcc5" },
    .{ "fcc6", .@"$fcc6" },
    .{ "fcc7", .@"$fcc7" },
    .{ "w0", .@"$w0" },
    .{ "w1", .@"$w1" },
    .{ "w2", .@"$w2" },
    .{ "w3", .@"$w3" },
    .{ "w4", .@"$w4" },
    .{ "w5", .@"$w5" },
    .{ "w6", .@"$w6" },
    .{ "w7", .@"$w7" },
    .{ "w8", .@"$w8" },
    .{ "w9", .@"$w9" },
    .{ "w10", .@"$w10" },
    .{ "w11", .@"$w11" },
    .{ "w12", .@"$w12" },
    .{ "w13", .@"$w13" },
    .{ "w14", .@"$w14" },
    .{ "w15", .@"$w15" },
    .{ "w16", .@"$w16" },
    .{ "w17", .@"$w17" },
    .{ "w18", .@"$w18" },
    .{ "w19", .@"$w19" },
    .{ "w20", .@"$w20" },
    .{ "w21", .@"$w21" },
    .{ "w22", .@"$w22" },
    .{ "w23", .@"$w23" },
    .{ "w24", .@"$w24" },
    .{ "w25", .@"$w25" },
    .{ "w26", .@"$w26" },
    .{ "w27", .@"$w27" },
    .{ "w28", .@"$w28" },
    .{ "w29", .@"$w29" },
    .{ "w30", .@"$w30" },
    .{ "w31", .@"$w31" },
    .{ "r0", .@"$0" },
    .{ "r1", .@"$1" },
    .{ "r2", .@"$2" },
    .{ "r3", .@"$3" },
    .{ "r4", .@"$4" },
    .{ "r5", .@"$5" },
    .{ "r6", .@"$6" },
    .{ "r7", .@"$7" },
    .{ "r8", .@"$8" },
    .{ "r9", .@"$9" },
    .{ "r10", .@"$10" },
    .{ "r11", .@"$11" },
    .{ "r12", .@"$12" },
    .{ "r13", .@"$13" },
    .{ "r14", .@"$14" },
    .{ "r15", .@"$15" },
    .{ "r16", .@"$16" },
    .{ "r17", .@"$17" },
    .{ "r18", .@"$18" },
    .{ "r19", .@"$19" },
    .{ "r20", .@"$20" },
    .{ "r21", .@"$21" },
    .{ "r22", .@"$22" },
    .{ "r23", .@"$23" },
    .{ "r24", .@"$24" },
    .{ "r25", .@"$25" },
    .{ "r26", .@"$26" },
    .{ "r27", .@"$27" },
    .{ "r28", .@"$28" },
    .{ "r29", .@"$29" },
    .{ "r30", .@"$30" },
    .{ "r31", .@"$31" },
});

const std = @import("std");
const Allocator = std.mem.Allocator;
const Builder = std.zig.llvm.Builder;
const assert = std.debug.assert;
const math = std.math;

const aarch64_c_abi = @import("../aarch64/abi.zig");
const arm_c_abi = @import("../arm/abi.zig");
const loongarch_c_abi = @import("../loongarch/abi.zig");
const mips_c_abi = @import("../mips/abi.zig");
const riscv_c_abi = @import("../riscv64/abi.zig");
const s390x_c_abi = @import("../s390x/abi.zig");
const wasm_c_abi = @import("../wasm/abi.zig");
const x86_64_abi = @import("../x86_64/abi.zig");

const Zcu = @import("../../Zcu.zig");
const Air = @import("../../Air.zig");
const Module = @import("../../Module.zig");
const InternPool = @import("../../InternPool.zig");
const Value = @import("../../Value.zig");
const Type = @import("../../Type.zig");
const codegen = @import("../../codegen.zig");

const target_util = @import("../../target.zig");
const libcFloatPrefix = target_util.libcFloatPrefix;
const libcFloatSuffix = target_util.libcFloatSuffix;
const compilerRtIntAbbrev = target_util.compilerRtIntAbbrev;
const compilerRtFloatAbbrev = target_util.compilerRtFloatAbbrev;

const llvm = @import("../llvm.zig");
const Object = llvm.Object;
const optional_layout_version = llvm.optional_layout_version;
