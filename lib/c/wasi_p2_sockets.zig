const std = @import("std");
const wasi = std.os.wasi;
const p2 = wasi.p2;

const FIONREAD: c_int = 1;
const FIONBIO: c_int = 2;
const POLLRDNORM: i16 = 0x1;
const POLLWRNORM: i16 = 0x2;
const POLLERR: i16 = 0x1000;
const POLLHUP: i16 = 0x2000;
const POLLNVAL: i16 = 0x4000;
const c_malloc = @extern(*const fn (usize) callconv(.c) ?[*]align(@alignOf(usize)) u8, .{ .name = "malloc" });
const c_free = @extern(*const fn (?*anyopaque) callconv(.c) void, .{ .name = "free" });
extern "wasi:sockets/network@0.2.6" fn @"network-error-code"(err: i32, ret_area: *anyopaque) void;
pub var installed: ?*const p2.SocketOps = null;
var ops_storage: p2.SocketOps = undefined;

pub fn install() void {
    if (installed != null) return;
    ops_storage = .{
        .is_socket = &isSocket,
        .close = &close,
        .read = &read,
        .write = &write,
        .fdstat_get = &fdstatGet,
        .fdstat_set_flags = &fdstatSetFlags,
        .filestat_get = &filestatGet,
        .poll = &pollMixed,
        .ioctl = &ioctl,
    };
    installed = &ops_storage;
}

pub fn configure(fd: wasi.fd_t) void {
    _ = p2.setSocketNetworkError(fd, &networkError);
}

fn networkError(handle: i32, fallback: wasi.errno_t) callconv(.c) wasi.errno_t {
    var ret: [2]u8 = @splat(0);
    @"network-error-code"(handle, &ret);
    p2.@"[resource-drop]error"(handle);
    if (ret[0] == 0) return fallback;
    const mapped = p2.socketErrorToErrno(ret[1]);
    return if (mapped == .OPNOTSUPP and fallback == .CONNRESET) fallback else mapped;
}

fn isSocket(fd: wasi.fd_t) callconv(.c) bool {
    return p2.isSocketFd(fd);
}

fn close(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    return p2.socketClose(fd);
}

fn read(fd: wasi.fd_t, iovs: [*]const wasi.iovec_t, iovs_len: usize, nread: *usize) callconv(.c) wasi.errno_t {
    return p2.fd_read(fd, iovs, iovs_len, nread);
}

fn write(fd: wasi.fd_t, iovs: [*]const wasi.ciovec_t, iovs_len: usize, nwritten: *usize) callconv(.c) wasi.errno_t {
    return p2.fd_write(fd, iovs, iovs_len, nwritten);
}

fn fdstatGet(fd: wasi.fd_t, stat: *wasi.fdstat_t) callconv(.c) wasi.errno_t {
    return p2.fd_fdstat_get(fd, stat);
}

fn fdstatSetFlags(fd: wasi.fd_t, flags: wasi.fdflags_t) callconv(.c) wasi.errno_t {
    return p2.fd_fdstat_set_flags(fd, flags);
}

fn filestatGet(fd: wasi.fd_t, stat: *wasi.filestat_t) callconv(.c) wasi.errno_t {
    return p2.fd_filestat_get(fd, stat);
}

