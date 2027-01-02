const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init.Minimal) !void {
    // make sure safety checks are enabled even in release modes
    var gpa_state: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    defer if (gpa_state.deinit() != .ok) {
        @panic("found memory leaks");
    };
    const gpa = gpa_state.allocator();

    var threaded: Io.Threaded = .init(gpa, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    const process_cwd_path = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(process_cwd_path);

    var environ_map = try init.environ.createMap(gpa);
    defer environ_map.deinit();

    var it = try init.args.iterateAllocator(gpa);
    defer it.deinit();
    _ = it.next() orelse unreachable; // skip binary name
    const child_path, const needs_free = child_path: {
        const child_path = it.next() orelse unreachable;
        const cwd_path = it.next() orelse break :child_path .{ child_path, false };
        // If there is a third argument, it is the current CWD somewhere within the cache directory.
        // In that case, modify the child path in order to test spawning a path with a leading `..` component.
        break :child_path .{ try std.fs.path.relative(gpa, process_cwd_path, &environ_map, cwd_path, child_path), true };
    };
    defer if (needs_free) gpa.free(child_path);

    var child = try std.process.spawn(io, .{
        .argv = &.{ child_path, "hello arg" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });

    const child_stdin = child.stdin.?;
    try child_stdin.writeStreamingAll(io, "hello from stdin"); // verified in child
    child_stdin.close(io);
    child.stdin = null;

    const hello_stdout = "hello from stdout";
    var buf: [hello_stdout.len]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(io, &.{});
    const n = try stdout_reader.interface.readSliceShort(&buf);
    if (!std.mem.eql(u8, buf[0..n], hello_stdout)) {
        testError(io, "child stdout: '{s}'; want '{s}'", .{ buf[0..n], hello_stdout });
    }

    switch (try child.wait(io)) {
        .exited => |code| {
            const child_ok_code = 42; // set by child if no test errors
            if (code != child_ok_code) {
                testError(io, "child exit code: {d}; want {d}", .{ code, child_ok_code });
            }
        },
        else => |term| testError(io, "abnormal child exit: {}", .{term}),
    }
    if (parent_test_error) return error.ParentTestError;

    try testOtherThread(io, child_path);

    // Check that FileNotFound is consistent across platforms when trying to spawn an executable that doesn't exist
    const missing_child_path = try std.mem.concat(gpa, u8, &.{ child_path, "_intentionally_missing" });
    defer gpa.free(missing_child_path);
    try std.testing.expectError(error.FileNotFound, std.process.run(gpa, io, .{ .argv = &.{missing_child_path} }));

    if (builtin.os.tag != .windows) try testProgress(gpa, &environ_map, child_path, missing_child_path);
}

/// One thread starts to read the output of the child, and another one waits for it.
fn testOtherThread(io: Io, child_path: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ child_path, "hello arg" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    var hello_buffer: [17]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(io, &.{});
    try stdout_reader.interface.readSliceAll(&hello_buffer);

    // The next read is done when the child ends. It first waits for its input.
    var buffer: [1]u8 = undefined;
    const data: [1][]u8 = .{&buffer};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, .{ .file_read_streaming = .{ .file = child.stdout.?, .data = &data } });

    var started: Io.Event = .unset;
    var done: Io.Event = .unset;
    var result: Io.Batch.AwaitConcurrentError!void = {};
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(b: *Io.Batch, i: Io, s: *Io.Event, d: *Io.Event, r: *Io.Batch.AwaitConcurrentError!void) void {
            r.* = b.awaitConcurrent(i, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } });
            s.set(i);
            d.waitUncancelable(i); // Windows cancels the reads of a thread that ends.
        }
    }.run, .{ &batch, io, &started, &done, &result });
    defer thread.join();
    defer done.set(io);
    started.waitUncancelable(io);
    try std.testing.expectError(error.Timeout, result);

    try child.stdin.?.writeStreamingAll(io, "hello from stdin");
    child.stdin.?.close(io);
    child.stdin = null;
    try batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
    try std.testing.expectError(error.EndOfStream, batch.next().?.result.file_read_streaming);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 42 }, try child.wait(io));
}

/// If a program cannot be started, the pipe for its progress is closed, and another program can use the node.
fn testProgress(
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    child_path: []const u8,
    missing_child_path: []const u8,
) !void {
    // Without a terminal, there is only progress if `ZIG_PROGRESS` is set.
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    const block = try environ_map.createPosixBlock(gpa, .{ .zig_progress_fd = pipe[1] });
    defer block.deinit(gpa);
    var threaded: Io.Threaded = .init(gpa, .{ .argv0 = .empty, .environ = .{ .block = block } });
    defer threaded.deinit();
    const io = threaded.io();
    defer for (pipe) |fd| Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = true } }, io);

    const root_node = std.Progress.start(io, .{});
    defer root_node.end();
    const node = root_node.start("child", 0);
    defer node.end();
    try std.testing.expect(node.index != .none);

    const before = countOpenFiles();
    for (0..10) |_| try std.testing.expectError(error.FileNotFound, std.process.spawn(io, .{
        .argv = &.{missing_child_path},
        .progress_node = node,
    }));
    try std.testing.expectEqual(before, countOpenFiles());

    var child = try std.process.spawn(io, .{
        .argv = &.{ child_path, "hello arg" },
        .stdin = .pipe,
        .stdout = .ignore,
        .progress_node = node,
    });
    try child.stdin.?.writeStreamingAll(io, "hello from stdin");
    child.stdin.?.close(io);
    child.stdin = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 42 }, try child.wait(io));
}

fn countOpenFiles() usize {
    const posix = std.posix;
    var count: usize = 0;
    for (0..1000) |fd| {
        if (posix.errno(posix.system.fcntl(@intCast(fd), posix.F.GETFD, @as(u32, 0))) == .SUCCESS) count += 1;
    }
    return count;
}

var parent_test_error = false;

fn testError(io: Io, comptime fmt: []const u8, args: anytype) void {
    var stderr_writer = Io.File.stderr().writer(io, &.{});
    const stderr = &stderr_writer.interface;
    stderr.print("PARENT TEST ERROR: ", .{}) catch {};
    stderr.print(fmt, args) catch {};
    if (fmt[fmt.len - 1] != '\n') {
        stderr.writeByte('\n') catch {};
    }
    parent_test_error = true;
}
