const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../c.zig").symbol;
const has_64_bit_long = @import("../c.zig").has_64_bit_long;
const time64 = @import("../c.zig").time64;
const errno = @import("../c.zig").errno;
const errnoSize = @import("../c.zig").errnoSize;
const syscallCp = @import("../c.zig").syscallCp;
const syscallArg = @import("../c.zig").syscallArg;

/// These targets have one syscall for all of these functions. Linux 5.1 added the separate ones there.
const has_ipc = @hasField(linux.SYS, "ipc");

/// The first argument of the syscall `ipc`.
const Call = enum(u32) {
    semop = 1,
    semget = 2,
    semctl = 3,
    semtimedop = 4,
    msgsnd = 11,
    msgrcv = 12,
    msgget = 13,
    msgctl = 14,
    shmat = 21,
    shmdt = 22,
    shmget = 23,
    shmctl = 24,
};

fn ipc(call: Call, first: c_int, second: usize, third: usize, ptr: ?*const anyopaque) usize {
    return linux.syscall5(.ipc, @backingInt(call), syscallArg(first), second, third, @intFromPtr(ptr));
}

/// The command for the kernel. MIPS and the syscall `ipc` use old structs without the bit `IPC_64`.
/// The separate syscalls of the other 64-bit targets reject it.
fn kernelCommand(cmd: c_int) linux.syscall_arg_t {
    const IPC_64: c_int = if (has_ipc or builtin.cpu.arch.isMIPS64()) 0x100 else 0;
    return syscallArg(cmd | IPC_64);
}

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&ftokLinux, "ftok");
        symbol(&msggetLinux, "msgget");
        symbol(&msgrcvLinux, "msgrcv");
        symbol(&msgsndLinux, "msgsnd");
        symbol(&semgetLinux, "semget");
        symbol(&semopLinux, "semop");
        symbol(&shmatLinux, "shmat");
        symbol(&shmdtLinux, "shmdt");
        symbol(&shmgetLinux, "shmget");
        if (has_64_bit_long) {
            symbol(&msgctlLinux, "msgctl");
            symbol(&semctlLinux, "semctl");
            symbol(&semtimedopLinux, "semtimedop");
            symbol(&shmctlLinux, "shmctl");
        }
    }
}

const Stat = @import("stat.zig").MuStat;
const stat = @extern(*const fn (path: [*:0]const u8, buf: *Stat) callconv(.c) c_int, .{ .name = time64("stat", "__stat_time64") });

fn ftokLinux(path: [*:0]const u8, id: c_int) callconv(.c) c_int {
    var st: Stat = undefined;
    if (stat(path, &st) != 0) return -1;
    const ino: c_uint = @truncate(st.ino);
    const dev: c_uint = @truncate(st.dev);
    const proj: c_uint = @bitCast(id);
    return @bitCast((ino & 0xffff) | ((dev & 0xff) << 16) | ((proj & 0xff) << 24));
}

fn msgctlLinux(q: c_int, cmd: c_int, buf: ?*anyopaque) callconv(.c) c_int {
    if (has_ipc) return errno(ipc(.msgctl, q, kernelCommand(cmd), 0, buf));
    return errno(linux.syscall3(
        .msgctl,
        syscallArg(q),
        kernelCommand(cmd),
        if (buf) |b| @intFromPtr(b) else 0,
    ));
}

fn msggetLinux(key: c_int, flag: c_int) callconv(.c) c_int {
    if (has_ipc) return errno(ipc(.msgget, key, syscallArg(flag), 0, null));
    return errno(linux.syscall2(
        .msgget,
        syscallArg(key),
        syscallArg(flag),
    ));
}

fn msgrcvLinux(q: c_int, m: *anyopaque, len: usize, typ: c_long, flag: c_int) callconv(.c) isize {
    if (has_ipc) {
        const message = [2]c_long{ @bitCast(@intFromPtr(m)), typ };
        return errnoSize(syscallCp(.ipc, .{
            @backingInt(Call.msgrcv),
            syscallArg(q),
            len,
            syscallArg(flag),
            @intFromPtr(&message),
        }));
    }
    return errnoSize(syscallCp(.msgrcv, .{
        syscallArg(q),
        @intFromPtr(m),
        len,
        syscallArg(typ),
        syscallArg(flag),
    }));
}

fn msgsndLinux(q: c_int, m: *const anyopaque, len: usize, flag: c_int) callconv(.c) c_int {
    if (has_ipc) return errno(syscallCp(.ipc, .{
        @backingInt(Call.msgsnd),
        syscallArg(q),
        len,
        syscallArg(flag),
        @intFromPtr(m),
    }));
    return errno(syscallCp(.msgsnd, .{
        syscallArg(q),
        @intFromPtr(m),
        len,
        syscallArg(flag),
    }));
}

