//! WASI 0.3.3 cooperative threading (`🧵`) implementation of `pthread_*` for `wasip3`.
//!
//! Uses lazy activation inside `pthread_create` so single-threaded `-lc` binaries
//! (including `wazig`) that never call `pthread_create` emit zero
//! `🧵` (`0x26..0x2d` / context slot 1) imports and run without
//! `-W component-model-threading=y`.

const std = @import("std");
const builtin = @import("builtin");
const wasi = std.os.wasi;
const p3 = wasi.p3;
const symbol = @import("../c.zig").symbol;

comptime {
    if (builtin.os.tag != .wasip3 or !builtin.target.isWasiLibC()) {
        @compileError("wasi_coop_threads is only for wasip3 with WASI libc");
    }
}

// musl pthread types matching pthread_impl.h and bits/alltypes.h
const PthreadMutex = extern struct { __i: [if (@sizeOf(c_long) == 8) 10 else 6]c_int };
const PthreadCond = extern struct { __i: [12]c_int };
const PthreadRwlock = extern struct { __i: [if (@sizeOf(c_long) == 8) 14 else 8]c_int };
const PthreadBarrier = extern struct { __i: [if (@sizeOf(c_long) == 8) 8 else 5]c_int };

const PthreadAttr = extern struct {
    _a_stacksize: usize = 0,
    _a_guardsize: usize = 0,
    _a_stackaddr: usize = 0,
    _a_detach: c_int = 0,
    _a_sched: c_int = 0,
    _a_policy: c_int = 0,
    _a_prio: c_int = 0,
    _padding: [attr_padding]u8 = @splat(0),

    const attr_total = if (@sizeOf(c_long) == 8) @as(usize, 56) else 36;
    const attr_padding = attr_total - 3 * @sizeOf(usize) - 4 * @sizeOf(c_int);
};

const PthreadMutexattr = extern struct { __attr: c_uint = 0 };
const PthreadCondattr = extern struct { __attr: c_uint = 0 };
const PthreadBarrierattr = extern struct { __attr: c_uint = 0 };
const PthreadRwlockattr = extern struct { __attr: [2]c_uint = .{ 0, 0 } };
const SchedParam = extern struct { sched_priority: c_int };

const Timespec = extern struct {
    tv_sec: c_longlong,
    tv_nsec: c_long,
};

const Ptcb = extern struct {
    __f: ?*const fn (?*anyopaque) callconv(.c) void,
    __x: ?*anyopaque,
    __next: ?*Ptcb,
};

const DT_EXITED: c_int = 0;
const DT_EXITING: c_int = 1;
const DT_JOINABLE: c_int = 2;
const DT_DETACHED: c_int = 3;

const MAIN_THREAD_TID: c_int = 0x3ffffffe;
const OWNER_MASK: c_int = 0x3fffffff;
const MAYBE_WAITERS: c_int = 0x40000000;
const RW_WRITER: c_int = 0x7fffffff;

/// WASI `struct __pthread` layout from `pthread_impl.h` plus cooperative-thread fields.
const Pthread = extern struct {
    self: ?*Pthread = null,
    prev: ?*Pthread = null,
    next: ?*Pthread = null,
    sysinfo: usize = 0,
    canary: usize = 0,

    tid: c_int = 0,
    errno_val: c_int = 0,
    detach_state: c_int = 0,
    cancel: c_int = 0,
    canceldisable: u8 = 0,
    cancelasync: u8 = 0,
    flags: u8 = 0, // bit 0: tsd_used, bit 1: dlerror_flag
    map_base: ?[*]align(16) u8 = null,
    map_size: usize = 0,
    stack: ?*anyopaque = null,
    stack_size: usize = 0,
    guard_size: usize = 0,
    result: ?*anyopaque = null,
    cancelbuf: ?*Ptcb = null,
    tsd: ?[*]?*anyopaque = null,
    robust_list_head: ?*anyopaque = null,
    robust_list_off: c_long = 0,
    robust_list_pending: ?*anyopaque = null,
    h_errno_val: c_int = 0,
    timer_id: c_int = 0,
    locale: ?*anyopaque = null,
    killlock: [1]c_int = .{0},
    dlerror_buf: ?[*]u8 = null,
    stdio_locks: ?*anyopaque = null,

    // Cooperative-threading extensions
    joiner_futex: u32 = 0,
    cm_tid: i32 = 0,
    slot_id: i32 = 0,
    shadow_stack_len: usize = 0,
    tls_address: usize = 0,
    name: [16]u8 = @splat(0),
};

const ClockId = extern struct {
    id: u32,
};

// WASI errno values (from __errno_values.h)
const EAGAIN: c_int = 6;
const EBUSY: c_int = 10;
const EDEADLK: c_int = 16;
const EINTR: c_int = 27;
const EINVAL: c_int = 28;
const ENOTSUP: c_int = 58;
const EPERM: c_int = 63;
const ERANGE: c_int = 68;
const ESRCH: c_int = 71;
const ETIMEDOUT: c_int = 73;

const PTHREAD_MUTEX_NORMAL: c_int = 0;
const PTHREAD_MUTEX_RECURSIVE: c_int = 1;
const PTHREAD_MUTEX_ERRORCHECK: c_int = 2;
const PTHREAD_BARRIER_SERIAL_THREAD: c_int = -1;
const PTHREAD_CREATE_DETACHED: c_int = 1;
const PTHREAD_PRIO_NONE: c_int = 0;
const PTHREAD_PRIO_INHERIT: c_int = 1;
const PTHREAD_PRIO_PROTECT: c_int = 2;
const PTHREAD_SCOPE_SYSTEM: c_int = 0;

const PTHREAD_KEYS_MAX: usize = 128;
const PTHREAD_DESTRUCTOR_ITERATIONS: usize = 4;
const PTHREAD_STACK_MIN: usize = 2048;
const MIN_ALLOC_STACK_SIZE: usize = 16 * 1024;
const DEFAULT_STACK_SIZE: c_uint = 131072;
const DEFAULT_GUARD_SIZE: c_uint = 0;

const TIMER_ABSTIME: c_int = 1;

const INT_MAX: c_uint = @bitCast(@as(c_int, std.math.maxInt(c_int)));
const INT_MIN_UINT: c_uint = @bitCast(@as(c_int, std.math.minInt(c_int)));

extern const _CLOCK_REALTIME: ClockId;
extern const _CLOCK_MONOTONIC: ClockId;
extern "c" fn clock_nanosleep(clock_id: *const ClockId, flags: c_int, request: ?*const anyopaque, remain: ?*anyopaque) c_int;
extern "c" fn exit(status: c_int) noreturn;
extern "c" fn __do_orphaned_stdio_locks() void;

const use_self_hosted_tls = !builtin.single_threaded and builtin.zig_backend == .stage2_wasm;

extern fn __wasm_init_tls(memory: [*]u8) void;

