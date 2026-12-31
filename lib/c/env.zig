const builtin = @import("builtin");
var environ_var: ?[*:null]?[*:0]u8 = null;
const std = @import("std");
const elf = std.elf;
const linux = std.os.linux;
const symbol = @import("../c.zig").symbol;
// C library dependencies.
extern "c" fn strncmp(a: [*:0]const u8, b: [*:0]const u8, n: usize) c_int;
extern "c" fn strlen(s: [*:0]const u8) usize;
extern "c" fn malloc(size: usize) ?[*]u8;
extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?[*]u8;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn memcpy(dst: *anyopaque, src: *const anyopaque, n: usize) *anyopaque;
extern "c" fn __strchrnul(s: [*:0]const u8, c: c_int) [*:0]const u8;
fn issetugidImpl() callconv(.c) c_int {
    return 0; // Linux does not have issetugid; always return 0
}
extern "c" fn __wasilibc_ensure_environ() void;
extern "c" var __wasilibc_environ: ?[*:null]?[*:0]u8;
extern "c" var __environ: ?[*:null]?[*:0]u8;

inline fn environPtr() *?[*:null]?[*:0]u8 {
    if (builtin.target.isWasiLibC()) {
        __wasilibc_ensure_environ();
        return &__wasilibc_environ;
    }
    return &__environ;
}

var env_alloced: ?[*]?[*:0]u8 = null;
var env_alloced_n: usize = 0;
var oldenv: ?[*:null]?[*:0]u8 = null;
var __stack_chk_guard: usize = 0;
const tls_module = extern struct {
    next: ?*tls_module,
    image: ?*anyopaque,
    len: usize,
    size: usize,
    @"align": usize,
    offset: usize,
};
/// musl's `struct __locale_struct` from include/locale.h.
const LocaleStruct = extern struct {
    cat: [6]?*const anyopaque,
};

// Partial __libc struct — fields used here. Must match musl's `struct __libc`
// (libc.h) up through `global_locale`.
const LibC = extern struct {
    can_do_threads: u8,
    threaded: u8,
    secure: u8,
    need_locks: i8,
    threads_minus_1: c_int,
    auxv: ?[*]usize,
    tls_head: ?*tls_module,
    tls_size: usize,
    tls_align: usize,
    tls_cnt: usize,
    page_size: usize,
    global_locale: LocaleStruct,
};
extern "c" fn __set_thread_area(tp: *anyopaque) c_int;
extern "c" fn memset(dst: *anyopaque, c: c_int, n: usize) *anyopaque;
extern "c" fn _init() void;
extern "c" fn exit(code: c_int) noreturn;
const AT_PHDR = 3;
const AT_PHENT = 4;
const AT_PHNUM = 5;
const AT_PAGESZ = 6;
const AT_UID = 11;
const AT_EUID = 12;
const AT_GID = 13;
const AT_EGID = 14;
const AT_SECURE = 23;
const AT_RANDOM = 25;
const AT_HWCAP = 16;
const AT_SYSINFO = 32;
const AT_EXECFN = 31;
const AUX_CNT = 38;
const PT_PHDR = 6;
const PT_DYNAMIC = 2;
const PT_TLS = 7;
const PT_GNU_STACK = 0x6474e551;
const PROT_READ = 1;
const PROT_WRITE = 2;
const MAP_ANONYMOUS = 0x20;
const MAP_PRIVATE = 0x02;
const O_RDWR = 2;
const O_LARGEFILE = if (@sizeOf(usize) == 4) 0o100000 else 0;
const POLLNVAL: c_short = 0x020;
const DEFAULT_STACK_MAX: c_uint = 8 << 20;
// DTP_OFFSET is arch-specific.
const DTP_OFFSET: usize = if (builtin.cpu.arch.isMIPS() or builtin.cpu.arch == .m68k or builtin.cpu.arch.isPowerPC())
    0x8000
else if (builtin.cpu.arch.isRISCV())
    0x800
else
    0;
// ── TLS init (musl src/env/__init_tls.c) ───────────────────────────────
//
// PThread layout follows musl's `struct pthread` in
// src/internal/pthread_impl.h. The byte offsets must match because musl C and
// assembly access fields relative to pthread_self()/TP.
const TLS_ABOVE_TP = switch (builtin.cpu.arch) {
    .aarch64,
    .aarch64_be,
    .arm,
    .armeb,
    .thumb,
    .thumbeb,
    .loongarch64,
    .m68k,
    .mips,
    .mipsel,
    .mips64,
    .mips64el,
    .powerpc,
    .powerpcle,
    .powerpc64,
    .powerpc64le,
    .riscv32,
    .riscv64,
    => true,
    else => false,
};

