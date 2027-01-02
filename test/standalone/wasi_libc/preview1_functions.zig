//! Uses the functions of Preview 1, and `std.Io`, without libc. On Preview 2 and 3, they are in `std/os/wasi`.
const builtin = @import("builtin");
const std = @import("std");
const wasi = std.os.wasi;
const net = if (builtin.os.tag == .wasip3) wasi.p3 else wasi.p2;
const expectEqual = std.testing.expectEqual;

/// The first folder is `/files`. After 40 other names for it comes `/dev`.
const files_fd = 3;
const dev_fd = files_fd + 41;

fn open(dir: wasi.fd_t, path: []const u8, oflags: wasi.oflags_t) !wasi.fd_t {
    var fd: wasi.fd_t = undefined;
    const rights: wasi.rights_t = .{ .FD_READ = true, .FD_WRITE = true };
    return switch (wasi.path_open(dir, .{}, path.ptr, path.len, oflags, rights, .{}, .{}, &fd)) {
        .SUCCESS => fd,
        .NOENT => error.FileNotFound,
        else => error.Unexpected,
    };
}

fn write(fd: wasi.fd_t, bytes: []const u8) wasi.errno_t {
    const iovecs = [_]wasi.ciovec_t{.{ .base = bytes.ptr, .len = bytes.len }};
    var written: usize = undefined;
    return wasi.fd_write(fd, &iovecs, iovecs.len, &written);
}

fn checkSocketFunctions(expected: wasi.errno_t, fd: wasi.fd_t) !void {
    var byte: [1]u8 = undefined;
    var input = [_]wasi.iovec_t{.{ .base = &byte, .len = 1 }};
    const output = [_]wasi.ciovec_t{.{ .base = "x", .len = 1 }};
    var count: usize = undefined;
    var flags: wasi.roflags_t = undefined;
    var new_fd: wasi.fd_t = undefined;
    try expectEqual(expected, wasi.sock_shutdown(fd, .{ .RD = true }));
    try expectEqual(expected, wasi.sock_accept(fd, .{}, &new_fd));
    try expectEqual(expected, wasi.sock_recv(fd, &input, input.len, 0, &count, &flags));
    try expectEqual(expected, wasi.sock_send(fd, &output, output.len, 0, &count));
}

/// In a folder that the program opened itself, this has to work as in `/files`.
fn checkAccess() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const files: std.Io.Dir = .{ .handle = files_fd };
    try files.createDirPath(io, "folder/inner");
    const folder = try files.openDir(io, "folder", .{});
    defer folder.close(io);
    try folder.writeFile(io, .{ .sub_path = "file", .data = "x" });
    for ([_]std.Io.Dir.AccessOptions{ .{}, .{ .read = true }, .{ .write = true }, .{ .read = true, .write = true } }) |options| {
        for ([_][]const u8{ "file", "inner" }) |path| try folder.access(io, path, options);
        try std.testing.expectError(error.FileNotFound, folder.access(io, "missing", options));
    }
}

pub fn main() !void {
    try checkAccess();

    const file = try open(files_fd, "file", .{ .CREAT = true });
    for ([_]wasi.fd_t{ 0, 1, 2, files_fd, file }) |fd| try checkSocketFunctions(.NOTSOCK, fd);
    try expectEqual(.SUCCESS, wasi.fd_close(file));
    for ([_]wasi.fd_t{ file, 100_000, -1 }) |fd| try checkSocketFunctions(.BADF, fd);

    // Each write to `/dev/full` fails. Only Linux has this file.
    if (open(dev_fd, "full", .{})) |full| {
        const data: [10_000]u8 = @splat('x');
        try expectEqual(.NOSPC, write(full, data[0..1]));
        try expectEqual(.NOSPC, write(full, &data));
        try expectEqual(.SUCCESS, wasi.fd_close(full));
    } else |err| if (err != error.FileNotFound) return err;

    try expectEqual(.SUCCESS, write(1, "ok\n"));
    for ([_]wasi.fd_t{ 0, 1 }) |fd| {
        var stat: wasi.fdstat_t = undefined;
        try expectEqual(.SUCCESS, wasi.fd_close(fd));
        try expectEqual(.BADF, wasi.fd_close(fd));
        try expectEqual(.BADF, wasi.fd_fdstat_get(fd, &stat));
        try expectEqual(.BADF, write(fd, "still open\n"));
        try checkSocketFunctions(.BADF, fd);
    }

    // With Preview 1, Wasmtime uses the highest number that was closed.
    if (builtin.os.tag == .wasi) return;
    try expectEqual(0, try open(files_fd, "file", .{}));
    try expectEqual(.SUCCESS, write(0, "a file"));
    var socket: wasi.fd_t = undefined;
    try expectEqual(.SUCCESS, net.sockCreate(.tcp_socket, .ipv4, false, &socket));
    try expectEqual(1, socket);
    try checkSocketFunctions(.NOTSOCK, 0);
    try expectEqual(.NOTCONN, wasi.sock_shutdown(socket, .{ .RD = true }));
    try expectEqual(dev_fd + 1, try open(files_fd, "file", .{}));
    // The file replaces the socket.
    try expectEqual(.SUCCESS, wasi.fd_renumber(dev_fd + 1, socket));
    try checkSocketFunctions(.NOTSOCK, socket);
    try expectEqual(.SUCCESS, wasi.fd_close(socket));
    try expectEqual(.BADF, wasi.fd_close(socket));
    try expectEqual(.SUCCESS, net.sockCreate(.udp_socket, .ipv4, false, &socket));
    try expectEqual(1, socket);
    try expectEqual(.SUCCESS, wasi.fd_close(socket));
    try expectEqual(1, try open(files_fd, "file", .{}));
    try expectEqual(.SUCCESS, net.sockCreate(.udp_socket, .ipv4, false, &socket));
    try expectEqual(if (builtin.os.tag == .wasip3) dev_fd + 1 else net.first_socket_fd, socket);
    try expectEqual(.SUCCESS, wasi.fd_close(socket));
}
