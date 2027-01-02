const builtin = @import("builtin");

const std = @import("std");
const linux = if (builtin.os.tag == .linux) std.os.linux else struct {};
const p2 = std.os.wasi.p2;
const p2_sockets = if (builtin.os.tag == .wasip2) @import("wasi_p2_sockets.zig") else struct {
    const installed: ?*const p2.SocketOps = null;
};

const symbol = @import("../c.zig").symbol;
const has_64_bit_long = @import("../c.zig").has_64_bit_long;
const time64 = @import("../c.zig").time64;
const errno = @import("../c.zig").errno;
const syscallCp = @import("../c.zig").syscallCp;
const errnoSize = @import("../c.zig").errnoSize;
const idSyscall = @import("../c.zig").idSyscall;

inline fn socketOps(fd: c_int) ?*const p2.SocketOps {
    if (comptime builtin.os.tag != .wasip2) return null;
    const ops = p2_sockets.installed orelse return null;
    return if (ops.is_socket(fd)) ops else null;
}

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&_exit, "_exit");

        symbol(&accessLinux, "access");
        symbol(&acctLinux, "acct");
        symbol(&chdirLinux, "chdir");
        symbol(&chownLinux, "chown");
        symbol(&close, "close");
        symbol(&posix_close, "posix_close");
        symbol(&fchownatLinux, "fchownat");
        symbol(&lchownLinux, "lchown");
        symbol(&chrootLinux, "chroot");
        symbol(&ctermidLinux, "ctermid");
        symbol(&dupLinux, "dup");
        symbol(&dup2Linux, "dup2");
        symbol(&dup3Linux, "__dup3");
        symbol(&dup3Linux, "dup3");

        symbol(&fdatasyncLinux, "fdatasync");
        symbol(&fsyncLinux, "fsync");
        symbol(&ftruncateLinux, "ftruncate");
        symbol(&isattyLinux, "isatty");

        symbol(&getegidLinux, "getegid");
        symbol(&geteuidLinux, "geteuid");
        symbol(&getgidLinux, "getgid");
        symbol(&getgroupsLinux, "getgroups");
        symbol(&getpgidLinux, "getpgid");
        symbol(&getpgrpLinux, "getpgrp");
        symbol(&setpgidLinux, "setpgid");
        symbol(&setpgrpLinux, "setpgrp");
        symbol(&getsidLinux, "getsid");
        symbol(&getpidLinux, "getpid");
        symbol(&getppidLinux, "getppid");
        symbol(&getuidLinux, "getuid");

        symbol(&lseekLinux, "__lseek");

        symbol(&readLinux, "read");
        symbol(&readvLinux, "readv");
        if (has_64_bit_long) symbol(&preadLinux, "pread");
        symbol(&preadvLinux, "preadv");
        symbol(&preadv2Linux, "preadv2");

        symbol(&writeLinux, "write");
        symbol(&writevLinux, "writev");
        if (has_64_bit_long) symbol(&pwriteLinux, "pwrite");
        symbol(&pwritevLinux, "pwritev");
        symbol(&pwritev2Linux, "pwritev2");
        symbol(&lseekLinux, "lseek");
        if (has_64_bit_long) symbol(&alarmLinux, "alarm");
        symbol(&setsidLinux, "setsid");
        symbol(&gethostnameLinux, "gethostname");
        symbol(&setregidLinux, "setregid");
        symbol(&setreuidLinux, "setreuid");
        symbol(&readlinkLinux, "readlink");
        symbol(&readlinkatLinux, "readlinkat");
        symbol(&getcwdLinux, "getcwd");
        if (has_64_bit_long) symbol(&ualarmLinux, "ualarm");

        symbol(&rmdirLinux, "rmdir");
        symbol(&linkLinux, "link");
        symbol(&linkatLinux, "linkat");
        symbol(&pipeLinux, "pipe");
        symbol(&renameatLinux, "renameat");
        symbol(&symlinkLinux, "symlink");
        symbol(&symlinkatLinux, "symlinkat");
        symbol(&syncLinux, "sync");
        symbol(&unlinkLinux, "unlink");
        symbol(&unlinkatLinux, "unlinkat");

        symbol(&execveLinux, "execve");
        symbol(&fexecveLinux, "fexecve");
        symbol(&niceLinux, "nice");
        symbol(&tcgetpgrpLinux, "tcgetpgrp");
        symbol(&tcsetpgrpLinux, "tcsetpgrp");
        symbol(&truncateLinux, "truncate");
        symbol(&ttynameLinux, "ttyname");
        symbol(&ttyname_rLinux, "ttyname_r");
        if (builtin.link_libc) {
            symbol(&getloginLinux, "getlogin");
            symbol(&getlogin_rLinux, "getlogin_r");
        }
    }
    if (builtin.target.isMuslLibC() or builtin.target.isWasiLibC()) {
        symbol(&swab, "swab");
    }
    if (builtin.target.isWasiLibC()) {
        symbol(&closeWasi, "close");
        symbol(&posixCloseWasi, "posix_close");
        symbol(&dupWasi, "dup");
        symbol(&dup2Wasi, "dup2");
        symbol(&dup3Wasi, "dup3");
        symbol(&pipeWasi, "pipe");
        symbol(&pipe2Wasi, "pipe2");
        symbol(&gethostnameWasi, "gethostname");
    }
}