const HAS_CANARY_PAD = !TLS_ABOVE_TP and builtin.cpu.arch == .x86_64 and @sizeOf(usize) == 4;

const GAP_ABOVE_TP: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => 16,
    .arm, .armeb, .thumb, .thumbeb => 8,
    else => 0,
};

const TP_OFFSET: usize = switch (builtin.cpu.arch) {
    .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpcle, .powerpc64, .powerpc64le, .m68k => 0x7000,
    else => 0,
};

const RobustList = extern struct {
    head: ?*volatile anyopaque,
    off: c_long,
    pending: ?*volatile anyopaque,
};

const PThread = if (TLS_ABOVE_TP) extern struct {
    self: ?*PThread,
    prev: ?*PThread,
    next: ?*PThread,
    sysinfo: usize,
    tid: c_int,
    errno_val: c_int,
    detach_state: c_int,
    cancel: c_int,
    canceldisable: u8,
    cancelasync: u8,
    tsd_flags: u8,
    map_base: ?[*]u8,
    map_size: usize,
    stack: ?*anyopaque,
    stack_size: usize,
    guard_size: usize,
    result: ?*anyopaque,
    cancelbuf: ?*anyopaque,
    tsd: ?[*]?*anyopaque,
    robust_list: RobustList,
    h_errno_val: c_int,
    timer_id: c_int,
    locale: ?*LocaleStruct,
    killlock: [1]c_int,
    dlerror_buf: ?[*]u8,
    stdio_locks: ?*anyopaque,
    canary: usize,
    dtv: ?[*]usize,
} else if (HAS_CANARY_PAD) extern struct {
    self: ?*PThread,
    dtv: ?[*]usize,
    prev: ?*PThread,
    next: ?*PThread,
    sysinfo: usize,
    canary_pad: usize,
    canary: usize,
    tid: c_int,
    errno_val: c_int,
    detach_state: c_int,
    cancel: c_int,
    canceldisable: u8,
    cancelasync: u8,
    tsd_flags: u8,
    map_base: ?[*]u8,
    map_size: usize,
    stack: ?*anyopaque,
    stack_size: usize,
    guard_size: usize,
    result: ?*anyopaque,
    cancelbuf: ?*anyopaque,
    tsd: ?[*]?*anyopaque,
    robust_list: RobustList,
    h_errno_val: c_int,
    timer_id: c_int,
    locale: ?*LocaleStruct,
    killlock: [1]c_int,
    dlerror_buf: ?[*]u8,
    stdio_locks: ?*anyopaque,
} else extern struct {
    self: ?*PThread,
    dtv: ?[*]usize,
    prev: ?*PThread,
    next: ?*PThread,
    sysinfo: usize,
    canary: usize,
    tid: c_int,
    errno_val: c_int,
    detach_state: c_int,
    cancel: c_int,
    canceldisable: u8,
    cancelasync: u8,
    tsd_flags: u8,
    map_base: ?[*]u8,
    map_size: usize,
    stack: ?*anyopaque,
    stack_size: usize,
    guard_size: usize,
    result: ?*anyopaque,
    cancelbuf: ?*anyopaque,
    tsd: ?[*]?*anyopaque,
    robust_list: RobustList,
    h_errno_val: c_int,
    timer_id: c_int,
    locale: ?*LocaleStruct,
    killlock: [1]c_int,
    dlerror_buf: ?[*]u8,
    stdio_locks: ?*anyopaque,
};

const BuiltinTls = extern struct {
    c: u8,
    pt: PThread,
    space: [16]?*anyopaque,
};

const MIN_TLS_ALIGN = @offsetOf(BuiltinTls, "pt");

var builtin_tls: [1]BuiltinTls = .{std.mem.zeroes(BuiltinTls)};
var main_tls: tls_module = std.mem.zeroes(tls_module);

fn get_DYNAMIC() ?[*]const usize {
    return @extern(?[*]const usize, .{
        .name = "_DYNAMIC",
        .linkage = .weak,
        .visibility = .hidden,
    });
}

