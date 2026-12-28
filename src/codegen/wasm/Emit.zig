const Emit = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

const Wasm = link.File.Wasm;
const Mir = @import("Mir.zig");
const link = @import("../../link.zig");
const Zcu = @import("../../Zcu.zig");
const InternPool = @import("../../InternPool.zig");
const codegen = @import("../../codegen.zig");

mir: Mir,
wasm: *Wasm,
/// The binary representation that will be emitted by this module.
code: *ArrayList(u8),

pub const Error = error{
    OutOfMemory,
};

pub fn lower(emit: *Emit) Error!void {
    const mir = &emit.mir;
    const code = emit.code;
    const wasm = emit.wasm;
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();
    const target = &comp.root_mod.resolved_target.result;
    const is_wasm32 = target.cpu.arch == .wasm32;

    // Write the locals in the prologue of the function body.
    try code.ensureUnusedCapacity(gpa, 5 + mir.locals.len * 6 + 48);

    encodeLocals(code, mir.locals);

    // Stack management section of function prologue.
    const stack_alignment = mir.prologue.flags.stack_alignment;
    if (stack_alignment.toByteUnits()) |align_bytes| {
        const const_op: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
        const sub_op: std.wasm.Opcode = if (is_wasm32) .i32_sub else .i64_sub;
        const and_op: std.wasm.Opcode = if (is_wasm32) .i32_and else .i64_and;
        // load stack pointer
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
        try appendStackPointerGlobalIndex(wasm, code, is_obj);
        if (!mir.prologue.flags.is_leaf) {
            // store stack pointer so we can restore it when we return from the function
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_tee));
            writeUleb128(code, mir.prologue.sp_local);
        }
        // get the total stack size
        const aligned_stack: i64 = @intCast(stack_alignment.forward(mir.prologue.stack_size));
        code.appendAssumeCapacity(@backingInt(const_op));
        writeSleb128(code, aligned_stack);
        // subtract it from the current stack pointer
        code.appendAssumeCapacity(@backingInt(sub_op));
        if (align_bytes != 16) {
            // Get negative stack alignment
            const neg_stack_align = @as(i64, @intCast(align_bytes)) * -1;
            code.appendAssumeCapacity(@backingInt(const_op));
            writeSleb128(code, neg_stack_align);
            // Bitwise-and the value to get the new stack pointer to ensure the
            // pointers are aligned with the abi alignment.
            code.appendAssumeCapacity(@backingInt(and_op));
        }
        if (mir.prologue.flags.is_leaf) {
            // The bottom will be used to calculate all stack pointer offsets.
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_set));
            writeUleb128(code, mir.prologue.bottom_stack_local);
        } else {
            // The bottom will be used to calculate all stack pointer offsets.
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_tee));
            writeUleb128(code, mir.prologue.bottom_stack_local);
            // Store the current stack pointer value into the global stack pointer so other function calls will
            // start from this value instead and not overwrite the current stack.
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
            try appendStackPointerGlobalIndex(wasm, code, is_obj);
        }
    }

    const pic = isPic(wasm);
    const tags = mir.instructions.items(.tag);
    const datas = mir.instructions.items(.data);
    var inst: u32 = 0;

    loop: switch (tags[inst]) {
        .dbg_epilogue_begin => {
            return;
        },
        .block, .loop => {
            const block_type = datas[inst].block_type;
            try code.ensureUnusedCapacity(gpa, 2);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            code.appendAssumeCapacity(@backingInt(block_type));

            inst += 1;
            continue :loop tags[inst];
        },
        .uav_ref => {
            if (is_obj) {
                try uavRefObj(wasm, code, datas[inst].ip_index, 0, is_wasm32);
            } else {
                try uavRefExe(wasm, code, datas[inst].ip_index, 0, is_wasm32);
            }
            inst += 1;
            continue :loop tags[inst];
        },
        .uav_ref_off => {
            const extra = mir.extraData(Mir.UavRefOff, datas[inst].payload).data;
            if (is_obj) {
                try uavRefObj(wasm, code, extra.value, extra.offset, is_wasm32);
            } else {
                try uavRefExe(wasm, code, extra.value, extra.offset, is_wasm32);
            }
            inst += 1;
            continue :loop tags[inst];
        },
        .nav_ref => {
            try navRefOff(wasm, code, .{ .nav_index = datas[inst].nav_index, .offset = 0 }, is_wasm32);
            inst += 1;
            continue :loop tags[inst];
        },
        .nav_ref_off => {
            try navRefOff(wasm, code, mir.extraData(Mir.NavRefOff, datas[inst].payload).data, is_wasm32);
            inst += 1;
            continue :loop tags[inst];
        },
        .tls_nav_ref => {
            try tlsNavRef(wasm, code, datas[inst].nav_index, is_wasm32);
            inst += 1;
            continue :loop tags[inst];
        },
        .func_ref => {
            const nav_index = datas[inst].nav_index;
            if (is_obj and pic and comp.zcu.?.intern_pool.getNav(nav_index).getExtern(&comp.zcu.?.intern_pool) != null) {
                try gotRefObj(wasm, code, .{ .function_nav = nav_index }, 0, is_wasm32);
                inst += 1;
                continue :loop tags[inst];
            }
            if (wasm.navGotImport(nav_index)) |got| {
                try gotRefExe(wasm, code, got, 0, is_wasm32);
                inst += 1;
                continue :loop tags[inst];
            }
            try code.ensureUnusedCapacity(gpa, 11);
            const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
            code.appendAssumeCapacity(@backingInt(opcode));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .function_nav = datas[inst].nav_index },
                    .tag = if (pic)
                        if (is_wasm32) .table_index_rel_sleb else .table_index_rel_sleb64
                    else if (is_wasm32) .table_index_sleb else .table_index_sleb64,
                    .addend = 0,
                });
                appendSlebRelocPlaceholder(code, is_wasm32);
            } else {
                const table_index = if (wasm.isNullFunctionNav(datas[inst].nav_index)) 0 else table_index: {
                    const function_index = Wasm.OutputFunctionIndex.fromIpNav(wasm, datas[inst].nav_index);
                    break :table_index wasm.functionTableBase() +
                        @as(u32, @intCast(wasm.flush_buffer.indirect_function_table.getIndex(function_index).?));
                };
                if (is_wasm32) {
                    writeSleb128(code, @as(i32, @bitCast(table_index)));
                } else {
                    writeSleb128(code, @as(i64, table_index));
                }
            }
            if (pic and !wasm.isNullFunctionNav(nav_index)) {
                try addBase(wasm, code, wasm.preloaded_strings.__table_base, is_wasm32);
            }
            inst += 1;
            continue :loop tags[inst];
        },
        .dbg_line => {
            inst += 1;
            continue :loop tags[inst];
        },
        .errors_len => {
            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
            // MIR is lowered during flush, so there is indeed only one thread at this time.
            const errors_len = 1 + comp.zcu.?.intern_pool.global_error_set.getNamesFromMainThread().len;
            writeSleb128(code, errors_len);

            inst += 1;
            continue :loop tags[inst];
        },
        .error_name_table_ref => {
            try code.ensureUnusedCapacity(gpa, 11);
            const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
            code.appendAssumeCapacity(@backingInt(opcode));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .data_resolution = .__zig_error_name_table },
                    .tag = addrRelocTag(wasm, is_wasm32),
                    .addend = 0,
                });
                appendSlebRelocPlaceholder(code, is_wasm32);
            } else {
                const addr = wasm.errorNameTableAddr();
                writeAddrSleb128(code, addr, is_wasm32);
            }
            if (pic) try addBase(wasm, code, wasm.preloaded_strings.__memory_base, is_wasm32);

            inst += 1;
            continue :loop tags[inst];
        },
        .br_if, .br, .memory_grow, .memory_size, .cont_new, .@"suspend" => {
            try code.ensureUnusedCapacity(gpa, 11);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            writeUleb128(code, datas[inst].label);

            inst += 1;
            continue :loop tags[inst];
        },
        .cont_bind, .@"switch" => {
            const pair = mir.extraData(Mir.IndexPair, datas[inst].payload).data;
            try code.ensureUnusedCapacity(gpa, 16);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            writeUleb128(code, pair.first);
            writeUleb128(code, pair.second);

            inst += 1;
            continue :loop tags[inst];
        },
        .@"resume", .resume_throw_ref => {
            try code.ensureUnusedCapacity(gpa, 16);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            writeUleb128(code, datas[inst].label);
            writeUleb128(code, @as(u32, 0));

            inst += 1;
            continue :loop tags[inst];
        },
        .resume_throw => {
            const pair = mir.extraData(Mir.IndexPair, datas[inst].payload).data;
            try code.ensureUnusedCapacity(gpa, 21);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            writeUleb128(code, pair.first);
            writeUleb128(code, pair.second);
            writeUleb128(code, @as(u32, 0));

            inst += 1;
            continue :loop tags[inst];
        },

        .local_get, .local_set, .local_tee => {
            try code.ensureUnusedCapacity(gpa, 11);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            writeUleb128(code, datas[inst].local);

            inst += 1;
            continue :loop tags[inst];
        },

        .br_table => {
            const extra_index = datas[inst].payload;
            const extra = mir.extraData(Mir.JumpTable, extra_index);
            const labels = mir.extra[extra.end..][0..extra.data.length];
            try code.ensureUnusedCapacity(gpa, 11 + 10 * labels.len);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_table));
            // -1 because default label is not part of length/depth.
            writeUleb128(code, extra.data.length - 1);
            for (labels) |label| writeUleb128(code, label);

            inst += 1;
            continue :loop tags[inst];
        },

        .call_nav, .return_call_nav => {
            try code.ensureUnusedCapacity(gpa, 6);
            const op: std.wasm.Opcode = if (tags[inst] == .return_call_nav) .return_call else .call;
            code.appendAssumeCapacity(@backingInt(op));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .function_nav = datas[inst].nav_index },
                    .tag = .function_index_leb,
                    .addend = 0,
                });
                appendUlebRelocPlaceholder(code);
            } else {
                appendOutputFunctionIndex(code, wasm.flush_buffer.callTarget(wasm, datas[inst].nav_index));
            }

            inst += 1;
            continue :loop tags[inst];
        },

        .call_indirect, .return_call_indirect => {
            try code.ensureUnusedCapacity(gpa, 11);
            const op: std.wasm.Opcode = if (tags[inst] == .return_call_indirect) .return_call_indirect else .call_indirect;
            const fn_info = comp.zcu.?.typeToFunc(.fromInterned(datas[inst].ip_index)).?;
            const func_ty_index = wasm.getExistingFunctionType(
                fn_info.cc,
                fn_info.param_types.get(&comp.zcu.?.intern_pool),
                .fromInterned(fn_info.return_type),
                fn_info.is_var_args,
                target,
            ).?;
            if (is_obj) {
                code.appendAssumeCapacity(@backingInt(op));
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .type_index = func_ty_index },
                    .tag = .type_index_leb,
                    .addend = 0,
                });
                appendUlebRelocPlaceholder(code);
                // The relocation tells the linker that the code needs the table. Like in LLVM, older
                // CPUs only accept a zero byte.
                if (target.cpu.has(.wasm, .call_indirect_overlong)) {
                    try wasm.zcu_relocations.append(gpa, .{
                        .offset = @intCast(code.items.len),
                        .pointee = .indirect_function_table,
                        .tag = .table_number_leb,
                        .addend = 0,
                    });
                    appendUlebRelocPlaceholder(code);
                    inst += 1;
                    continue :loop tags[inst];
                }
            } else {
                const index: Wasm.Flush.FuncTypeIndex = @fromBackingInt(@intCast(wasm.flush_buffer.func_types.getIndex(func_ty_index) orelse {
                    // In this case we tried to call a function pointer for
                    // which the type signature does not match any function
                    // body or function import in the entire wasm executable.
                    //
                    // Since there is no way to create a reference to a
                    // function without it being in the function table or
                    // import table, this instruction is unreachable.
                    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.@"unreachable"));
                    inst += 1;
                    continue :loop tags[inst];
                }));
                code.appendAssumeCapacity(@backingInt(op));
                writeUleb128(code, @backingInt(index));
            }
            const table_index = if (is_obj) null else wasm.functionTableIndex();
            writeUleb128(code, if (table_index) |i| @backingInt(i) else 0);

            inst += 1;
            continue :loop tags[inst];
        },

        .call_tag_index => {
            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .tag_function = datas[inst].ip_index },
                    .tag = .function_index_leb,
                    .addend = 0,
                });
                appendUlebRelocPlaceholder(code);
            } else {
                appendOutputFunctionIndex(code, .fromTagIndexType(wasm, datas[inst].ip_index));
            }

            inst += 1;
            continue :loop tags[inst];
        },

        .enum_tag_name_table_ref => {
            try code.ensureUnusedCapacity(gpa, 11);
            const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
            code.appendAssumeCapacity(@backingInt(opcode));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .data_resolution = .__zig_tag_name_table },
                    .tag = addrRelocTag(wasm, is_wasm32),
                    .addend = @intCast(wasm.tagIndexTableOffset(datas[inst].ip_index)),
                });
                appendSlebRelocPlaceholder(code, is_wasm32);
            } else {
                const addr = wasm.tagIndexTableAddr(datas[inst].ip_index);
                writeAddrSleb128(code, addr, is_wasm32);
            }
            if (pic) try addBase(wasm, code, wasm.preloaded_strings.__memory_base, is_wasm32);

            inst += 1;
            continue :loop tags[inst];
        },

        .call_intrinsic => {
            // Although this currently uses `wasm.internString`, note that it
            // *could* be changed to directly index into a preloaded strings
            // table initialized based on the `Mir.Intrinsic` enum.
            const symbol_name = try wasm.internString(@tagName(datas[inst].intrinsic));

            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .function_name = symbol_name },
                    .tag = .function_index_leb,
                    .addend = 0,
                });
                appendUlebRelocPlaceholder(code);
            } else {
                appendOutputFunctionIndex(code, .fromSymbolName(wasm, symbol_name));
            }

            inst += 1;
            continue :loop tags[inst];
        },

        .global_get, .global_set => {
            const symbol_name = try wasm.internString(datas[inst].str.toSlice(&comp.zcu.?.intern_pool));
            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            if (is_obj) {
                try wasm.zcu_relocations.append(gpa, .{
                    .offset = @intCast(code.items.len),
                    .pointee = .{ .global_name = symbol_name },
                    .tag = .global_index_leb,
                    .addend = 0,
                });
                appendUlebRelocPlaceholder(code);
            } else {
                writeUleb128(code, @backingInt(Wasm.GlobalIndex.fromSymbolName(wasm, symbol_name)));
            }

            inst += 1;
            continue :loop tags[inst];
        },

        .global_set_sp => {
            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
            try appendStackPointerGlobalIndex(wasm, code, is_obj);

            inst += 1;
            continue :loop tags[inst];
        },

        .f32_const => {
            try code.ensureUnusedCapacity(gpa, 5);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.f32_const));
            std.mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), @bitCast(datas[inst].float32), .little);

            inst += 1;
            continue :loop tags[inst];
        },

        .f64_const => {
            try code.ensureUnusedCapacity(gpa, 9);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.f64_const));
            const float64 = mir.extraData(Mir.Float64, datas[inst].payload).data;
            std.mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), float64.toInt(), .little);

            inst += 1;
            continue :loop tags[inst];
        },
        .i32_const => {
            try code.ensureUnusedCapacity(gpa, 6);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
            writeSleb128(code, datas[inst].imm32);

            inst += 1;
            continue :loop tags[inst];
        },
        .i64_const => {
            try code.ensureUnusedCapacity(gpa, 11);
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_const));
            const int64: i64 = @bitCast(mir.extraData(Mir.Imm64, datas[inst].payload).data.toInt());
            writeSleb128(code, int64);

            inst += 1;
            continue :loop tags[inst];
        },

        .i32_load,
        .i64_load,
        .f32_load,
        .f64_load,
        .i32_load8_s,
        .i32_load8_u,
        .i32_load16_s,
        .i32_load16_u,
        .i64_load8_s,
        .i64_load8_u,
        .i64_load16_s,
        .i64_load16_u,
        .i64_load32_s,
        .i64_load32_u,
        .i32_store,
        .i64_store,
        .f32_store,
        .f64_store,
        .i32_store8,
        .i32_store16,
        .i64_store8,
        .i64_store16,
        .i64_store32,
        => {
            try code.ensureUnusedCapacity(gpa, 1 + 20);
            code.appendAssumeCapacity(@backingInt(tags[inst]));
            encodeMemArg(code, mir.extraData(Mir.MemArg, datas[inst].payload).data);
            inst += 1;
            continue :loop tags[inst];
        },

        .end,
        .@"return",
        .@"unreachable",
        .drop,
        .select,
        .i32_eqz,
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_lt_u,
        .i32_gt_s,
        .i32_gt_u,
        .i32_le_s,
        .i32_le_u,
        .i32_ge_s,
        .i32_ge_u,
        .i64_eqz,
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_lt_u,
        .i64_gt_s,
        .i64_gt_u,
        .i64_le_s,
        .i64_le_u,
        .i64_ge_s,
        .i64_ge_u,
        .f32_eq,
        .f32_ne,
        .f32_lt,
        .f32_gt,
        .f32_le,
        .f32_ge,
        .f64_eq,
        .f64_ne,
        .f64_lt,
        .f64_gt,
        .f64_le,
        .f64_ge,
        .i32_add,
        .i32_sub,
        .i32_mul,
        .i32_div_s,
        .i32_div_u,
        .i32_and,
        .i32_or,
        .i32_xor,
        .i32_shl,
        .i32_shr_s,
        .i32_shr_u,
        .i32_rotl,
        .i32_rotr,
        .i64_add,
        .i64_sub,
        .i64_mul,
        .i64_div_s,
        .i64_div_u,
        .i64_and,
        .i64_or,
        .i64_xor,
        .i64_shl,
        .i64_shr_s,
        .i64_shr_u,
        .i64_rotl,
        .i64_rotr,
        .f32_abs,
        .f32_neg,
        .f32_ceil,
        .f32_floor,
        .f32_trunc,
        .f32_nearest,
        .f32_sqrt,
        .f32_add,
        .f32_sub,
        .f32_mul,
        .f32_div,
        .f32_min,
        .f32_max,
        .f32_copysign,
        .f64_abs,
        .f64_neg,
        .f64_ceil,
        .f64_floor,
        .f64_trunc,
        .f64_nearest,
        .f64_sqrt,
        .f64_add,
        .f64_sub,
        .f64_mul,
        .f64_div,
        .f64_min,
        .f64_max,
        .f64_copysign,
        .i32_wrap_i64,
        .i64_extend_i32_s,
        .i64_extend_i32_u,
        .i32_extend8_s,
        .i32_extend16_s,
        .i64_extend8_s,
        .i64_extend16_s,
        .i64_extend32_s,
        .f32_demote_f64,
        .f64_promote_f32,
        .i32_reinterpret_f32,
        .i64_reinterpret_f64,
        .f32_reinterpret_i32,
        .f64_reinterpret_i64,
        .i32_trunc_f32_s,
        .i32_trunc_f32_u,
        .i32_trunc_f64_s,
        .i32_trunc_f64_u,
        .i64_trunc_f32_s,
        .i64_trunc_f32_u,
        .i64_trunc_f64_s,
        .i64_trunc_f64_u,
        .f32_convert_i32_s,
        .f32_convert_i32_u,
        .f32_convert_i64_s,
        .f32_convert_i64_u,
        .f64_convert_i32_s,
        .f64_convert_i32_u,
        .f64_convert_i64_s,
        .f64_convert_i64_u,
        .i32_rem_s,
        .i32_rem_u,
        .i64_rem_s,
        .i64_rem_u,
        .i32_popcnt,
        .i64_popcnt,
        .i32_clz,
        .i32_ctz,
        .i64_clz,
        .i64_ctz,
        => {
            try code.append(gpa, @backingInt(tags[inst]));
            inst += 1;
            continue :loop tags[inst];
        },

        .misc_prefix => {
            try code.ensureUnusedCapacity(gpa, 6 + 6);
            const extra_index = datas[inst].payload;
            const opcode = mir.extra[extra_index];
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
            writeUleb128(code, opcode);
            switch (@as(std.wasm.MiscOpcode, @fromBackingInt(@intCast(opcode)))) {
                // bulk-memory opcodes
                .data_drop => {
                    const segment = mir.extra[extra_index + 1];
                    writeUleb128(code, segment);

                    inst += 1;
                    continue :loop tags[inst];
                },
                .memory_init => {
                    const segment = mir.extra[extra_index + 1];
                    writeUleb128(code, segment);
                    writeUleb128(code, @as(u32, 0)); // memory index

                    inst += 1;
                    continue :loop tags[inst];
                },
                .memory_fill => {
                    writeUleb128(code, @as(u32, 0)); // memory index

                    inst += 1;
                    continue :loop tags[inst];
                },
                .memory_copy => {
                    writeUleb128(code, @as(u32, 0)); // dst memory index
                    writeUleb128(code, @as(u32, 0)); // src memory index

                    inst += 1;
                    continue :loop tags[inst];
                },

                // nontrapping-float-to-int-conversion opcodes
                .i32_trunc_sat_f32_s,
                .i32_trunc_sat_f32_u,
                .i32_trunc_sat_f64_s,
                .i32_trunc_sat_f64_u,
                .i64_trunc_sat_f32_s,
                .i64_trunc_sat_f32_u,
                .i64_trunc_sat_f64_s,
                .i64_trunc_sat_f64_u,
                // wide-arithmetic opcodes
                .i64_add128,
                .i64_sub128,
                .i64_mul_wide_s,
                .i64_mul_wide_u,
                => {
                    inst += 1;
                    continue :loop tags[inst];
                },

                .table_init => @panic("TODO"),
                .elem_drop => @panic("TODO"),
                .table_copy => @panic("TODO"),
                .table_grow => @panic("TODO"),
                .table_size => @panic("TODO"),
                .table_fill => @panic("TODO"),

                _ => unreachable,
            }
            comptime unreachable;
        },
        .simd_prefix => {
            try code.ensureUnusedCapacity(gpa, 6 + 20 + 1);
            const extra_index = datas[inst].payload;
            const opcode = mir.extra[extra_index];
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.simd_prefix));
            writeUleb128(code, opcode);
            switch (@as(std.wasm.SimdOpcode, @fromBackingInt(@intCast(opcode)))) {
                .v128_store,
                .v128_load,
                .v128_load8x8_s,
                .v128_load8x8_u,
                .v128_load16x4_s,
                .v128_load16x4_u,
                .v128_load32x2_s,
                .v128_load32x2_u,
                .v128_load8_splat,
                .v128_load16_splat,
                .v128_load32_splat,
                .v128_load64_splat,
                .v128_load32_zero,
                .v128_load64_zero,
                => {
                    encodeMemArg(code, mir.extraData(Mir.MemArg, extra_index + 1).data);
                    inst += 1;
                    continue :loop tags[inst];
                },
                .v128_load8_lane,
                .v128_load16_lane,
                .v128_load32_lane,
                .v128_load64_lane,
                .v128_store8_lane,
                .v128_store16_lane,
                .v128_store32_lane,
                .v128_store64_lane,
                => {
                    const extra = mir.extraData(Mir.MemArg, extra_index + 1);
                    encodeMemArg(code, extra.data);
                    code.appendAssumeCapacity(@intCast(mir.extra[extra.end]));
                    inst += 1;
                    continue :loop tags[inst];
                },
                .v128_const, .i8x16_shuffle => {
                    code.appendSliceAssumeCapacity(std.mem.asBytes(mir.extra[extra_index + 1 ..][0..4]));
                    inst += 1;
                    continue :loop tags[inst];
                },
                .i8x16_extract_lane_s,
                .i8x16_extract_lane_u,
                .i8x16_replace_lane,
                .i16x8_extract_lane_s,
                .i16x8_extract_lane_u,
                .i16x8_replace_lane,
                .i32x4_extract_lane,
                .i32x4_replace_lane,
                .i64x2_extract_lane,
                .i64x2_replace_lane,
                .f32x4_extract_lane,
                .f32x4_replace_lane,
                .f64x2_extract_lane,
                .f64x2_replace_lane,
                => {
                    code.appendAssumeCapacity(@intCast(mir.extra[extra_index + 1]));
                    inst += 1;
                    continue :loop tags[inst];
                },
                .i8x16_swizzle,
                .i8x16_splat,
                .i16x8_splat,
                .i32x4_splat,
                .i64x2_splat,
                .f32x4_splat,
                .f64x2_splat,
                .i8x16_eq,
                .i16x8_eq,
                .i32x4_eq,
                .i8x16_ne,
                .i16x8_ne,
                .i32x4_ne,
                .i8x16_lt_s,
                .i16x8_lt_s,
                .i32x4_lt_s,
                .i8x16_lt_u,
                .i16x8_lt_u,
                .i32x4_lt_u,
                .i8x16_gt_s,
                .i16x8_gt_s,
                .i32x4_gt_s,
                .i8x16_gt_u,
                .i16x8_gt_u,
                .i32x4_gt_u,
                .i8x16_le_s,
                .i16x8_le_s,
                .i32x4_le_s,
                .i8x16_le_u,
                .i16x8_le_u,
                .i32x4_le_u,
                .i8x16_ge_s,
                .i16x8_ge_s,
                .i32x4_ge_s,
                .i8x16_ge_u,
                .i16x8_ge_u,
                .i32x4_ge_u,
                .f32x4_eq,
                .f64x2_eq,
                .f32x4_ne,
                .f64x2_ne,
                .f32x4_lt,
                .f64x2_lt,
                .f32x4_gt,
                .f64x2_gt,
                .f32x4_le,
                .f64x2_le,
                .f32x4_ge,
                .f64x2_ge,
                .v128_not,
                .v128_and,
                .v128_andnot,
                .v128_or,
                .v128_xor,
                .v128_bitselect,
                .v128_any_true,
                .f32x4_demote_f64x2_zero,
                .f64x2_promote_low_f32x4,
                .i8x16_abs,
                .i16x8_abs,
                .i32x4_abs,
                .i64x2_abs,
                .i8x16_neg,
                .i16x8_neg,
                .i32x4_neg,
                .i64x2_neg,
                .i8x16_popcnt,
                .i16x8_q15mulr_sat_s,
                .i8x16_all_true,
                .i16x8_all_true,
                .i32x4_all_true,
                .i64x2_all_true,
                .i8x16_bitmask,
                .i16x8_bitmask,
                .i32x4_bitmask,
                .i64x2_bitmask,
                .i8x16_narrow_i16x8_s,
                .i16x8_narrow_i32x4_s,
                .i8x16_narrow_i16x8_u,
                .i16x8_narrow_i32x4_u,
                .f32x4_ceil,
                .i16x8_extend_low_i8x16_s,
                .i32x4_extend_low_i16x8_s,
                .i64x2_extend_low_i32x4_s,
                .f32x4_floor,
                .i16x8_extend_high_i8x16_s,
                .i32x4_extend_high_i16x8_s,
                .i64x2_extend_high_i32x4_s,
                .f32x4_trunc,
                .i16x8_extend_low_i8x16_u,
                .i32x4_extend_low_i16x8_u,
                .i64x2_extend_low_i32x4_u,
                .f32x4_nearest,
                .i16x8_extend_high_i8x16_u,
                .i32x4_extend_high_i16x8_u,
                .i64x2_extend_high_i32x4_u,
                .i8x16_shl,
                .i16x8_shl,
                .i32x4_shl,
                .i64x2_shl,
                .i8x16_shr_s,
                .i16x8_shr_s,
                .i32x4_shr_s,
                .i64x2_shr_s,
                .i8x16_shr_u,
                .i16x8_shr_u,
                .i32x4_shr_u,
                .i64x2_shr_u,
                .i8x16_add,
                .i16x8_add,
                .i32x4_add,
                .i64x2_add,
                .i8x16_add_sat_s,
                .i16x8_add_sat_s,
                .i8x16_add_sat_u,
                .i16x8_add_sat_u,
                .i8x16_sub,
                .i16x8_sub,
                .i32x4_sub,
                .i64x2_sub,
                .i8x16_sub_sat_s,
                .i16x8_sub_sat_s,
                .i8x16_sub_sat_u,
                .i16x8_sub_sat_u,
                .f64x2_ceil,
                .f64x2_nearest,
                .f64x2_floor,
                .i16x8_mul,
                .i32x4_mul,
                .i64x2_mul,
                .i8x16_min_s,
                .i16x8_min_s,
                .i32x4_min_s,
                .i64x2_eq,
                .i8x16_min_u,
                .i16x8_min_u,
                .i32x4_min_u,
                .i64x2_ne,
                .i8x16_max_s,
                .i16x8_max_s,
                .i32x4_max_s,
                .i64x2_lt_s,
                .i8x16_max_u,
                .i16x8_max_u,
                .i32x4_max_u,
                .i64x2_gt_s,
                .f64x2_trunc,
                .i32x4_dot_i16x8_s,
                .i64x2_le_s,
                .i8x16_avgr_u,
                .i16x8_avgr_u,
                .i64x2_ge_s,
                .i16x8_extadd_pairwise_i8x16_s,
                .i16x8_extmul_low_i8x16_s,
                .i32x4_extmul_low_i16x8_s,
                .i64x2_extmul_low_i32x4_s,
                .i16x8_extadd_pairwise_i8x16_u,
                .i16x8_extmul_high_i8x16_s,
                .i32x4_extmul_high_i16x8_s,
                .i64x2_extmul_high_i32x4_s,
                .i32x4_extadd_pairwise_i16x8_s,
                .i16x8_extmul_low_i8x16_u,
                .i32x4_extmul_low_i16x8_u,
                .i64x2_extmul_low_i32x4_u,
                .i32x4_extadd_pairwise_i16x8_u,
                .i16x8_extmul_high_i8x16_u,
                .i32x4_extmul_high_i16x8_u,
                .i64x2_extmul_high_i32x4_u,
                .f32x4_abs,
                .f64x2_abs,
                .f32x4_neg,
                .f64x2_neg,
                .f32x4_sqrt,
                .f64x2_sqrt,
                .f32x4_add,
                .f64x2_add,
                .f32x4_sub,
                .f64x2_sub,
                .f32x4_mul,
                .f64x2_mul,
                .f32x4_div,
                .f64x2_div,
                .f32x4_min,
                .f64x2_min,
                .f32x4_max,
                .f64x2_max,
                .f32x4_pmin,
                .f64x2_pmin,
                .f32x4_pmax,
                .f64x2_pmax,
                .i32x4_trunc_sat_f32x4_s,
                .i32x4_trunc_sat_f32x4_u,
                .f32x4_convert_i32x4_s,
                .f32x4_convert_i32x4_u,
                .i32x4_trunc_sat_f64x2_s_zero,
                .i32x4_trunc_sat_f64x2_u_zero,
                .f64x2_convert_low_i32x4_s,
                .f64x2_convert_low_i32x4_u,
                .i8x16_relaxed_swizzle,
                .i32x4_relaxed_trunc_f32x4_s,
                .i32x4_relaxed_trunc_f32x4_u,
                .i32x4_relaxed_trunc_f64x2_s_zero,
                .i32x4_relaxed_trunc_f64x2_u_zero,
                .f32x4_relaxed_madd,
                .f32x4_relaxed_nmadd,
                .f64x2_relaxed_madd,
                .f64x2_relaxed_nmadd,
                .i8x16_relaxed_laneselect,
                .i16x8_relaxed_laneselect,
                .i32x4_relaxed_laneselect,
                .i64x2_relaxed_laneselect,
                .f32x4_relaxed_min,
                .f32x4_relaxed_max,
                .f64x2_relaxed_min,
                .f64x2_relaxed_max,
                .i16x8_relaxed_q15mulr_s,
                .i16x8_relaxed_dot_i8x16_i7x16_s,
                .i32x4_relaxed_dot_i8x16_i7x16_add_s,
                .f32x4_relaxed_dot_bf16x8_add_f32x4,
                => {
                    inst += 1;
                    continue :loop tags[inst];
                },
            }
            comptime unreachable;
        },
        .atomics_prefix => {
            try code.ensureUnusedCapacity(gpa, 6 + 20);

            const extra_index = datas[inst].payload;
            const opcode = mir.extra[extra_index];
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
            writeUleb128(code, opcode);
            switch (@as(std.wasm.AtomicsOpcode, @fromBackingInt(@intCast(opcode)))) {
                .i32_atomic_load,
                .i64_atomic_load,
                .i32_atomic_load8_u,
                .i32_atomic_load16_u,
                .i64_atomic_load8_u,
                .i64_atomic_load16_u,
                .i64_atomic_load32_u,
                .i32_atomic_store,
                .i64_atomic_store,
                .i32_atomic_store8,
                .i32_atomic_store16,
                .i64_atomic_store8,
                .i64_atomic_store16,
                .i64_atomic_store32,
                .i32_atomic_rmw_add,
                .i64_atomic_rmw_add,
                .i32_atomic_rmw8_add_u,
                .i32_atomic_rmw16_add_u,
                .i64_atomic_rmw8_add_u,
                .i64_atomic_rmw16_add_u,
                .i64_atomic_rmw32_add_u,
                .i32_atomic_rmw_sub,
                .i64_atomic_rmw_sub,
                .i32_atomic_rmw8_sub_u,
                .i32_atomic_rmw16_sub_u,
                .i64_atomic_rmw8_sub_u,
                .i64_atomic_rmw16_sub_u,
                .i64_atomic_rmw32_sub_u,
                .i32_atomic_rmw_and,
                .i64_atomic_rmw_and,
                .i32_atomic_rmw8_and_u,
                .i32_atomic_rmw16_and_u,
                .i64_atomic_rmw8_and_u,
                .i64_atomic_rmw16_and_u,
                .i64_atomic_rmw32_and_u,
                .i32_atomic_rmw_or,
                .i64_atomic_rmw_or,
                .i32_atomic_rmw8_or_u,
                .i32_atomic_rmw16_or_u,
                .i64_atomic_rmw8_or_u,
                .i64_atomic_rmw16_or_u,
                .i64_atomic_rmw32_or_u,
                .i32_atomic_rmw_xor,
                .i64_atomic_rmw_xor,
                .i32_atomic_rmw8_xor_u,
                .i32_atomic_rmw16_xor_u,
                .i64_atomic_rmw8_xor_u,
                .i64_atomic_rmw16_xor_u,
                .i64_atomic_rmw32_xor_u,
                .i32_atomic_rmw_xchg,
                .i64_atomic_rmw_xchg,
                .i32_atomic_rmw8_xchg_u,
                .i32_atomic_rmw16_xchg_u,
                .i64_atomic_rmw8_xchg_u,
                .i64_atomic_rmw16_xchg_u,
                .i64_atomic_rmw32_xchg_u,

                .i32_atomic_rmw_cmpxchg,
                .i64_atomic_rmw_cmpxchg,
                .i32_atomic_rmw8_cmpxchg_u,
                .i32_atomic_rmw16_cmpxchg_u,
                .i64_atomic_rmw8_cmpxchg_u,
                .i64_atomic_rmw16_cmpxchg_u,
                .i64_atomic_rmw32_cmpxchg_u,
                .memory_atomic_notify,
                .memory_atomic_wait32,
                .memory_atomic_wait64,
                => {
                    const mem_arg = mir.extraData(Mir.MemArg, extra_index + 1).data;
                    encodeMemArg(code, mem_arg);
                    inst += 1;
                    continue :loop tags[inst];
                },
                .atomic_fence => {
                    // Hard-codes memory index 0 since multi-memory proposal is
                    // not yet accepted nor implemented.
                    const memory_index: u32 = 0;
                    writeUleb128(code, memory_index);
                    inst += 1;
                    continue :loop tags[inst];
                },
            }
            comptime unreachable;
        },
    }
    comptime unreachable;
}

