const std = @import("std");
const wasi = std.os.wasi;
const p2 = wasi.p2;

const FIONREAD: c_int = 1;
const FIONBIO: c_int = 2;
const POLLRDNORM: i16 = 0x1;
const POLLWRNORM: i16 = 0x2;
const POLLPRI: i16 = 0x200;
const POLLERR: i16 = 0x1000;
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
        .poll = &socketPoll,
        .pollable = &socketPollable,
        .ioctl = &ioctl,
        .renumber = &renumber,
        .renumber_file = &renumberFile,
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

fn socketPoll(fd: wasi.fd_t, events: i16) callconv(.c) i16 {
    return p2.socketPollNow(fd, events);
}

fn socketPollable(fd: wasi.fd_t, event: i16) callconv(.c) i32 {
    return p2.socketPollable(fd, event) orelse -1;
}

/// `poll` for all descriptors. The adapter has the files, but it does not know the sockets, so they and
/// standard input are waited for with `wasi:io/poll`. Files are always ready.
///
/// This uses sockets only through `installed`, so that programs without sockets do not import them.
pub fn poll(fds_opt: ?[*]p2.SocketPollFd, nfds: usize, timeout: c_int) c_int {
    const fds: []p2.SocketPollFd = if (fds_opt) |ptr| ptr[0..nfds] else &.{};
    const handles_mem = c_malloc((2 * fds.len + 1) * @sizeOf(i32)) orelse return fail(.NOMEM);
    defer c_free(handles_mem);
    const handles: [*]i32 = @ptrCast(handles_mem);

    const started = if (timeout > 0) p2.monotonic_clock.now() else 0;
    var remaining = timeout;
    var timed_out = timeout == 0;
    while (true) {
        var ready: c_int = 0;
        for (fds) |*pollfd| {
            pollfd.revents = if (socketOps(pollfd.fd)) |ops|
                ops.poll(pollfd.fd, pollfd.events)
            else
                filePoll(pollfd.fd, pollfd.events) orelse return fail(.NOSYS);
            ready += @intFromBool(pollfd.revents != 0);
        }
        if (ready != 0) return ready;
        if (timed_out) return 0;

        timed_out = p2.waitPollables(installed, fds, handles, remaining);
        if (timeout > 0) {
            const elapsed_ms = (p2.monotonic_clock.now() -| started) / 1_000_000;
            if (elapsed_ms >= @as(u64, @intCast(timeout))) {
                timed_out = true; // Look at the descriptors once more, then return.
            } else {
                remaining = timeout - @as(c_int, @intCast(elapsed_ms));
            }
        }
    }
}

fn socketOps(fd: wasi.fd_t) ?*const p2.SocketOps {
    const ops = installed orelse return null;
    return if (ops.is_socket(fd)) ops else null;
}

fn filePoll(fd: wasi.fd_t, events: i16) ?i16 {
    if (fd < 0) return 0;
    // WASI has no out-of-band data. Together with other events, this one is ignored.
    if (events & (POLLRDNORM | POLLWRNORM | POLLPRI) == POLLPRI) return null;
    var stat: wasi.fdstat_t = undefined;
    switch (wasi.fd_fdstat_get(fd, &stat)) {
        .SUCCESS => {},
        .BADF => return POLLNVAL,
        else => return POLLERR,
    }
    // Files can have the descriptors of the standard streams. Only standard streams do not have this right.
    const ready: i16 = if (stat.fs_rights_base.FD_FILESTAT_GET) POLLRDNORM | POLLWRNORM else switch (fd) {
        0 => if (events & POLLRDNORM != 0 and p2.stdinReady()) POLLRDNORM else 0,
        1, 2 => POLLWRNORM,
        else => POLLRDNORM | POLLWRNORM,
    };
    return events & ready;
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

/// `fd_renumber` if one of the descriptors is a socket. The adapter does not know the sockets.
fn renumber(from: wasi.fd_t, to: wasi.fd_t) callconv(.c) wasi.errno_t {
    // The descriptors of files and standard streams are too low for the table of the sockets.
    if (p2.isSocketFd(from)) return if (from == to) .SUCCESS else .OPNOTSUPP;
    const err = wasi.fd_renumber(from, to);
    if (err == .SUCCESS) _ = p2.socketClose(to);
    return err;
}

fn renumberFile(fd: *wasi.fd_t) callconv(.c) wasi.errno_t {
    const from = fd.*;
    fd.* += 1;
    while (p2.isSocketFd(fd.*) or p2.isAdapterFd(fd.*)) fd.* += 1;
    if (wasi.fd_renumber(from, fd.*) == .SUCCESS) return .SUCCESS;
    // The adapter cannot have more files.
    _ = wasi.fd_close(from);
    return .MFILE;
}

fn fail(err: wasi.errno_t) c_int {
    std.c._errno().* = @backingInt(err);
    return -1;
}
