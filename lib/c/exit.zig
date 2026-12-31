const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../c.zig").symbol;
const Hook = @import("../c.zig").Hook;
const stdio_exit = &@import("stdio.zig").exit_hook;
fn _ExitImpl(code: c_int) callconv(.c) noreturn {
    std.os.linux.exit_group(@intCast(code));
}
extern "c" fn abort() noreturn;
extern "c" fn _Exit(code: c_int) noreturn;
fn _finiStub() callconv(.c) void {}
extern const __fini_array_start: *const fn () callconv(.c) void;
extern const __fini_array_end: *const fn () callconv(.c) void;
// Internal musl lock functions (provided by the thread subsystem).
extern "c" fn __lock(lock: *c_int) void;
extern "c" fn __unlock(lock: *c_int) void;
inline fn lock(l: *c_int) void {
    if (!builtin.target.isWasiLibC()) __lock(l);
}
inline fn unlock(l: *c_int) void {
    if (!builtin.target.isWasiLibC()) __unlock(l);
}
// C library functions used by atexit.
extern "c" fn calloc(nmemb: usize, size: usize) ?*anyopaque;
const COUNT = 32;
var qe_funcs: [COUNT]?*const fn () callconv(.c) void = @splat(null);
var qe_count: c_int = 0;
var qe_lock: c_int = 0;
const qe_lockptr: *c_int = &qe_lock;
const FuncList = extern struct {
    next: ?*FuncList,
    f: [COUNT]?*const fn (?*anyopaque) callconv(.c) void,
    a: [COUNT]?*anyopaque,
    dso: [COUNT]?*anyopaque,
};
var ae_builtin: FuncList = std.mem.zeroes(FuncList);
var ae_head: ?*FuncList = null;
var ae_slot: c_int = 0;
var ae_lock: c_int = 0;
/// For `__funcs_on_exit`.
var ae_hook: Hook(fn () callconv(.c) void) = .{};
/// 1 from the call of `exit` on.
var ae_exiting: c_int = 0;
const ae_lockptr: *c_int = &ae_lock;
extern "c" fn raise(sig: c_int) c_int;
extern "c" fn __block_all_sigs(set: ?*anyopaque) void;
extern "c" var stderr: *anyopaque;
extern "c" fn fprintf(stream: *anyopaque, fmt: [*:0]const u8, ...) c_int;
extern "c" fn fflush(stream: ?*anyopaque) c_int;
var __abort_lock: c_int = 0;
var dso_handle: ?*anyopaque = null;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&abortImpl, "abort");
        symbol(&_ExitImpl, "_Exit");
        @export(&__abort_lock, .{ .name = "__abort_lock" });
    }
    if (builtin.link_libc) {
        symbol(&quick_exit, "quick_exit");
        symbol(&__funcs_on_quick_exit, "__funcs_on_quick_exit");
        symbol(&at_quick_exit, "at_quick_exit");
        symbol(&__funcs_on_exit, "__funcs_on_exit");
        symbol(&__cxa_finalize, "__cxa_finalize");
        symbol(&__cxa_atexit, "__cxa_atexit");
        symbol(&atexit, "atexit");
        symbol(@ptrCast(&qe_lockptr), "__at_quick_exit_lockptr");
        symbol(@ptrCast(&ae_lockptr), "__atexit_lockptr");
        symbol(&__assert_fail, "__assert_fail");
        if (builtin.cpu.arch == .arm or builtin.cpu.arch == .armeb or builtin.cpu.arch == .thumb or builtin.cpu.arch == .thumbeb) {
            symbol(&__aeabi_atexit, "__aeabi_atexit");
        }
        if (builtin.target.isWasiLibC()) {
            symbol(&__wasm_call_dtors, "__wasm_call_dtors");
            @export(&dso_handle, .{ .name = "__dso_handle", .linkage = .weak, .visibility = .hidden });
        }
        symbol(&libc_exit_fini, "__libc_exit_fini");
        symbol(&exitImpl, "exit");
    }
}

fn __wasm_call_dtors() callconv(.c) void {
    callExitFunctions();
    if (stdio_exit.get()) |flush| flush();
    // If a module is neither a command nor a reactor, this runs after each call of an exported function.
    @atomicStore(c_int, &ae_exiting, 0, .release);
}

/// The functions can still register other ones.
inline fn callExitFunctions() void {
    _ = @atomicRmw(c_int, &ae_exiting, .Xchg, 1, .acq_rel);
    if (ae_hook.get()) |call_functions| call_functions();
}

fn _ExitLinux(exit_code: c_int) callconv(.c) noreturn {
    linux.exit_group(exit_code);
}

fn quick_exit(code: c_int) callconv(.c) noreturn {
    __funcs_on_quick_exit();
    if (builtin.target.isWasiLibC()) _Exit(code) else _ExitImpl(code);
}

fn __funcs_on_quick_exit() callconv(.c) void {
    lock(&qe_lock);
    while (qe_count > 0) {
        qe_count -= 1;
        const func = qe_funcs[@intCast(qe_count)].?;
        unlock(&qe_lock);
        func();
        lock(&qe_lock);
    }
    unlock(&qe_lock);
}

fn at_quick_exit(func: ?*const fn () callconv(.c) void) callconv(.c) c_int {
    lock(&qe_lock);
    defer unlock(&qe_lock);
    if (qe_count == COUNT) return -1;
    qe_funcs[@intCast(qe_count)] = func;
    qe_count += 1;
    return 0;
}

