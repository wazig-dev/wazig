const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../c.zig").symbol;
const has_64_bit_long = @import("../c.zig").has_64_bit_long;
const errno = @import("../c.zig").errno;
const SI_LOAD_SHIFT = 16;
const UL_SETFSIZE = 2;
const FTW_PHYS = 1;
extern "c" fn nftw(
    path: [*:0]const u8,
    func: *const anyopaque,
    fd_limit: c_int,
    flags: c_int,
) c_int;
const VaList = std.builtin.VaList;
const CVaList = switch (builtin.cpu.arch) {
    .x86_64 => switch (builtin.os.tag) {
        .uefi, .windows => VaList,
        else => *VaList,
    },
    .hexagon, .powerpc, .powerpcle, .s390x => *VaList,
    else => VaList,
};

inline fn passVaList(ap: *VaList) CVaList {
    return if (CVaList == *VaList) ap else ap.*;
}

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
extern "c" var stderr: *anyopaque;
extern "c" var __progname: [*:0]const u8;
extern "c" fn fprintf(stream: *anyopaque, fmt: [*:0]const u8, ...) c_int;
extern "c" fn vfprintf(stream: *anyopaque, fmt: [*:0]const u8, ap: CVaList) c_int;
extern "c" fn fputs(s: [*:0]const u8, stream: *anyopaque) c_int;
extern "c" fn putc(c: c_int, stream: *anyopaque) c_int;
extern "c" fn perror(s: ?[*:0]const u8) void;
extern "c" fn exit(status: c_int) noreturn;
const FILE = anyopaque;
const in_addr_t = u32;
const in_addr = extern struct {
    s_addr: in_addr_t,
};
const timeval = extern struct { tv_sec: isize, tv_usec: isize };
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fclose(stream: *FILE) c_int;
extern "c" fn fmemopen(buf: *const anyopaque, size: usize, mode: [*:0]const u8) ?*FILE;
extern "c" fn getline(lineptr: *?[*:0]u8, n: *usize, stream: *FILE) isize;
const defshells = "/bin/sh\n/bin/csh\n";
var us_line: ?[*:0]u8 = null;
var us_linesize: usize = 0;
var us_f: ?*FILE = null;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn tcgetattr(fd: c_int, termios_p: *anyopaque) c_int;
extern "c" fn tcsetattr(fd: c_int, action: c_int, termios_p: *const anyopaque) c_int;
extern "c" fn tcdrain(fd: c_int) c_int;
extern "c" fn dprintf(fd: c_int, fmt: [*:0]const u8, ...) c_int;
const TCSAFLUSH = 2;
// termios struct is large and arch-specific; use an opaque buffer
const TERMIOS_SIZE = 60; // sizeof(struct termios) on Linux

var password: [128]u8 = undefined;
const L_cuserid = 20;
const passwd = extern struct {
    pw_name: ?[*:0]const u8,
    pw_passwd: ?[*:0]const u8,
    pw_uid: c_uint,
    pw_gid: c_uint,
    pw_gecos: ?[*:0]const u8,
    pw_dir: ?[*:0]const u8,
    pw_shell: ?[*:0]const u8,
};
extern "c" fn getpwuid_r(uid: c_uint, pwd: *passwd, buf: [*]u8, buflen: usize, result: *?*passwd) c_int;
extern "c" fn geteuid() c_uint;
extern "c" fn strnlen(s: [*]const u8, maxlen: usize) usize;
extern "c" fn memcpy(dst: *anyopaque, src: *const anyopaque, n: usize) *anyopaque;
var usridbuf: [L_cuserid]u8 = undefined;

