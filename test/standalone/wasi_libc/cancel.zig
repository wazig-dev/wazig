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
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len > 1) return testTwoWriters(io);
    try testAccept(io);
    try testConnect(io);
    if (builtin.link_libc) try testPendingConnect(io);
    try testStream(io);
    for ([_]bool{ false, true }) |with_poll| try testShutdown(io, with_poll);
    try testDatagrams(io);
    try testLookup(io);
    try testSleep(io);
    try testSync(io);
    try testStdin(io);
    try testSocketAsStdin(io);
    try testFileWriters(io);
    try testOutput(io);
    try testEnd(io);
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

/// Two tasks wait for a connection that `poll` has before. The second one then waits for the first one.
fn testPendingConnect(io: Io) !void {
    const c = std.c;
    const S = struct {
        fn write(io_: Io, file: Io.File) !void {
            try pause(io_);
            _ = try file.writeStreaming(io_, "", &.{"x"}, 1);
        }
    };
    var server = try loopback.listen(io, .{ .kernel_backlog = 1 });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const address: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var sockets: [20]c.fd_t = undefined;
    var len: usize = 0;
    defer for (sockets[0..len]) |socket| {
        _ = c.close(socket);
    };
    var fds: [1]c.pollfd = undefined;
    while (len < sockets.len) {
        const socket = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        sockets[len] = socket;
        len += 1;
        try expectEqual(.SUCCESS, std.os.wasi.fd_fdstat_set_flags(socket, .{ .NONBLOCK = true }));
        if (c.connect(socket, @ptrCast(&address), @sizeOf(c.sockaddr.in)) == 0) continue;
        fds[0] = .{ .fd = socket, .events = c.POLL.OUT, .revents = 0 };
        if (c.poll(&fds, fds.len, 10) == 0) break;
    } else return error.TestUnexpectedResult;
    const file: Io.File = .{ .handle = fds[0].fd, .flags = .{ .nonblocking = false } };
    try expectEqual(.SUCCESS, std.os.wasi.fd_fdstat_set_flags(file.handle, .{}));
    var tasks: [2]Io.Future(@typeInfo(@TypeOf(S.write)).@"fn".return_type.?) = undefined;
    for (&tasks) |*task| task.* = try io.concurrent(S.write, .{ io, file });
    try expectEqual(0, c.poll(&fds, fds.len, 50));
    try pause(io);
    for (&tasks) |*task| try expectError(error.Canceled, task.cancel(io));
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

/// The first task writes, and ends the stream while the second one still waits to write to it.
fn testShutdown(io: Io, with_poll: bool) !void {
    const S = struct {
        fn write(io_: Io, stream: net.Stream, data: []const u8) net.Stream.Writer.Error!void {
            var writer = stream.writer(io_, &.{});
            writer.interface.writeAll(data) catch return writer.err.?;
        }
        fn readAll(io_: Io, stream: net.Stream) !usize {
            try pause(io_);
            var buffer: [10_000]u8 = undefined;
            var reader = stream.reader(io_, &.{});
            var count: usize = 0;
            while (true) {
                const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
                count += len;
                if (len < buffer.len) return count;
            }
        }
    };
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const connection = try server.accept(io);
    defer connection.close(io);

    // The system has no space for so many bytes. While the first task waits, the second one starts.
    const data = try std.heap.page_allocator.alloc(u8, 4 << 20);
    defer std.heap.page_allocator.free(data);
    @memset(data, 'x');
    var reader = try io.concurrent(S.readAll, .{ io, connection });
    var second = try io.concurrent(S.write, .{ io, client, "y" });
    try S.write(io, client, data);
    if (builtin.link_libc and with_poll) {
        var fds: [1]std.c.pollfd = .{.{ .fd = client.socket.handle, .events = std.c.POLL.OUT, .revents = 0 }};
        try expectEqual(1, std.c.poll(&fds, fds.len, 0));
    }
    try client.shutdown(io, .send);
    const has_written = if (second.await(io)) true else |_| false;
    try expectEqual(data.len + @intFromBool(has_written), try reader.await(io));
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
    try expectEqual(.SUCCESS, wasi.fd_fdstat_set_flags(0, .{ .NONBLOCK = true }));
    try expectError(error.WouldBlock, readStdin(io, &buffer));

    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const file: Io.File = .{ .handle = client.socket.handle, .flags = .{ .nonblocking = false } };
    try expectCanceled(io, S.write, .{ io, file });
    try expectEqual(.SUCCESS, wasi.fd_fdstat_set_flags(file.handle, .{ .NONBLOCK = true }));
    try expectError(error.WouldBlock, S.write(io, file));
}

/// Tasks that write to a file in a loop must not keep others from using it.
fn testFileWriters(io: Io) !void {
    const S = struct {
        fn write(io_: Io, file: Io.File, count: *usize) Io.File.Writer.Error!noreturn {
            while (true) count.* += try file.writeStreaming(io_, "", &.{"x"}, 1);
        }
    };
    const file = try Io.Dir.cwd().createFile(io, "file", .{});
    defer file.close(io);
    var counts: [2]usize = @splat(0);
    var tasks: [2]Io.Future(Io.File.Writer.Error!noreturn) = undefined;
    for (&tasks, &counts) |*task, *count| task.* = try io.concurrent(S.write, .{ io, file, count });
    for (0..10) |_| {
        const old_counts = counts;
        while (std.meta.eql(old_counts, counts)) try pause(io);
        try file.writeStreamingAll(io, "main");
    }
    for (&tasks) |*task| try expectError(error.Canceled, task.cancel(io));
    for (counts) |count| try expect(count > 0);
    // No write has replaced another one.
    try expectEqual(40 + counts[0] + counts[1], try file.length(io));
}

/// A task that writes in a loop must not keep others from writing.
fn testTwoWriters(io: Io) !void {
    const S = struct {
        fn write(io_: Io) !noreturn {
            while (true) _ = try Io.File.stdout().writeStreaming(io_, "", &.{"xxxx"}, 1);
        }
    };
    var task = try io.concurrent(S.write, .{io});
    try pause(io);
    try Io.File.stdout().writeStreamingAll(io, "ok\n");
    try expectError(error.Canceled, task.cancel(io));
    try Io.File.stdout().writeStreamingAll(io, "canceled\n");
}

/// Writes to standard output if the host needs time for it. Wasmtime can't test this: it stops the whole program until
/// it has written everything. So this program is the host too.
const SlowHost = struct {
    const wasi = std.os.wasi;
    const p3 = wasi.p3;

    /// Of each write, in the order in which they started.
    var streams: [16]i32 = undefined;
    var futures: [16]i32 = undefined;
    var write_count: usize = 0;

    fn writeViaStream(stream: i32) callconv(.c) i32 {
        const pair = p3.future_u8.new();
        streams[write_count] = stream;
        futures[write_count] = @bitCast(@as(u32, @truncate(pair >> 32)));
        write_count += 1;
        return @bitCast(@as(u32, @truncate(pair)));
    }

    const Future = struct {
        pub fn @"read-async"(handle: i32, result: *[2]u8) u32 {
            return p3.future_u8.@"read-async"(handle, &result[0]);
        }
        pub const @"cancel-read" = p3.future_u8.@"cancel-read";
        pub const @"drop-readable" = p3.future_u8.@"drop-readable";
    };

    /// Takes up to 3 bytes of a write.
    fn accept(id: usize) []const u8 {
        const S = struct {
            var buffer: [3]u8 = undefined;
        };
        const result = p3.stream_u8.@"read-async"(streams[id], &S.buffer, S.buffer.len);
        return S.buffer[0 .. result >> 4];
    }

    /// Says that a write is finished. Returns when the program knows it.
    fn finish(id: usize, result: u8) void {
        p3.stream_u8.@"drop-readable"(streams[id]);
        const handle = futures[id];
        if (p3.future_u8.@"write-async"(handle, &result) == p3.BLOCKED) {
            const set = p3.waitable_set.new();
            p3.waitable.join(handle, set);
            var payload: [2]i32 = undefined;
            _ = p3.waitableSetWait(set, &payload);
            p3.waitable.join(handle, 0);
            p3.waitable_set.drop(set);
        }
        p3.future_u8.@"drop-writable"(handle);
    }

    /// A thread of the program that writes.
    const Writer = struct {
        interrupt: p3.Interrupt = .{},
        count: usize = 0,

        fn write(writer: *Writer, output: *p3.Output, bytes: []const u8) wasi.errno_t {
            writer.interrupt.begin();
            defer p3.Interrupt.end();
            writer.count = 0;
            const iovec: wasi.ciovec_t = .{ .base = bytes.ptr, .len = bytes.len };
            return output.write(Future, writeViaStream, &.{iovec}, 1, &writer.count);
        }
    };

    /// Leaves 3 bytes that the host has accepted, but not written.
    fn interruptWrite(io: Io, output: *p3.Output) !void {
        const id = write_count;
        var writer: Writer = .{};
        var task = try io.concurrent(Writer.write, .{ &writer, output, "abcdef" });
        try pause(io);
        try expectEqualStrings("abc", accept(id));
        try pause(io);
        writer.interrupt.request();
        try expectEqual(.SUCCESS, task.await(io));
        try expectEqual(3, writer.count);
    }
};

fn testOutput(io: Io) !void {
    const Writer = SlowHost.Writer;
    var output: SlowHost.p3.Output = .{};
    var a: Writer = .{};
    var b: Writer = .{};

    // The host has accepted nothing.
    var task_a = try io.concurrent(Writer.write, .{ &a, &output, "abc" });
    try pause(io);
    a.interrupt.request();
    try expectEqual(.INTR, task_a.await(io));
    try expectEqual(0, a.count);
    SlowHost.finish(0, 0);

    // Writes of two threads do not wait for each other.
    task_a = try io.concurrent(Writer.write, .{ &a, &output, "abc" });
    try pause(io);
    var task_b = try io.concurrent(Writer.write, .{ &b, &output, "def" });
    try pause(io);
    try expectEqual(3, SlowHost.write_count);
    try expectEqualStrings("def", SlowHost.accept(2));
    try pause(io);
    SlowHost.finish(2, 0);
    try expectEqual(.SUCCESS, task_b.await(io));
    try expectEqualStrings("abc", SlowHost.accept(1));
    try pause(io);
    SlowHost.finish(1, 0);
    try expectEqual(.SUCCESS, task_a.await(io));
    try expectEqual(6, a.count + b.count);

    // The next writes wait until the host has written what two interrupted writes have left. They can be interrupted too.
    try SlowHost.interruptWrite(io, &output);
    task_a = try io.concurrent(Writer.write, .{ &a, &output, "ghi" });
    task_b = try io.concurrent(Writer.write, .{ &b, &output, "jkl" });
    try pause(io);
    a.interrupt.request();
    try expectEqual(.INTR, task_a.await(io));
    try expectEqual(0, a.count);
    task_a = try io.concurrent(Writer.write, .{ &a, &output, "ghi" });
    try pause(io);
    try expectEqual(4, SlowHost.write_count);
    SlowHost.finish(3, 0);
    try pause(io);
    try expectEqual(6, SlowHost.write_count);

    // Both are interrupted after the host has accepted everything.
    for (4..6) |id| try expectEqual(3, SlowHost.accept(id).len);
    try pause(io);
    a.interrupt.request();
    b.interrupt.request();
    try expectEqual(.SUCCESS, task_a.await(io));
    try expectEqual(.SUCCESS, task_b.await(io));
    try expectEqual(6, a.count + b.count);

    // The host could not write them, so the next two writes fail.
    var finish: [2]Io.Future(void) = undefined;
    for (&finish, 4..) |*task, id| task.* = try io.concurrent(SlowHost.finish, .{ id, 1 });
    for (&finish) |_| {
        try expectEqual(.IO, a.write(&output, "mno"));
        try expectEqual(0, a.count);
    }
    for (&finish) |*task| task.await(io);
    task_a = try io.concurrent(Writer.write, .{ &a, &output, "mno" });
    try pause(io);
    try expectEqual(7, SlowHost.write_count);
    try expectEqualStrings("mno", SlowHost.accept(6));
    try pause(io);
    SlowHost.finish(6, 0);
    try expectEqual(.SUCCESS, task_a.await(io));
}

/// The program only ends when the host has written everything. Then it writes the last line.
fn testEnd(io: Io) !void {
    const p3 = SlowHost.p3;
    // Not standard output, so that this host can write to it.
    const state: *p3.State = if (builtin.link_libc) @extern(*p3.State, .{ .name = "__zig_wasip3_state" }) else &p3.local_state;
    const id = SlowHost.write_count;
    try SlowHost.interruptWrite(io, &state.outputs[1]);
    const S = struct {
        fn run(i: usize) void {
            p3.waitClock(.MONOTONIC, 10 * std.time.ns_per_ms, false);
            var count: usize = undefined;
            std.debug.assert(p3.fd_write(1, &.{.{ .base = "ok\n", .len = 3 }}, 1, &count) == .SUCCESS);
            SlowHost.finish(i, 0);
        }
    };
    (try std.Thread.spawn(.{}, S.run, .{id})).detach();
}