/// Asserts `code` has at least `5 + locals.len * 6` bytes of unused capacity.
pub fn encodeLocals(code: *ArrayList(u8), locals: []const std.wasm.Valtype) void {
    Mir.Optimize.encodeLocals(code, locals);
}

/// Asserts 20 unused capacity.
fn encodeMemArg(code: *ArrayList(u8), mem_arg: Mir.MemArg) void {
    assert(code.unusedCapacitySlice().len >= 20);
    writeUleb128(code, mem_arg.alignment.toLog2Units());
    writeUleb128(code, mem_arg.offset);
}

fn uavRefObj(wasm: *Wasm, code: *ArrayList(u8), value: InternPool.Index, offset: u64, is_wasm32: bool) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;

    try code.ensureUnusedCapacity(gpa, 11);
    code.appendAssumeCapacity(@backingInt(opcode));

    try wasm.zcu_relocations.append(gpa, .{
        .offset = @intCast(code.items.len),
        .pointee = .{ .data_uav = value },
        .tag = addrRelocTag(wasm, is_wasm32),
        .addend = wasm.relocAddend(offset),
    });
    appendSlebRelocPlaceholder(code, is_wasm32);
    if (isPic(wasm)) try addBase(wasm, code, wasm.preloaded_strings.__memory_base, is_wasm32);
}