fn _exit(exit_code: c_int) callconv(.c) noreturn {
    std.c._Exit(exit_code);
}

fn accessLinux(path: [*:0]const c_char, amode: c_int) callconv(.c) c_int {
    return errno(linux.access(@ptrCast(path), @bitCast(amode)));
}

fn acctLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.acct(@ptrCast(path)));
}

fn chdirLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.chdir(@ptrCast(path)));
}

fn chownLinux(path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.chown(@ptrCast(path), uid, gid));
}

fn fchownatLinux(fd: c_int, path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t, flags: c_int) callconv(.c) c_int {
    return errno(linux.fchownat(fd, @ptrCast(path), uid, gid, @bitCast(flags)));
}

fn lchownLinux(path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.lchown(@ptrCast(path), uid, gid));
}

fn chrootLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.chroot(@ptrCast(path)));
}

fn ctermidLinux(maybe_path: ?[*]c_char) callconv(.c) [*:0]c_char {
    const default_tty = "/dev/tty";

    return if (maybe_path) |path| blk: {
        path[0..(default_tty.len + 1)].* = @bitCast(default_tty.*);
        break :blk path[0..default_tty.len :0].ptr;
    } else @ptrCast(@constCast(default_tty));
}

fn dupLinux(fd: c_int) callconv(.c) c_int {
    return errno(linux.dup(fd));
}

fn getegidLinux() callconv(.c) linux.gid_t {
    return linux.getegid();
}

fn geteuidLinux() callconv(.c) linux.uid_t {
    return linux.geteuid();
}

fn getgidLinux() callconv(.c) linux.gid_t {
    return linux.getgid();
}

fn getgroupsLinux(size: c_int, list: ?[*]linux.gid_t) callconv(.c) c_int {
    return errno(linux.getgroups(@intCast(size), list));
}

fn getpgidLinux(pid: linux.pid_t) callconv(.c) linux.pid_t {
    return errno(linux.getpgid(pid));
}

fn getpgrpLinux() callconv(.c) linux.pid_t {
    return @intCast(linux.getpgid(0)); // @intCast as it cannot fail
}

fn setpgidLinux(pid: linux.pid_t, pgid: linux.pid_t) callconv(.c) c_int {
    return errno(linux.setpgid(pid, pgid));
}

fn setpgrpLinux() callconv(.c) linux.pid_t {
    return @intCast(linux.setpgid(0, 0)); // @intCast as it cannot fail
}

fn getpidLinux() callconv(.c) linux.pid_t {
    return linux.getpid();
}

fn getppidLinux() callconv(.c) linux.pid_t {
    return linux.getppid();
}