inline fn __tls_size() usize {
    return asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_size, i64, immutable
            \\ global.get __tls_size
            \\ local.set %[ret]
        else
            \\ .globaltype __tls_size, i32, immutable
            \\ global.get __tls_size
            \\ local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

inline fn __tls_align() usize {
    return asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_align, i64, immutable
            \\ global.get __tls_align
            \\ local.set %[ret]
        else
            \\ .globaltype __tls_align, i32, immutable
            \\ global.get __tls_align
            \\ local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

// --- Global state ---

var __default_stacksize: c_uint = DEFAULT_STACK_SIZE;
var __default_guardsize: c_uint = DEFAULT_GUARD_SIZE;

var __pthread_tsd_size: usize = @sizeOf(?*anyopaque) * PTHREAD_KEYS_MAX;
var __pthread_tsd_main: [PTHREAD_KEYS_MAX]?*anyopaque = @splat(null);
var __wasilibc_pthread_self: Pthread = .{};

const DtorFn = *const fn (?*anyopaque) callconv(.c) void;
var keys: [PTHREAD_KEYS_MAX]?DtorFn = @splat(null);
var key_lock: PthreadRwlock = std.mem.zeroes(PthreadRwlock);
var next_key: c_uint = 0;

// Lazy cooperative-threading dispatch table.
// Initialized to single-threaded handlers so binaries that never call
// `pthread_create` emit zero `🧵` (`0x26..0x2d` / context slot 1) imports.
var coop_threading_enabled: bool = false;
var current_thread_fn: *const fn () *Pthread = &mainThreadSelf;
var futex_wait_fn: *const fn (*const u32, u32) p3.FutexWaitResult = &stubFutexWait;
var futex_timedwait_fn: *const fn (*const u32, u32, wasi.clockid_t, u64, bool) p3.FutexWaitResult = &stubFutexTimedWait;
var futex_wake_fn: *const fn (*const u32, u32, bool) u32 = &stubFutexWake;
var park_thread_fn: *const fn () noreturn = &exitZero;

// Slot table mapping 1-based i32 `context` slot-1 handles to `*Pthread` (safe on wasm32 & wasm64).
var inline_slots: [64]?*Pthread = @splat(null);
var slot_table: []?*Pthread = &inline_slots;
var slot_table_heap_allocated: bool = false;

// Detached thread deferred cleanup (never free the stack we are currently running on).
var deferred_free_head: ?*Pthread = null;

fn nodtor(arg: ?*anyopaque) callconv(.c) void {
    _ = arg;
}

fn ensureMainThreadInit() void {
    const main = &__wasilibc_pthread_self;
    if (main.self == main) return;
    main.self = main;
    main.prev = main;
    main.next = main;
    main.tid = MAIN_THREAD_TID;
    main.detach_state = DT_JOINABLE;
    main.tsd = &__pthread_tsd_main;
}

fn mainThreadSelf() *Pthread {
    ensureMainThreadInit();
    return &__wasilibc_pthread_self;
}

fn coopThreadSelf() *Pthread {
    const slot = p3.contextGet1();
    if (slot > 0) {
        const idx: usize = @intCast(slot - 1);
        if (idx < slot_table.len) {
            if (slot_table[idx]) |td| return td;
        }
    }
    ensureMainThreadInit();
    return &__wasilibc_pthread_self;
}

fn stubFutexWait(_: *const u32, _: u32) p3.FutexWaitResult {
    @trap();
}

fn stubFutexTimedWait(_: *const u32, _: u32, clock_id: wasi.clockid_t, timeout_ns: u64, is_abstime: bool) p3.FutexWaitResult {
    var ts: Timespec = .{
        .tv_sec = @intCast(@min(timeout_ns / std.time.ns_per_s, @as(u64, std.math.maxInt(c_longlong)))),
        .tv_nsec = @intCast(timeout_ns % std.time.ns_per_s),
    };
    const clk = if (clock_id == .MONOTONIC) &_CLOCK_MONOTONIC else &_CLOCK_REALTIME;
    const flags: c_int = if (is_abstime) TIMER_ABSTIME else 0;
    _ = clock_nanosleep(clk, flags, &ts, null);
    return .timedout;
}

fn stubFutexWake(_: *const u32, _: u32, _: bool) u32 {
    return 0;
}

fn exitZero() noreturn {
    exit(0);
}

fn activateCoopThreading() void {
    if (coop_threading_enabled) return;
    ensureMainThreadInit();
    coop_threading_enabled = true;
    current_thread_fn = &coopThreadSelf;
    futex_wait_fn = &p3.futexWait;
    futex_timedwait_fn = &p3.futexTimedWait;
    futex_wake_fn = &p3.futexWake;
    park_thread_fn = &p3.threadParkForever;
    if (comptime use_self_hosted_tls) {
        // Until now, everything has used the variables of the main thread.
        main_tls_base = getTlsBase();
        main_interrupted.tls_base = main_tls_base;
        task_hook_fn = &switchThread;
    }
}

fn allocThreadSlot(td: *Pthread) ?i32 {
    for (slot_table, 0..) |*entry, i| {
        if (entry.* == null) {
            if (i + 1 >= @as(usize, @intCast(MAIN_THREAD_TID))) return null;
            entry.* = td;
            return @intCast(i + 1);
        }
    }
    const old_len = slot_table.len;
    const new_len = old_len * 2;
    if (new_len >= @as(usize, @intCast(MAIN_THREAD_TID))) return null;
    const new_table = std.heap.wasm_allocator.alloc(?*Pthread, new_len) catch return null;
    @memcpy(new_table[0..old_len], slot_table);
    @memset(new_table[old_len..], null);
    if (slot_table_heap_allocated) {
        std.heap.wasm_allocator.free(slot_table);
    }
    slot_table = new_table;
    slot_table_heap_allocated = true;
    slot_table[old_len] = td;
    return @intCast(old_len + 1);
}

fn freeThreadSlot(slot_id: i32) void {
    if (slot_id <= 0) return;
    const idx: usize = @intCast(slot_id - 1);
    if (idx < slot_table.len) {
        slot_table[idx] = null;
    }
}

fn freeThreadResources(td: *Pthread) void {
    const slot_id = td.slot_id;
    const map_base = td.map_base;
    const map_size = td.map_size;
    const ss_len = td.shadow_stack_len;
    if (builtin.mode == .debug or builtin.mode == .safe) {
        if (map_base) |base| {
            if (ss_len >= p3.ShadowStack.canary_size) {
                const w0 = std.mem.readInt(u64, base[0..8], .little);
                const w1 = std.mem.readInt(u64, base[8..16], .little);
                if (w0 != p3.stack_canary or w1 != p3.stack_canary) {
                    @panic("wasip3 pthread shadow stack overflow");
                }
            }
        }
    }
    freeThreadSlot(slot_id);
    if (map_base) |base| {
        std.heap.wasm_allocator.free(base[0..map_size]);
    }
}

fn drainDeferredFrees() void {
    var cur = deferred_free_head;
    deferred_free_head = null;
    while (cur) |td| {
        const next = td.next;
        freeThreadResources(td);
        cur = next;
    }
}

fn timespecToAbsNs(ts: *const Timespec) union(enum) { ok: u64, invalid, past } {
    if (ts.tv_nsec < 0 or ts.tv_nsec >= std.time.ns_per_s) return .invalid;
    if (ts.tv_sec < 0) return .past;
    const sec: u64 = @intCast(ts.tv_sec);
    const nsec: u64 = @intCast(ts.tv_nsec);
    return .{ .ok = sec *| std.time.ns_per_s +| nsec };
}

// --- Calls from the host ---
//
// The host calls exports and their callbacks in threads that did not start with `pthread_create`. Then
// `__stack_pointer` and `__tls_base` still have the values of the thread that ran last. That one can be waiting, and
// needs its stack, or it has ended and its memory is free. So the component linker adds calls of `__wasm_task_hook`
// around each call from the host, see `src/link/Wasm/component/task_hooks.zig`.
//
// A call gets the stack and the identity of the main thread, as in programs without threads. If another call has not
// returned yet and has them, it gets those of a thread that only exists for that, with its own thread-local variables.
// wasi-libc only gives it a stack. But then, both calls are the same thread for a mutex, and it does not protect one
// from the other.
//
// The host only starts synchronous functions, and async functions with a callback, when no other one of these is
// running. So they always are the main thread, unless they interrupt it: the destructor of a resource that the program
// drops itself, for example. The others are async functions without a callback. They can wait in the middle.

/// The parameter of `__wasm_task_hook`, with the values of `wasm-tools`.
const TaskEvent = enum(i32) {
    sync_start = 0,
    sync_finish = 1,
    async_start = 2,
    /// The host calls the callback of an async function.
    async_resume = 3,
    /// The async function or its callback returns, but the task has not ended.
    async_block = 4,
    async_finish = 5,
    initialize_start = 6,
    initialize_finish = 7,
    resource_dtor_start = 8,
    resource_dtor_finish = 9,
    post_return_start = 10,
    post_return_finish = 11,
    realloc_start = 12,
    realloc_finish = 13,
    _,
};

/// What ran before a call, and continues after it if the call has interrupted it.
const Interrupted = extern struct {
    stack_pointer: usize = 0,
    tls_base: usize = 0,
    slot_id: i32 = 0,

    fn save(stack_pointer: usize) Interrupted {
        return .{ .stack_pointer = stack_pointer, .tls_base = getTlsBase(), .slot_id = p3.contextGet1() };
    }

    /// Returns the stack pointer.
    fn restore(interrupted: Interrupted) usize {
        setTlsBase(interrupted.tls_base);
        p3.contextSet1(interrupted.slot_id);
        return interrupted.stack_pointer;
    }
};

/// How many calls are on the stack of the main thread. Only without other threads, there can be more than one.
var main_calls: u32 = 0;
/// Where the stack of the main thread starts.
var main_stack_pointer: usize = 0;
var main_tls_base: usize = 0;
var main_interrupted: Interrupted = .{};

/// A thread for calls that can't be on the main thread.
const CallThread = struct {
    td: Pthread,
    interrupted: Interrupted = .{},
    next_idle: ?*CallThread = null,
};
/// Those that no call needs now.
var idle_call_threads: ?*CallThread = null;
var call_stacks: p3.ShadowStackPool = .{ .max_cached = 4 };
/// Calls can need a larger stack than `DEFAULT_STACK_SIZE`, because it is normally the one of the main thread.
const max_call_stack_size = 1024 * 1024;

/// `__wasm_task_hook` itself uses this stack, and so does `cabi_realloc`. Neither of them can wait.
var hook_stack: [16 * 1024]u8 align(16) = undefined;
var realloc_interrupted: Interrupted = .{};

/// Programs without `pthread_create` do not need to import the functions for threads.
var task_hook_fn: *const fn (TaskEvent, usize) usize = &trackMainThread;

/// There is no stack yet when this starts.
fn __wasm_task_hook(_: TaskEvent) callconv(.naked) void {
    asm volatile (switch (builtin.cpu.arch) {
            .wasm32 =>
            \\.globaltype __stack_pointer, i32
            \\local.get 0
            \\global.get __stack_pointer
            \\local.get %[stack]
            \\i32.const %[stack_size]
            \\i32.add
            \\global.set __stack_pointer
            \\call %[handler]
            \\global.set __stack_pointer
            \\return
            ,
            .wasm64 =>
            \\.globaltype __stack_pointer, i64
            \\local.get 0
            \\global.get __stack_pointer
            \\local.get %[stack]
            \\i64.const %[stack_size]
            \\i64.add
            \\global.set __stack_pointer
            \\call %[handler]
            \\global.set __stack_pointer
            \\return
            ,
            else => unreachable,
        }
        :
        : [stack] "r" (&hook_stack),
          [stack_size] "i" (hook_stack.len),
          [handler] "X" (&handleTaskEvent),
    );
}

/// Returns the new value of `__stack_pointer`.
fn handleTaskEvent(event: TaskEvent, stack_pointer: usize) callconv(.c) usize {
    return task_hook_fn(event, stack_pointer);
}

/// Without other threads, every call can continue on the stack of the main thread.
fn trackMainThread(event: TaskEvent, stack_pointer: usize) usize {
    switch (event) {
        .sync_start, .async_start, .async_resume, .initialize_start, .resource_dtor_start, .post_return_start => {
            if (main_calls == 0) {
                main_stack_pointer = stack_pointer;
                main_interrupted.stack_pointer = stack_pointer;
            }
            main_calls += 1;
        },
        .sync_finish, .async_block, .async_finish, .initialize_finish, .resource_dtor_finish, .post_return_finish => {
            main_calls -= 1;
        },
        .realloc_start, .realloc_finish => {},
        _ => @trap(),
    }
    return stack_pointer;
}

fn switchThread(event: TaskEvent, stack_pointer: usize) usize {
    switch (event) {
        .sync_start, .async_start, .async_resume, .initialize_start, .resource_dtor_start, .post_return_start => {
            return startCall(.save(stack_pointer));
        },
        .sync_finish, .async_block, .async_finish, .initialize_finish, .resource_dtor_finish, .post_return_finish => {
            return finishCall(stack_pointer);
        },
        .realloc_start => {
            realloc_interrupted = .save(stack_pointer);
            const td = coopThreadSelf();
            setTlsBase(if (td == &__wasilibc_pthread_self) main_tls_base else td.tls_address);
            return @intFromPtr(&hook_stack) + hook_stack.len;
        },
        .realloc_finish => return realloc_interrupted.restore(),
        _ => @trap(),
    }
}

fn startCall(interrupted: Interrupted) usize {
    if (main_calls == 0) {
        main_calls = 1;
        main_interrupted = interrupted;
        p3.contextSet1(0);
        setTlsBase(main_tls_base);
        return main_stack_pointer;
    }
    // The host can't handle errors of this function.
    const thread = idle_call_threads orelse createCallThread() orelse @trap();
    const stack = call_stacks.acquire(std.heap.wasm_allocator) catch @trap();
    idle_call_threads = thread.next_idle;
    thread.interrupted = interrupted;
    const td = &thread.td;
    td.stack = @ptrFromInt(stack.stack_top);
    td.stack_size = stack.stack_top - stack.usableBase();
    td.cm_tid = p3.threadIndex();
    p3.contextSet1(td.slot_id);
    setTlsBase(td.tls_address);
    return stack.stack_top;
}

fn finishCall(stack_pointer: usize) usize {
    const td = coopThreadSelf();
    if (td == &__wasilibc_pthread_self) {
        main_calls -= 1;
        // The calls that started before there were other threads are all on the same stack.
        return if (main_calls == 0) main_interrupted.restore() else stack_pointer;
    }
    const stack_top = @intFromPtr(td.stack);
    const stack_base = stack_top - td.stack_size - p3.ShadowStack.canary_size;
    call_stacks.release(std.heap.wasm_allocator, .{
        .memory = @as([*]align(16) u8, @ptrFromInt(stack_base))[0 .. stack_top - stack_base],
        .stack_base = stack_base,
        .stack_top = stack_top,
        .saved_sp = stack_top,
    });
    const thread: *CallThread = @alignCast(@fieldParentPtr("td", td));
    thread.next_idle = idle_call_threads;
    idle_call_threads = thread;
    return thread.interrupted.restore();
}

/// Returns null if there is not enough memory.
fn createCallThread() ?*CallThread {
    const stack_low = @extern(?*const u8, .{ .name = "__stack_low", .linkage = .weak });
    const stack_high = @extern(?*const u8, .{ .name = "__stack_high", .linkage = .weak });
    const main_stack_size = if (stack_high) |high| @intFromPtr(high) - @intFromPtr(stack_low) else max_call_stack_size;
    call_stacks.stack_size = @max(@min(main_stack_size, max_call_stack_size), MIN_ALLOC_STACK_SIZE);

    const thread_size = std.mem.alignForward(usize, @sizeOf(CallThread), 16);
    const tsd_size = std.mem.alignForward(usize, @sizeOf(?*anyopaque) * PTHREAD_KEYS_MAX, 16);
    const tls_align = @max(__tls_align(), 1);
    const memory = std.heap.wasm_allocator.alignedAlloc(u8, .@"16", thread_size + tsd_size + __tls_size() + tls_align - 1) catch return null;
    @memset(memory, 0);

    const thread: *CallThread = @ptrCast(memory.ptr);
    const td = &thread.td;
    const slot_id = allocThreadSlot(td) orelse {
        std.heap.wasm_allocator.free(memory);
        return null;
    };
    const main = mainThreadSelf();
    thread.* = .{
        .td = .{
            .self = td,
            .prev = td,
            .next = td,
            .canary = main.canary,
            .sysinfo = main.sysinfo,
            .tid = slot_id,
            // Nothing can wait for the end of this thread.
            .detach_state = DT_DETACHED,
            .map_base = memory.ptr,
            .map_size = memory.len,
            .tsd = @ptrCast(@alignCast(memory.ptr + thread_size)),
            .slot_id = slot_id,
            .tls_address = std.mem.alignForward(usize, @intFromPtr(memory.ptr) + thread_size + tsd_size, tls_align),
        },
    };
    // It has none if it has called `pthread_exit`.
    if (main.next) |next| {
        td.prev = main;
        td.next = next;
        next.prev = td;
        main.next = td;
    }
    __wasm_init_tls(@ptrFromInt(td.tls_address));
    return thread;
}

inline fn getTlsBase() usize {
    return asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_base, i64
            \\ global.get __tls_base
            \\ local.set %[ret]
        else
            \\ .globaltype __tls_base, i32
            \\ global.get __tls_base
            \\ local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

inline fn setTlsBase(address: usize) void {
    asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_base, i64
            \\ local.get %[address]
            \\ global.set __tls_base
        else
            \\ .globaltype __tls_base, i32
            \\ local.get %[address]
            \\ global.set __tls_base
        :
        : [address] "r" (address),
    );
}

// --- Attributes (pthread_attr_*) ---

fn pthread_attr_init(a: *PthreadAttr) callconv(.c) c_int {
    a.* = .{
        ._a_stacksize = __default_stacksize,
        ._a_guardsize = __default_guardsize,
    };
    return 0;
}

fn pthread_attr_destroy(a: ?*PthreadAttr) callconv(.c) c_int {
    _ = a;
    return 0;
}

fn pthread_attr_getdetachstate(a: *const PthreadAttr, state: *c_int) callconv(.c) c_int {
    state.* = a._a_detach;
    return 0;
}

fn pthread_attr_setdetachstate(a: *PthreadAttr, state: c_int) callconv(.c) c_int {
    if (@as(c_uint, @bitCast(state)) > 1) return EINVAL;
    a._a_detach = state;
    return 0;
}

fn pthread_attr_getguardsize(a: *const PthreadAttr, size: *usize) callconv(.c) c_int {
    size.* = a._a_guardsize;
    return 0;
}

fn pthread_attr_setguardsize(a: *PthreadAttr, size: usize) callconv(.c) c_int {
    // WASI doesn't have memory protection required for stack guards.
    if (size > 0) return EINVAL;
    a._a_guardsize = size;
    return 0;
}

fn pthread_attr_getinheritsched(a: *const PthreadAttr, inherit: *c_int) callconv(.c) c_int {
    inherit.* = a._a_sched;
    return 0;
}

fn pthread_attr_getschedparam(a: *const PthreadAttr, param: *SchedParam) callconv(.c) c_int {
    _ = a;
    param.sched_priority = 0;
    return 0;
}

fn pthread_attr_setschedparam(a: *PthreadAttr, param: *const SchedParam) callconv(.c) c_int {
    _ = a;
    if (param.sched_priority != 0) return ENOTSUP;
    return 0;
}

fn pthread_attr_getschedpolicy(a: *const PthreadAttr, policy: *c_int) callconv(.c) c_int {
    policy.* = a._a_policy;
    return 0;
}

fn pthread_attr_getscope(a: *const PthreadAttr, scope: *c_int) callconv(.c) c_int {
    _ = a;
    scope.* = PTHREAD_SCOPE_SYSTEM;
    return 0;
}

fn pthread_attr_getstack(a: *const PthreadAttr, addr: *?*anyopaque, size: *usize) callconv(.c) c_int {
    if (a._a_stackaddr == 0) return EINVAL;
    size.* = a._a_stacksize;
    addr.* = @ptrFromInt(a._a_stackaddr -% size.*);
    return 0;
}

fn pthread_attr_setstack(a: *PthreadAttr, addr: ?*anyopaque, size: usize) callconv(.c) c_int {
    if (size -% PTHREAD_STACK_MIN > std.math.maxInt(usize) / 4) return EINVAL;
    a._a_stackaddr = @intFromPtr(addr) +% size;
    a._a_stacksize = size;
    return 0;
}

fn pthread_attr_getstacksize(a: *const PthreadAttr, size: *usize) callconv(.c) c_int {
    size.* = a._a_stacksize;
    return 0;
}

fn pthread_attr_setstacksize(a: *PthreadAttr, size: usize) callconv(.c) c_int {
    if (size -% PTHREAD_STACK_MIN > std.math.maxInt(usize) / 4) return EINVAL;
    a._a_stackaddr = 0;
    a._a_stacksize = size;
    return 0;
}

// --- Barrier ---
// Layout: __i[0] = _b_gen, __i[2] = _b_limit (count - 1), __i[3] = _b_count,
//         __i[4] = _b_leaving (waiters that have not yet exited barrier_wait).

fn pthread_barrier_destroy(b: ?*PthreadBarrier) callconv(.c) c_int {
    const bar = b orelse return EINVAL;
    if (bar.__i[3] != 0) return EBUSY; // waiters still arriving at barrier
    while (bar.__i[4] != 0) {
        const leaving: u32 = @bitCast(bar.__i[4]);
        _ = futex_wait_fn(@ptrCast(&bar.__i[4]), leaving);
    }
    return 0;
}

fn pthread_barrier_init(b: *PthreadBarrier, a: ?*const anyopaque, count: c_uint) callconv(.c) c_int {
    _ = a;
    if (count -% 1 > INT_MAX - 1) return EINVAL;
    b.* = std.mem.zeroes(PthreadBarrier);
    b.__i[2] = @intCast(count -% 1); // _b_limit = count - 1
    return 0;
}

fn pthread_barrier_wait(b: *PthreadBarrier) callconv(.c) c_int {
    const limit = b.__i[2];
    if (limit == 0) return PTHREAD_BARRIER_SERIAL_THREAD;

    const gen: u32 = @bitCast(b.__i[0]); // _b_gen
    b.__i[3] += 1; // _b_count
    if (b.__i[3] > limit) {
        // Last thread to arrive: reset count, advance generation, wake all waiters.
        b.__i[3] = 0;
        b.__i[0] = @bitCast(gen +% 1);
        _ = futex_wake_fn(@ptrCast(&b.__i[0]), std.math.maxInt(u32), false);
        return PTHREAD_BARRIER_SERIAL_THREAD;
    }

    b.__i[4] += 1; // _b_leaving
    while (@as(u32, @bitCast(b.__i[0])) == gen) {
        _ = futex_wait_fn(@ptrCast(&b.__i[0]), gen);
    }
    b.__i[4] -= 1;
    if (b.__i[4] == 0) {
        _ = futex_wake_fn(@ptrCast(&b.__i[4]), std.math.maxInt(u32), false);
    }
    return 0;
}

fn pthread_barrierattr_init(a: *PthreadBarrierattr) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_barrierattr_destroy(a: ?*PthreadBarrierattr) callconv(.c) c_int {
    _ = a;
    return 0;
}

fn pthread_barrierattr_getpshared(a: *const PthreadBarrierattr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intFromBool(a.__attr != 0);
    return 0;
}

fn pthread_barrierattr_setpshared(a: *PthreadBarrierattr, pshared: c_int) callconv(.c) c_int {
    if (@as(c_uint, @bitCast(pshared)) > 1) return EINVAL;
    a.__attr = if (pshared != 0) INT_MIN_UINT else 0;
    return 0;
}

// --- Condition variable ---

fn pthread_cond_init(cv: *PthreadCond, a: ?*const PthreadCondattr) callconv(.c) c_int {
    cv.* = std.mem.zeroes(PthreadCond);
    if (a) |attr| {
        cv.__i[4] = @intCast(attr.__attr & 0x7fffffff); // _c_clock
    }
    return 0;
}

fn pthread_cond_destroy(cv: ?*PthreadCond) callconv(.c) c_int {
    const cond = cv orelse return EINVAL;
    if (cond.__i[3] != 0) return EBUSY; // _c_waiters
    return 0;
}

fn pthread_cond_signal(cv: *PthreadCond) callconv(.c) c_int {
    const seq: u32 = @bitCast(cv.__i[2]);
    cv.__i[2] = @bitCast(seq +% 1);
    if (cv.__i[3] > 0) {
        _ = futex_wake_fn(@ptrCast(&cv.__i[2]), 1, false);
    }
    return 0;
}

fn pthread_cond_broadcast(cv: *PthreadCond) callconv(.c) c_int {
    const seq: u32 = @bitCast(cv.__i[2]);
    cv.__i[2] = @bitCast(seq +% 1);
    if (cv.__i[3] > 0) {
        _ = futex_wake_fn(@ptrCast(&cv.__i[2]), std.math.maxInt(u32), false);
    }
    return 0;
}

fn pthread_cond_timedwait(cv: *PthreadCond, m: *PthreadMutex, ts: *const Timespec) callconv(.c) c_int {
    const self_tid = current_thread_fn().tid;
    if (m.__i[5] == 0 or (m.__i[1] != 0 and (m.__i[1] & OWNER_MASK) != self_tid)) return EPERM;

    const deadline_ns = switch (timespecToAbsNs(ts)) {
        .invalid => return EINVAL,
        .past => return ETIMEDOUT,
        .ok => |ns| ns,
    };

    const clk: wasi.clockid_t = if (cv.__i[4] == 1) .MONOTONIC else .REALTIME;
    const seq: u32 = @bitCast(cv.__i[2]);
    const saved_count = m.__i[5];

    cv.__i[3] += 1;
    m.__i[5] = 1;
    _ = mutexUnlock(m, false);

    const wait_res = futex_timedwait_fn(@ptrCast(&cv.__i[2]), seq, clk, deadline_ns, true);

    cv.__i[3] -= 1;
    _ = pthread_mutex_lock(m);
    m.__i[5] = saved_count;

    return if (wait_res == .timedout) ETIMEDOUT else 0;
}

fn pthread_cond_wait(cv: *PthreadCond, m: *PthreadMutex) callconv(.c) c_int {
    const self_tid = current_thread_fn().tid;
    if (m.__i[5] == 0 or (m.__i[1] != 0 and (m.__i[1] & OWNER_MASK) != self_tid)) return EPERM;

    const seq: u32 = @bitCast(cv.__i[2]);
    const saved_count = m.__i[5];

    cv.__i[3] += 1;
    m.__i[5] = 1;
    _ = mutexUnlock(m, false);

    _ = futex_wait_fn(@ptrCast(&cv.__i[2]), seq);

    cv.__i[3] -= 1;
    _ = pthread_mutex_lock(m);
    m.__i[5] = saved_count;
    return 0;
}

fn pthread_condattr_init(a: *PthreadCondattr) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_condattr_destroy(a: ?*PthreadCondattr) callconv(.c) c_int {
    _ = a;
    return 0;
}

fn pthread_condattr_getclock(a: *const PthreadCondattr, clk: **const ClockId) callconv(.c) c_int {
    if ((a.__attr & 0x7fffffff) == 0) clk.* = &_CLOCK_REALTIME;
    if ((a.__attr & 0x7fffffff) == 1) clk.* = &_CLOCK_MONOTONIC;
    return 0;
}

fn pthread_condattr_setclock(a: *PthreadCondattr, clk: *const ClockId) callconv(.c) c_int {
    if (clk.id -% 2 < 2) return EINVAL;
    a.__attr &= 0x80000000;
    a.__attr |= clk.id;
    return 0;
}

fn pthread_condattr_getpshared(a: *const PthreadCondattr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intCast(a.__attr >> 31);
    return 0;
}

fn pthread_condattr_setpshared(a: *PthreadCondattr, pshared: c_int) callconv(.c) c_int {
    const pshared_u: c_uint = @bitCast(pshared);
    if (pshared_u > 1) return EINVAL;
    a.__attr &= 0x7fffffff;
    a.__attr |= pshared_u << 31;
    return 0;
}

// --- Thread lifecycle & cancellation ---

const StartFn = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

const StartPayload = struct {
    td: *Pthread,
    entry: StartFn,
    arg: ?*anyopaque,
};

fn dummy() callconv(.c) void {}

fn __do_cleanup_push(cb: *Ptcb) callconv(.c) void {
    const self = current_thread_fn();
    cb.__next = self.cancelbuf;
    self.cancelbuf = cb;
}

fn __do_cleanup_pop(cb: *Ptcb) callconv(.c) void {
    current_thread_fn().cancelbuf = cb.__next;
}

fn _pthread_cleanup_push(cb: *Ptcb, f: ?*const fn (?*anyopaque) callconv(.c) void, x: ?*anyopaque) callconv(.c) void {
    cb.__f = f;
    cb.__x = x;
    __do_cleanup_push(cb);
}

fn _pthread_cleanup_pop(cb: *Ptcb, run: c_int) callconv(.c) void {
    __do_cleanup_pop(cb);
    if (run != 0) {
        if (cb.__f) |f| f(cb.__x);
    }
}

/// Runs cleanup handlers, TSD destructors, unlinks `self` from the active thread
/// list, and either defers stack deallocation (detached) or wakes any joiner.
/// Returns `true` if `self` was the last thread and called `exit(0)` (unreachable).
fn finishCurrentThread(result: ?*anyopaque) void {
    const self = current_thread_fn();
    self.canceldisable = 1;
    self.cancelasync = 0;
    self.result = result;

    while (self.cancelbuf) |cb| {
        self.cancelbuf = cb.__next;
        if (cb.__f) |f| f(cb.__x);
    }

    __pthread_tsd_run_dtors();
    __do_orphaned_stdio_locks();
    p3.taskContextSet(null);

    if (self.detach_state == DT_JOINABLE) {
        self.detach_state = DT_EXITING;
    }
    const state = self.detach_state;

    // If this is the only live thread, exit the process cleanly.
    if (self.next == null or self.next == self) {
        self.detach_state = state;
        exit(0);
    }

    self.tid = 0;

    // Unlink from active circular thread list.
    const next = self.next.?;
    const prev = self.prev.?;
    next.prev = prev;
    prev.next = next;
    self.prev = null;
    self.next = null;

    if (state == DT_DETACHED) {
        if (self.map_base != null) {
            // Free any previously-exited detached threads, then defer freeing `self`
            // until after we return / park so we never UAF our own active shadow stack.
            drainDeferredFrees();
            self.next = deferred_free_head;
            deferred_free_head = self;
        } else {
            freeThreadSlot(self.slot_id);
        }
        return;
    }

    self.detach_state = DT_EXITED;
    // Wake joiner via `resume-later` (yield=false) so our shadow stack cannot be
    // freed by the joiner before this function returns / parks.
    _ = futex_wake_fn(&self.joiner_futex, 1, false);
}

fn pthreadStartEntry(raw_payload: usize) callconv(.c) void {
    const payload: *StartPayload = @ptrFromInt(raw_payload);
    const td = payload.td;
    const entry = payload.entry;
    const arg = payload.arg;

    // Install per-thread handle in Component Model context slot 1.
    p3.contextSet1(td.slot_id);
    if (comptime use_self_hosted_tls) {
        if (td.tls_address != 0) {
            __wasm_init_tls(@ptrFromInt(td.tls_address));
        }
    }
    td.cm_tid = p3.threadIndex();

    const ret = entry(arg);
    finishCurrentThread(ret);
    // Returning here lets Wasmtime immediately reclaim this cooperative thread.
}

fn pthread_create(
    res: *?*Pthread,
    attrp: ?*const PthreadAttr,
    entry: StartFn,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    activateCoopThreading();
    drainDeferredFrees();

    const self = current_thread_fn();
    var attr: PthreadAttr = .{
        ._a_stacksize = __default_stacksize,
        ._a_guardsize = __default_guardsize,
    };
    if (attrp) |a| attr = a.*;

    const requested_stack = if (attr._a_stacksize != 0) attr._a_stacksize else __default_stacksize;
    const use_user_stack = attr._a_stackaddr != 0;

    // Metadata placed outside the user stack (or above the allocated shadow stack).
    const td_size = std.mem.alignForward(usize, @sizeOf(Pthread), 16);
    const tsd_bytes = std.mem.alignForward(usize, @sizeOf(?*anyopaque) * PTHREAD_KEYS_MAX, 16);

    var tls_bytes: usize = 0;
    var tls_align: usize = 1;
    var has_tls_block = false;
    if (comptime use_self_hosted_tls) {
        const tls_sz = __tls_size();
        if (tls_sz > 0) {
            tls_align = @max(__tls_align(), 1);
            // Over-allocate by `tls_align - 1` so runtime alignment stays inside the slice even if `tls_align > 16`.
            tls_bytes = std.mem.alignForward(usize, tls_sz + (tls_align - 1), 16);
            has_tls_block = true;
        }
    }

    var map_slice: []align(16) u8 = undefined;
    var shadow_stack_len: usize = 0;
    var stack_limit: usize = 0;
    var stack_top: usize = 0;
    var td: *Pthread = undefined;
    var tsd_ptr: [*]?*anyopaque = undefined;
    var tls_address: usize = 0;

    if (use_user_stack) {
        const meta_total = td_size + tsd_bytes + tls_bytes;
        map_slice = std.heap.wasm_allocator.alignedAlloc(u8, .@"16", meta_total) catch return EAGAIN;
        @memset(map_slice, 0);
        td = @ptrCast(@alignCast(map_slice.ptr));
        tsd_ptr = @ptrCast(@alignCast(map_slice.ptr + td_size));
        if (has_tls_block) {
            tls_address = std.mem.alignForward(usize, @intFromPtr(map_slice.ptr) + td_size + tsd_bytes, tls_align);
        }
        stack_top = attr._a_stackaddr & ~@as(usize, 15);
        stack_limit = attr._a_stackaddr -% requested_stack;
    } else {
        shadow_stack_len = std.mem.alignForward(
            usize,
            @max(requested_stack, MIN_ALLOC_STACK_SIZE) + p3.ShadowStack.canary_size,
            16,
        );
        const total = shadow_stack_len + td_size + tsd_bytes + tls_bytes;
        map_slice = std.heap.wasm_allocator.alignedAlloc(u8, .@"16", total) catch return EAGAIN;
        // Write shadow-stack canary at base[0..16] and zero metadata.
        var ss = p3.ShadowStack.init(map_slice[0..shadow_stack_len]);
        _ = &ss;
        @memset(map_slice[shadow_stack_len..], 0);
        stack_limit = @intFromPtr(map_slice.ptr) + p3.ShadowStack.canary_size;
        stack_top = @intFromPtr(map_slice.ptr) + shadow_stack_len;
        td = @ptrCast(@alignCast(map_slice.ptr + shadow_stack_len));
        tsd_ptr = @ptrCast(@alignCast(map_slice.ptr + shadow_stack_len + td_size));
        if (has_tls_block) {
            tls_address = std.mem.alignForward(
                usize,
                @intFromPtr(map_slice.ptr) + shadow_stack_len + td_size + tsd_bytes,
                tls_align,
            );
        }
    }

    const slot_id = allocThreadSlot(td) orelse {
        std.heap.wasm_allocator.free(map_slice);
        return EAGAIN;
    };

    // Place StartPayload and CoopStartArgs at the top of the child's shadow stack.
    const payload_size = std.mem.alignForward(usize, @sizeOf(StartPayload), 16);
    const start_args_size = std.mem.alignForward(usize, @sizeOf(p3.CoopStartArgs), 16);
    const reserved = payload_size + start_args_size;
    if (stack_top < stack_limit + reserved) {
        freeThreadSlot(slot_id);
        std.heap.wasm_allocator.free(map_slice);
        return EINVAL;
    }

    const payload_addr = stack_top - payload_size;
    const args_addr = payload_addr - start_args_size;
    const child_sp = args_addr & ~@as(usize, 15);

    const payload: *StartPayload = @ptrFromInt(payload_addr);
    payload.* = .{
        .td = td,
        .entry = entry,
        .arg = arg,
    };

    const start_args: *p3.CoopStartArgs = @ptrFromInt(args_addr);
    start_args.* = .{
        .stack_top = child_sp,
        .entry = &pthreadStartEntry,
        .arg = payload_addr,
    };

    td.* = .{
        .self = td,
        .tid = slot_id,
        .detach_state = if (attr._a_detach != 0) DT_DETACHED else DT_JOINABLE,
        .map_base = map_slice.ptr,
        .map_size = map_slice.len,
        .stack = @ptrFromInt(child_sp),
        .stack_size = child_sp - stack_limit,
        .guard_size = 0,
        .tsd = tsd_ptr,
        .canary = self.canary,
        .sysinfo = self.sysinfo,
        .slot_id = slot_id,
        .shadow_stack_len = shadow_stack_len,
        .tls_address = tls_address,
    };

    const cm_tid = p3.spawnCooperativeThread(start_args);
    if (cm_tid < 0) {
        // Component Model #760: thread.new-indirect returns -1 on resource exhaustion.
        freeThreadSlot(slot_id);
        std.heap.wasm_allocator.free(map_slice);
        return EAGAIN;
    }
    td.cm_tid = cm_tid;

    // Link into circular live thread list.
    const self_next = self.next.?;
    td.next = self_next;
    td.prev = self;
    self_next.prev = td;
    self.next = td;

    res.* = td;

    // Eagerly give the newly created cooperative thread its first turn.
    _ = p3.threadYieldThenResume(cm_tid);
    return 0;
}

/// Terminates the calling cooperative pthread without unwinding Wasm frames.
/// Note: WASI 0.3.3 does not provide a `thread.exit` built-in yet; guest linear
/// memory is still reclaimed on `pthread_join`/deferred free because
/// `park_thread_fn` (`threadParkForever`) never touches `__stack_pointer` or
/// linear memory, while the host fiber remains parked until task completion.
/// Returning normally from the thread entry function reclaims the host fiber
/// immediately.
fn pthread_exit(retval: ?*anyopaque) callconv(.c) noreturn {
    finishCurrentThread(retval);
    park_thread_fn();
}

fn pthread_detach(t: ?*Pthread) callconv(.c) c_int {
    const td = t orelse return ESRCH;
    const state = td.detach_state;
    if (state == DT_DETACHED) return EINVAL;
    if (state == DT_EXITING or state == DT_EXITED) {
        return pthread_join(td, null);
    }
    td.detach_state = DT_DETACHED;
    return 0;
}

fn pthread_getattr_np(t: ?*Pthread, a: *PthreadAttr) callconv(.c) c_int {
    const td = t orelse return ESRCH;
    a.* = .{
        ._a_stacksize = td.stack_size,
        ._a_guardsize = td.guard_size,
        ._a_stackaddr = @intFromPtr(td.stack),
        ._a_detach = if (td.detach_state == DT_DETACHED) PTHREAD_CREATE_DETACHED else 0,
    };
    return 0;
}

fn pthread_timedjoin_np(t: ?*Pthread, res: ?*?*anyopaque, at: ?*const Timespec) callconv(.c) c_int {
    drainDeferredFrees();
    const td = t orelse return ESRCH;
    if (td == current_thread_fn()) return EDEADLK;
    const state = td.detach_state;
    if (state >= DT_DETACHED) return EINVAL;

    if (state == DT_EXITED) {
        if (res) |r| r.* = td.result;
        freeThreadResources(td);
        return 0;
    }

    if (td.joiner_futex != 0) return EINVAL; // another thread is already joining

    var deadline_ns: u64 = 0;
    if (at) |ts| {
        switch (timespecToAbsNs(ts)) {
            .invalid => return EINVAL,
            .past => return ETIMEDOUT,
            .ok => |ns| deadline_ns = ns,
        }
    }

    td.joiner_futex = 1;
    var rc: c_int = 0;
    while (td.detach_state != DT_EXITED) {
        const wait_res = if (at != null)
            futex_timedwait_fn(&td.joiner_futex, 1, .REALTIME, deadline_ns, true)
        else
            futex_wait_fn(&td.joiner_futex, 1);
        if (td.detach_state == DT_EXITED) break;
        if (wait_res == .timedout) {
            rc = ETIMEDOUT;
            break;
        }
        _ = p3.threadYield();
    }
    td.joiner_futex = 0;
    if (rc != 0) return rc;

    if (res) |r| r.* = td.result;
    freeThreadResources(td);
    return 0;
}

fn pthread_join(t: ?*Pthread, res: ?*?*anyopaque) callconv(.c) c_int {
    return pthread_timedjoin_np(t, res, null);
}

fn pthread_tryjoin_np(t: ?*Pthread, res: ?*?*anyopaque) callconv(.c) c_int {
    const td = t orelse return ESRCH;
    if (td.detach_state == DT_JOINABLE or td.detach_state == DT_EXITING) return EBUSY;
    return pthread_join(td, res);
}

fn pthread_self() callconv(.c) *Pthread {
    return current_thread_fn();
}

/// The variable that Preview 2 objects from other WASI toolchains access directly. The main thread
/// keeps its value here so that they can be linked into a Preview 3 program.
const errno_variable = @extern(*c_int, .{ .name = "errno" });

fn __errno_location() callconv(.c) *c_int {
    const td = current_thread_fn();
    return if (td.tid == MAIN_THREAD_TID) errno_variable else &td.errno_val;
}

fn __init_tp(p: ?*anyopaque) callconv(.c) c_int {
    _ = p;
    ensureMainThreadInit();
    return 0;
}

fn pthread_equal(a: ?*anyopaque, b: ?*anyopaque) callconv(.c) c_int {
    return @intFromBool(a == b);
}

fn pthread_setcancelstate(new: c_int, old: ?*c_int) callconv(.c) c_int {
    if (@as(c_uint, @bitCast(new)) > 2) return EINVAL;
    const self = current_thread_fn();
    if (old) |o| o.* = self.canceldisable;
    self.canceldisable = @intCast(@as(c_uint, @bitCast(new)));
    return 0;
}

fn pthread_setcanceltype(new: c_int, old: ?*c_int) callconv(.c) c_int {
    if (@as(c_uint, @bitCast(new)) > 1) return EINVAL;
    const self = current_thread_fn();
    if (old) |o| o.* = self.cancelasync;
    self.cancelasync = @intCast(@as(c_uint, @bitCast(new)));
    return 0;
}

fn pthread_cancel(t: ?*anyopaque) callconv(.c) c_int {
    _ = t;
    return ENOTSUP;
}

fn pthread_setname_np(t: ?*Pthread, name: [*:0]const u8) callconv(.c) c_int {
    const td = t orelse return ESRCH;
    const len = std.mem.len(name);
    if (len >= td.name.len) return ERANGE;
    @memcpy(td.name[0..len], name[0..len]);
    td.name[len] = 0;
    return 0;
}

fn pthread_getname_np(t: ?*Pthread, buf: [*]u8, len: usize) callconv(.c) c_int {
    const td = t orelse return ESRCH;
    const name_len = std.mem.indexOfScalar(u8, &td.name, 0) orelse td.name.len;
    if (len <= name_len) return ERANGE;
    @memcpy(buf[0..name_len], td.name[0..name_len]);
    buf[name_len] = 0;
    return 0;
}

fn thrd_sleep(req: ?*const anyopaque, rem: ?*anyopaque) callconv(.c) c_int {
    const ret = -clock_nanosleep(&_CLOCK_REALTIME, 0, req, rem);
    return switch (ret) {
        0 => 0,
        -EINTR => -1, // value specified by C11
        else => -2,
    };
}

fn thrd_yield() callconv(.c) void {
    _ = p3.threadYield();
}

fn __wasilibc_task_context_get() callconv(.c) ?*anyopaque {
    return p3.taskContextGet();
}

fn __wasilibc_task_context_set(ctx: ?*anyopaque) callconv(.c) void {
    p3.taskContextSet(ctx);
}

// --- Thread-specific data (TSD) ---

fn __pthread_key_create(k: *c_uint, dtor_arg: ?DtorFn) callconv(.c) c_int {
    const self = current_thread_fn();
    if (self.tsd == null) self.tsd = &__pthread_tsd_main;

    const dtor: DtorFn = dtor_arg orelse &nodtor;

    _ = pthread_rwlock_wrlock(&key_lock);
    var j: c_uint = next_key;
    while (true) {
        if (keys[j] == null) {
            next_key = (j + 1) % @as(c_uint, PTHREAD_KEYS_MAX);
            k.* = j;
            keys[j] = dtor;
            _ = pthread_rwlock_unlock(&key_lock);
            return 0;
        }
        j = (j + 1) % @as(c_uint, PTHREAD_KEYS_MAX);
        if (j == next_key) break;
    }
    _ = pthread_rwlock_unlock(&key_lock);
    return EAGAIN;
}

fn __pthread_key_delete(k: c_uint) callconv(.c) c_int {
    if (k >= PTHREAD_KEYS_MAX) return EINVAL;
    const self = current_thread_fn();
    _ = pthread_rwlock_wrlock(&key_lock);

    var td: ?*Pthread = self;
    while (td) |cur| {
        if (cur.tsd) |tsd| tsd[k] = null;
        if (cur.next == null or cur.next == self) break;
        td = cur.next;
    }

    keys[k] = null;
    _ = pthread_rwlock_unlock(&key_lock);
    return 0;
}

fn __pthread_tsd_run_dtors() callconv(.c) void {
    const self = current_thread_fn();
    var j: usize = 0;
    while ((self.flags & 1) != 0 and j < PTHREAD_DESTRUCTOR_ITERATIONS) : (j += 1) {
        _ = pthread_rwlock_rdlock(&key_lock);
        self.flags &= ~@as(u8, 1);
        for (0..PTHREAD_KEYS_MAX) |i| {
            const tsd = self.tsd orelse break;
            const val = tsd[i];
            const dtor = keys[i];
            tsd[i] = null;
            if (val != null and dtor != null and dtor != @as(?DtorFn, &nodtor)) {
                _ = pthread_rwlock_unlock(&key_lock);
                dtor.?(val);
                _ = pthread_rwlock_rdlock(&key_lock);
            }
        }
        _ = pthread_rwlock_unlock(&key_lock);
    }
}

fn pthread_getspecific(k: c_uint) callconv(.c) ?*anyopaque {
    if (k >= PTHREAD_KEYS_MAX) return null;
    const self = current_thread_fn();
    const tsd = self.tsd orelse return null;
    return tsd[k];
}

fn pthread_setspecific(k: c_uint, x: ?*const anyopaque) callconv(.c) c_int {
    if (k >= PTHREAD_KEYS_MAX) return EINVAL;
    const self = current_thread_fn();
    const tsd = self.tsd orelse blk: {
        self.tsd = &__pthread_tsd_main;
        break :blk @as([*]?*anyopaque, &__pthread_tsd_main);
    };
    const mut_x: ?*anyopaque = @constCast(x);
    if (tsd[k] != mut_x) {
        tsd[k] = mut_x;
        self.flags |= 1; // tsd_used = 1
    }
    return 0;
}

// --- Mutex ---

fn pthread_mutex_init(m: *PthreadMutex, a: ?*const PthreadMutexattr) callconv(.c) c_int {
    m.* = std.mem.zeroes(PthreadMutex);
    if (a) |attr| m.__i[0] = @bitCast(attr.__attr); // _m_type
    return 0;
}

fn pthread_mutex_destroy(m: *PthreadMutex) callconv(.c) c_int {
    if (m.__i[0] > 128) return EINVAL;
    if (m.__i[1] != 0 or m.__i[2] != 0) return EBUSY;
    return 0;
}

fn pthread_mutex_consistent(m: ?*anyopaque) callconv(.c) c_int {
    _ = m;
    return EINVAL;
}

fn pthread_mutex_getprioceiling(m: ?*const anyopaque, ceiling: ?*c_int) callconv(.c) c_int {
    _ = .{ m, ceiling };
    return EINVAL;
}

fn pthread_mutex_lock(m: *PthreadMutex) callconv(.c) c_int {
    const self_tid = current_thread_fn().tid;
    const mtype = m.__i[0] & 3;

    if (m.__i[1] == 0) {
        m.__i[1] = self_tid;
        m.__i[5] = 1;
        return 0;
    }
    if ((m.__i[1] & OWNER_MASK) == self_tid) {
        if (mtype == PTHREAD_MUTEX_RECURSIVE) {
            if (@as(c_uint, @bitCast(m.__i[5])) >= INT_MAX) return EAGAIN;
            m.__i[5] += 1;
            return 0;
        }
        return EDEADLK;
    }

    m.__i[2] += 1;
    defer m.__i[2] -= 1;

    while (m.__i[1] != 0) {
        const cur = m.__i[1] | MAYBE_WAITERS;
        m.__i[1] = cur;
        _ = futex_wait_fn(@ptrCast(&m.__i[1]), @bitCast(cur));
    }
    m.__i[1] = self_tid | (if (m.__i[2] > 1) MAYBE_WAITERS else 0);
    m.__i[5] = 1;
    return 0;
}

fn pthread_mutex_timedlock(m: *PthreadMutex, at: *const Timespec) callconv(.c) c_int {
    const self_tid = current_thread_fn().tid;
    const mtype = m.__i[0] & 3;

    if (m.__i[1] == 0) {
        m.__i[1] = self_tid;
        m.__i[5] = 1;
        return 0;
    }
    if ((m.__i[1] & OWNER_MASK) == self_tid) {
        if (mtype == PTHREAD_MUTEX_RECURSIVE) {
            if (@as(c_uint, @bitCast(m.__i[5])) >= INT_MAX) return EAGAIN;
            m.__i[5] += 1;
            return 0;
        }
        if (mtype == PTHREAD_MUTEX_ERRORCHECK) return EDEADLK;
    }

    const deadline_ns = switch (timespecToAbsNs(at)) {
        .invalid => return EINVAL,
        .past => return ETIMEDOUT,
        .ok => |ns| ns,
    };

    m.__i[2] += 1;
    defer m.__i[2] -= 1;

    while (m.__i[1] != 0) {
        const cur = m.__i[1] | MAYBE_WAITERS;
        m.__i[1] = cur;
        if (futex_timedwait_fn(@ptrCast(&m.__i[1]), @bitCast(cur), .REALTIME, deadline_ns, true) == .timedout) {
            if (m.__i[1] == 0) break;
            return ETIMEDOUT;
        }
    }
    m.__i[1] = self_tid | (if (m.__i[2] > 1) MAYBE_WAITERS else 0);
    m.__i[5] = 1;
    return 0;
}

fn pthread_mutex_trylock(m: *PthreadMutex) callconv(.c) c_int {
    const self_tid = current_thread_fn().tid;
    const mtype = m.__i[0] & 3;

    if (m.__i[1] == 0) {
        m.__i[1] = self_tid;
        m.__i[5] = 1;
        return 0;
    }
    if (mtype == PTHREAD_MUTEX_RECURSIVE and (m.__i[1] & OWNER_MASK) == self_tid) {
        if (@as(c_uint, @bitCast(m.__i[5])) >= INT_MAX) return EAGAIN;
        m.__i[5] += 1;
        return 0;
    }
    return EBUSY;
}

fn mutexUnlock(m: *PthreadMutex, yield_to_waiter: bool) c_int {
    const self_tid = current_thread_fn().tid;
    if (m.__i[5] == 0 or m.__i[1] == 0) return EPERM;
    if ((m.__i[1] & OWNER_MASK) != self_tid) return EPERM;

    if (m.__i[5] > 1) {
        m.__i[5] -= 1;
        return 0;
    }

    const had_waiters = (m.__i[1] & MAYBE_WAITERS) != 0 or m.__i[2] > 0;
    m.__i[5] = 0;
    m.__i[1] = 0;
    if (had_waiters) {
        _ = futex_wake_fn(@ptrCast(&m.__i[1]), 1, yield_to_waiter);
    }
    return 0;
}

fn pthread_mutex_unlock(m: *PthreadMutex) callconv(.c) c_int {
    return mutexUnlock(m, true);
}

// --- Cooperative stdio locking helpers (called by lib/c/stdio.zig) ---

fn __wasip3_lockfile(lock_ptr: *c_int) callconv(.c) c_int {
    if (!coop_threading_enabled) return 0;
    const tid = current_thread_fn().tid;
    if ((lock_ptr.* & ~MAYBE_WAITERS) == tid) return 0;
    if (lock_ptr.* == 0) {
        lock_ptr.* = tid;
        return 1;
    }
    while (lock_ptr.* != 0) {
        const owner = lock_ptr.* | MAYBE_WAITERS;
        lock_ptr.* = owner;
        _ = futex_wait_fn(@ptrCast(lock_ptr), @bitCast(owner));
    }
    // Preserve MAYBE_WAITERS on slow-path acquire so any remaining queued
    // waiters are woken when this thread unlocks.
    lock_ptr.* = tid | MAYBE_WAITERS;
    return 1;
}

fn __wasip3_unlockfile(lock_ptr: *c_int) callconv(.c) void {
    const prev = lock_ptr.*;
    lock_ptr.* = 0;
    if (coop_threading_enabled and (prev & MAYBE_WAITERS) != 0) {
        _ = futex_wake_fn(@ptrCast(lock_ptr), 1, false);
    }
}

fn __wasip3_current_tid() callconv(.c) c_int {
    return current_thread_fn().tid;
}

fn __wasip3_stdio_locks_ptr() callconv(.c) *?*anyopaque {
    return &current_thread_fn().stdio_locks;
}

fn pthread_mutexattr_init(a: *PthreadMutexattr) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_mutexattr_destroy(a: ?*PthreadMutexattr) callconv(.c) c_int {
    _ = a;
    return 0;
}

fn pthread_mutexattr_getprotocol(a: *const PthreadMutexattr, protocol: *c_int) callconv(.c) c_int {
    protocol.* = @intCast((a.__attr / 8) % 2);
    return 0;
}

fn pthread_mutexattr_setprotocol(a: *PthreadMutexattr, protocol: c_int) callconv(.c) c_int {
    return switch (protocol) {
        PTHREAD_PRIO_NONE => {
            a.__attr &= ~@as(c_uint, 8);
            return 0;
        },
        PTHREAD_PRIO_INHERIT, PTHREAD_PRIO_PROTECT => ENOTSUP,
        else => EINVAL,
    };
}

fn pthread_mutexattr_getpshared(a: *const PthreadMutexattr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intCast((a.__attr / 128) % 2);
    return 0;
}

fn pthread_mutexattr_setpshared(a: *PthreadMutexattr, pshared: c_int) callconv(.c) c_int {
    const pshared_u: c_uint = @bitCast(pshared);
    if (pshared_u > 1) return EINVAL;
    a.__attr &= ~@as(c_uint, 128);
    a.__attr |= pshared_u << 7;
    return 0;
}

fn pthread_mutexattr_getrobust(a: *const PthreadMutexattr, robust: *c_int) callconv(.c) c_int {
    robust.* = @intCast((a.__attr / 4) % 2);
    return 0;
}

fn pthread_mutexattr_setrobust(a: *PthreadMutexattr, robust: c_int) callconv(.c) c_int {
    _ = a;
    if (robust != 0) return EINVAL;
    return 0;
}

fn pthread_mutexattr_gettype(a: *const PthreadMutexattr, @"type": *c_int) callconv(.c) c_int {
    @"type".* = @intCast(a.__attr & 3);
    return 0;
}

fn pthread_mutexattr_settype(a: *PthreadMutexattr, @"type": c_int) callconv(.c) c_int {
    const type_u: c_uint = @bitCast(@"type");
    if (type_u > 2) return EINVAL;
    a.__attr = (a.__attr & ~@as(c_uint, 3)) | type_u;
    return 0;
}

// --- Once ---

fn pthread_once(control: *c_int, init: *const fn () callconv(.c) void) callconv(.c) c_int {
    if (control.* == 2) return 0;
    if (control.* == 0) {
        control.* = 1;
        init();
        control.* = 2;
        _ = futex_wake_fn(@ptrCast(control), std.math.maxInt(u32), false);
        return 0;
    }
    while (control.* == 1) {
        _ = futex_wait_fn(@ptrCast(control), 1);
    }
    return 0;
}

// --- Read-write lock ---

fn pthread_rwlock_init(rw: *PthreadRwlock, a: ?*const PthreadRwlockattr) callconv(.c) c_int {
    rw.* = std.mem.zeroes(PthreadRwlock);
    if (a) |attr| rw.__i[2] = @bitCast(attr.__attr[0] *% 128); // _rw_shared
    return 0;
}

fn pthread_rwlock_destroy(rw: ?*PthreadRwlock) callconv(.c) c_int {
    const lock = rw orelse return EINVAL;
    if (lock.__i[0] != 0 or lock.__i[1] != 0) return EBUSY;
    return 0;
}

fn pthread_rwlock_rdlock(rw: *PthreadRwlock) callconv(.c) c_int {
    while (rw.__i[0] == RW_WRITER) {
        if (!coop_threading_enabled) return EDEADLK;
        rw.__i[1] += 1;
        _ = futex_wait_fn(@ptrCast(&rw.__i[0]), @bitCast(@as(c_int, RW_WRITER)));
        rw.__i[1] -= 1;
    }
    if (rw.__i[0] == RW_WRITER - 1) return EAGAIN;
    rw.__i[0] += 1;
    return 0;
}

fn pthread_rwlock_timedrdlock(rw: *PthreadRwlock, at: *const Timespec) callconv(.c) c_int {
    if (rw.__i[0] != RW_WRITER) {
        if (rw.__i[0] == RW_WRITER - 1) return EAGAIN;
        rw.__i[0] += 1;
        return 0;
    }
    const deadline_ns = switch (timespecToAbsNs(at)) {
        .invalid => return EINVAL,
        .past => return ETIMEDOUT,
        .ok => |ns| ns,
    };
    while (rw.__i[0] == RW_WRITER) {
        rw.__i[1] += 1;
        const res = futex_timedwait_fn(@ptrCast(&rw.__i[0]), @bitCast(@as(c_int, RW_WRITER)), .REALTIME, deadline_ns, true);
        rw.__i[1] -= 1;
        if (res == .timedout) {
            if (rw.__i[0] != RW_WRITER) break;
            return ETIMEDOUT;
        }
    }
    if (rw.__i[0] == RW_WRITER - 1) return EAGAIN;
    rw.__i[0] += 1;
    return 0;
}

fn pthread_rwlock_wrlock(rw: *PthreadRwlock) callconv(.c) c_int {
    while (rw.__i[0] != 0) {
        if (!coop_threading_enabled) return EDEADLK;
        const cur = rw.__i[0];
        rw.__i[1] += 1;
        _ = futex_wait_fn(@ptrCast(&rw.__i[0]), @bitCast(cur));
        rw.__i[1] -= 1;
    }
    rw.__i[0] = RW_WRITER;
    return 0;
}

fn pthread_rwlock_timedwrlock(rw: *PthreadRwlock, at: *const Timespec) callconv(.c) c_int {
    if (rw.__i[0] == 0) {
        rw.__i[0] = RW_WRITER;
        return 0;
    }
    const deadline_ns = switch (timespecToAbsNs(at)) {
        .invalid => return EINVAL,
        .past => return ETIMEDOUT,
        .ok => |ns| ns,
    };
    while (rw.__i[0] != 0) {
        const cur = rw.__i[0];
        rw.__i[1] += 1;
        const res = futex_timedwait_fn(@ptrCast(&rw.__i[0]), @bitCast(cur), .REALTIME, deadline_ns, true);
        rw.__i[1] -= 1;
        if (res == .timedout) {
            if (rw.__i[0] == 0) break;
            return ETIMEDOUT;
        }
    }
    rw.__i[0] = RW_WRITER;
    return 0;
}

fn pthread_rwlock_tryrdlock(rw: *PthreadRwlock) callconv(.c) c_int {
    if (rw.__i[0] == RW_WRITER) return EBUSY;
    if (rw.__i[0] == RW_WRITER - 1) return EAGAIN;
    rw.__i[0] += 1;
    return 0;
}

fn pthread_rwlock_trywrlock(rw: *PthreadRwlock) callconv(.c) c_int {
    if (rw.__i[0] != 0) return EBUSY;
    rw.__i[0] = RW_WRITER;
    return 0;
}

fn pthread_rwlock_unlock(rw: *PthreadRwlock) callconv(.c) c_int {
    if (rw.__i[0] == RW_WRITER) {
        rw.__i[0] = 0;
        if (rw.__i[1] > 0) {
            _ = futex_wake_fn(@ptrCast(&rw.__i[0]), std.math.maxInt(u32), false);
        }
    } else if (rw.__i[0] > 0) {
        rw.__i[0] -= 1;
        if (rw.__i[0] == 0 and rw.__i[1] > 0) {
            _ = futex_wake_fn(@ptrCast(&rw.__i[0]), std.math.maxInt(u32), false);
        }
    }
    return 0;
}

fn pthread_rwlockattr_init(a: *PthreadRwlockattr) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_rwlockattr_destroy(a: ?*PthreadRwlockattr) callconv(.c) c_int {
    _ = a;
    return 0;
}

fn pthread_rwlockattr_getpshared(a: *const PthreadRwlockattr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @bitCast(a.__attr[0]);
    return 0;
}

fn pthread_rwlockattr_setpshared(a: *PthreadRwlockattr, pshared: c_int) callconv(.c) c_int {
    const pshared_u: c_uint = @bitCast(pshared);
    if (pshared_u > 1) return EINVAL;
    a.__attr[0] = pshared_u;
    return 0;
}

// --- Symbol exports ---

comptime {
    // Global variables
    symbol(&__default_stacksize, "__default_stacksize");
    symbol(&__default_guardsize, "__default_guardsize");
    symbol(&__pthread_tsd_size, "__pthread_tsd_size");
    symbol(&__pthread_tsd_main, "__pthread_tsd_main");
    symbol(&__wasilibc_pthread_self, "__wasilibc_pthread_self");

    if (use_self_hosted_tls) symbol(&__wasm_task_hook, "__wasm_task_hook");

    // Per-thread errno & task context
    symbol(&__errno_location, "__errno_location");
    symbol(&__wasilibc_task_context_get, "__wasilibc_task_context_get");
    symbol(&__wasilibc_task_context_set, "__wasilibc_task_context_set");

    // Attributes
    symbol(&pthread_attr_init, "pthread_attr_init");
    symbol(&pthread_attr_destroy, "pthread_attr_destroy");
    symbol(&pthread_attr_getdetachstate, "pthread_attr_getdetachstate");
    symbol(&pthread_attr_setdetachstate, "pthread_attr_setdetachstate");
    symbol(&pthread_attr_getguardsize, "pthread_attr_getguardsize");
    symbol(&pthread_attr_setguardsize, "pthread_attr_setguardsize");
    symbol(&pthread_attr_getinheritsched, "pthread_attr_getinheritsched");
    symbol(&pthread_attr_getschedparam, "pthread_attr_getschedparam");
    symbol(&pthread_attr_setschedparam, "pthread_attr_setschedparam");
    symbol(&pthread_attr_getschedpolicy, "pthread_attr_getschedpolicy");
    symbol(&pthread_attr_getscope, "pthread_attr_getscope");
    symbol(&pthread_attr_getstack, "pthread_attr_getstack");
    symbol(&pthread_attr_setstack, "pthread_attr_setstack");
    symbol(&pthread_attr_getstacksize, "pthread_attr_getstacksize");
    symbol(&pthread_attr_setstacksize, "pthread_attr_setstacksize");

    // Barrier
    symbol(&pthread_barrier_destroy, "pthread_barrier_destroy");
    symbol(&pthread_barrier_init, "pthread_barrier_init");
    symbol(&pthread_barrier_wait, "pthread_barrier_wait");
    symbol(&pthread_barrierattr_init, "pthread_barrierattr_init");
    symbol(&pthread_barrierattr_destroy, "pthread_barrierattr_destroy");
    symbol(&pthread_barrierattr_getpshared, "pthread_barrierattr_getpshared");
    symbol(&pthread_barrierattr_setpshared, "pthread_barrierattr_setpshared");

    // Condition variable
    symbol(&pthread_cond_broadcast, "pthread_cond_broadcast");
    symbol(&pthread_cond_destroy, "pthread_cond_destroy");
    symbol(&pthread_cond_init, "pthread_cond_init");
    symbol(&pthread_cond_signal, "pthread_cond_signal");
    symbol(&pthread_cond_timedwait, "__pthread_cond_timedwait");
    symbol(&pthread_cond_timedwait, "pthread_cond_timedwait");
    symbol(&pthread_cond_wait, "pthread_cond_wait");
    symbol(&pthread_condattr_init, "pthread_condattr_init");
    symbol(&pthread_condattr_destroy, "pthread_condattr_destroy");
    symbol(&pthread_condattr_getclock, "pthread_condattr_getclock");
    symbol(&pthread_condattr_setclock, "pthread_condattr_setclock");
    symbol(&pthread_condattr_getpshared, "pthread_condattr_getpshared");
    symbol(&pthread_condattr_setpshared, "pthread_condattr_setpshared");

    // Thread lifecycle & cancellation
    symbol(&dummy, "__acquire_ptc");
    symbol(&dummy, "__release_ptc");
    symbol(&dummy, "__tl_lock");
    symbol(&dummy, "__tl_unlock");
    symbol(&__do_cleanup_push, "__do_cleanup_push");
    symbol(&__do_cleanup_pop, "__do_cleanup_pop");
    symbol(&_pthread_cleanup_push, "_pthread_cleanup_push");
    symbol(&_pthread_cleanup_pop, "_pthread_cleanup_pop");
    symbol(&pthread_create, "__pthread_create");
    symbol(&pthread_create, "pthread_create");
    symbol(&pthread_exit, "__pthread_exit");
    symbol(&pthread_exit, "pthread_exit");
    symbol(&pthread_detach, "__pthread_detach");
    symbol(&pthread_detach, "pthread_detach");
    symbol(&pthread_detach, "thrd_detach");
    symbol(&pthread_getattr_np, "pthread_getattr_np");
    symbol(&pthread_tryjoin_np, "__pthread_tryjoin_np");
    symbol(&pthread_tryjoin_np, "pthread_tryjoin_np");
    symbol(&pthread_timedjoin_np, "__pthread_timedjoin_np");
    symbol(&pthread_timedjoin_np, "pthread_timedjoin_np");
    symbol(&pthread_join, "__pthread_join");
    symbol(&pthread_join, "pthread_join");
    symbol(&pthread_self, "__pthread_self");
    symbol(&pthread_self, "pthread_self");
    symbol(&pthread_self, "thrd_current");
    symbol(&__init_tp, "__init_tp");
    symbol(&pthread_equal, "pthread_equal");
    symbol(&pthread_equal, "thrd_equal");
    symbol(&pthread_setcancelstate, "__pthread_setcancelstate");
    symbol(&pthread_setcancelstate, "pthread_setcancelstate");
    symbol(&pthread_setcanceltype, "pthread_setcanceltype");
    symbol(&dummy, "__testcancel");
    symbol(&dummy, "__pthread_testcancel");
    symbol(&dummy, "pthread_testcancel");
    symbol(&dummy, "_pthread_testcancel");
    symbol(&pthread_cancel, "pthread_cancel");
    symbol(&pthread_setname_np, "pthread_setname_np");
    symbol(&pthread_getname_np, "pthread_getname_np");
    symbol(&thrd_sleep, "thrd_sleep");
    symbol(&thrd_yield, "thrd_yield");

    // Thread-specific data
    symbol(&__pthread_key_create, "__pthread_key_create");
    symbol(&__pthread_key_create, "pthread_key_create");
    symbol(&__pthread_key_delete, "__pthread_key_delete");
    symbol(&__pthread_key_delete, "pthread_key_delete");
    symbol(&__pthread_tsd_run_dtors, "__pthread_tsd_run_dtors");
    symbol(&pthread_getspecific, "pthread_getspecific");
    symbol(&pthread_getspecific, "tss_get");
    symbol(&pthread_setspecific, "pthread_setspecific");
    symbol(&pthread_setspecific, "tss_set");

    // Mutex
    symbol(&__wasip3_lockfile, "__wasip3_lockfile");
    symbol(&__wasip3_unlockfile, "__wasip3_unlockfile");
    symbol(&__wasip3_current_tid, "__wasip3_current_tid");
    symbol(&__wasip3_stdio_locks_ptr, "__wasip3_stdio_locks_ptr");
    symbol(&pthread_mutex_init, "pthread_mutex_init");
    symbol(&pthread_mutex_destroy, "pthread_mutex_destroy");
    symbol(&pthread_mutex_consistent, "pthread_mutex_consistent");
    symbol(&pthread_mutex_getprioceiling, "pthread_mutex_getprioceiling");
    symbol(&pthread_mutex_lock, "__pthread_mutex_lock");
    symbol(&pthread_mutex_lock, "pthread_mutex_lock");
    symbol(&pthread_mutex_timedlock, "__pthread_mutex_timedlock");
    symbol(&pthread_mutex_timedlock, "pthread_mutex_timedlock");
    symbol(&pthread_mutex_trylock, "__pthread_mutex_trylock");
    symbol(&pthread_mutex_trylock, "pthread_mutex_trylock");
    symbol(&pthread_mutex_unlock, "__pthread_mutex_unlock");
    symbol(&pthread_mutex_unlock, "pthread_mutex_unlock");
    symbol(&pthread_mutexattr_init, "pthread_mutexattr_init");
    symbol(&pthread_mutexattr_destroy, "pthread_mutexattr_destroy");
    symbol(&pthread_mutexattr_getprotocol, "pthread_mutexattr_getprotocol");
    symbol(&pthread_mutexattr_setprotocol, "pthread_mutexattr_setprotocol");
    symbol(&pthread_mutexattr_getpshared, "pthread_mutexattr_getpshared");
    symbol(&pthread_mutexattr_setpshared, "pthread_mutexattr_setpshared");
    symbol(&pthread_mutexattr_getrobust, "pthread_mutexattr_getrobust");
    symbol(&pthread_mutexattr_setrobust, "pthread_mutexattr_setrobust");
    symbol(&pthread_mutexattr_gettype, "pthread_mutexattr_gettype");
    symbol(&pthread_mutexattr_settype, "pthread_mutexattr_settype");

    // Once
    symbol(&pthread_once, "__pthread_once");
    symbol(&pthread_once, "pthread_once");

    // Read-write lock
    symbol(&pthread_rwlock_init, "pthread_rwlock_init");
    symbol(&pthread_rwlock_destroy, "pthread_rwlock_destroy");
    symbol(&pthread_rwlock_rdlock, "__pthread_rwlock_rdlock");
    symbol(&pthread_rwlock_rdlock, "pthread_rwlock_rdlock");
    symbol(&pthread_rwlock_timedrdlock, "__pthread_rwlock_timedrdlock");
    symbol(&pthread_rwlock_timedrdlock, "pthread_rwlock_timedrdlock");
    symbol(&pthread_rwlock_timedwrlock, "__pthread_rwlock_timedwrlock");
    symbol(&pthread_rwlock_timedwrlock, "pthread_rwlock_timedwrlock");
    symbol(&pthread_rwlock_tryrdlock, "__pthread_rwlock_tryrdlock");
    symbol(&pthread_rwlock_tryrdlock, "pthread_rwlock_tryrdlock");
    symbol(&pthread_rwlock_trywrlock, "__pthread_rwlock_trywrlock");
    symbol(&pthread_rwlock_trywrlock, "pthread_rwlock_trywrlock");
    symbol(&pthread_rwlock_unlock, "__pthread_rwlock_unlock");
    symbol(&pthread_rwlock_unlock, "pthread_rwlock_unlock");
    symbol(&pthread_rwlock_wrlock, "__pthread_rwlock_wrlock");
    symbol(&pthread_rwlock_wrlock, "pthread_rwlock_wrlock");
    symbol(&pthread_rwlockattr_init, "pthread_rwlockattr_init");
    symbol(&pthread_rwlockattr_destroy, "pthread_rwlockattr_destroy");
    symbol(&pthread_rwlockattr_getpshared, "pthread_rwlockattr_getpshared");
    symbol(&pthread_rwlockattr_setpshared, "pthread_rwlockattr_setpshared");
}