comptime {
    if (builtin.target.isMuslLibC()) {
        if (has_64_bit_long) {
            symbol(&futimesLinux, "futimes");
            symbol(&lutimesLinux, "lutimes");
        }
        symbol(&getpagesize, "getpagesize");
        symbol(&getdtablesizeLinux, "getdtablesize");
        symbol(&euidaccessLinux, "euidaccess");
        symbol(&euidaccessLinux, "eaccess");
        symbol(&endutxent, "endutxent");
        symbol(&endutxent, "endutent");
        symbol(&setutxent, "setutxent");
        symbol(&setutxent, "setutent");
        symbol(&getutxent, "getutxent");
        symbol(&getutxent, "getutent");
        symbol(&getutxid, "getutxid");
        symbol(&getutxid, "getutid");
        symbol(&getutxline, "getutxline");
        symbol(&getutxline, "getutline");
        symbol(&pututxline, "pututxline");
        symbol(&pututxline, "pututline");
        symbol(&updwtmpx, "updwtmpx");
        symbol(&updwtmpx, "updwtmp");
        symbol(&utmpxname, "utmpname");
        symbol(&utmpxname, "utmpxname");
        symbol(&getloadavgLinux, "getloadavg");
        symbol(&daemonLinux, "daemon");
        symbol(&ulimitLinux, "ulimit");
    }
    if (builtin.target.isWasiLibC()) {
        symbol(&getpagesize, "getpagesize");
    }
    if (builtin.target.isMuslLibC() and builtin.link_libc) {
        symbol(&ftw, "ftw");
        symbol(&vwarn, "vwarn");
        symbol(&vwarnx, "vwarnx");
        symbol(&verr, "verr");
        symbol(&verrx, "verrx");
        symbol(&warn_fn, "warn");
        symbol(&warnx_fn, "warnx");
        symbol(&err_fn, "err");
        symbol(&errx_fn, "errx");
        symbol(&endusershell, "endusershell");
        symbol(&setusershell, "setusershell");
        symbol(&getusershell, "getusershell");
        symbol(&getpass, "getpass");
        symbol(&cuserid, "cuserid");
    }
}

fn networkEndian(comptime T: type, n: T) T {
    return switch (builtin.target.cpu.arch.endian()) {
        .little => @byteSwap(n),
        .big => n,
    };
}

fn ntohl_impl(n: u32) u32 {
    return networkEndian(u32, n);
}

fn asciiIsDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn inet_addr_impl(p: [*:0]const u8) callconv(.c) in_addr_t {
    var a: in_addr = undefined;
    if (inet_aton_impl(p, &a) == 0) return std.math.maxInt(in_addr_t);
    return a.s_addr;
}

fn parseLegacyNumber(s: [*:0]const u8, z: *[*:0]const u8) c_ulong {
    var p = s;
    var base: c_ulong = 10;
    if (p[0] == '0') {
        base = 8;
        if ((p[1] == 'x' or p[1] == 'X') and std.ascii.isHex(p[2])) {
            base = 16;
            p += 2;
        }
    }

    var n: c_ulong = 0;
    while (true) : (p += 1) {
        const digit: c_ulong = switch (p[0]) {
            '0'...'9' => p[0] - '0',
            'a'...'f' => p[0] - 'a' + 10,
            'A'...'F' => p[0] - 'A' + 10,
            else => break,
        };
        if (digit >= base) break;
        n = std.math.mul(c_ulong, n, base) catch std.math.maxInt(c_ulong);
        n = std.math.add(c_ulong, n, digit) catch std.math.maxInt(c_ulong);
    }
    z.* = p;
    return n;
}

fn inet_aton_impl(s0: [*:0]const u8, dest: *in_addr) callconv(.c) c_int {
    var s: [*:0]const u8 = s0;
    const d: *[4]u8 = @ptrCast(dest);
    var a = [4]c_ulong{ 0, 0, 0, 0 };
    var i: usize = 0;

    while (i < 4) : (i += 1) {
        var z: [*:0]const u8 = undefined;
        a[i] = parseLegacyNumber(s, &z);
        if (z == s or (z[0] != 0 and z[0] != '.') or !asciiIsDigit(s[0])) return 0;
        if (z[0] == 0) break;
        s = z + 1;
    }
    if (i == 4) return 0;

    switch (i) {
        0 => {
            a[1] = a[0] & 0xffffff;
            a[0] >>= 24;
            a[2] = a[1] & 0xffff;
            a[1] >>= 16;
            a[3] = a[2] & 0xff;
            a[2] >>= 8;
        },
        1 => {
            a[2] = a[1] & 0xffff;
            a[1] >>= 16;
            a[3] = a[2] & 0xff;
            a[2] >>= 8;
        },
        2 => {
            a[3] = a[2] & 0xff;
            a[2] >>= 8;
        },
        else => {},
    }

    i = 0;
    while (i < 4) : (i += 1) {
        if (a[i] > 255) return 0;
        d[i] = @intCast(a[i]);
    }
    return 1;
}

fn inet_network_impl(p: [*:0]const u8) callconv(.c) in_addr_t {
    return ntohl_impl(inet_addr_impl(p));
}

fn inet_makeaddr_impl(n: in_addr_t, host: in_addr_t) callconv(.c) in_addr {
    var h = host;
    if (n < 256) {
        h |= n << 24;
    } else if (n < 65536) {
        h |= n << 16;
    } else {
        h |= n << 8;
    }
    return .{ .s_addr = h };
}