fn uavRefExe(wasm: *Wasm, code: *ArrayList(u8), value: InternPool.Index, offset: u64, is_wasm32: bool) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;

    try code.ensureUnusedCapacity(gpa, 11);
    code.appendAssumeCapacity(@backingInt(opcode));

    const addr = wasm.uavAddr(value);
    writeAddrSleb128(code, addr +% offset, is_wasm32);
    if (isPic(wasm)) try addBase(wasm, code, wasm.preloaded_strings.__memory_base, is_wasm32);
}

/// Whether the code must not contain addresses that are only known at run time.
fn isPic(wasm: *const Wasm) bool {
    return if (wasm.base.isRelocatable()) wasm.base.comp.root_mod.pic else wasm.pic != .none;
}

fn addrRelocTag(wasm: *const Wasm, is_wasm32: bool) Wasm.Object.RelocationType {
    if (isPic(wasm)) return if (is_wasm32) .memory_addr_rel_sleb else .memory_addr_rel_sleb64;
    return if (is_wasm32) .memory_addr_sleb else .memory_addr_sleb64;
}

/// Adds `__memory_base` or `__table_base` to the value on the stack.
fn addBase(wasm: *Wasm, code: *ArrayList(u8), base: Wasm.String, is_wasm32: bool) !void {
    const gpa = wasm.base.comp.gpa;
    try code.ensureUnusedCapacity(gpa, 7);
    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
    if (wasm.base.isRelocatable()) {
        try wasm.zcu_relocations.append(gpa, .{
            .offset = @intCast(code.items.len),
            .pointee = .{ .global_name = base },
            .tag = .global_index_leb,
            .addend = 0,
        });
        appendUlebRelocPlaceholder(code);
    } else {
        writeUleb128(code, @backingInt(Wasm.GlobalIndex.fromSymbolName(wasm, base)));
    }
    code.appendAssumeCapacity(@backingInt(@as(std.wasm.Opcode, if (is_wasm32) .i32_add else .i64_add)));
}

