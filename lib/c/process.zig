const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../c.zig").symbol;
const has_64_bit_long = @import("../c.zig").has_64_bit_long;
const errno = @import("../c.zig").errno;
const NSIG = linux.NSIG;
const sigset_t = linux.sigset_t;
const SigsetElement = @typeInfo(sigset_t).array.child;
const bits_per_elem = @bitSizeOf(SigsetElement);
// app_mask: all signals set except internal signals 32, 33, 34
const app_mask = blk: {
    var mask: sigset_t = undefined;
    for (&mask) |*elem| elem.* = ~@as(SigsetElement, 0);
    for (.{ 31, 32, 33 }) |s| {
        mask[s / bits_per_elem] &= ~(@as(SigsetElement, 1) << @intCast(s % bits_per_elem));
    }
    break :blk mask;
};
const itimerval = extern struct {
    it_interval: linux.timeval,
    it_value: linux.timeval,
};
const musl_sigset_t = [128 / @sizeOf(c_ulong)]c_ulong;
const posix_spawnattr_t = extern struct {
    __flags: c_int,
    __pgrp: linux.pid_t,
    __def: musl_sigset_t,
    __mask: musl_sigset_t,
    __prio: c_int,
    __pol: c_int,
    __fn: ?*anyopaque,
    __pad: [64 - @sizeOf(?*anyopaque)]u8,
};
const posix_spawn_file_actions_t = extern struct {
    __pad0: [2]c_int,
    __actions: ?*anyopaque,
    __pad: [16]c_int,
};
const FDOP_CLOSE = 1;
const FDOP_DUP2 = 2;
const FDOP_OPEN = 3;
const FDOP_CHDIR = 4;
const FDOP_FCHDIR = 5;
const fdop = extern struct {
    next: ?*fdop,
    prev: ?*fdop,
    cmd: c_int,
    fd: c_int,
    srcfd: c_int,
    oflag: c_int,
    mode: linux.mode_t,
    // flexible array member follows; for alloc sizing only
};
extern "c" fn malloc(size: usize) callconv(.c) ?[*]u8;
extern "c" fn free(ptr: ?*anyopaque) callconv(.c) void;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) callconv(.c) c_int;
extern "c" var __environ: [*:null]?[*:0]u8;
extern "c" fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]const u8;
const NAME_MAX = 255;
const PATH_MAX = 4096;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) callconv(.c) c_int;
const MAX_ARGS = 256;
const c_sigaction = extern struct {
    handler: ?*const fn (c_int) callconv(.c) void,
    mask: musl_sigset_t,
    flags: c_int,
    restorer: ?*const fn () callconv(.c) void,
};
const SIG_IGN: ?*const fn (c_int) callconv(.c) void = @ptrFromInt(1);
extern "c" fn sigaction(sig: c_int, act: ?*const c_sigaction, oact: ?*c_sigaction) callconv(.c) c_int;
extern "c" fn sigprocmask(how: c_int, set: ?*const musl_sigset_t, oset: ?*musl_sigset_t) callconv(.c) c_int;
extern "c" fn sigemptyset(set: *musl_sigset_t) callconv(.c) c_int;
extern "c" fn sigaddset(set: *musl_sigset_t, sig: c_int) callconv(.c) c_int;
extern "c" fn posix_spawnattr_destroy(attr: *posix_spawnattr_t) callconv(.c) c_int;
extern "c" fn posix_spawn(pid: *linux.pid_t, path: [*:0]const u8, fa: ?*anyopaque, attr: ?*const posix_spawnattr_t, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) callconv(.c) c_int;
extern "c" fn waitpid(pid: linux.pid_t, status: ?*c_int, options: c_int) callconv(.c) linux.pid_t;
extern "c" fn pthread_testcancel() callconv(.c) void;
const POSIX_SPAWN_SETSIGDEF: c_short = 0x4;
const POSIX_SPAWN_SETSIGMASK: c_short = 0x8;
const SIGINT = 2;
const SIGQUIT = 3;
const SIGCHLD = @backingInt(linux.SIG.CHLD);
const SIG_BLOCK = linux.SIG.BLOCK;
const SIG_SETMASK = linux.SIG.SETMASK;
const E = linux.E;
const ptr_size = @sizeOf(usize);
const arch = builtin.target.cpu.arch;
const tls_above_tp = switch (arch) {
    .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb, .riscv64, .riscv32, .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpcle, .powerpc64, .powerpc64le, .loongarch64, .m68k => true,
    else => false,
};
const tp_offset: usize = switch (arch) {
    .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpcle, .powerpc64, .powerpc64le, .m68k => 0x7000,
    else => 0,
};
/// Its canary has a padding.
const is_x32 = arch == .x86_64 and ptr_size == 4;
const part1_size: usize = if (tls_above_tp) 4 * ptr_size else if (is_x32) 7 * ptr_size else 6 * ptr_size;
const sizeof_pthread: usize = if (ptr_size == 8) 200 else 112;
const map_base_off: usize = if (ptr_size == 8) 24 else 20;
const off_prev = if (tls_above_tp) ptr_size else 2 * ptr_size;
const off_next = off_prev + ptr_size;
const off_tid = part1_size;
const off_robust_head: usize = part1_size + map_base_off + 8 * ptr_size;
const off_robust_off: usize = off_robust_head + ptr_size;
const off_robust_pending: usize = off_robust_head + 2 * ptr_size;
const VaList = std.builtin.VaList;