fn a_crash() noreturn {
    @trap();
}

pub fn pthread_self_ptr() *PThread {
    const tp = get_tp();
    const self = if (TLS_ABOVE_TP) tp - @sizeOf(PThread) - TP_OFFSET else tp;
    return @ptrFromInt(self);
}

fn __init_tp_fn(p: *anyopaque) callconv(.c) c_int {
    const td: *PThread = @ptrCast(@alignCast(p));
    td.self = td;
    const tp: *anyopaque = if (TLS_ABOVE_TP)
        @ptrFromInt(@intFromPtr(p) + @sizeOf(PThread) + TP_OFFSET)
    else
        p;
    const r = __set_thread_area(tp);
    if (r < 0) return -1;
    if (r == 0) __libc.can_do_threads = 1;
    td.detach_state = 2;
    td.tid = @bitCast(@as(u32, @truncate(linux.syscall1(.set_tid_address, @intFromPtr(&__thread_list_lock)))));
    td.locale = &__libc.global_locale;
    td.robust_list.head = @ptrCast(&td.robust_list.head);
    td.sysinfo = __sysinfo;
    td.next = td;
    td.prev = td;
    return 0;
}

fn __copy_tls_fn(mem_arg: [*]u8) callconv(.c) *anyopaque {
    var mem = mem_arg;
    var td: *PThread = undefined;
    var dtv: [*]usize = undefined;

    if (TLS_ABOVE_TP) {
        dtv = @as([*]usize, @ptrCast(@alignCast(mem + __libc.tls_size))) - (__libc.tls_cnt + 1);

        mem += (@as(usize, 0) -% (@intFromPtr(mem) + @sizeOf(PThread))) & (__libc.tls_align -% 1);
        td = @ptrCast(@alignCast(mem));
        mem += @sizeOf(PThread);

        var i: usize = 1;
        var p = __libc.tls_head;
        while (p) |mod| : ({
            i += 1;
            p = mod.next;
        }) {
            dtv[i] = @intFromPtr(mem + mod.offset) + DTP_OFFSET;
            _ = memcpy(mem + mod.offset, mod.image orelse continue, mod.len);
        }
    } else {
        dtv = @ptrCast(@alignCast(mem));

        mem += __libc.tls_size - @sizeOf(PThread);
        mem = @ptrFromInt(@intFromPtr(mem) - (@intFromPtr(mem) & (__libc.tls_align -% 1)));
        td = @ptrCast(@alignCast(mem));

        var i: usize = 1;
        var p = __libc.tls_head;
        while (p) |mod| : ({
            i += 1;
            p = mod.next;
        }) {
            dtv[i] = @intFromPtr(mem - mod.offset) + DTP_OFFSET;
            _ = memcpy(mem - mod.offset, mod.image orelse continue, mod.len);
        }
    }

    dtv[0] = __libc.tls_cnt;
    td.dtv = dtv;
    return td;
}

extern "c" fn __vm_wait() void;

/// `pthread_create` calls this, so from now on there can be other threads.
fn copyTlsForThread(mem: [*]u8) callconv(.c) *anyopaque {
    @import("sys/mman.zig").wait_hook.set(__vm_wait);
    return __copy_tls_fn(mem);
}

const Phdr = elf.ElfN.Phdr;