fn __funcs_on_exit() callconv(.c) void {
    lock(&ae_lock);
    // A function can register other ones, or call `exit`. So each iteration reads the variables again.
    while (ae_head) |head| {
        if (ae_slot == 0) {
            // At the end, there is no list, so that `__cxa_atexit` fails.
            ae_head = head.next;
            if (ae_head != null) ae_slot = COUNT;
            continue;
        }
        ae_slot -= 1;
        const func = head.f[@intCast(ae_slot)];
        const arg = head.a[@intCast(ae_slot)];
        unlock(&ae_lock);
        if (func) |f| f(arg);
        lock(&ae_lock);
    }
    unlock(&ae_lock);
}

fn __cxa_finalize(dso: ?*anyopaque) callconv(.c) void {
    if (dso == null) return;
    lock(&ae_lock);
    var head = ae_head;
    var slot = ae_slot;
    while (head) |h| {
        slot -= 1;
        while (slot >= 0) : (slot -= 1) {
            const idx: usize = @intCast(slot);
            if (h.dso[idx] == dso) {
                const func = h.f[idx];
                const arg = h.a[idx];
                h.f[idx] = null;
                unlock(&ae_lock);
                if (func) |f| f(arg);
                lock(&ae_lock);
            }
        }
        head = h.next;
        slot = COUNT;
    }
    unlock(&ae_lock);
}

fn __cxa_atexit(
    func: ?*const fn (?*anyopaque) callconv(.c) void,
    arg: ?*anyopaque,
    dso: ?*anyopaque,
) callconv(.c) c_int {
    lock(&ae_lock);
    defer unlock(&ae_lock);

    // Defer initialization of head so it can be in BSS.
    if (ae_head == null) {
        ae_hook.set(__funcs_on_exit);
        // It is too late after `exit` has called the last function, or if it had nothing to call. `exit` can also
        // run in another thread now. Both change `ae_exiting`, so either this fails, or `exit` sees the hook.
        if (@atomicRmw(c_int, &ae_exiting, .Or, 0, .acq_rel) != 0) return -1;
        ae_head = &ae_builtin;
    }

    // If the current function list is full, add a new one.
    if (ae_slot == COUNT) {
        const new_fl: ?*FuncList = @ptrCast(@alignCast(calloc(@sizeOf(FuncList), 1)));
        if (new_fl == null) return -1;
        new_fl.?.next = ae_head;
        ae_head = new_fl;
        ae_slot = 0;
    }

    const idx: usize = @intCast(ae_slot);
    ae_head.?.f[idx] = func;
    ae_head.?.a[idx] = arg;
    ae_head.?.dso[idx] = dso;
    ae_slot += 1;
    return 0;
}

fn call(p: ?*anyopaque) callconv(.c) void {
    const func: *const fn () callconv(.c) void = @ptrCast(@alignCast(p));
    func();
}

fn atexit(func: ?*const fn () callconv(.c) void) callconv(.c) c_int {
    return __cxa_atexit(call, @ptrCast(@constCast(func)), null);
}

fn __aeabi_atexit(obj: ?*anyopaque, func: ?*const fn (?*anyopaque) callconv(.c) void, dso: ?*anyopaque) callconv(.c) c_int {
    return __cxa_atexit(func, obj, dso);
}

fn __assert_fail(expr: [*:0]const u8, file: [*:0]const u8, line: c_int, func: [*:0]const u8) callconv(.c) noreturn {
    _ = fprintf(stderr, "Assertion failed: %s (%s: %s: %d)\n", expr, file, func, line);
    _ = fflush(null);
    if (builtin.target.isWasiLibC()) abort() else abortImpl();
}

fn abortImpl() callconv(.c) noreturn {
    _ = raise(@backingInt(linux.SIG.ABRT));

    // If we get here, SIGABRT was caught/blocked/ignored.
    // Block all signals, lock to prevent new handlers, reset SIGABRT to default,
    // then re-raise.
    __block_all_sigs(null);
    __lock(&__abort_lock);

    // Reset SIGABRT handler to SIG_DFL via rt_sigaction.
    const SIG_DFL: usize = 0;
    var sa: [4]usize = .{ SIG_DFL, 0, 0, 0 };
    _ = linux.syscall4(
        .rt_sigaction,
        @backingInt(linux.SIG.ABRT),
        @intFromPtr(&sa),
        0,
        linux.NSIG / 8,
    );

    // Send SIGABRT to this thread.
    _ = linux.tkill(linux.gettid(), linux.SIG.ABRT);

    // Unblock SIGABRT.
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .ABRT);
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &set, null);

    // Should be unreachable. Crash hard.
    _ = raise(@backingInt(linux.SIG.KILL));
    _ExitImpl(127);
}

fn dummy() callconv(.c) void {}

fn libc_exit_fini() callconv(.c) void {
    if (builtin.target.isWasiLibC()) return;
    const start: usize = @intFromPtr(&__fini_array_start);
    const end: usize = @intFromPtr(&__fini_array_end);
    const ptr_size = @sizeOf(*const fn () callconv(.c) void);
    var a: usize = end;
    while (a > start) {
        a -= ptr_size;
        const func: *const *const fn () callconv(.c) void = @ptrFromInt(a);
        func.*();
    }
    _finiStub();
}

fn exitImpl(code: c_int) callconv(.c) noreturn {
    if (builtin.target.isWasiLibC()) {
        __wasm_call_dtors();
        _Exit(code);
    } else {
        callExitFunctions();
        libc_exit_fini();
        if (stdio_exit.get()) |flush| flush();
        _ExitImpl(code);
    }
}

comptime {
    if (builtin.target.isMuslLibC()) symbol(&_finiStub, "_fini");
}