fn getsidLinux(pid: linux.pid_t) callconv(.c) linux.pid_t {
    return errno(linux.getsid(pid));
}

fn getuidLinux() callconv(.c) linux.uid_t {
    return linux.getuid();
}

fn linkLinux(old: [*:0]const c_char, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.link(@ptrCast(old), @ptrCast(new)));
}

fn linkatLinux(old_fd: c_int, old: [*:0]const c_char, new_fd: c_int, new: [*:0]const c_char, flags: c_int) callconv(.c) c_int {
    return errno(linux.linkat(old_fd, @ptrCast(old), new_fd, @ptrCast(new), @bitCast(flags)));
}

fn pipeLinux(fd: *[2]c_int) callconv(.c) c_int {
    var fds: [2]linux.fd_t = undefined;
    const rc = errno(linux.pipe(&fds));
    if (rc == 0) fd.* = fds;
    return rc;
}

fn renameatLinux(old_fd: c_int, old: [*:0]const c_char, new_fd: c_int, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.renameat(old_fd, @ptrCast(old), new_fd, @ptrCast(new)));
}

fn rmdirLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.rmdir(@ptrCast(path)));
}

fn symlinkLinux(existing: [*:0]const c_char, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.symlink(@ptrCast(existing), @ptrCast(new)));
}

fn symlinkatLinux(existing: [*:0]const c_char, fd: c_int, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.symlinkat(@ptrCast(existing), fd, @ptrCast(new)));
}

fn fdatasyncLinux(fd: c_int) callconv(.c) c_int {
    return errno(syscallCp(.fdatasync, .{syscallArg(fd)}));
}

fn fsyncLinux(fd: c_int) callconv(.c) c_int {
    return errno(syscallCp(.fsync, .{syscallArg(fd)}));
}

fn ftruncateLinux(fd: c_int, length: linux.off_t) callconv(.c) c_int {
    return errno(linux.ftruncate(fd, length));
}

fn syncLinux() callconv(.c) void {
    linux.sync();
}

fn unlinkLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.unlink(@ptrCast(path)));
}

fn unlinkatLinux(fd: c_int, path: [*:0]const c_char, flags: c_int) callconv(.c) c_int {
    return errno(linux.unlinkat(fd, @ptrCast(path), @bitCast(flags)));
}

fn execveLinux(path: [*:0]const c_char, argv: [*:null]const ?[*:0]c_char, envp: [*:null]const ?[*:0]c_char) callconv(.c) c_int {
    return errno(linux.execve(@ptrCast(path), @ptrCast(argv), @ptrCast(envp)));
}

fn dup2Linux(old_fd: c_int, new_fd: c_int) callconv(.c) c_int {
    if (!@hasField(linux.SYS, "dup2") and old_fd == new_fd)
        return if (errno(linux.fcntl(old_fd, linux.F.GETFD, 0)) < 0) -1 else old_fd;
    while (true) {
        const rc = linux.dup2(old_fd, new_fd);
        if (linux.errno(rc) != .BUSY) return errno(rc);
    }
}

fn dup3Linux(old_fd: c_int, new_fd: c_int, flags: c_int) callconv(.c) c_int {
    while (true) {
        const rc = linux.dup3(old_fd, new_fd, @bitCast(flags));
        switch (linux.errno(rc)) {
            .BUSY => continue,
            .NOSYS => break,
            else => return errno(rc),
        }
    }

    // Kernels before 2.6.27 only have `dup2`.
    const cloexec: c_int = @bitCast(linux.O{ .CLOEXEC = true });
    if (old_fd == new_fd or flags & ~cloexec != 0) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return -1;
    }
    const rc = dup2Linux(old_fd, new_fd);
    if (rc >= 0 and flags != 0) _ = linux.fcntl(rc, linux.F.SETFD, linux.FD_CLOEXEC);
    return rc;
}

fn isattyLinux(fd: c_int) callconv(.c) c_int {
    var wsz: std.posix.winsize = undefined;
    if (errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&wsz))) == 0) return 1;
    if (std.c._errno().* != @backingInt(linux.E.BADF))
        std.c._errno().* = @backingInt(linux.E.NOTTY);
    return 0;
}

