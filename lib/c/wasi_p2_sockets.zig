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

fn pollMixed(
    fds_opt: ?[*]p2.SocketPollFd,
    nfds: usize,
    timeout: c_int,
    poll_adapter: p2.AdapterPollFn,
    fdstat_adapter: p2.AdapterFdstatFn,
) callconv(.c) c_int {
    const fds = fds_opt orelse return poll_adapter(null, 0, timeout);
    const file_mem = c_malloc(nfds * @sizeOf(p2.SocketPollFd)) orelse return fail(.NOMEM);
    defer c_free(@ptrCast(file_mem));
    const file_fds: [*]p2.SocketPollFd = @ptrCast(@alignCast(file_mem));

    const started = if (timeout > 0) p2.monotonic_clock.now() else 0;
    var remaining = timeout;
    var wake: u8 = 0;
    while (true) {
        var have_files = false;
        for (fds[0..nfds], file_fds) |pollfd, *file| {
            file.* = .{ .fd = pollfd.fd, .events = pollfd.events, .revents = 0 };
            if (pollfd.fd >= 0 and isSocket(pollfd.fd)) file.fd = -1;
            have_files = have_files or file.fd >= 0;
        }
        if (have_files and pollAdapterNow(file_fds, nfds, poll_adapter, fdstat_adapter) < 0) return -1;

        var ready: c_int = 0;
        for (fds[0..nfds], file_fds) |*pollfd, file| {
            pollfd.revents = if (pollfd.fd >= 0 and isSocket(pollfd.fd))
                p2.socketPollNow(pollfd.fd, pollfd.events)
            else
                file.revents;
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
            var available: usize = 0;
            const err = p2.socketBytesAvailable(fd, &available);
            if (err != .SUCCESS) return fail(err);
            result.* = std.math.cast(c_int, available) orelse std.math.maxInt(c_int);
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
