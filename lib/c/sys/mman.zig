const builtin = @import("builtin");

const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.zig").symbol;
const Hook = @import("../../c.zig").Hook;
const errno = @import("../../c.zig").errno;
const syscallArg = @import("../../c.zig").syscallArg;
const syscallCp = @import("../../c.zig").syscallCp;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&madviseLinux, "madvise");

        symbol(&mincoreLinux, "mincore");

        symbol(&mlockLinux, "mlock");
        symbol(&mlockallLinux, "mlockall");

        symbol(&mmapLinux, "mmap");

        symbol(&mprotectLinux, "mprotect");

        symbol(&msyncLinux, "msync");

        symbol(&munlockLinux, "munlock");
        symbol(&munlockallLinux, "munlockall");

        symbol(&munmapLinux, "munmap");
        symbol(&mprotectLinux, "__mprotect");
        symbol(&munmapLinux, "__munmap");
        symbol(&mmapLinux, "__mmap");

        symbol(&posix_madviseLinux, "posix_madvise");

        symbol(&shm_mapnameLinux, "__shm_mapname");
        symbol(&shm_openLinux, "shm_open");
        symbol(&shm_unlinkLinux, "shm_unlink");
    }
}

fn madviseLinux(addr: *anyopaque, len: usize, advice: c_int) callconv(.c) c_int {
    return errno(std.os.linux.madvise(@ptrCast(addr), len, @bitCast(advice)));
}

fn mincoreLinux(addr: *anyopaque, len: usize, vec: [*]u8) callconv(.c) c_int {
    return errno(std.os.linux.mincore(@ptrCast(addr), len, vec));
}

fn mlockLinux(addr: *const anyopaque, len: usize) callconv(.c) c_int {
    return errno(std.os.linux.mlock(@ptrCast(addr), len));
}

fn mlockallLinux(flags: c_int) callconv(.c) c_int {
    return errno(std.os.linux.mlockall(@bitCast(flags)));
}

fn mprotectLinux(addr: *anyopaque, len: usize, prot: c_int) callconv(.c) c_int {
    const page_size = std.heap.pageSize();
    const start = std.mem.alignBackward(usize, @intFromPtr(addr), page_size);
    const aligned_len = std.mem.alignForward(usize, len, page_size);
    return errno(std.os.linux.mprotect(@ptrFromInt(start), aligned_len, @bitCast(prot)));
}

fn msyncLinux(addr: *anyopaque, len: usize, flags: c_int) callconv(.c) c_int {
    return errno(syscallCp(.msync, .{ @intFromPtr(addr), len, syscallArg(flags) }));
}

fn munlockLinux(addr: *const anyopaque, len: usize) callconv(.c) c_int {
    return errno(std.os.linux.munlock(@ptrCast(addr), len));
}

fn munlockallLinux() callconv(.c) c_int {
    return errno(std.os.linux.munlockall());
}

/// For `__vm_wait`, if there can be other threads. It waits for those that are just unlocking a mutex or leaving a
/// barrier that processes can share. They, or the kernel if the process ends now, can still change that memory.
/// So nothing else must be at this address yet.
pub var wait_hook: Hook(fn () callconv(.c) void) = .{};

fn munmapLinux(addr: *anyopaque, len: usize) callconv(.c) c_int {
    if (wait_hook.get()) |wait| wait();
    return errno(std.os.linux.munmap(@ptrCast(addr), len));
}

fn posix_madviseLinux(addr: *anyopaque, len: usize, advice: c_int) callconv(.c) c_int {
    if (advice == std.os.linux.MADV.DONTNEED) return 0;
    return @intCast(-@as(isize, @bitCast(std.os.linux.madvise(@ptrCast(addr), len, @bitCast(advice)))));
}

fn shm_mapnameLinux(name: [*:0]const u8, buf: [*]u8) callconv(.c) ?[*:0]u8 {
    var ptr = name;
    while (ptr[0] == '/') ptr += 1;
    if (ptr[0] == 0) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return null;
    }
    var len: usize = 0;
    while (ptr[len] != 0) : (len += 1) {
        if (ptr[len] == '/') {
            std.c._errno().* = @backingInt(linux.E.INVAL);
            return null;
        }
    }
    if (len <= 2 and ptr[0] == '.' and (len == 1 or ptr[1] == '.')) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return null;
    }
    if (len > 255) {
        std.c._errno().* = @backingInt(linux.E.NAMETOOLONG);
        return null;
    }
    @memcpy(buf[0..9], "/dev/shm/");
    @memcpy(buf[9..][0 .. len + 1], ptr[0 .. len + 1]);
    return @ptrCast(buf);
}

fn shm_openLinux(name: [*:0]const u8, flag: c_int, mode: linux.mode_t) callconv(.c) c_int {
    var buf: [255 + 10]u8 = undefined;
    const path = shm_mapnameLinux(name, &buf) orelse return -1;

    // Open with O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    var extra_flags: linux.O = .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true };
    if (@hasField(linux.O, "LARGEFILE")) extra_flags.LARGEFILE = true;
    const combined: linux.O = @bitCast(@as(u32, @bitCast(extra_flags)) | @as(u32, @bitCast(flag)));
    const fd = errno(linux.open(path, combined, mode));
    // Kernels before 2.6.23 ignore `CLOEXEC`.
    if (fd >= 0) _ = linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC);
    return fd;
}

fn shm_unlinkLinux(name: [*:0]const u8) callconv(.c) c_int {
    var buf: [255 + 10]u8 = undefined;
    const path = shm_mapnameLinux(name, &buf) orelse return -1;

    return errno(linux.unlink(path));
}

const MAP_FAILED: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));

fn mmapLinux(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) callconv(.c) ?*anyopaque {
    // Reject offsets that `mmap2` would round or cut off
    const unit = 4096;
    const max_units = std.math.maxInt(linux.syscall_arg_t);
    if (off & (unit - 1) != 0 or @as(u64, @bitCast(off)) / unit > max_units) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return MAP_FAILED;
    }
    // Reject mappings that would overflow ptrdiff_t
    if (len >= @as(usize, @intCast(std.math.maxInt(isize)))) {
        std.c._errno().* = @backingInt(linux.E.NOMEM);
        return MAP_FAILED;
    }
    const map: linux.MAP = @bitCast(@as(u32, @bitCast(flags)));
    if (map.FIXED) if (wait_hook.get()) |wait| wait();
    const ret = linux.mmap(@ptrCast(addr), len, @bitCast(@as(u32, @bitCast(prot))), map, fd, off);
    const signed: isize = @bitCast(ret);
    if (signed < 0 and signed >= -4095) {
        @branchHint(.unlikely);
        var e: c_int = @intCast(-signed);
        // Fixup incorrect EPERM from kernel for anonymous mappings
        if (e == @backingInt(linux.E.PERM) and addr == null and map.ANONYMOUS and !map.FIXED) e = @backingInt(linux.E.NOMEM);
        std.c._errno().* = e;
        return MAP_FAILED;
    }
    return @ptrFromInt(ret);
}