fn syscallArg(val: anytype) linux.syscall_arg_t {
    const T = @TypeOf(val);
    return switch (@typeInfo(T)) {
        .pointer => @intFromPtr(val),
        .optional => if (val) |p| @intFromPtr(p) else 0,
        .int => |i| if (i.signedness == .signed)
            @bitCast(@as(@Int(.signed, @bitSizeOf(linux.syscall_arg_t)), @intCast(val)))
        else
            @intCast(val),
        .@"enum" => @intCast(@backingInt(val)),
        else => @compileError("unsupported syscall argument type"),
    };
}

fn lseekLinux(fd: c_int, offset: linux.off_t, whence: c_int) callconv(.c) linux.off_t {
    if (@sizeOf(linux.syscall_arg_t) == 4) {
        var result: linux.off_t = undefined;
        const signed: i32 = @bitCast(linux.llseek(fd, offset, &result, @bitCast(whence)));
        if (signed < 0) {
            @branchHint(.unlikely);
            std.c._errno().* = @intCast(-signed);
            return -1;
        }
        return result;
    } else {
        const signed: i64 = @bitCast(linux.lseek(fd, offset, @bitCast(whence)));
        if (signed < 0 and signed > -4096) {
            @branchHint(.unlikely);
            std.c._errno().* = @intCast(-signed);
            return -1;
        }
        return signed;
    }
}

fn readLinux(fd: c_int, buf: [*]u8, count: usize) callconv(.c) isize {
    return errnoSize(syscallCp(.read, .{ syscallArg(fd), @intFromPtr(buf), count }));
}

fn readvLinux(fd: c_int, iov: [*]const std.posix.iovec, count: c_int) callconv(.c) isize {
    return errnoSize(syscallCp(.readv, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count) }));
}

fn preadLinux(fd: c_int, buf: [*]u8, count: usize, offset: linux.off_t) callconv(.c) isize {
    return errnoSize(syscallCp(.pread64, .{ syscallArg(fd), @intFromPtr(buf), count, syscallArg(offset) }));
}

/// The syscalls for vectors have two arguments for the offset on all targets.
fn offsetArgs(offset: linux.off_t) [2]linux.syscall_arg_t {
    const bits: u64 = @bitCast(offset);
    return .{ @truncate(bits), if (@sizeOf(linux.syscall_arg_t) < @sizeOf(u64)) @truncate(bits >> 32) else 0 };
}

fn preadvLinux(fd: c_int, iov: [*]const std.posix.iovec, count: c_int, offset: linux.off_t) callconv(.c) isize {
    const low, const high = offsetArgs(offset);
    return errnoSize(syscallCp(.preadv, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count), low, high }));
}

fn writeLinux(fd: c_int, buf: [*]const u8, count: usize) callconv(.c) isize {
    return errnoSize(syscallCp(.write, .{ syscallArg(fd), @intFromPtr(buf), count }));
}

fn writevLinux(fd: c_int, iov: [*]const std.posix.iovec_const, count: c_int) callconv(.c) isize {
    return errnoSize(syscallCp(.writev, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count) }));
}

fn pwriteLinux(fd: c_int, buf: [*]const u8, count: usize, offset: linux.off_t) callconv(.c) isize {
    return errnoSize(syscallCp(.pwrite64, .{ syscallArg(fd), @intFromPtr(buf), count, syscallArg(offset) }));
}

fn pwritevLinux(fd: c_int, iov: [*]const std.posix.iovec_const, count: c_int, offset: linux.off_t) callconv(.c) isize {
    const low, const high = offsetArgs(offset);
    return errnoSize(syscallCp(.pwritev, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count), low, high }));
}

fn preadv2Linux(fd: c_int, iov: [*]const std.posix.iovec, count: c_int, offset: linux.off_t, flags: c_int) callconv(.c) isize {
    // Without flags, this also works with kernels that don't have `preadv2`.
    if (flags == 0) return if (offset == -1) readvLinux(fd, iov, count) else preadvLinux(fd, iov, count, offset);
    const low, const high = offsetArgs(offset);
    return errnoSize(syscallCp(.preadv2, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count), low, high, syscallArg(flags) }));
}