fn inet_lnaof_impl(in: in_addr) callconv(.c) in_addr_t {
    const h = in.s_addr;
    if (h >> 24 < 128) return h & 0xffffff;
    if (h >> 24 < 192) return h & 0xffff;
    return h & 0xff;
}

fn inet_netof_impl(in: in_addr) callconv(.c) in_addr_t {
    const h = in.s_addr;
    if (h >> 24 < 128) return h >> 24;
    if (h >> 24 < 192) return h >> 16;
    return h >> 8;
}

var inet_ntoa_buf: [16]u8 = undefined;

fn inetNtoaArg(raw: in_addr_t) in_addr_t {
    if (comptime builtin.cpu.arch == .aarch64_be) {
        const x0 = asm volatile ("mov %[ret], x0"
            : [ret] "=r" (-> usize),
        );
        return @truncate(x0 >> 32);
    }
    return raw;
}

fn inet_ntoa_impl(raw: in_addr_t) callconv(.c) [*]u8 {
    const in = inetNtoaArg(raw);
    const bytes: [4]u8 = switch (builtin.cpu.arch.endian()) {
        .little => .{
            @as(u8, @truncate(in)),
            @as(u8, @truncate(in >> 8)),
            @as(u8, @truncate(in >> 16)),
            @as(u8, @truncate(in >> 24)),
        },
        .big => .{
            @as(u8, @truncate(in >> 24)),
            @as(u8, @truncate(in >> 16)),
            @as(u8, @truncate(in >> 8)),
            @as(u8, @truncate(in)),
        },
    };
    var len: usize = 0;
    inetNtopWriteUnsigned(&inet_ntoa_buf, &len, 10, bytes[0]);
    inetNtopWriteByte(&inet_ntoa_buf, &len, '.');
    inetNtopWriteUnsigned(&inet_ntoa_buf, &len, 10, bytes[1]);
    inetNtopWriteByte(&inet_ntoa_buf, &len, '.');
    inetNtopWriteUnsigned(&inet_ntoa_buf, &len, 10, bytes[2]);
    inetNtopWriteByte(&inet_ntoa_buf, &len, '.');
    inetNtopWriteUnsigned(&inet_ntoa_buf, &len, 10, bytes[3]);
    inet_ntoa_buf[len] = 0;
    return &inet_ntoa_buf;
}

fn inetNtopWriteByte(dst: [*]u8, pos: *usize, byte: u8) void {
    dst[pos.*] = byte;
    pos.* += 1;
}

fn inetNtopWriteUnsigned(dst: [*]u8, pos: *usize, comptime base: u8, n0: u32) void {
    var buf: [10]u8 = undefined;
    var n = n0;
    var len: usize = 0;
    while (true) {
        const digit: u8 = @intCast(n % base);
        buf[len] = if (digit < 10) '0' + digit else 'a' + digit - 10;
        len += 1;
        n /= base;
        if (n == 0) break;
    }
    while (len > 0) {
        len -= 1;
        inetNtopWriteByte(dst, pos, buf[len]);
    }
}

extern "c" fn utimensat(fd: c_int, path: ?[*:0]const u8, times: ?*const [2]linux.timespec, flags: c_int) c_int;
extern "c" fn faccessat(fd: c_int, path: [*:0]const u8, amode: c_int, flags: c_int) c_int;
extern "c" fn getrlimit(resource: c_int, limit: *linux.rlimit) c_int;
extern "c" fn setrlimit(resource: c_int, limit: *const linux.rlimit) c_int;

fn futimesLinux(fd: c_int, tv: ?*const [2]timeval) callconv(.c) c_int {
    if (tv) |t| {
        const times = [2]linux.timespec{
            .{ .sec = t[0].tv_sec, .nsec = t[0].tv_usec * 1000 },
            .{ .sec = t[1].tv_sec, .nsec = t[1].tv_usec * 1000 },
        };
        return utimensat(fd, null, &times, 0);
    }
    return utimensat(fd, null, null, 0);
}

fn lutimesLinux(path: [*:0]const u8, tv: ?*const [2]timeval) callconv(.c) c_int {
    if (tv) |t| {
        const times = [2]linux.timespec{
            .{ .sec = t[0].tv_sec, .nsec = t[0].tv_usec * 1000 },
            .{ .sec = t[1].tv_sec, .nsec = t[1].tv_usec * 1000 },
        };
        return utimensat(linux.AT.FDCWD, path, &times, linux.AT.SYMLINK_NOFOLLOW);
    }
    return utimensat(linux.AT.FDCWD, path, null, linux.AT.SYMLINK_NOFOLLOW);
}