inline fn cVaArg(ap: *VaList, comptime T: type) T {
    if ((builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .aarch64_be) and
        builtin.os.tag != .macos and builtin.os.tag != .ios and
        builtin.os.tag != .tvos and builtin.os.tag != .watchos and
        builtin.os.tag != .visionos and builtin.os.tag != .windows)
    {
        const is_be = builtin.cpu.arch == .aarch64_be;
        const align_bytes: usize = @max(@alignOf(T), 8);
        const size_bytes: usize = @sizeOf(T);
        const offs = ap.__gr_offs;
        if (offs < 0) {
            const aligned_offs: c_int = if (align_bytes > 8)
                (offs + @as(c_int, @intCast(align_bytes - 1))) & -@as(c_int, @intCast(align_bytes))
            else
                offs;
            const reg_size: c_int = @intCast((size_bytes + 7) & ~@as(usize, 7));
            const new_offs = aligned_offs + reg_size;
            ap.__gr_offs = new_offs;
            if (new_offs <= 0) {
                const top: usize = @intFromPtr(ap.__gr_top);
                const base_addr: usize = @bitCast(@as(isize, @bitCast(top)) + @as(isize, aligned_offs));
                const be_delta: usize = if (is_be and size_bytes < 8) 8 - size_bytes else 0;
                return @as(*align(1) const T, @ptrFromInt(base_addr + be_delta)).*;
            }
        }
        const stack_addr: usize = @intFromPtr(ap.__stack);
        const aligned_stack: usize = (stack_addr + (align_bytes - 1)) & ~(align_bytes - 1);
        const stack_size: usize = (size_bytes + 7) & ~@as(usize, 7);
        ap.__stack = @ptrFromInt(aligned_stack + stack_size);
        const be_delta: usize = if (is_be and size_bytes < 8) 8 - size_bytes else 0;
        return @as(*align(1) const T, @ptrFromInt(aligned_stack + be_delta)).*;
    }
    if (builtin.cpu.arch == .s390x) {
        const padded_size: usize = 8;
        const padding: usize = padded_size - @sizeOf(T);
        const addr: usize = if (ap.__gpr < 5) blk: {
            const count: usize = @intCast(ap.__gpr);
            ap.__gpr += 1;
            break :blk @intFromPtr(ap.__reg_save_area) + (2 + count) * padded_size + padding;
        } else blk: {
            const ovf: usize = @intFromPtr(ap.__overflow_arg_area);
            ap.__overflow_arg_area = @ptrFromInt(ovf + padded_size);
            break :blk ovf + padding;
        };
        return @as(*align(1) const T, @ptrFromInt(addr)).*;
    }
    if (builtin.cpu.arch == .x86_64 and (builtin.os.tag == .windows or builtin.os.tag == .uefi)) {
        const cur: usize = @intFromPtr(ap.*);
        ap.* = @ptrFromInt(cur + 8);
        return @as(*align(1) const T, @ptrFromInt(cur)).*;
    }
    return @cVaArg(ap, T);
}

const LibC = extern struct {
    can_do_threads: u8,
    threaded: u8,
    secure: u8,
    need_locks: i8,
    threads_minus_1: c_int,
    auxv: ?[*]usize,
    tls_head: ?*anyopaque,
    tls_size: usize,
    tls_align: usize,
    tls_cnt: usize,
    page_size: usize,
};