fn pwritev2Linux(fd: c_int, iov: [*]const std.posix.iovec_const, count: c_int, offset: linux.off_t, flags: c_int) callconv(.c) isize {
    if (flags == 0) return if (offset == -1) writevLinux(fd, iov, count) else pwritevLinux(fd, iov, count, offset);
    const low, const high = offsetArgs(offset);
    return errnoSize(syscallCp(.pwritev2, .{ syscallArg(fd), @intFromPtr(iov), syscallArg(count), low, high, syscallArg(flags) }));
}

fn alarmLinux(seconds: c_uint) callconv(.c) c_uint {
    // setitimer syscall uses itimerval (usec), but Zig wraps it with itimerspec.
    // The memory layout is identical, so nsec field holds microseconds at ABI level.
    const it = linux.itimerspec{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = @intCast(seconds), .nsec = 0 },
    };
    var old: linux.itimerspec = undefined;
    _ = linux.setitimer(0, &it, &old); // ITIMER_REAL = 0
    return @intCast(@as(u64, @intCast(old.it_value.sec)) + @as(u64, if (old.it_value.nsec != 0) 1 else 0));
}

extern "c" fn strdup(s: [*]const u8) ?[*]u8;

fn getcwdLinux(buf_or_null: ?[*]u8, size: usize) callconv(.c) ?[*]u8 {
    const buf = buf_or_null orelse {
        var tmp: [linux.PATH_MAX]u8 = undefined;
        return strdup(getcwdLinux(&tmp, tmp.len) orelse return null);
    };
    if (size == 0) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return null;
    }
    const rc: isize = @bitCast(linux.getcwd(buf, size));
    if (rc < 0) {
        std.c._errno().* = @intCast(-rc);
        return null;
    }
    if (rc == 0 or buf[0] != '/') {
        std.c._errno().* = @backingInt(linux.E.NOENT);
        return null;
    }
    return buf;
}

fn gethostnameLinux(name: [*]u8, len: usize) callconv(.c) c_int {
    var uts: linux.utsname = undefined;
    const rc: isize = @bitCast(linux.uname(&uts));
    if (rc < 0) {
        std.c._errno().* = @intCast(-rc);
        return -1;
    }
    copyNodename(name, len, &uts.nodename);
    return 0;
}

fn gethostnameWasi(name: [*]u8, len: usize) callconv(.c) c_int {
    var uts: std.c.utsname = undefined;
    if (std.c.uname(&uts) != 0) return -1;
    copyNodename(name, len, &uts.nodename);
    return 0;
}

/// A name that does not fit is truncated.
fn copyNodename(name: [*]u8, len: usize, nodename: *const [64:0]u8) void {
    const max_len = @min(len, nodename.len + 1);
    var i: usize = 0;
    while (i < max_len) : (i += 1) {
        name[i] = nodename[i];
        if (nodename[i] == 0) return;
    }
    if (i > 0) name[i - 1] = 0;
}

fn niceLinux(inc: c_int) callconv(.c) c_int {
    const NZERO: c_int = 20;
    var prio: c_int = inc;
    if (inc > -2 * NZERO and inc < 2 * NZERO) {
        // Kernel getpriority returns 20-nice (1..40), negative on error
        const gp: isize = @bitCast(linux.syscall2(.getpriority, 0, 0));
        if (gp < 0) {
            std.c._errno().* = @intCast(-gp);
            return -1;
        }
        prio += NZERO - @as(c_int, @intCast(gp));
    }
    if (prio > NZERO - 1) prio = NZERO - 1;
    if (prio < -NZERO) prio = -NZERO;
    const sp: isize = @bitCast(linux.syscall3(
        .setpriority,
        0,
        0,
        syscallArg(prio),
    ));
    if (sp < 0) {
        const err: c_int = @intCast(-sp);
        std.c._errno().* = if (err == @backingInt(linux.E.ACCES)) @backingInt(linux.E.PERM) else err;
        return -1;
    }
    return prio;
}