/// The address of an extern, which another module can define.
fn gotRefObj(
    wasm: *Wasm,
    code: *ArrayList(u8),
    pointee: Wasm.ZcuRelocation.Pointee,
    offset: u64,
    is_wasm32: bool,
) !void {
    const gpa = wasm.base.comp.gpa;
    try code.ensureUnusedCapacity(gpa, 6);
    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
    try wasm.zcu_relocations.append(gpa, .{
        .offset = @intCast(code.items.len),
        .pointee = pointee,
        .tag = .global_index_leb,
        .addend = 0,
    });
    appendUlebRelocPlaceholder(code);
    try addOffset(gpa, code, offset, is_wasm32);
}

fn gotRefExe(wasm: *Wasm, code: *ArrayList(u8), got: Wasm.GotGlobal, offset: u64, is_wasm32: bool) !void {
    const gpa = wasm.base.comp.gpa;
    try code.ensureUnusedCapacity(gpa, 6);
    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
    writeUleb128(code, @backingInt(Wasm.Flush.gotGlobalIndex(wasm, got)));
    try addOffset(gpa, code, offset, is_wasm32);
}

fn addOffset(gpa: Allocator, code: *ArrayList(u8), offset: u64, is_wasm32: bool) !void {
    if (offset == 0) return;
    try code.ensureUnusedCapacity(gpa, 12);
    code.appendAssumeCapacity(@backingInt(@as(std.wasm.Opcode, if (is_wasm32) .i32_const else .i64_const)));
    writeAddrSleb128(code, offset, is_wasm32);
    code.appendAssumeCapacity(@backingInt(@as(std.wasm.Opcode, if (is_wasm32) .i32_add else .i64_add)));
}