fn static_init_tls(aux: [*]usize) callconv(.c) void {
    var tls_phdr: ?*Phdr = null;
    var base: usize = 0;

    var p: [*]u8 = @ptrFromInt(aux[AT_PHDR]);
    var n = aux[AT_PHNUM];
    while (n != 0) : ({
        n -= 1;
        p += aux[AT_PHENT];
    }) {
        const phdr: *Phdr = @ptrCast(@alignCast(p));
        switch (@backingInt(phdr.type)) {
            PT_PHDR => base = aux[AT_PHDR] -% @as(usize, @intCast(phdr.vaddr)),
            PT_DYNAMIC => if (get_DYNAMIC()) |dyn| {
                base = @intFromPtr(dyn) -% @as(usize, @intCast(phdr.vaddr));
            },
            PT_TLS => tls_phdr = phdr,
            PT_GNU_STACK => if (phdr.memsz > __default_stacksize) {
                __default_stacksize = if (phdr.memsz < DEFAULT_STACK_MAX)
                    @intCast(phdr.memsz)
                else
                    DEFAULT_STACK_MAX;
            },
            else => {},
        }
    }

    if (tls_phdr) |phdr| {
        main_tls.image = @ptrFromInt(base +% @as(usize, @intCast(phdr.vaddr)));
        main_tls.len = @intCast(phdr.filesz);
        main_tls.size = @intCast(phdr.memsz);
        main_tls.@"align" = @intCast(phdr.@"align");
        __libc.tls_cnt = 1;
        __libc.tls_head = &main_tls;
    }

    const image_addr = @intFromPtr(main_tls.image);
    main_tls.size +%= (@as(usize, 0) -% main_tls.size -% image_addr) & (main_tls.@"align" -% 1);
    if (TLS_ABOVE_TP) {
        main_tls.offset = GAP_ABOVE_TP;
        main_tls.offset +%= (@as(usize, 0) -% GAP_ABOVE_TP +% image_addr) & (main_tls.@"align" -% 1);
    } else {
        main_tls.offset = main_tls.size;
    }
    if (main_tls.@"align" < MIN_TLS_ALIGN) main_tls.@"align" = MIN_TLS_ALIGN;

    __libc.tls_align = main_tls.@"align";
    const raw_size =
        2 * @sizeOf(*anyopaque) + @sizeOf(PThread) +
        (if (TLS_ABOVE_TP) main_tls.offset else 0) +
        main_tls.size + main_tls.@"align" +
        MIN_TLS_ALIGN - 1;
    __libc.tls_size = raw_size & (@as(usize, 0) -% MIN_TLS_ALIGN);

    const mem: [*]u8 = blk: {
        if (__libc.tls_size > @sizeOf(@TypeOf(builtin_tls))) {
            break :blk @ptrFromInt(mmap_tls(__libc.tls_size));
        }
        break :blk @ptrCast(&builtin_tls);
    };

    if (__init_tp_fn(__copy_tls_fn(mem)) < 0) a_crash();
}

/// `std` can have a stack protector, whose canary is in the thread-local storage. So until that exists,
/// functions of `std` have to be inlined here. `std.os.linux.tls` does the same.
inline fn mmap_tls(length: usize) usize {
    const prot: linux.PROT = .{ .READ = true, .WRITE = true };
    const flags: linux.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const args = [_]usize{
        0,
        length,
        @as(u32, @bitCast(prot)),
        @as(u32, @bitCast(flags)),
        @as(usize, @bitCast(@as(isize, -1))),
        0,
    };
    // On s390x, `mmap` takes a pointer to its arguments.
    if (builtin.cpu.arch == .s390x) return @call(.always_inline, linux.syscall1, .{ .mmap, @intFromPtr(&args) });
    const number: linux.SYS = if (@hasField(linux.SYS, "mmap2")) .mmap2 else .mmap;
    return @call(.always_inline, linux.syscall6, .{ number, args[0], args[1], args[2], args[3], args[4], args[5] });
}

fn __reset_tls_fn() callconv(.c) void {
    const self = pthread_self_ptr();
    const dtv = self.dtv orelse return;
    const n = dtv[0];
    if (n == 0) return;
    var p = __libc.tls_head;
    var i: usize = 1;
    while (i <= n and p != null) : ({
        i += 1;
        p = p.?.next;
    }) {
        const mem: [*]u8 = @ptrFromInt(dtv[i] -% DTP_OFFSET);
        if (p) |mod| {
            _ = memcpy(mem, mod.image orelse continue, mod.len);
            _ = memset(mem + mod.len, 0, mod.size - mod.len);
        }
    }
}

// ── __libc_start_main ──────────────────────────────────────────────────

fn dummy() callconv(.c) void {}

extern const __init_array_start: *const fn () callconv(.c) void;
extern const __init_array_end: *const fn () callconv(.c) void;

extern var __libc: LibC;
extern var __hwcap: usize;
extern var __sysinfo: usize;
extern var __progname: ?[*:0]u8;
extern var __progname_full: ?[*:0]u8;
extern "c" fn __libc_start_init() void;
extern var __default_stacksize: c_uint;
var __thread_list_lock: c_int = 0;

