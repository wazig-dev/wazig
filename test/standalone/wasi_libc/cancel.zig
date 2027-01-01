//! Cancels tasks that wait, with threads on WASI Preview 3. The input is "input\n", after the file `ready` exists.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    try testAccept(io);
    try testConnect(io);
    try testStream(io);
    try testDatagrams(io);
    try testLookup(io);
    try testSleep(io);
    try testSync(io);
    try testStdin(io);
    try testSocketAsStdin(io);
    try Io.File.stdout().writeStreamingAll(io, "ok\n");
}

/// Lets all tasks run until they wait.
fn pause(io: Io) !void {
    try io.sleep(.fromMilliseconds(10), .awake);
}

fn expectCanceled(io: Io, function: anytype, args: anytype) !void {
    var task = try io.concurrent(function, args);
    try pause(io);
    try expectError(error.Canceled, task.cancel(io));
}

fn testAccept(io: Io) !void {
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const accept_args = .{ &server, io };
    for (0..2) |_| try expectCanceled(io, net.Server.accept, accept_args);

    // The first task waits for a connection, and the others wait for the first one.
    var tasks: [3]Io.Future(net.Server.AcceptError!net.Stream) = undefined;
    for (&tasks) |*task| task.* = try io.concurrent(net.Server.accept, accept_args);
    try pause(io);
    try expectError(error.Canceled, tasks[1].cancel(io));
    try expectError(error.Canceled, tasks[0].cancel(io));
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    (try tasks[2].await(io)).close(io);

    // A task that does not want to be canceled.
    const S = struct {
        fn protected(s: *net.Server, io_: Io) !void {
            _ = io_.swapCancelProtection(.blocked);
            (try s.accept(io_)).close(io_);
        }
        fn connect(io_: Io, address: *const net.IpAddress) !void {
            try pause(io_);
            (try address.connect(io_, .{ .mode = .stream })).close(io_);
        }
    };
    var accept = try io.concurrent(S.protected, accept_args);
    var connect = try io.concurrent(S.connect, .{ io, &server.socket.address });
    try io.sleep(.fromMilliseconds(1), .awake);
    try accept.cancel(io);
    try connect.await(io);
}

fn testConnect(io: Io) !void {
    var server = try loopback.listen(io, .{ .kernel_backlog = 1 });
    defer server.deinit(io);
    var clients: [20]net.Stream = undefined;
    var len: usize = 0;
    defer for (clients[0..len]) |client| client.close(io);
    // When the backlog is full, Linux does not answer any more.
    while (len < clients.len) : (len += 1) {
        const options: net.IpAddress.ConnectOptions = .{ .mode = .stream };
        var task = try io.concurrent(net.IpAddress.connect, .{ &server.socket.address, io, options });
        try pause(io);
        clients[len] = task.cancel(io) catch |err| return expectEqual(error.Canceled, err);
    }
    return error.TestUnexpectedResult;
}

fn testStream(io: Io) !void {
    const S = struct {
        fn read(io_: Io, stream: net.Stream, buffer: []u8) !void {
            var reader = stream.reader(io_, &.{});
            reader.interface.readSliceAll(buffer) catch return reader.err.?;
        }
        fn write(io_: Io, stream: net.Stream, count: *usize) net.Stream.Writer.Error!noreturn {
            var writer = stream.writer(io_, &.{});
            const data: [10_000]u8 = @splat('x');
            while (true) count.* += writer.interface.write(&data) catch return writer.err.?;
        }
    };
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const connection = try server.accept(io);
    defer connection.close(io);

    var buffer: [10_000]u8 = undefined;
    for (0..2) |_| try expectCanceled(io, S.read, .{ io, connection, &buffer });
    // Fills the buffers of the system. Nothing that was written gets lost.
    var count: usize = 0;
    var task = try io.concurrent(S.write, .{ io, client, &count });
    var old_count: usize = 1;
    while (count != old_count) {
        old_count = count;
        try pause(io);
    }
    try expectError(error.Canceled, task.cancel(io));
    while (count > 0) {
        const len = @min(count, buffer.len);
        try S.read(io, connection, buffer[0..len]);
        count -= len;
    }
}

fn testDatagrams(io: Io) !void {
    const S = struct {
        fn receive(io_: Io, socket: net.Socket) !u8 {
            var buffer: [1]u8 = undefined;
            return (try socket.receive(io_, &buffer)).data[0];
        }
    };
    const socket = try loopback.bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    const receive_args = .{ io, socket };
    try expectCanceled(io, S.receive, receive_args);
    var task = try io.concurrent(S.receive, receive_args);
    try expectCanceled(io, S.receive, receive_args);
    try socket.send(io, &socket.address, "x");
    try expectEqual('x', try task.await(io));
}