fn pollSockets(fds: ?[*]p2.SocketPollFd, nfds: usize, timeout: c_int) c_int {
    const max_subs = 2 * nfds + 1;
    const subs = std.heap.wasm_allocator.alloc(wasi.subscription_t, max_subs) catch return fail(.NOMEM);
    defer std.heap.wasm_allocator.free(subs);
    var nsubs: usize = 0;

    if (fds) |poll_fds| {
        for (poll_fds[0..nfds]) |*pollfd| {
            pollfd.revents = 0;
            if (pollfd.fd < 0) continue;
            if (pollfd.events & POLLRDNORM != 0) {
                subs[nsubs] = std.mem.zeroes(wasi.subscription_t);
                subs[nsubs].userdata = @intFromPtr(pollfd);
                subs[nsubs].u.tag = .FD_READ;
                subs[nsubs].u.u.fd_read.fd = pollfd.fd;
                nsubs += 1;
            }
            if (pollfd.events & POLLWRNORM != 0) {
                subs[nsubs] = std.mem.zeroes(wasi.subscription_t);
                subs[nsubs].userdata = @intFromPtr(pollfd);
                subs[nsubs].u.tag = .FD_WRITE;
                subs[nsubs].u.u.fd_write.fd = pollfd.fd;
                nsubs += 1;
            }
            if (pollfd.events & (POLLRDNORM | POLLWRNORM) == 0) {
                const status = p2.fdPollErrorStatus(pollfd.fd);
                if (!status.valid) pollfd.revents |= POLLNVAL;
                if (status.has_err) pollfd.revents |= POLLERR;
                if (status.has_hup) pollfd.revents |= POLLHUP;
            }
        }
    }

    var effective_timeout = timeout;
    if (fds) |poll_fds| for (poll_fds[0..nfds]) |pollfd| {
        if (pollfd.revents != 0) {
            effective_timeout = 0;
            break;
        }
    };
    if (effective_timeout >= 0) {
        subs[nsubs] = std.mem.zeroes(wasi.subscription_t);
        subs[nsubs].u.tag = .CLOCK;
        subs[nsubs].u.u.clock.id = .MONOTONIC;
        subs[nsubs].u.u.clock.timeout = @as(u64, @intCast(effective_timeout)) * 1_000_000;
        nsubs += 1;
    }
    if (nsubs == 0) return fail(.INVAL);

    const events = std.heap.wasm_allocator.alloc(wasi.event_t, nsubs) catch return fail(.NOMEM);
    defer std.heap.wasm_allocator.free(events);
    var nevents: usize = 0;
    const poll_err = p2.poll_oneoff(&subs[0], &events[0], nsubs, &nevents);
    if (poll_err != .SUCCESS) return fail(poll_err);

    if (fds) |poll_fds| for (poll_fds[0..nfds]) |*pollfd| {
        pollfd.revents &= POLLNVAL;
    };
    for (events[0..nevents]) |event| {
        if (event.type != .FD_READ and event.type != .FD_WRITE) continue;
        const pollfd: *p2.SocketPollFd = @ptrFromInt(@as(usize, @intCast(event.userdata)));
        if (event.@"error" == .BADF) {
            pollfd.revents |= POLLNVAL;
        } else if (event.@"error" == .PIPE) {
            pollfd.revents |= POLLHUP | POLLERR;
            if (event.type == .FD_WRITE) pollfd.revents |= POLLWRNORM;
        } else if (event.@"error" != .SUCCESS) {
            pollfd.revents |= POLLERR;
            if (event.type == .FD_WRITE) pollfd.revents |= POLLWRNORM;
        } else if (event.type == .FD_READ) {
            pollfd.revents |= POLLRDNORM;
            if (event.fd_readwrite.flags & wasi.EVENT_FD_READWRITE_HANGUP != 0)
                pollfd.revents |= POLLHUP;
        } else {
            pollfd.revents |= POLLWRNORM;
            if (event.fd_readwrite.flags & wasi.EVENT_FD_READWRITE_HANGUP != 0)
                pollfd.revents |= POLLHUP;
        }
    }

    var ready: c_int = 0;
    if (fds) |poll_fds| for (poll_fds[0..nfds]) |*pollfd| {
        if (pollfd.revents & POLLERR != 0 and pollfd.events & POLLWRNORM != 0)
            pollfd.revents |= POLLWRNORM;
        ready += @intFromBool(pollfd.revents != 0);
    };
    return ready;
}