extern var __libc: LibC;
extern var __abort_lock: c_int;
extern var __thread_list_lock: c_int;
extern "c" fn __lock(lock: *c_int) void;
extern "c" fn __unlock(lock: *c_int) void;
extern "c" fn __block_all_sigs(set: ?*sigset_t) void;
extern "c" fn __block_app_sigs(set: ?*sigset_t) void;
extern "c" fn __restore_sigs(set: *const sigset_t) void;
extern "c" fn __inhibit_ptc() void;
extern "c" fn __release_ptc() void;
extern "c" fn __tl_lock() void;
extern "c" fn __tl_unlock() void;
extern "c" fn __fork_handler(who: c_int) void;
extern "c" fn __malloc_atfork(who: c_int) void;
extern "c" fn __aio_atfork(who: c_int) void;
extern "c" fn __pthread_key_atfork(who: c_int) void;
extern "c" fn __ldso_atfork(who: c_int) void;
extern var __at_quick_exit_lockptr: ?*c_int;
extern var __atexit_lockptr: ?*c_int;
extern var __vmlock_lockptr: ?[*]c_int;
extern var __gettext_lockptr: ?*c_int;
extern var __locale_lockptr: ?*c_int;
extern var __random_lockptr: ?*c_int;
extern var __sem_open_lockptr: ?*c_int;
extern var __stdio_ofl_lockptr: ?*c_int;
extern var __syslog_lockptr: ?*c_int;
extern var __timezone_lockptr: ?*c_int;
extern var __bump_lockptr: ?*c_int;
const atfork_locks = [_]*?*c_int{
    &__at_quick_exit_lockptr,
    &__atexit_lockptr,
    &__gettext_lockptr,
    &__locale_lockptr,
    &__random_lockptr,
    &__sem_open_lockptr,
    &__stdio_ofl_lockptr,
    &__syslog_lockptr,
    &__timezone_lockptr,
    &__bump_lockptr,
};

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&raiseLinux, "raise");
        if (has_64_bit_long) {
            symbol(&getitimerLinux, "getitimer");
            symbol(&setitimerLinux, "setitimer");
        }
        if (has_vfork) symbol(&vforkLinux, "vfork") else symbol(&_ForkImpl, "vfork");
        symbol(&posix_spawnattr_init, "posix_spawnattr_init");
        symbol(&posix_spawnattr_getflags, "posix_spawnattr_getflags");
        symbol(&posix_spawnattr_setflags, "posix_spawnattr_setflags");
        symbol(&posix_spawnattr_getpgroup, "posix_spawnattr_getpgroup");
        symbol(&posix_spawnattr_setpgroup, "posix_spawnattr_setpgroup");
        symbol(&posix_spawnattr_getsigdefault, "posix_spawnattr_getsigdefault");
        symbol(&posix_spawnattr_setsigdefault, "posix_spawnattr_setsigdefault");
        symbol(&posix_spawnattr_getsigmask, "posix_spawnattr_getsigmask");
        symbol(&posix_spawnattr_setsigmask, "posix_spawnattr_setsigmask");
        symbol(&posix_spawn_file_actions_init, "posix_spawn_file_actions_init");
        symbol(&_ForkImpl, "_Fork");
        symbol(&__post_Fork, "__post_Fork");
    }
    if (builtin.link_libc) {
        symbol(&execvImpl, "execv");
        symbol(&posix_spawn_file_actions_addclose_impl, "posix_spawn_file_actions_addclose");
        symbol(&posix_spawn_file_actions_adddup2_impl, "posix_spawn_file_actions_adddup2");
        symbol(&posix_spawn_file_actions_addopen_impl, "posix_spawn_file_actions_addopen");
        symbol(&posix_spawn_file_actions_addchdir_impl, "posix_spawn_file_actions_addchdir_np");
        symbol(&posix_spawn_file_actions_addfchdir_impl, "posix_spawn_file_actions_addfchdir_np");
        symbol(&posix_spawn_file_actions_destroy_impl, "posix_spawn_file_actions_destroy");
        symbol(&__execvpe, "__execvpe");
        symbol(&__execvpe, "execvpe");
        symbol(&execvpImpl, "execvp");
        symbol(&execlImpl, "execl");
        symbol(&execleImpl, "execle");
        symbol(&execlpImpl, "execlp");
        symbol(&forkImpl, "fork");
        symbol(&dummyForkHandler, "__fork_handler");
        symbol(&dummyForkHandler, "__malloc_atfork");
        symbol(&dummyForkHandler, "__ldso_atfork");
        symbol(&dummy0, "__tl_lock");
        symbol(&dummy0, "__tl_unlock");
        symbol(@ptrCast(&dummyLockPtr), "__sem_open_lockptr");
        symbol(@ptrCast(&dummyLockPtr), "__stdio_ofl_lockptr");
        symbol(@ptrCast(&dummyLockPtr), "__bump_lockptr");
        symbol(@ptrCast(&dummyVmlockLockPtr), "__vmlock_lockptr");
    }
}