fn navRefOff(wasm: *Wasm, code: *ArrayList(u8), data: Mir.NavRefOff, is_wasm32: bool) !void {
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();
    const nav_ty = ip.getNav(data.nav_index).resolved.?.type;
    assert(!ip.isFunctionType(nav_ty));

    const pic = isPic(wasm);
    if (is_obj and pic and ip.getNav(data.nav_index).getExtern(ip) != null) {
        return gotRefObj(wasm, code, .{ .data_nav = data.nav_index }, data.offset, is_wasm32);
    }
    if (wasm.navGotImport(data.nav_index)) |got| return gotRefExe(wasm, code, got, data.offset, is_wasm32);

    try code.ensureUnusedCapacity(gpa, 11);

    const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
    code.appendAssumeCapacity(@backingInt(opcode));
    if (is_obj) {
        try wasm.zcu_relocations.append(gpa, .{
            .offset = @intCast(code.items.len),
            .pointee = .{ .data_nav = data.nav_index },
            .tag = addrRelocTag(wasm, is_wasm32),
            .addend = wasm.relocAddend(data.offset),
        });
        appendSlebRelocPlaceholder(code, is_wasm32);
    } else {
        const addr = wasm.navAddr(data.nav_index);
        writeAddrSleb128(code, addr +% data.offset, is_wasm32);
    }
    if (pic and !wasm.isNullDataNav(data.nav_index)) try addBase(wasm, code, wasm.preloaded_strings.__memory_base, is_wasm32);
}