fn testLookup(io: Io) !void {
    const S = struct {
        fn lookup(io_: Io) !void {
            var buffer: [16]net.HostName.LookupResult = undefined;
            var results: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
            try net.HostName.lookup(.{ .bytes = "ziglang.org" }, io_, &results, .{ .port = 80 });
        }
    };
    var task = try io.concurrent(S.lookup, .{io});
    try io.sleep(.fromNanoseconds(1), .awake);
    // This depends on the network. It must not fail for another reason.
    task.cancel(io) catch |err| switch (err) {
        error.Canceled, error.UnknownHostName, error.NameServerFailure => {},
        else => return err,
    };
}

fn testSleep(io: Io) !void {
    const S = struct {
        fn sleep(io_: Io) !void {
            try io_.sleep(.fromSeconds(1000), .awake);
        }
        fn recancel(io_: Io) !void {
            if (io_.sleep(.fromSeconds(1000), .awake)) return error.TestUnexpectedResult else |err| switch (err) {
                error.Canceled => {},
            }
            // The task has seen that it is canceled, so it can wait again.
            const begin: Io.Timestamp = .now(io_, .awake);
            try pause(io_);
            try expect(begin.durationTo(.now(io_, .awake)).toMilliseconds() >= 9);
            io_.recancel();
            try io_.sleep(.fromSeconds(1000), .awake);
        }
        fn waitForOther(io_: Io) !void {
            var task = try io_.concurrent(sleep, .{io_});
            defer task.cancel(io_) catch {};
            try task.await(io_);
        }
    };
    try expectCanceled(io, S.sleep, .{io});
    try expectCanceled(io, S.recancel, .{io});
    try expectCanceled(io, S.waitForOther, .{io});

    var group: Io.Group = .init;
    for (0..3) |_| try group.concurrent(io, Io.sleep, .{ io, .fromSeconds(1000), .awake });
    try pause(io);
    group.cancel(io);
}

fn testSync(io: Io) !void {
    const S = struct {
        fn lock(io_: Io, mutex: *Io.Mutex) !void {
            try mutex.lock(io_);
            mutex.unlock(io_);
        }
        fn wait(io_: Io, condition: *Io.Condition, mutex: *Io.Mutex) !void {
            try mutex.lock(io_);
            defer mutex.unlock(io_);
            try condition.wait(io_, mutex);
        }
    };
    var mutex: Io.Mutex = .init;
    var condition: Io.Condition = .init;
    try expectCanceled(io, S.wait, .{ io, &condition, &mutex });
    try mutex.lock(io);
    try expectCanceled(io, S.lock, .{ io, &mutex });
    var task = try io.concurrent(S.lock, .{ io, &mutex });
    try expectCanceled(io, S.lock, .{ io, &mutex });
    mutex.unlock(io);
    try task.await(io);

    var event: Io.Event = .unset;
    try expectCanceled(io, Io.Event.wait, .{ &event, io });
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1000), .clock = .awake } };
    try expectCanceled(io, Io.Event.waitTimeout, .{ &event, io, timeout });
}

fn readStdin(io: Io, buffer: []u8) ![]u8 {
    return buffer[0..try Io.File.stdin().readStreaming(io, &.{buffer})];
}

fn testStdin(io: Io) !void {
    var buffer: [16]u8 = undefined;
    const read_args = .{ io, &buffer };
    for (0..2) |_| try expectCanceled(io, readStdin, read_args);
    var task = try io.concurrent(readStdin, read_args);
    try expectCanceled(io, readStdin, read_args);
    (try Io.Dir.cwd().createFile(io, "ready", .{})).close(io);
    // No input gets lost.
    try expectEqualStrings("input\n", try task.await(io));
    try expectError(error.EndOfStream, readStdin(io, &buffer));
}

/// With libc, libc opens the socket, and the program reads and writes with functions of libc.
fn testSocketAsStdin(io: Io) !void {
    const S = struct {
        fn write(io_: Io, file: Io.File) !noreturn {
            const data: [10_000]u8 = @splat('x');
            while (true) _ = try file.writeStreaming(io_, "", &.{&data}, 1);
        }
    };
    const wasi = std.os.wasi;
    var buffer: [1]u8 = undefined;
    const fd = if (builtin.link_libc) fd: {
        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.DGRAM, 0);
        const address: std.c.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        try expectEqual(0, std.c.bind(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))));
        break :fd fd;
    } else (try loopback.bind(io, .{ .mode = .dgram })).handle;
    try expectEqual(.SUCCESS, wasi.fd_renumber(fd, 0));
    try expectCanceled(io, readStdin, .{ io, &buffer });
    if (builtin.link_libc) {
        try expectEqual(.SUCCESS, wasi.fd_fdstat_set_flags(0, .{ .NONBLOCK = true }));
        try expectError(error.WouldBlock, readStdin(io, &buffer));
    }

    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    try expectCanceled(io, S.write, .{ io, Io.File{ .handle = client.socket.handle, .flags = .{ .nonblocking = false } } });
}