var dummyLockPtr: ?*c_int = null;
var dummyVmlockLockPtr: ?[*]c_int = null;

fn dummyForkHandler(_: c_int) callconv(.c) void {}

fn dummy0() callconv(.c) void {}

fn pthreadSelfPtr() usize {
    const tp = switch (arch) {
        .x86_64 => if (@sizeOf(usize) == 8) asm volatile ("movq %%fs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ) else asm volatile ("movl %%fs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .x86 => asm volatile ("movl %%gs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .aarch64, .aarch64_be => asm volatile ("mrs %[ret], tpidr_el0"
            : [ret] "=r" (-> usize),
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile ("mrc p15,0,%[ret],c13,c0,3"
            : [ret] "=r" (-> usize),
        ),
        .riscv64, .riscv32 => asm volatile ("mv %[ret], tp"
            : [ret] "=r" (-> usize),
        ),
        .s390x => asm volatile (
            \\ear  %[ret], %%a0
            \\sllg %[ret], %[ret], 32
            \\ear  %[ret], %%a1
            : [ret] "=r" (-> usize),
        ),
        .mips, .mipsel => asm volatile (
            \\.set push
            \\.set mips32r2
            \\rdhwr %[ret], $29
            \\.set pop
            : [ret] "=r" (-> usize),
        ),
        .mips64, .mips64el => asm volatile (
            \\rdhwr %[ret], $29
            : [ret] "=r" (-> usize),
        ),
        .powerpc, .powerpcle => asm volatile (""
            : [ret] "={r2}" (-> usize),
        ),
        .powerpc64, .powerpc64le => asm volatile (""
            : [ret] "={r13}" (-> usize),
        ),
        .loongarch64 => asm volatile (""
            : [ret] "={$r2}" (-> usize),
        ),
        .m68k => linux.syscall0(.get_thread_area),
        .hexagon => asm volatile ("%[ret] = ugp"
            : [ret] "=r" (-> usize),
        ),
        else => @compileError("unsupported architecture for __pthread_self"),
    };
    return if (tls_above_tp) tp - sizeof_pthread - tp_offset else tp;
}

fn pthreadField(comptime T: type, self: usize, comptime off: usize) *T {
    return @ptrFromInt(self + off);
}

fn errnoPid(r: usize) linux.pid_t {
    const signed: isize = @bitCast(r);
    if (signed < 0) {
        @branchHint(.unlikely);
        std.c._errno().* = @intCast(-signed);
        return -1;
    }
    return @intCast(signed);
}

fn __post_Fork(ret: linux.pid_t) callconv(.c) void {
    if (ret == 0) {
        const self = pthreadSelfPtr();
        pthreadField(c_int, self, off_tid).* = @intCast(@as(isize, @bitCast(linux.syscall2(
            .set_tid_address,
            @intFromPtr(&__thread_list_lock),
            0,
        ))));
        pthreadField(isize, self, off_robust_off).* = 0;
        pthreadField(usize, self, off_robust_pending).* = 0;
        pthreadField(usize, self, off_next).* = self;
        pthreadField(usize, self, off_prev).* = self;
        __thread_list_lock = 0;
        __libc.threads_minus_1 = 0;
        if (__libc.need_locks != 0) __libc.need_locks = -1;
    }
    __unlock(&__abort_lock);
    if (ret == 0) __aio_atfork(1);
}

fn _ForkImpl() callconv(.c) linux.pid_t {
    var set: sigset_t = undefined;
    __block_all_sigs(&set);
    __lock(&__abort_lock);
    const ret_raw = linux.fork();
    const ret: linux.pid_t = @intCast(@as(isize, @bitCast(ret_raw)));
    __post_Fork(ret);
    __restore_sigs(&set);
    return errnoPid(ret_raw);
}

fn forkImpl() callconv(.c) linux.pid_t {
    var set: sigset_t = undefined;
    __fork_handler(-1);
    __block_app_sigs(&set);
    const need_locks = __libc.need_locks > 0;
    if (need_locks) {
        __ldso_atfork(-1);
        __pthread_key_atfork(-1);
        __aio_atfork(-1);
        __inhibit_ptc();
        for (atfork_locks) |lockp| {
            if (lockp.*) |lock| __lock(lock);
        }
        __malloc_atfork(-1);
        __tl_lock();
    }
    const self = pthreadSelfPtr();
    const next = pthreadField(usize, self, off_next).*;
    const ret = _ForkImpl();
    const errno_save = std.c._errno().*;
    if (need_locks) {
        if (ret == 0) {
            var td = next;
            while (td != self) {
                pthreadField(c_int, td, off_tid).* = -1;
                td = pthreadField(usize, td, off_next).*;
            }
            if (__vmlock_lockptr) |vm| {
                vm[0] = 0;
                vm[1] = 0;
            }
        }
        __tl_unlock();
        __malloc_atfork(@intFromBool(ret == 0));
        for (atfork_locks) |lockp| {
            if (lockp.*) |lock| {
                if (ret != 0) {
                    __unlock(lock);
                } else {
                    lock.* = 0;
                }
            }
        }
        __release_ptc();
        if (ret != 0) __aio_atfork(0);
        __pthread_key_atfork(@intFromBool(ret == 0));
        __ldso_atfork(@intFromBool(ret == 0));
    }
    __restore_sigs(&set);
    __fork_handler(@intFromBool(ret == 0));
    if (ret < 0) std.c._errno().* = errno_save;
    return ret;
}

fn raiseLinux(sig: c_int) callconv(.c) c_int {
    var set: sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &app_mask, &set);
    const ret = errno(linux.tkill(linux.gettid(), @fromBackingInt(@intCast(@as(u32, @bitCast(sig))))));
    _ = linux.sigprocmask(linux.SIG.SETMASK, &set, null);
    return ret;
}

fn errnoP(r: usize) linux.pid_t {
    const signed: isize = @bitCast(r);
    if (signed < 0) {
        @branchHint(.unlikely);
        std.c._errno().* = @intCast(-signed);
        return -1;
    }
    return @intCast(signed);
}

fn waitLinux(status: ?*c_int) callconv(.c) linux.pid_t {
    return waitpidLinux(-1, status, 0);
}

fn waitpidLinux(pid: linux.pid_t, status: ?*c_int, options: c_int) callconv(.c) linux.pid_t {
    return errnoP(linux.syscall4(
        .wait4,
        @as(usize, @bitCast(@as(isize, pid))),
        @intFromPtr(status),
        @as(usize, @bitCast(@as(isize, options))),
        0,
    ));
}

fn waitidLinux(idtype: c_uint, id: c_uint, info: ?*linux.siginfo_t, options: c_int) callconv(.c) c_int {
    return errno(linux.syscall5(
        .waitid,
        @as(usize, idtype),
        @as(usize, id),
        @intFromPtr(info),
        @as(usize, @bitCast(@as(isize, options))),
        0,
    ));
}

fn getitimerLinux(which: c_int, old: *itimerval) callconv(.c) c_int {
    return errno(linux.syscall2(.getitimer, @as(usize, @bitCast(@as(isize, which))), @intFromPtr(old)));
}

fn setitimerLinux(which: c_int, new: *const itimerval, old: ?*itimerval) callconv(.c) c_int {
    return errno(linux.syscall3(.setitimer, @as(usize, @bitCast(@as(isize, which))), @intFromPtr(new), @intFromPtr(old)));
}

/// On the other CPUs, `vfork` is `_Fork`. musl makes the syscall `fork` there, but then the list of threads can stay
/// locked by a thread that the child doesn't have, and functions such as `setuid` never return.
const has_vfork = switch (arch) {
    .x86, .x86_64, .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb, .riscv64, .s390x => true,
    else => false,
};

/// The child has the memory and the stack of its parent, which waits until the child ends or starts another program.
/// The child returns first, and can then overwrite everything below the stack pointer of the caller. So until the
/// syscall is done, the return address must be in a register.
fn vforkLinux() callconv(.naked) linux.pid_t {
    asm volatile (switch (arch) {
            .x86_64 =>
            \\ popq %%rdx
            \\ movl %[number], %%eax
            \\ syscall
            \\ pushq %%rdx
            \\ movq %%rax, %%rdi
            \\ jmp %[result:P]
            ,
            .x86 =>
            \\ popl %%edx
            \\ movl %[number], %%eax
            \\ int $0x80
            \\ pushl %%edx
            \\ subl $8, %%esp
            \\ pushl %%eax
            \\ calll %[result:P]
            \\ addl $12, %%esp
            \\ retl
            ,
            .aarch64, .aarch64_be =>
            \\ mov x8, %[number]
            \\ mov x0, %[flags]
            \\ mov x1, #0
            \\ svc #0
            \\ b %[result]
            ,
            .arm, .armeb, .thumb, .thumbeb =>
            // Note that this code must work for Thumb-1.
            \\ mov ip, r7
            \\ movs r7, %[number]
            \\ svc #0
            \\ mov r7, ip
            \\ push {r3, lr}
            \\ bl %[result]
            \\ pop {r3, pc}
            ,
            .riscv64 =>
            \\ li a7, %[number]
            \\ li a0, %[flags]
            \\ mv a1, sp
            \\ ecall
            \\ tail %[result]
            ,
            .s390x =>
            \\ svc %[number]
            \\ jg %[result]
            ,
            else => unreachable,
        }
        :
        : [number] "i" (@backingInt(if (@hasField(linux.SYS, "vfork")) linux.SYS.vfork else linux.SYS.clone)),
          [flags] "i" (linux.CLONE.VM | linux.CLONE.VFORK | @backingInt(linux.SIG.CHLD)),
          [result] "X" (&vforkResult),
    );
}

fn vforkResult(syscall_return_value: usize) callconv(.c) linux.pid_t {
    return errnoPid(syscall_return_value);
}

fn posix_spawnattr_init(attr: *posix_spawnattr_t) callconv(.c) c_int {
    @memset(std.mem.asBytes(attr), 0);
    return 0;
}

fn posix_spawnattr_getflags(attr: *const posix_spawnattr_t, flags: *c_short) callconv(.c) c_int {
    flags.* = @intCast(attr.__flags);
    return 0;
}

fn posix_spawnattr_setflags(attr: *posix_spawnattr_t, flags: c_short) callconv(.c) c_int {
    const all_flags: c_uint = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x80;
    if (@as(c_uint, @bitCast(@as(c_int, flags))) & ~all_flags != 0)
        return @backingInt(linux.E.INVAL);
    attr.__flags = flags;
    return 0;
}

fn posix_spawnattr_getpgroup(attr: *const posix_spawnattr_t, pgrp: *linux.pid_t) callconv(.c) c_int {
    pgrp.* = attr.__pgrp;
    return 0;
}

fn posix_spawnattr_setpgroup(attr: *posix_spawnattr_t, pgrp: linux.pid_t) callconv(.c) c_int {
    attr.__pgrp = pgrp;
    return 0;
}

fn posix_spawnattr_getsigdefault(attr: *const posix_spawnattr_t, def: *musl_sigset_t) callconv(.c) c_int {
    def.* = attr.__def;
    return 0;
}

fn posix_spawnattr_setsigdefault(attr: *posix_spawnattr_t, def: *const musl_sigset_t) callconv(.c) c_int {
    attr.__def = def.*;
    return 0;
}

fn posix_spawnattr_getsigmask(attr: *const posix_spawnattr_t, mask: *musl_sigset_t) callconv(.c) c_int {
    mask.* = attr.__mask;
    return 0;
}

fn posix_spawnattr_setsigmask(attr: *posix_spawnattr_t, mask: *const musl_sigset_t) callconv(.c) c_int {
    attr.__mask = mask.*;
    return 0;
}

fn posix_spawn_file_actions_init(fa: *posix_spawn_file_actions_t) callconv(.c) c_int {
    fa.__actions = null;
    return 0;
}

fn execvImpl(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) callconv(.c) c_int {
    return execve(path, argv, @ptrCast(__environ));
}

fn allocFdop(extra: usize) ?*fdop {
    const ptr = malloc(@sizeOf(fdop) + extra) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn prependOp(fa: *posix_spawn_file_actions_t, op: *fdop) void {
    op.next = @ptrCast(@alignCast(fa.__actions));
    if (@as(?*fdop, @ptrCast(@alignCast(fa.__actions)))) |existing| existing.prev = op;
    op.prev = null;
    fa.__actions = @ptrCast(op);
}

fn posix_spawn_file_actions_addclose_impl(fa: *posix_spawn_file_actions_t, fd: c_int) callconv(.c) c_int {
    if (fd < 0) return @backingInt(linux.E.BADF);
    const op = allocFdop(0) orelse return @backingInt(linux.E.NOMEM);
    op.cmd = FDOP_CLOSE;
    op.fd = fd;
    prependOp(fa, op);
    return 0;
}

fn posix_spawn_file_actions_adddup2_impl(fa: *posix_spawn_file_actions_t, srcfd: c_int, fd: c_int) callconv(.c) c_int {
    if (srcfd < 0 or fd < 0) return @backingInt(linux.E.BADF);
    const op = allocFdop(0) orelse return @backingInt(linux.E.NOMEM);
    op.cmd = FDOP_DUP2;
    op.srcfd = srcfd;
    op.fd = fd;
    prependOp(fa, op);
    return 0;
}

fn posix_spawn_file_actions_addopen_impl(fa: *posix_spawn_file_actions_t, fd: c_int, path: [*:0]const u8, flags: c_int, mode: linux.mode_t) callconv(.c) c_int {
    if (fd < 0) return @backingInt(linux.E.BADF);
    const pathlen = std.mem.len(path) + 1;
    const op = allocFdop(pathlen) orelse return @backingInt(linux.E.NOMEM);
    op.cmd = FDOP_OPEN;
    op.fd = fd;
    op.oflag = flags;
    op.mode = mode;
    const dest: [*]u8 = @as([*]u8, @ptrCast(op)) + @sizeOf(fdop);
    @memcpy(dest[0..pathlen], path[0..pathlen]);
    prependOp(fa, op);
    return 0;
}

fn posix_spawn_file_actions_addchdir_impl(fa: *posix_spawn_file_actions_t, path: [*:0]const u8) callconv(.c) c_int {
    const pathlen = std.mem.len(path) + 1;
    const op = allocFdop(pathlen) orelse return @backingInt(linux.E.NOMEM);
    op.cmd = FDOP_CHDIR;
    op.fd = -1;
    const dest: [*]u8 = @as([*]u8, @ptrCast(op)) + @sizeOf(fdop);
    @memcpy(dest[0..pathlen], path[0..pathlen]);
    prependOp(fa, op);
    return 0;
}

fn posix_spawn_file_actions_addfchdir_impl(fa: *posix_spawn_file_actions_t, fd: c_int) callconv(.c) c_int {
    if (fd < 0) return @backingInt(linux.E.BADF);
    const op = allocFdop(0) orelse return @backingInt(linux.E.NOMEM);
    op.cmd = FDOP_FCHDIR;
    op.fd = fd;
    prependOp(fa, op);
    return 0;
}

fn posix_spawn_file_actions_destroy_impl(fa: *posix_spawn_file_actions_t) callconv(.c) c_int {
    var op: ?*fdop = @ptrCast(@alignCast(fa.__actions));
    while (op) |o| {
        const next = o.next;
        free(@ptrCast(o));
        op = next;
    }
    return 0;
}

fn strchrnul(s: [*]const u8, c: u8) [*]const u8 {
    var p = s;
    while (p[0] != 0 and p[0] != c) p += 1;
    return p;
}

fn strnlen(s: [*]const u8, max: usize) usize {
    var i: usize = 0;
    while (i < max and s[i] != 0) i += 1;
    return i;
}

fn __execvpe(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) callconv(.c) c_int {
    std.c._errno().* = @backingInt(linux.E.NOENT);
    if (file[0] == 0) return -1;

    // If file contains '/', exec directly
    if (std.mem.indexOfScalar(u8, std.mem.span(file), '/') != null)
        return execve(file, argv, envp);

    const path = getenv("PATH") orelse "/usr/local/bin:/bin:/usr/bin";
    const k = strnlen(file, NAME_MAX + 1);
    if (k > NAME_MAX) {
        std.c._errno().* = @backingInt(linux.E.NAMETOOLONG);
        return -1;
    }
    const l = strnlen(path, PATH_MAX - 1) + 1;

    var buf: [PATH_MAX + NAME_MAX + 2]u8 = undefined;
    var seen_eacces = false;
    var p: [*]const u8 = path;

    while (true) {
        const z = strchrnul(p, ':');
        const seg_len = @intFromPtr(z) - @intFromPtr(p);
        if (seg_len < l) {
            @memcpy(buf[0..seg_len], p[0..seg_len]);
            var pos = seg_len;
            if (seg_len > 0) {
                buf[pos] = '/';
                pos += 1;
            }
            @memcpy(buf[pos..][0 .. k + 1], file[0 .. k + 1]);
            buf[pos + k] = 0;
            _ = execve(@ptrCast(buf[0 .. pos + k :0]), argv, envp);
            switch (@as(linux.E, @fromBackingInt(@intCast(std.c._errno().*)))) {
                .ACCES => seen_eacces = true,
                .NOENT, .NOTDIR => {},
                else => return -1,
            }
        }
        if (z[0] == 0) break;
        p = z + 1;
    }
    if (seen_eacces) std.c._errno().* = @backingInt(linux.E.ACCES);
    return -1;
}

fn execvpImpl(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) callconv(.c) c_int {
    return __execvpe(file, argv, @ptrCast(__environ));
}

fn execlImpl(path: [*:0]const u8, argv0: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);

    var argv_buf: [MAX_ARGS + 1]?[*:0]const u8 = undefined;
    argv_buf[0] = argv0;
    var argc: usize = 1;
    while (argc < MAX_ARGS) : (argc += 1) {
        argv_buf[argc] = cVaArg(&ap, ?[*:0]const u8);
        if (argv_buf[argc] == null) break;
    }
    argv_buf[argc] = null;

    return execve(path, @ptrCast(&argv_buf), @ptrCast(__environ));
}

fn execleImpl(path: [*:0]const u8, argv0: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);

    var argv_buf: [MAX_ARGS + 1]?[*:0]const u8 = undefined;
    argv_buf[0] = argv0;
    var argc: usize = 1;
    while (argc < MAX_ARGS) : (argc += 1) {
        argv_buf[argc] = cVaArg(&ap, ?[*:0]const u8);
        if (argv_buf[argc] == null) break;
    }
    argv_buf[argc] = null;
    // envp follows the null terminator
    const envp = cVaArg(&ap, [*:null]const ?[*:0]const u8);

    return execve(path, @ptrCast(&argv_buf), envp);
}