comptime {
    if (builtin.target.isMuslLibC()) {
        @export(&environ_var, .{ .name = "__environ", .linkage = .weak, .visibility = .hidden });
        @export(&environ_var, .{ .name = "___environ", .linkage = .weak, .visibility = .hidden });
        @export(&environ_var, .{ .name = "_environ", .linkage = .weak, .visibility = .hidden });
        @export(&environ_var, .{ .name = "environ", .linkage = .weak, .visibility = .hidden });
        symbol(&issetugidImpl, "issetugid");
        symbol(&__reset_tls_fn, "__reset_tls");
        symbol(&__init_tp_fn, "__init_tp");
        symbol(&copyTlsForThread, "__copy_tls");
        symbol(&static_init_tls, "__init_tls");
        @export(&__thread_list_lock, .{ .name = "__thread_list_lock", .linkage = .strong, .visibility = .hidden });
        symbol(&dummy, "_init");
        symbol(&libc_start_init_fn, "__libc_start_init");
        symbol(&__init_libc_fn, "__init_libc");
        symbol(&__libc_start_main_fn, "__libc_start_main");
    }
    if (builtin.target.isMuslLibC() or builtin.target.isWasiLibC()) {
        symbol(&__stack_chk_guard, "__stack_chk_guard");
        symbol(&__init_ssp, "__init_ssp");
        symbol(&__stack_chk_fail, "__stack_chk_fail");
    }
    if (builtin.link_libc) {
        symbol(&__env_rm_add, "__env_rm_add");
        symbol(&__putenv, "__putenv");
        symbol(&getenv, "getenv");
        symbol(&setenv, "setenv");
        symbol(&putenv, "putenv");
        symbol(&unsetenv, "unsetenv");
        symbol(&clearenv, "clearenv");
        symbol(&secure_getenv, "secure_getenv");
    }
}

fn __env_rm_add(old: ?[*:0]u8, new_val: ?[*:0]u8) callconv(.c) void {
    var new = new_val;
    for (0..env_alloced_n) |i| {
        if (env_alloced.?[i] == old) {
            env_alloced.?[i] = new;
            free(old);
            return;
        } else if (env_alloced.?[i] == null and new != null) {
            env_alloced.?[i] = new;
            new = null;
        }
    }
    if (new == null) return;
    const t: ?[*]?[*:0]u8 = @ptrCast(@alignCast(realloc(@ptrCast(env_alloced), @sizeOf(?[*:0]u8) * (env_alloced_n + 1))));
    if (t == null) return;
    env_alloced = t;
    t.?[env_alloced_n] = new;
    env_alloced_n += 1;
}

fn __putenv(s: [*:0]u8, l: usize, r: ?[*:0]u8) callconv(.c) c_int {
    var i: usize = 0;
    const env_slot = environPtr();
    if (env_slot.*) |env| {
        var e = env;
        while (e[0]) |entry| : ({
            e = @ptrCast(@as([*]?[*:0]u8, @ptrCast(e)) + 1);
            i += 1;
        }) {
            if (strncmp(s, entry, l + 1) == 0) {
                const tmp = entry;
                e[0] = s;
                __env_rm_add(tmp, r);
                return 0;
            }
        }
    }
    const ptr_size = @sizeOf(?[*:0]u8);
    var newenv: ?[*:null]?[*:0]u8 = undefined;
    if (env_slot.* == oldenv) {
        newenv = @ptrCast(@alignCast(realloc(@ptrCast(oldenv), ptr_size * (i + 2))));
        if (newenv == null) {
            free(r);
            return -1;
        }
    } else {
        newenv = @ptrCast(@alignCast(malloc(ptr_size * (i + 2))));
        if (newenv == null) {
            free(r);
            return -1;
        }
        if (i > 0) _ = memcpy(@ptrCast(newenv.?), @as(*const anyopaque, @ptrCast(env_slot.*.?)), ptr_size * i);
        free(@ptrCast(oldenv));
    }
    const nv = newenv.?;
    @as([*]?[*:0]u8, @ptrCast(nv))[i] = s;
    @as([*]?[*:0]u8, @ptrCast(nv))[i + 1] = null;
    env_slot.* = nv;
    oldenv = nv;
    if (r) |rv| __env_rm_add(null, rv);
    return 0;
}

fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const l = @intFromPtr(__strchrnul(name, '=')) - @intFromPtr(name);
    if (l != 0 and name[l] == 0) {
        if (environPtr().*) |env| {
            var e: [*]?[*:0]u8 = @ptrCast(env);
            while (e[0]) |entry| : (e += 1) {
                if (strncmp(name, entry, l) == 0 and entry[l] == '=')
                    return @ptrCast(@as([*]u8, @ptrCast(entry)) + l + 1);
            }
        }
    }
    return null;
}

fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int {
    const l1 = @intFromPtr(__strchrnul(name, '=')) - @intFromPtr(name);
    if (l1 == 0 or name[l1] != 0) {
        std.c._errno().* = @backingInt(std.posix.E.INVAL);
        return -1;
    }
    if (overwrite == 0 and getenv(name) != null) return 0;

    const l2 = strlen(value);
    const s: ?[*]u8 = malloc(l1 + l2 + 2);
    if (s == null) return -1;
    _ = memcpy(s.?, @as(*const anyopaque, @ptrCast(name)), l1);
    s.?[l1] = '=';
    _ = memcpy(@ptrCast(s.? + l1 + 1), @as(*const anyopaque, @ptrCast(value)), l2 + 1);
    return __putenv(@ptrCast(s.?), l1, @ptrCast(s.?));
}

fn putenv(s: [*:0]u8) callconv(.c) c_int {
    const l = @intFromPtr(__strchrnul(s, '=')) - @intFromPtr(s);
    if (l == 0 or s[l] == 0) return unsetenv(s);
    return __putenv(s, l, null);
}

fn unsetenv(name: [*:0]const u8) callconv(.c) c_int {
    const l = @intFromPtr(__strchrnul(name, '=')) - @intFromPtr(name);
    if (l == 0 or name[l] != 0) {
        std.c._errno().* = @backingInt(std.posix.E.INVAL);
        return -1;
    }
    if (environPtr().*) |env| {
        var e: [*]?[*:0]u8 = @ptrCast(env);
        var eo: [*]?[*:0]u8 = e;
        while (e[0]) |entry| : (e += 1) {
            if (strncmp(name, entry, l) == 0 and entry[l] == '=') {
                __env_rm_add(entry, null);
            } else {
                if (eo != e) eo[0] = entry;
                eo += 1;
            }
        }
        if (eo != e) eo[0] = null;
    }
    return 0;
}

fn clearenv() callconv(.c) c_int {
    const env_slot = environPtr();
    if (env_slot.*) |env| {
        var e: [*]?[*:0]u8 = @ptrCast(env);
        env_slot.* = null;
        while (e[0]) |entry| : (e += 1) {
            __env_rm_add(entry, null);
        }
    } else {
        env_slot.* = null;
    }
    return 0;
}

fn secure_getenv(name: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    if (issetugidImpl() != 0) return null;
    return getenv(name);
}

fn __init_ssp(entropy: ?*const anyopaque) callconv(.c) void {
    if (entropy) |ent| {
        const src: [*]const u8 = @ptrCast(ent);
        @memcpy(std.mem.asBytes(&__stack_chk_guard), src[0..@sizeOf(usize)]);
    } else {
        __stack_chk_guard = @intFromPtr(&__stack_chk_guard) *% 1103515245;
    }
    // On 64-bit, zero out the second byte to prevent string-based leaks.
    if (@sizeOf(usize) >= 8) {
        const bytes: *[8]u8 = @ptrCast(&__stack_chk_guard);
        bytes[1] = 0;
    }
}

fn __stack_chk_fail() callconv(.c) noreturn {
    @trap();
}