fn tlsNavRef(wasm: *Wasm, code: *ArrayList(u8), nav_index: InternPool.Nav.Index, is_wasm32: bool) !void {
    const comp = wasm.base.comp;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();
    const nav_ty = ip.getNav(nav_index).resolved.?.type;
    assert(!ip.isFunctionType(nav_ty));

    try code.ensureUnusedCapacity(gpa, 11);

    const opcode: std.wasm.Opcode = if (is_wasm32) .i32_const else .i64_const;
    code.appendAssumeCapacity(@backingInt(opcode));
    if (is_obj) {
        try wasm.zcu_relocations.append(gpa, .{
            .offset = @intCast(code.items.len),
            .pointee = .{ .data_nav = nav_index },
            .tag = if (is_wasm32) .memory_addr_tls_sleb else .memory_addr_tls_sleb64,
            .addend = 0,
        });
        appendSlebRelocPlaceholder(code, is_wasm32);
    } else {
        const offset = wasm.navTlsOffset(nav_index);
        writeAddrSleb128(code, offset, is_wasm32);
    }
}

fn appendOutputFunctionIndex(code: *ArrayList(u8), i: Wasm.OutputFunctionIndex) void {
    writeUleb128(code, @backingInt(i));
}

fn appendStackPointerGlobalIndex(
    wasm: *Wasm,
    code: *ArrayList(u8),
    is_obj: bool,
) Error!void {
    if (is_obj) {
        try wasm.zcu_relocations.append(wasm.base.comp.gpa, .{
            .offset = @intCast(code.items.len),
            .pointee = .stack_pointer,
            .tag = .global_index_leb,
            .addend = 0,
        });
        appendUlebRelocPlaceholder(code);
    } else {
        const sp_global: Wasm.GlobalIndex = .stack_pointer;
        writeUleb128(code, @backingInt(sp_global));
    }
}