fn execlpImpl(file: [*:0]const u8, argv0: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);

    var argv_buf: [MAX_ARGS + 1]?[*:0]const u8 = undefined;
    argv_buf[0] = argv0;
    var argc: usize = 1;
    while (argc < MAX_ARGS) : (argc += 1) {
        argv_buf[argc] = cVaArg(&ap, ?[*:0]const u8);
        if (argv_buf[argc] == null) break;
    }
    argv_buf[argc] = null;

    return execvp(file, @ptrCast(&argv_buf));
}

fn systemImpl(cmd: ?[*:0]const u8) callconv(.c) c_int {
    pthread_testcancel();

    if (cmd == null) return 1;

    var sa: c_sigaction = .{ .handler = SIG_IGN, .mask = @splat(0), .flags = 0, .restorer = null };
    var oldint: c_sigaction = undefined;
    var oldquit: c_sigaction = undefined;
    _ = sigaction(SIGINT, &sa, &oldint);
    _ = sigaction(SIGQUIT, &sa, &oldquit);
    _ = sigaddset(&sa.mask, SIGCHLD);

    var old: musl_sigset_t = undefined;
    _ = sigprocmask(SIG_BLOCK, &sa.mask, &old);

    var reset: musl_sigset_t = undefined;
    _ = sigemptyset(&reset);
    if (oldint.handler != SIG_IGN) _ = sigaddset(&reset, SIGINT);
    if (oldquit.handler != SIG_IGN) _ = sigaddset(&reset, SIGQUIT);

    var attr: posix_spawnattr_t = undefined;
    _ = posix_spawnattr_init(&attr);
    _ = posix_spawnattr_setsigmask(&attr, &old);
    _ = posix_spawnattr_setsigdefault(&attr, &reset);
    _ = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    var pid: linux.pid_t = undefined;
    var argv = [4:null]?[*:0]const u8{ "sh", "-c", cmd, null };
    const ret = posix_spawn(&pid, "/bin/sh", null, &attr, @ptrCast(&argv), @ptrCast(__environ));
    _ = posix_spawnattr_destroy(&attr);

    var status: c_int = -1;
    if (ret == 0) {
        while (waitpid(pid, &status, 0) < 0) {
            if (std.c._errno().* != @backingInt(linux.E.INTR)) break;
        }
    }

    _ = sigaction(SIGINT, &oldint, null);
    _ = sigaction(SIGQUIT, &oldquit, null);
    _ = sigprocmask(SIG_SETMASK, &old, null);

    if (ret != 0) std.c._errno().* = ret;
    return status;
}