// __pthread_self() for the current arch.
inline fn get_tp() usize {
    return switch (builtin.cpu.arch) {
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
        .riscv32, .riscv64 => asm volatile ("mv %[ret], tp"
            : [ret] "=r" (-> usize),
        ),
        .powerpc, .powerpcle => asm volatile (""
            : [ret] "={r2}" (-> usize),
        ),
        .powerpc64, .powerpc64le => asm volatile (""
            : [ret] "={r13}" (-> usize),
        ),
        .s390x => asm volatile (
            \\ear  %[ret], %%a0
            \\sllg %[ret], %[ret], 32
            \\ear  %[ret], %%a1
            : [ret] "=r" (-> usize),
        ),
        .loongarch64 => asm volatile (""
            : [ret] "={$r2}" (-> usize),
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
        .m68k => linux.syscall0(.get_thread_area),
        .hexagon => asm volatile ("%[ret] = ugp"
            : [ret] "=r" (-> usize),
        ),
        else => @compileError("unsupported arch for get_tp"),
    };
}

fn libc_start_init_fn() callconv(.c) void {
    _init();
    const start: usize = @intFromPtr(&__init_array_start);
    const end: usize = @intFromPtr(&__init_array_end);
    const ptr_size = @sizeOf(*const fn () callconv(.c) void);
    var a = start;
    while (a < end) : (a += ptr_size) {
        const func: *const *const fn () callconv(.c) void = @ptrFromInt(a);
        func.*();
    }
}

fn __init_libc_fn(envp: [*:null]?[*:0]u8, pn: ?[*:0]u8) callconv(.c) void {
    __environ = envp;

    // Count env entries to find auxv.
    var env_count: usize = 0;
    while (envp[env_count] != null) : (env_count += 1) {}
    const auxv_ptr: [*]usize = @ptrCast(@alignCast(@as([*]?[*:0]u8, @ptrCast(envp)) + env_count + 1));
    __libc.auxv = auxv_ptr;

    var aux: [AUX_CNT]usize = @splat(0);
    var idx: usize = 0;
    while (auxv_ptr[idx] != 0) : (idx += 2) {
        if (auxv_ptr[idx] < AUX_CNT) aux[auxv_ptr[idx]] = auxv_ptr[idx + 1];
    }

    __hwcap = aux[AT_HWCAP];
    if (aux[AT_SYSINFO] != 0) __sysinfo = aux[AT_SYSINFO];
    __libc.page_size = aux[AT_PAGESZ];

    var progname = pn;
    if (progname == null) progname = @ptrFromInt(aux[AT_EXECFN]);
    if (progname == null) progname = @ptrCast(@constCast(""));
    __progname = progname;
    __progname_full = progname;
    if (progname) |p| {
        var i: usize = 0;
        while (p[i] != 0) : (i += 1) {
            if (p[i] == '/') __progname = @ptrCast(@as([*]u8, @ptrCast(p)) + i + 1);
        }
    }

    static_init_tls(&aux);
    __init_ssp(@ptrFromInt(aux[AT_RANDOM]));

    if (aux[AT_UID] == aux[AT_EUID] and aux[AT_GID] == aux[AT_EGID] and aux[AT_SECURE] == 0) return;

    // Check for closed stdin/stdout/stderr and open /dev/null if needed.
    var pfd: [3]linux.pollfd = .{
        .{ .fd = 0, .events = 0, .revents = 0 },
        .{ .fd = 1, .events = 0, .revents = 0 },
        .{ .fd = 2, .events = 0, .revents = 0 },
    };
    const r: isize = @bitCast(if (@hasField(linux.SYS, "poll"))
        linux.syscall3(.poll, @intFromPtr(&pfd), 3, 0)
    else
        linux.syscall4(
            if (@hasField(linux.SYS, "ppoll")) .ppoll else .ppoll_time64,
            @intFromPtr(&pfd),
            3,
            @intFromPtr(&linux.timespec{ .sec = 0, .nsec = 0 }),
            0,
        ));
    if (r < 0) @trap();
    for (&pfd) |*p2| {
        if (p2.revents & POLLNVAL != 0) {
            const orc: isize = @bitCast(linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0));
            if (orc < 0) @trap();
        }
    }
    __libc.secure = 1;
}

const MainFn = *const fn (c_int, [*]?[*:0]u8, [*:null]?[*:0]u8) callconv(.c) c_int;

fn libc_start_main_stage2(
    main_fn: MainFn,
    argc: c_int,
    argv: [*]?[*:0]u8,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    __libc_start_init();
    const envp: [*:null]?[*:0]u8 = @ptrCast(argv + @as(usize, @intCast(argc)) + 1);
    exit(main_fn(argc, argv, envp));
}

fn __libc_start_main_fn(
    main_fn: MainFn,
    argc: c_int,
    argv: [*]?[*:0]u8,
    _: ?*anyopaque, // init_dummy
    _: ?*anyopaque, // fini_dummy
    _: ?*anyopaque, // ldso_dummy
) callconv(.c) c_int {
    const envp: [*:null]?[*:0]u8 = @ptrCast(argv + @as(usize, @intCast(argc)) + 1);
    @call(.never_inline, __init_libc_fn, .{ envp, argv[0] });
    return @call(.never_inline, libc_start_main_stage2, .{ main_fn, argc, argv, null, null, null });
}