fn pauseLinux() callconv(.c) c_int {
    return errno(linux.pause());
}

fn readlinkLinux(path: [*:0]const c_char, buf: [*]u8, bufsiz: usize) callconv(.c) isize {
    return errnoSize(linux.readlink(@ptrCast(path), buf, bufsiz));
}

fn readlinkatLinux(fd: c_int, path: [*:0]const c_char, buf: [*]u8, bufsiz: usize) callconv(.c) isize {
    return errnoSize(linux.readlinkat(fd, @ptrCast(path), buf, bufsiz));
}

fn sleepLinux(seconds: c_uint) callconv(.c) c_uint {
    var tv = linux.timespec{ .sec = @intCast(seconds), .nsec = 0 };
    const rc: isize = @bitCast(linux.nanosleep(&tv, &tv));
    if (rc != 0) return @intCast(@max(tv.sec, 0));
    return 0;
}

fn tcgetpgrpLinux(fd: c_int) callconv(.c) linux.pid_t {
    var pgrp: linux.pid_t = undefined;
    const rc = errno(linux.tcgetpgrp(fd, &pgrp));
    if (rc < 0) return rc;
    return pgrp;
}

fn tcsetpgrpLinux(fd: c_int, pgrp: linux.pid_t) callconv(.c) c_int {
    return errno(linux.tcsetpgrp(fd, &pgrp));
}

fn truncateLinux(path: [*:0]const c_char, length: linux.off_t) callconv(.c) c_int {
    if (@sizeOf(linux.syscall_arg_t) < @sizeOf(u64)) {
        const length_u: u64 = @bitCast(length);
        const low: u32 = @truncate(length_u);
        const high: u32 = @truncate(length_u >> 32);
        const first: u32, const second: u32 = switch (builtin.cpu.arch.endian()) {
            .little => .{ low, high },
            .big => .{ high, low },
        };
        const sys: linux.SYS = if (@hasField(linux.SYS, "truncate64")) .truncate64 else .truncate;
        const require_aligned_register_pair = switch (builtin.cpu.arch) {
            .arm, .armeb, .thumb, .thumbeb, .csky, .hexagon, .xtensa => true,
            else => builtin.cpu.arch.isMIPS32() or builtin.cpu.arch.isPowerPC32(),
        };
        if (require_aligned_register_pair) {
            return errno(linux.syscall4(sys, @intFromPtr(path), 0, first, second));
        } else {
            return errno(linux.syscall3(sys, @intFromPtr(path), first, second));
        }
    } else {
        return errno(linux.syscall2(.truncate, @intFromPtr(path), @as(u64, @bitCast(length))));
    }
}

extern "c" fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]u8;

fn getloginLinux() callconv(.c) ?[*:0]u8 {
    return getenv("LOGNAME");
}

fn getlogin_rLinux(name: [*]u8, size: usize) callconv(.c) c_int {
    const logname = getloginLinux() orelse return @backingInt(linux.E.NXIO);
    const len = std.mem.len(logname);
    if (len >= size) return @backingInt(linux.E.RANGE);
    @memcpy(name[0 .. len + 1], logname[0 .. len + 1]);
    return 0;
}

const Stat = @import("stat.zig").MuStat;
const stat = @extern(*const fn (path: [*:0]const u8, buf: *Stat) callconv(.c) c_int, .{ .name = time64("stat", "__stat_time64") });
const fstat = @extern(*const fn (fd: c_int, buf: *Stat) callconv(.c) c_int, .{ .name = time64("fstat", "__fstat_time64") });

var ttyname_buf: [32]u8 = undefined;

fn ttynameLinux(fd: c_int) callconv(.c) ?[*:0]u8 {
    const result = ttyname_rLinux(fd, &ttyname_buf, ttyname_buf.len);
    if (result != 0) {
        std.c._errno().* = result;
        return null;
    }
    return @ptrCast(&ttyname_buf);
}