fn getpagesize() callconv(.c) c_int {
    return @intCast(@import("conf.zig").pageSize());
}

fn getdtablesizeLinux() callconv(.c) c_int {
    var rl: linux.rlimit = undefined;
    _ = getrlimit(@backingInt(linux.rlimit_resource.NOFILE), &rl);
    return if (rl.cur < std.math.maxInt(c_int)) @intCast(rl.cur) else std.math.maxInt(c_int);
}

fn isastreamLinux(fd: c_int) callconv(.c) c_int {
    const F_GETFD = 1;
    const rc: isize = @bitCast(linux.fcntl(fd, F_GETFD, 0));
    return if (rc < 0) -1 else 0;
}

fn euidaccessLinux(path: [*:0]const u8, amode: c_int) callconv(.c) c_int {
    const AT_EACCESS = 0x200;
    return faccessat(linux.AT.FDCWD, path, amode, AT_EACCESS);
}

fn endutxent() callconv(.c) void {}

fn setutxent() callconv(.c) void {}

fn getutxent() callconv(.c) ?*anyopaque {
    return null;
}

fn getutxid(_: ?*const anyopaque) callconv(.c) ?*anyopaque {
    return null;
}

fn getutxline(_: ?*const anyopaque) callconv(.c) ?*anyopaque {
    return null;
}

fn pututxline(_: ?*const anyopaque) callconv(.c) ?*anyopaque {
    return null;
}

fn updwtmpx(_: ?[*:0]const u8, _: ?*const anyopaque) callconv(.c) void {}

fn utmpxname(_: ?[*:0]const u8) callconv(.c) c_int {
    std.c._errno().* = @backingInt(linux.E.OPNOTSUPP);
    return -1;
}

fn getloadavgLinux(a: [*]f64, n: c_int) callconv(.c) c_int {
    if (n <= 0) return if (n != 0) -1 else 0;
    var si: linux.Sysinfo = undefined;
    _ = linux.sysinfo(&si);
    const count: usize = if (n > 3) 3 else @intCast(n);
    for (0..count) |i| {
        a[i] = @as(f64, @floatFromInt(si.loads[i])) / @as(f64, @floatFromInt(@as(u64, 1) << SI_LOAD_SHIFT));
    }
    return @intCast(count);
}

fn daemonLinux(nochdir: c_int, noclose: c_int) callconv(.c) c_int {
    if (nochdir == 0) {
        if (errno(linux.chdir("/")) < 0) return -1;
    }

    if (noclose == 0) {
        const rc: isize = @bitCast(linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0));
        if (rc < 0) {
            @branchHint(.unlikely);
            std.c._errno().* = @intCast(-rc);
            return -1;
        }
        const fd: i32 = @intCast(rc);
        var failed = false;
        if (@as(isize, @bitCast(linux.dup2(fd, 0))) < 0) failed = true;
        if (@as(isize, @bitCast(linux.dup2(fd, 1))) < 0) failed = true;
        if (@as(isize, @bitCast(linux.dup2(fd, 2))) < 0) failed = true;
        if (fd > 2) _ = linux.close(fd);
        if (failed) return -1;
    }

    // First fork.
    const f1: isize = @bitCast(linux.fork());
    if (f1 < 0) return -1;
    if (f1 > 0) linux.exit_group(0);

    if (@as(isize, @bitCast(linux.setsid())) < 0) return -1;

    // Second fork.
    const f2: isize = @bitCast(linux.fork());
    if (f2 < 0) return -1;
    if (f2 > 0) linux.exit_group(0);

    return 0;
}

fn ulimitLinux(cmd: c_int, ...) callconv(.c) c_long {
    var rl: linux.rlimit = undefined;
    _ = getrlimit(@backingInt(linux.rlimit_resource.FSIZE), &rl);
    if (cmd == UL_SETFSIZE) {
        var ap = @cVaStart();
        const val = cVaArg(&ap, c_long);
        @cVaEnd(&ap);
        rl.cur = @as(u64, 512) * @as(u64, @intCast(val));
        if (setrlimit(@backingInt(linux.rlimit_resource.FSIZE), &rl) < 0) return -1;
    }
    return if (rl.cur / 512 > std.math.maxInt(c_long)) std.math.maxInt(c_long) else @intCast(rl.cur / 512);
}

