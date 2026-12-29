const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.zig").symbol;
const has_64_bit_long = @import("../../c.zig").has_64_bit_long;
const errno = @import("../../c.zig").errno;
const syscallCp = @import("../../c.zig").syscallCp;
const syscallArg = @import("../../c.zig").syscallArg;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pollLinux, "poll");
        if (has_64_bit_long) {
            symbol(&ppollLinux, "ppoll");
            symbol(&pselectLinux, "pselect");
            symbol(&selectLinux, "select");
        }
    }
}

fn pollLinux(fds: [*]linux.pollfd, n: linux.nfds_t, timeout: c_int) callconv(.c) c_int {
    if (@hasField(linux.SYS, "poll"))
        return errno(syscallCp(.poll, .{ @intFromPtr(fds), n, syscallArg(timeout) }));

    const time: linux.timespec = .{ .sec = @divTrunc(timeout, 1000), .nsec = @rem(timeout, 1000) * 1000000 };
    const number: linux.SYS = if (has_64_bit_long) .ppoll else .ppoll_time64;
    return errno(syscallCp(number, .{ @intFromPtr(fds), n, if (timeout >= 0) @intFromPtr(&time) else 0, 0, linux.NSIG / 8 }));
}

fn ppollLinux(fds: [*]linux.pollfd, n: linux.nfds_t, timeout: ?*const linux.timespec, sigmask: ?*const linux.sigset_t) callconv(.c) c_int {
    // The kernel writes the remaining time to it.
    var copy: linux.timespec = undefined;
    if (timeout) |t| copy = t.*;
    return errno(syscallCp(.ppoll, .{
        @intFromPtr(fds),
        n,
        if (timeout != null) @intFromPtr(&copy) else 0,
        @intFromPtr(sigmask),
        linux.NSIG / 8,
    }));
}

fn pselectLinux(
    nfds: c_int,
    readfds: ?*anyopaque,
    writefds: ?*anyopaque,
    exceptfds: ?*anyopaque,
    timeout: ?*const linux.timespec,
    sigmask: ?*const linux.sigset_t,
) callconv(.c) c_int {
    const data = [2]linux.syscall_arg_t{ @intFromPtr(sigmask), linux.NSIG / 8 };
    // The kernel writes the remaining time to it.
    var copy: linux.timespec = undefined;
    if (timeout) |t| copy = t.*;
    return errno(syscallCp(.pselect6, .{
        syscallArg(nfds),
        @intFromPtr(readfds),
        @intFromPtr(writefds),
        @intFromPtr(exceptfds),
        if (timeout != null) @intFromPtr(&copy) else 0,
        @intFromPtr(&data),
    }));
}

fn selectLinux(
    nfds: c_int,
    readfds: ?*anyopaque,
    writefds: ?*anyopaque,
    exceptfds: ?*anyopaque,
    timeout: ?*linux.timeval,
) callconv(.c) c_int {
    const tv = timeout orelse return pselectLinux(nfds, readfds, writefds, exceptfds, null, null);
    if (tv.sec < 0 or tv.usec < 0) {
        std.c._errno().* = @backingInt(linux.E.INVAL);
        return -1;
    }
    const ts = linux.timespec{
        .sec = @intCast(tv.sec +| @divTrunc(tv.usec, 1000000)),
        .nsec = @intCast(@rem(tv.usec, 1000000) * 1000),
    };
    return pselectLinux(nfds, readfds, writefds, exceptfds, &ts, null);
}