fn pollMixed(
    fds_opt: ?[*]p2.SocketPollFd,
    nfds: usize,
    timeout: c_int,
    poll_adapter: p2.AdapterPollFn,
    fdstat_adapter: p2.AdapterFdstatFn,
) callconv(.c) c_int {
    const fds = fds_opt orelse return poll_adapter(null, 0, timeout);
    const bytes = nfds * @sizeOf(p2.SocketPollFd);
    const file_mem: [*]align(@alignOf(p2.SocketPollFd)) u8 = @alignCast(c_malloc(bytes) orelse return fail(.NOMEM));
    defer c_free(@ptrCast(file_mem));
    const socket_mem: [*]align(@alignOf(p2.SocketPollFd)) u8 = @alignCast(c_malloc(bytes) orelse return fail(.NOMEM));
    defer c_free(@ptrCast(socket_mem));
    const file_fds: [*]p2.SocketPollFd = @ptrCast(file_mem);
    const socket_fds: [*]p2.SocketPollFd = @ptrCast(socket_mem);

    const started = if (timeout > 0) p2.monotonic_clock.now() else 0;
    var remaining = timeout;
    var wake: u8 = 0;
    while (true) {
        for (fds[0..nfds], 0..) |pollfd, i| {
            file_fds[i] = pollfd;
            socket_fds[i] = pollfd;
            file_fds[i].revents = 0;
            socket_fds[i].revents = 0;
            if (pollfd.fd >= 0 and isSocket(pollfd.fd))
                file_fds[i].fd = -1
            else
                socket_fds[i].fd = -1;
        }

        if (pollAdapterNow(file_fds, nfds, poll_adapter, fdstat_adapter) < 0) return -1;
        if (pollSockets(socket_fds, nfds, 0) < 0) return -1;
        var ready: c_int = 0;
        for (fds[0..nfds], 0..) |*pollfd, i| {
            pollfd.revents = file_fds[i].revents | socket_fds[i].revents;
            if (pollfd.fd == 0 and pollfd.events & POLLRDNORM != 0 and wake & 2 != 0)
                pollfd.revents |= POLLRDNORM;
            if (pollfd.fd == 1 and pollfd.events & POLLWRNORM != 0 and wake & 8 != 0)
                pollfd.revents |= POLLWRNORM;
            if (pollfd.fd == 2 and pollfd.events & POLLWRNORM != 0 and wake & 16 != 0)
                pollfd.revents |= POLLWRNORM;
            ready += @intFromBool(pollfd.revents != 0);
        }
        if (ready != 0) return ready;
        if (wake & 4 != 0) return 0;

        wake = 0;
        const wait_err = p2.waitSocketPollables(fds, nfds, remaining, &wake);
        if (wait_err != .SUCCESS) return fail(wait_err);
        if (timeout > 0) {
            const elapsed_ms = (p2.monotonic_clock.now() -| started) / 1_000_000;
            if (elapsed_ms >= @as(u64, @intCast(timeout))) {
                wake |= 4; // Look at the descriptors once more, then return.
            } else {
                remaining = timeout - @as(c_int, @intCast(elapsed_ms));
            }
        }
    }
}

fn pollAdapterNow(
    fds: [*]p2.SocketPollFd,
    nfds: usize,
    poll_adapter: p2.AdapterPollFn,
    fdstat_adapter: p2.AdapterFdstatFn,
) c_int {
    const result = poll_adapter(fds, nfds, 0);
    if (result >= 0) return result;
    if (std.c._errno().* != @backingInt(wasi.errno_t.NOSYS)) return -1;

    var ready: c_int = 0;
    for (fds[0..nfds]) |*pollfd| {
        pollfd.revents = 0;
        if (pollfd.fd < 0) continue;
        var stat: wasi.fdstat_t = undefined;
        if (fdstat_adapter(pollfd.fd, &stat) != .SUCCESS) {
            pollfd.revents = POLLNVAL;
        } else if ((pollfd.fd == 1 or pollfd.fd == 2) and pollfd.events & POLLWRNORM != 0) {
            pollfd.revents = POLLWRNORM;
        } else switch (stat.fs_filetype) {
            .REGULAR_FILE, .DIRECTORY, .BLOCK_DEVICE => {
                pollfd.revents = pollfd.events & (POLLRDNORM | POLLWRNORM);
            },
            else => {},
        }
        ready += @intFromBool(pollfd.revents != 0);
    }
    return ready;
}

fn ioctl(fd: wasi.fd_t, request: c_int, result: *c_int) callconv(.c) c_int {
    switch (request) {
        FIONREAD => {
            var subscriptions: [2]wasi.subscription_t = .{
                std.mem.zeroes(wasi.subscription_t),
                std.mem.zeroes(wasi.subscription_t),
            };
            subscriptions[0].u.tag = .FD_READ;
            subscriptions[0].u.u.fd_read.fd = fd;
            subscriptions[1].u.tag = .CLOCK;
            subscriptions[1].u.u.clock.id = .MONOTONIC;
            var events: [2]wasi.event_t = undefined;
            var event_count: usize = 0;
            const err = p2.poll_oneoff(&subscriptions[0], &events[0], subscriptions.len, &event_count);
            if (err != .SUCCESS) return fail(err);
            for (events[0..event_count]) |event| {
                if (event.@"error" != .SUCCESS) return fail(event.@"error");
                if (event.type == .FD_READ) {
                    result.* = @intCast(@min(event.fd_readwrite.nbytes, std.math.maxInt(c_int)));
                    return 0;
                }
            }
            result.* = 0;
            return 0;
        },
        FIONBIO => {
            var stat: wasi.fdstat_t = undefined;
            var err = p2.fd_fdstat_get(fd, &stat);
            if (err != .SUCCESS) return fail(err);
            stat.fs_flags.NONBLOCK = result.* != 0;
            err = p2.fd_fdstat_set_flags(fd, stat.fs_flags);
            return if (err == .SUCCESS) 0 else fail(err);
        },
        else => return fail(.INVAL),
    }
}

fn fail(err: wasi.errno_t) c_int {
    std.c._errno().* = @backingInt(err);
    return -1;
}