fn ttyname_rLinux(fd: c_int, name: [*]u8, size: usize) callconv(.c) c_int {
    if (isattyLinux(fd) == 0) return std.c._errno().*;

    var procname: ["/proc/self/fd/".len + 11]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&procname, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const l = readlinkLinux(@ptrCast(proc_path.ptr), name, size);

    if (l < 0) return std.c._errno().*;
    const ulen: usize = @intCast(l);
    if (ulen == size) return @backingInt(linux.E.RANGE);

    name[ulen] = 0;

    var st1: Stat = undefined;
    var st2: Stat = undefined;
    if (stat(@ptrCast(name), &st1) != 0 or fstat(fd, &st2) != 0) return std.c._errno().*;
    return if (st1.dev != st2.dev or st1.ino != st2.ino) @backingInt(linux.E.NODEV) else 0;
}

fn ualarmLinux(value: c_uint, interval: c_uint) callconv(.c) c_uint {
    const it = linux.itimerspec{
        .it_interval = .{ .sec = 0, .nsec = @intCast(interval) },
        .it_value = .{ .sec = 0, .nsec = @intCast(value) },
    };
    var old: linux.itimerspec = undefined;
    _ = linux.setitimer(0, &it, &old); // ITIMER_REAL = 0
    // nsec field holds microseconds at ABI level (kernel itimerval.usec)
    return @intCast(@as(u64, @intCast(old.it_value.sec)) * 1000000 + @as(u64, @intCast(old.it_value.nsec)));
}

fn usleepLinux(useconds: c_uint) callconv(.c) c_int {
    const tv = linux.timespec{
        .sec = @intCast(useconds / 1000000),
        .nsec = @intCast(@as(u64, useconds % 1000000) * 1000),
    };
    return errno(linux.nanosleep(&tv, null));
}
fn setuidLinux(uid: linux.uid_t) callconv(.c) c_int {
    return errno(linux.setuid(uid));
}

fn setgidLinux(gid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.setgid(gid));
}

fn seteuidLinux(euid: linux.uid_t) callconv(.c) c_int {
    return errno(linux.seteuid(euid));
}

fn setegidLinux(egid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.setegid(egid));
}

/// On Linux, each thread has its own IDs. This makes the syscall in all threads.
extern "c" fn __setxid(number: c_int, id: c_int, eid: c_int, sid: c_int) c_int;

fn setreuidLinux(ruid: linux.uid_t, euid: linux.uid_t) callconv(.c) c_int {
    return __setxid(@intCast(@backingInt(idSyscall("setreuid"))), @bitCast(ruid), @bitCast(euid), 0);
}

fn setregidLinux(rgid: linux.gid_t, egid: linux.gid_t) callconv(.c) c_int {
    return __setxid(@intCast(@backingInt(idSyscall("setregid"))), @bitCast(rgid), @bitCast(egid), 0);
}

fn setresuidLinux(ruid: linux.uid_t, euid: linux.uid_t, suid: linux.uid_t) callconv(.c) c_int {
    return errno(linux.setresuid(ruid, euid, suid));
}

fn setresgidLinux(rgid: linux.gid_t, egid: linux.gid_t, sgid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.setresgid(rgid, egid, sgid));
}

fn setsidLinux() callconv(.c) linux.pid_t {
    return errno(linux.setsid());
}
fn fexecveLinux(fd: c_int, argv: [*:null]const ?[*:0]c_char, envp: [*:null]const ?[*:0]c_char) callconv(.c) c_int {
    const r: isize = @bitCast(linux.execveat(fd, "", @ptrCast(argv), @ptrCast(envp), .{ .SYMLINK_NOFOLLOW = false, .EMPTY_PATH = true }));
    if (r != -@as(isize, @backingInt(linux.E.NOSYS))) {
        return errno(@bitCast(r));
    }
    // Fallback: construct /proc/self/fd/<fd> path and call execve.
    var buf: ["/proc/self/fd/".len + 11]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{@as(u32, @intCast(fd))}, 0) catch unreachable;
    _ = errno(linux.execve(proc_path.ptr, @ptrCast(argv), @ptrCast(envp)));
    if (std.c._errno().* == @backingInt(linux.E.NOENT)) {
        std.c._errno().* = @backingInt(linux.E.BADF);
    }
    return -1;
}