const IPC = struct {
    const SET = 1;
    const STAT = 2;
    const INFO = 3;
};
const GETALL = 13;
const SETVAL = 16;
const SETALL = 17;
const SEM_STAT = 18;
const SEM_INFO = 19;
const SEM_STAT_ANY = 20;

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

fn semctlLinux(id: c_int, num: c_int, cmd: c_int, ...) callconv(.c) c_int {
    const arg: usize = switch (cmd) {
        IPC.SET, IPC.STAT, IPC.INFO, GETALL, SETVAL, SETALL, SEM_STAT, SEM_INFO, SEM_STAT_ANY => arg: {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            break :arg cVaArg(&ap, usize);
        },
        else => 0,
    };
    if (has_ipc) return errno(ipc(.semctl, id, syscallArg(num), kernelCommand(cmd), &arg));
    return errno(linux.syscall4(
        .semctl,
        syscallArg(id),
        syscallArg(num),
        kernelCommand(cmd),
        arg,
    ));
}

fn semgetLinux(key: c_int, n: c_int, fl: c_int) callconv(.c) c_int {
    if (n > std.math.maxInt(c_ushort)) {
        std.c._errno().* = @intCast(@backingInt(linux.E.INVAL));
        return -1;
    }
    if (has_ipc) return errno(ipc(.semget, key, syscallArg(n), syscallArg(fl), null));
    return errno(linux.syscall3(
        .semget,
        syscallArg(key),
        syscallArg(n),
        syscallArg(fl),
    ));
}

fn semopLinux(id: c_int, buf: *anyopaque, n: usize) callconv(.c) c_int {
    if (has_ipc) return errno(ipc(.semop, id, n, 0, buf));
    if (@hasField(linux.SYS, "semop")) {
        return errno(linux.syscall3(
            .semop,
            syscallArg(id),
            @intFromPtr(buf),
            n,
        ));
    }
    return semtimedopLinux(id, buf, n, null);
}

fn semtimedopLinux(id: c_int, buf: *anyopaque, n: usize, ts: ?*const anyopaque) callconv(.c) c_int {
    if (has_ipc) {
        // Only on s390x, the timeout is the third argument instead of the fifth.
        if (builtin.cpu.arch == .s390x) return errno(ipc(.semtimedop, id, n, @intFromPtr(ts), buf));
        return errno(linux.syscall6(
            .ipc,
            @backingInt(Call.semtimedop),
            syscallArg(id),
            n,
            0,
            @intFromPtr(buf),
            @intFromPtr(ts),
        ));
    }
    return errno(linux.syscall4(
        if (@hasField(linux.SYS, "semtimedop_time64")) .semtimedop_time64 else .semtimedop,
        syscallArg(id),
        @intFromPtr(buf),
        n,
        if (ts) |t| @intFromPtr(t) else 0,
    ));
}

fn shmatLinux(id: c_int, addr: ?*const anyopaque, flag: c_int) callconv(.c) ?*anyopaque {
    var result: usize = undefined;
    var rc = if (has_ipc)
        ipc(.shmat, id, syscallArg(flag), @intFromPtr(&result), addr)
    else
        linux.syscall3(.shmat, syscallArg(id), @intFromPtr(addr), syscallArg(flag));
    if (has_ipc and rc == 0) rc = result;
    const signed: isize = @bitCast(rc);
    if (signed > -4096 and signed < 0) {
        @branchHint(.unlikely);
        std.c._errno().* = @intCast(-signed);
        return @ptrFromInt(std.math.maxInt(usize));
    }
    if (rc == 0) return null;
    return @ptrFromInt(rc);
}

fn shmctlLinux(id: c_int, cmd: c_int, buf: ?*anyopaque) callconv(.c) c_int {
    if (has_ipc) return errno(ipc(.shmctl, id, kernelCommand(cmd), 0, buf));
    return errno(linux.syscall3(
        .shmctl,
        syscallArg(id),
        kernelCommand(cmd),
        if (buf) |b| @intFromPtr(b) else 0,
    ));
}

fn shmdtLinux(addr: *const anyopaque) callconv(.c) c_int {
    if (has_ipc) return errno(ipc(.shmdt, 0, 0, 0, addr));
    return errno(linux.syscall1(
        .shmdt,
        @intFromPtr(addr),
    ));
}

fn shmgetLinux(key: c_int, size: usize, flag: c_int) callconv(.c) c_int {
    const sz = if (size > std.math.maxInt(isize)) std.math.maxInt(usize) else size;
    if (has_ipc) return errno(ipc(.shmget, key, sz, syscallArg(flag), null));
    return errno(linux.syscall3(
        .shmget,
        syscallArg(key),
        sz,
        syscallArg(flag),
    ));
}