fn appendUlebRelocPlaceholder(code: *ArrayList(u8)) void {
    code.appendSliceAssumeCapacity(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 });
}

fn appendSlebRelocPlaceholder(code: *ArrayList(u8), is_wasm32: bool) void {
    if (is_wasm32) {
        code.appendSliceAssumeCapacity(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 });
    } else {
        code.appendSliceAssumeCapacity(&.{
            0x80, 0x80, 0x80, 0x80, 0x80,
            0x80, 0x80, 0x80, 0x80, 0x00,
        });
    }
}

fn writeUleb128(code: *ArrayList(u8), arg: anytype) void {
    var w: std.Io.Writer = .fixed(code.unusedCapacitySlice());
    w.writeUleb128(arg) catch unreachable;
    code.items.len += w.end;
}

fn writeSleb128(code: *ArrayList(u8), arg: anytype) void {
    var w: std.Io.Writer = .fixed(code.unusedCapacitySlice());
    w.writeSleb128(arg) catch unreachable;
    code.items.len += w.end;
}

fn writeAddrSleb128(code: *ArrayList(u8), addr: u64, is_wasm32: bool) void {
    if (is_wasm32) {
        writeSleb128(code, @as(i32, @bitCast(@as(u32, @truncate(addr)))));
    } else {
        writeSleb128(code, @as(i64, @bitCast(addr)));
    }
}
