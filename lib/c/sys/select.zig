const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.zig").symbol;
const has_64_bit_long = @import("../../c.zig").has_64_bit_long;
const errno = @import("../../c.zig").errno;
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
    return errno(linux.poll(fds, n, timeout));
}

fn ppollLinux(fds: [*]linux.pollfd, n: linux.nfds_t, timeout: ?*const linux.timespec, sigmask: ?*const linux.sigset_t) callconv(.c) c_int {
    // The kernel writes the remaining time to it.
    var copy: linux.timespec = undefined;
    if (timeout) |t| copy = t.*;
    return errno(linux.ppoll(fds, n, if (timeout != null) &copy else null, sigmask));
}

fn pselectLinux(
    nfds: c_int,
    readfds: ?*anyopaque,
    writefds: ?*anyopaque,
    exceptfds: ?*anyopaque,
    timeout: ?*const linux.timespec,
    sigmask: ?*const linux.sigset_t,
) callconv(.c) c_int {
    const sys = if (@hasField(linux.SYS, "pselect6")) linux.SYS.pselect6 else linux.SYS.pselect6_time64;
    const data = [2]linux.syscall_arg_t{ @intFromPtr(sigmask), linux.NSIG / 8 };
    // The kernel writes the remaining time to it.
    var copy: linux.timespec = undefined;
    if (timeout) |t| copy = t.*;
    return errno(linux.syscall6(
        sys,
        syscallArg(nfds),
        @intFromPtr(readfds),
        @intFromPtr(writefds),
        @intFromPtr(exceptfds),
        if (timeout != null) @intFromPtr(&copy) else 0,
        @intFromPtr(&data),
    ));
}

fn selectLinux(
    nfds: c_int,
    readfds: ?*anyopaque,
    writefds: ?*anyopaque,
    exceptfds: ?*anyopaque,
    timeout: ?*linux.timeval,
) callconv(.c) c_int {
    if (timeout) |tv| {
        if (tv.sec < 0 or tv.usec < 0) {
            std.c._errno().* = @backingInt(linux.E.INVAL);
            return -1;
        }
        const ts = linux.timespec{
            .sec = @intCast(tv.sec + @divTrunc(tv.usec, 1000000)),
            .nsec = @intCast(@rem(tv.usec, 1000000) * 1000),
        };
        const sys = if (@hasField(linux.SYS, "pselect6")) linux.SYS.pselect6 else linux.SYS.pselect6_time64;
        const data = [2]linux.syscall_arg_t{ 0, linux.NSIG / 8 };
        return errno(linux.syscall6(
            sys,
            syscallArg(nfds),
            @intFromPtr(readfds),
            @intFromPtr(writefds),
            @intFromPtr(exceptfds),
            @intFromPtr(&ts),
            @intFromPtr(&data),
        ));
    } else {
        const sys = if (@hasField(linux.SYS, "pselect6")) linux.SYS.pselect6 else linux.SYS.pselect6_time64;
        const data = [2]linux.syscall_arg_t{ 0, linux.NSIG / 8 };
        return errno(linux.syscall6(
            sys,
            syscallArg(nfds),
            @intFromPtr(readfds),
            @intFromPtr(writefds),
            @intFromPtr(exceptfds),
            0,
            @intFromPtr(&data),
        ));
    }
}