fn swab(noalias src_ptr: *const anyopaque, noalias dest_ptr: *anyopaque, n: isize) callconv(.c) void {
    var src: [*]const u8 = @ptrCast(src_ptr);
    var dest: [*]u8 = @ptrCast(dest_ptr);
    var i = n;

    while (i > 1) : (i -= 2) {
        dest[0] = src[1];
        dest[1] = src[0];
        dest += 2;
        src += 2;
    }
}

test swab {
    var a: [4]u8 = undefined;
    @memset(a[0..], '\x00');
    swab("abcd", &a, 4);
    try std.testing.expectEqualSlices(u8, "badc", &a);

    // Partial copy
    @memset(a[0..], '\x00');
    swab("abcd", &a, 2);
    try std.testing.expectEqualSlices(u8, "ba\x00\x00", &a);

    // n < 1
    @memset(a[0..], '\x00');
    swab("abcd", &a, 0);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\x00", &a);
    swab("abcd", &a, -1);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\x00", &a);

    // Odd n
    @memset(a[0..], '\x00');
    swab("abcd", &a, 1);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\x00", &a);
    swab("abcd", &a, 3);
    try std.testing.expectEqualSlices(u8, "ba\x00\x00", &a);
}

fn close(fd: std.c.fd_t) callconv(.c) c_int {
    const signed: isize = @bitCast(syscallCp(.close, .{syscallArg(fd)}));
    if (signed < 0) {
        @branchHint(.unlikely);
        if (-signed == @backingInt(linux.E.INTR)) return 0;
        std.c._errno().* = @intCast(-signed);
        return -1;
    }
    return 0;
}

fn posix_close(fd: std.c.fd_t, _: c_int) callconv(.c) c_int {
    return close(fd);
}

fn closeWasi(fd: std.c.fd_t) callconv(.c) c_int {
    if (socketOps(fd)) |ops| {
        const result = ops.close(fd);
        if (result == .SUCCESS) return 0;
        std.c._errno().* = @backingInt(result);
        return -1;
    }
    switch (std.os.wasi.fd_close(fd)) {
        .SUCCESS => {
            @import("wasi_sources.zig").countClosedDescriptor();
            return 0;
        },
        else => |e| {
            std.c._errno().* = @backingInt(e);
            return -1;
        },
    }
}

fn posixCloseWasi(fd: std.c.fd_t, _: c_int) callconv(.c) c_int {
    return closeWasi(fd);
}

fn failWasi(e: std.c.E) c_int {
    std.c._errno().* = @backingInt(e);
    return -1;
}

// WASI Preview 1, which this libc also uses on Preview 2, can't duplicate a descriptor. On Preview 3,
// `lib/std/os/wasi/p3.zig` keeps the offset of a file in its descriptor, so two of them can't share it.

fn dupWasi(_: c_int) callconv(.c) c_int {
    return failWasi(.OPNOTSUPP);
}

fn dup2Wasi(_: c_int, _: c_int) callconv(.c) c_int {
    return failWasi(.OPNOTSUPP);
}

fn dup3Wasi(_: c_int, _: c_int, flags: c_int) callconv(.c) c_int {
    // `O_CLOEXEC` is 0.
    return failWasi(if (flags != 0) .INVAL else .OPNOTSUPP);
}

fn pipeWasi(fds: *[2]c_int) callconv(.c) c_int {
    return pipe2Wasi(fds, 0);
}

fn pipe2Wasi(_: *[2]c_int, flags: c_int) callconv(.c) c_int {
    const O_NONBLOCK: c_int = 4;
    return failWasi(if (flags & ~O_NONBLOCK != 0) .INVAL else .OPNOTSUPP);
}
