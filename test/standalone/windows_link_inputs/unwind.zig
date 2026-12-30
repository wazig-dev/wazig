//! Exits with 0 if Windows can unwind the stack from `finish` to `call`, and `call` gets back the registers that
//! the functions between them saved.

const std = @import("std");
const windows = std.os.windows;

/// The values of `xmm6` to `xmm15` in `call`.
const vectors = vectors: {
    var values: [10]@Vector(2, u64) = undefined;
    for (&values, 0..) |*value, i| value.* = .{ 100 + i, 200 + i };
    break :vectors values;
};

const preserved_registers: std.lang.assembly.Clobbers = .{
    .rbx = true,
    .rsi = true,
    .rdi = true,
    .r12 = true,
    .r13 = true,
    .r14 = true,
    .r15 = true,
    .xmm6 = true,
    .xmm7 = true,
    .xmm8 = true,
    .xmm9 = true,
    .xmm10 = true,
    .xmm11 = true,
    .xmm12 = true,
    .xmm13 = true,
    .xmm14 = true,
    .xmm15 = true,
};

/// Calls `doNotReturn` with known values in the registers that it must preserve.
noinline fn call() void {
    _ = asm volatile (
        \\ movq %%rsp, %%r12
        \\ andq $-16, %%rsp
        \\ subq $32, %%rsp
        \\ callq *%%rax
        \\ movq %%r12, %%rsp
        : [ret] "={rax}" (-> usize),
        : [function] "{rax}" (&doNotReturn),
          [rbx] "{rbx}" (@as(u64, 1)),
          [rsi] "{rsi}" (@as(u64, 2)),
          [rdi] "{rdi}" (@as(u64, 3)),
          [r13] "{r13}" (@as(u64, 4)),
          [r14] "{r14}" (@as(u64, 5)),
          [r15] "{r15}" (@as(u64, 6)),
          [xmm6] "{xmm6}" (vectors[0]),
          [xmm7] "{xmm7}" (vectors[1]),
          [xmm8] "{xmm8}" (vectors[2]),
          [xmm9] "{xmm9}" (vectors[3]),
          [xmm10] "{xmm10}" (vectors[4]),
          [xmm11] "{xmm11}" (vectors[5]),
          [xmm12] "{xmm12}" (vectors[6]),
          [xmm13] "{xmm13}" (vectors[7]),
          [xmm14] "{xmm14}" (vectors[8]),
          [xmm15] "{xmm15}" (vectors[9]),
        : .{ .rcx = true, .rdx = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .r12 = true, .xmm0 = true, .xmm1 = true, .xmm2 = true, .xmm3 = true, .xmm4 = true, .xmm5 = true, .memory = true });
}

fn doNotReturn() callconv(.c) void {
    overwriteAll();
}

/// The caller of this function does not save registers for it, because it does not return.
noinline fn overwriteAll() noreturn {
    overwritePreservedRegisters();
    saveAll();
    std.process.exit(4);
}

noinline fn saveAll() callconv(.c) void {
    overwritePreservedRegisters();
    saveSome();
}

inline fn overwritePreservedRegisters() void {
    asm volatile (
        \\ movq $0, %%rbx
        \\ movq $0, %%rsi
        \\ movq $0, %%rdi
        \\ movq $0, %%r12
        \\ movq $0, %%r13
        \\ movq $0, %%r14
        \\ movq $0, %%r15
        \\ xorps %%xmm6, %%xmm6
        \\ xorps %%xmm7, %%xmm7
        \\ xorps %%xmm8, %%xmm8
        \\ xorps %%xmm9, %%xmm9
        \\ xorps %%xmm10, %%xmm10
        \\ xorps %%xmm11, %%xmm11
        \\ xorps %%xmm12, %%xmm12
        \\ xorps %%xmm13, %%xmm13
        \\ xorps %%xmm14, %%xmm14
        \\ xorps %%xmm15, %%xmm15
        ::: preserved_registers);
}

/// This function also aligns its stack frame, so that its distance to the saved registers varies.
noinline fn saveSome() callconv(.c) void {
    var buffer: [100]u8 align(256) = @splat(1);
    std.mem.doNotOptimizeAway(&buffer);
    asm volatile (
        \\ movq $0, %%rbx
        \\ movq $0, %%rdi
        \\ xorps %%xmm9, %%xmm9
        ::: .{ .rbx = true, .rdi = true, .xmm9 = true });
    largeFrame();
    std.mem.doNotOptimizeAway(&buffer);
}

noinline fn largeFrame() void {
    var buffer: [100_000]u8 = @splat(1);
    std.mem.doNotOptimizeAway(&buffer);
    if (buffer[1000] == 1) callAtEnd();
    std.mem.doNotOptimizeAway(&buffer);
}

/// The call is the last instruction, so its return address is not in the code that comes from this function.
noinline fn callAtEnd() noreturn {
    finish();
}

noinline fn finish() noreturn {
    @setRuntimeSafety(false);
    var context: windows.CONTEXT = undefined;
    windows.ntdll.RtlCaptureContext(&context);
    var history_table = std.mem.zeroes(windows.UNWIND_HISTORY_TABLE);
    for (0..10) |_| {
        var image_base: usize = undefined;
        const function = windows.ntdll.RtlLookupFunctionEntry(context.Rip, &image_base, &history_table) orelse
            std.process.exit(2);
        if (image_base + function.BeginAddress == @intFromPtr(&call))
            std.process.exit(if (isCorrect(&context)) 0 else 1);

        var handler_data: ?*anyopaque = null;
        var establisher_frame: usize = undefined;
        _ = windows.ntdll.RtlVirtualUnwind(
            windows.UNW_FLAG_NHANDLER,
            image_base,
            context.Rip,
            function,
            &context,
            &handler_data,
            &establisher_frame,
            null,
        );
    }
    std.process.exit(3);
}

fn isCorrect(context: *const windows.CONTEXT) bool {
    if (context.Rbx != 1 or context.Rsi != 2 or context.Rdi != 3) return false;
    if (context.R13 != 4 or context.R14 != 5 or context.R15 != 6) return false;
    if (context.R12 < context.Rsp + 32 or context.R12 > context.Rsp + 48) return false;
    for (context.DUMMYUNIONNAME.FltSave.XmmRegisters[6..], vectors) |register, vector| {
        if (register.Low != vector[0] or register.High != vector[1]) return false;
    }
    return true;
}

pub fn main() void {
    call();
}