fn ftw(
    path: [*:0]const u8,
    func: *const anyopaque,
    fd_limit: c_int,
) callconv(.c) c_int {
    return nftw(path, func, fd_limit, FTW_PHYS);
}

fn vwarn(fmt: ?[*:0]const u8, ap: CVaList) callconv(.c) void {
    _ = fprintf(stderr, "%s: ", __progname);
    if (fmt) |f| {
        _ = vfprintf(stderr, f, ap);
        _ = fputs(": ", stderr);
    }
    perror(null);
}

fn vwarnx(fmt: ?[*:0]const u8, ap: CVaList) callconv(.c) void {
    _ = fprintf(stderr, "%s: ", __progname);
    if (fmt) |f| _ = vfprintf(stderr, f, ap);
    _ = putc('\n', stderr);
}

fn verr(status: c_int, fmt: ?[*:0]const u8, ap: CVaList) callconv(.c) noreturn {
    vwarn(fmt, ap);
    exit(status);
}

fn verrx(status: c_int, fmt: ?[*:0]const u8, ap: CVaList) callconv(.c) noreturn {
    vwarnx(fmt, ap);
    exit(status);
}

fn warn_fn(fmt: ?[*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    vwarn(fmt, passVaList(&ap));
}

fn warnx_fn(fmt: ?[*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    vwarnx(fmt, passVaList(&ap));
}

fn err_fn(status: c_int, fmt: ?[*:0]const u8, ...) callconv(.c) noreturn {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    verr(status, fmt, passVaList(&ap));
}

fn errx_fn(status: c_int, fmt: ?[*:0]const u8, ...) callconv(.c) noreturn {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    verrx(status, fmt, passVaList(&ap));
}

fn endusershell() callconv(.c) void {
    if (us_f) |stream| {
        _ = fclose(stream);
        us_f = null;
    }
}

fn setusershell() callconv(.c) void {
    if (us_f == null) us_f = fopen("/etc/shells", "rbe");
    if (us_f == null) us_f = fmemopen(@ptrCast(@constCast(defshells)), defshells.len, "rb");
}

fn getusershell() callconv(.c) ?[*:0]u8 {
    if (us_f == null) setusershell();
    const stream = us_f orelse return null;
    const l = getline(&us_line, &us_linesize, stream);
    if (l <= 0) return null;
    const line = us_line orelse return null;
    if (line[@intCast(l - 1)] == '\n') line[@intCast(l - 1)] = 0;
    return line;
}

fn getpass(prompt: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const fd = open("/dev/tty", @as(c_int, @bitCast(flags)));
    if (fd < 0) return null;

    var saved: [TERMIOS_SIZE]u8 = undefined;
    var current: [TERMIOS_SIZE]u8 align(@alignOf(linux.tcflag_t)) = undefined;
    _ = tcgetattr(fd, &current);
    saved = current;

    const termios: *linux.termios = @ptrCast(&current);
    termios.lflag.ECHO = false;
    termios.lflag.ISIG = false;
    termios.lflag.ICANON = true;
    termios.iflag.INLCR = false;
    termios.iflag.IGNCR = false;
    termios.iflag.ICRNL = true;

    _ = tcsetattr(fd, TCSAFLUSH, &current);
    _ = tcdrain(fd);

    _ = dprintf(fd, "%s", prompt);

    const l = read(fd, &password, password.len);

    if (l >= 0) {
        var end: usize = @intCast(l);
        if ((end > 0 and password[end - 1] == '\n') or end == password.len) end -= 1;
        password[end] = 0;
    }

    _ = tcsetattr(fd, TCSAFLUSH, &saved);
    _ = dprintf(fd, "\n");
    _ = close(fd);

    return if (l < 0) null else @ptrCast(&password);
}

fn cuserid(buf: ?[*]u8) callconv(.c) ?[*:0]u8 {
    if (buf) |b| b[0] = 0;

    var pw: passwd = undefined;
    var ppw: ?*passwd = null;
    var pwb: [256 * @sizeOf(c_long)]u8 = undefined;
    _ = getpwuid_r(geteuid(), &pw, &pwb, pwb.len, &ppw);
    if (ppw == null) return if (buf) |b| @ptrCast(b) else null;

    const name = pw.pw_name orelse return if (buf) |b| @ptrCast(b) else null;
    const len = strnlen(name, L_cuserid);
    if (len == L_cuserid) return if (buf) |b| @ptrCast(b) else null;

    const dest: [*]u8 = buf orelse &usridbuf;
    _ = memcpy(dest, name, len + 1);
    return @ptrCast(dest);
}
