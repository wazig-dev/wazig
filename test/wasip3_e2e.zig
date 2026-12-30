const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

extern fn cabi_realloc(
    old_ptr: ?[*]u8,
    old_len: usize,
    alignment: usize,
    new_len: usize,
) callconv(.c) ?[*]u8;

fn verifyTarget() !void {
    try testing.expectEqual(std.Target.Os.Tag.wasip3, builtin.os.tag);
    try testing.expectEqual(std.Target.Os.Tag.wasip3, builtin.target.os.tag);
    try testing.expect(builtin.os.tag.isWasi());
    try testing.expect(builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64);
}

fn verifyCabiRealloc() !void {
    // Invalid alignment (0 or non-power-of-two) returns null.
    try testing.expectEqual(@as(?[*]u8, null), cabi_realloc(null, 0, 0, 16));
    try testing.expectEqual(@as(?[*]u8, null), cabi_realloc(null, 0, 3, 16));

    const alignments = [_]usize{ 1, 4, 8, 16 };
    for (alignments) |alignment| {
        // Zero-size allocation returns an aligned dangling pointer without trapping.
        const zero_ptr = cabi_realloc(null, 0, alignment, 0) orelse return error.UnexpectedNull;
        try testing.expectEqual(alignment, @intFromPtr(zero_ptr));

        // Fresh allocation.
        const initial_len: usize = 32;
        const ptr = cabi_realloc(null, 0, alignment, initial_len) orelse return error.OutOfMemory;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % alignment);
        for (0..initial_len) |i| {
            ptr[i] = @truncate(i *% 7 + alignment);
        }

        // Growing resize preserves existing bytes.
        const grown_len: usize = 128;
        const grown = cabi_realloc(ptr, initial_len, alignment, grown_len) orelse return error.OutOfMemory;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(grown) % alignment);
        for (0..initial_len) |i| {
            try testing.expectEqual(@as(u8, @truncate(i *% 7 + alignment)), grown[i]);
        }
        for (initial_len..grown_len) |i| {
            grown[i] = @truncate(i *% 13 + 3);
        }

        // Shrinking resize preserves prefix bytes.
        const shrunk_len: usize = 16;
        const shrunk = cabi_realloc(grown, grown_len, alignment, shrunk_len) orelse return error.OutOfMemory;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(shrunk) % alignment);
        for (0..shrunk_len) |i| {
            try testing.expectEqual(@as(u8, @truncate(i *% 7 + alignment)), shrunk[i]);
        }

        // Zero-size resize frees the allocation and returns an aligned dangling pointer.
        const freed_ptr = cabi_realloc(shrunk, shrunk_len, alignment, 0) orelse return error.UnexpectedNull;
        try testing.expectEqual(alignment, @intFromPtr(freed_ptr));
    }
}

fn verifyStdio(io: Io) !void {
    try Io.File.stdout().writeStreamingAll(io, "wasip3-stdout-ok\n");
    try Io.File.stderr().writeStreamingAll(io, "wasip3-stderr-ok\n");
    std.debug.print("wasip3-debug-print-ok\n", .{});
}

fn verifyClocks(io: Io) !void {
    const awake_start = Io.Clock.Timestamp.now(io, .awake);
    const real_now = Io.Clock.Timestamp.now(io, .real);
    try testing.expect(awake_start.raw.nanoseconds > 0);
    try testing.expect(real_now.raw.nanoseconds > 0);

    try io.sleep(.fromMilliseconds(5), .awake);

    const awake_end = Io.Clock.Timestamp.now(io, .awake);
    const elapsed = awake_start.durationTo(awake_end);
    try testing.expect(elapsed.raw.nanoseconds >= 1 * std.time.ns_per_ms);
}

fn verifyRandom(io: Io) !void {
    var buf1: [32]u8 = @splat(0);
    var buf2: [32]u8 = @splat(0);
    io.random(&buf1);
    io.random(&buf2);

    var non_zero = false;
    for (buf1) |b| {
        if (b != 0) {
            non_zero = true;
            break;
        }
    }
    try testing.expect(non_zero);
    try testing.expect(!std.mem.eql(u8, &buf1, &buf2));
}

fn verifyFilesystem(io: Io) !void {
    const cwd = Io.Dir.cwd();
    const base_dir = "wasip3_e2e_fs_test_dir";
    const sub_dir = "wasip3_e2e_fs_test_dir/nested";
    const file_path = "wasip3_e2e_fs_test_dir/nested/hello.txt";
    const peer_path = "wasip3_e2e_fs_test_dir/nested/peer.txt";
    const renamed_path = "wasip3_e2e_fs_test_dir/nested/renamed.txt";

    // Clean up any leftover artifacts from a prior interrupted run.
    cwd.deleteFile(io, file_path) catch {};
    cwd.deleteFile(io, peer_path) catch {};
    cwd.deleteFile(io, renamed_path) catch {};
    cwd.deleteDir(io, sub_dir) catch {};
    cwd.deleteDir(io, base_dir) catch {};

    try cwd.createDirPath(io, sub_dir);

    {
        var file = try cwd.createFile(io, file_path, .{ .read = true, .truncate = true });
        defer file.close(io);

        try file.writeStreamingAll(io, "Hello, WASI Preview 3!");
        try file.writePositionalAll(io, "WORLD", 7);

        const fstat = try file.stat(io);
        try testing.expectEqual(Io.File.Kind.file, fstat.kind);
        try testing.expectEqual(@as(u64, 22), fstat.size);

        var pos_buf: [5]u8 = undefined;
        const pos_n = try file.readPositionalAll(io, &pos_buf, 7);
        try testing.expectEqual(@as(usize, 5), pos_n);
        try testing.expectEqualStrings("WORLD", pos_buf[0..pos_n]);
    }

    const dstat = try cwd.statFile(io, file_path, .{});
    try testing.expectEqual(Io.File.Kind.file, dstat.kind);
    try testing.expectEqual(@as(u64, 22), dstat.size);

    var read_buf: [64]u8 = undefined;
    const content = try cwd.readFile(io, file_path, &read_buf);
    try testing.expectEqualStrings("Hello, WORLDPreview 3!", content);

    {
        var dir = try cwd.openDir(io, sub_dir, .{ .iterate = true });
        defer dir.close(io);

        var found_hello = false;
        var entry_count: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            entry_count += 1;
            if (std.mem.eql(u8, entry.name, "hello.txt")) {
                try testing.expectEqual(Io.File.Kind.file, entry.kind);
                found_hello = true;
            }
        }
        try testing.expect(found_hello);
        try testing.expectEqual(@as(usize, 1), entry_count);

        // Verify directory mutation (createFile / deleteFile) on an opened subdirectory
        // exercises descriptor-flags.mutate-directory (0x20) in path_open.
        {
            var nested_file = try dir.createFile(io, "nested_via_opendir.txt", .{ .read = true });
            defer nested_file.close(io);
            var nested_writer = nested_file.writer(io, &.{});
            try nested_writer.interface.writeAll("Opened dir mutation!");
        }
        const nested_content = try dir.readFile(io, "nested_via_opendir.txt", &read_buf);
        try testing.expectEqualStrings("Opened dir mutation!", nested_content);
        try dir.deleteFile(io, "nested_via_opendir.txt");
        try testing.expectError(error.FileNotFound, dir.statFile(io, "nested_via_opendir.txt", .{}));
    }

    // Verify metadata-hash inode consistency across statFile, file.stat, and fd_readdir,
    // plus O_APPEND position update and WASI preview1 error codes (ILSEQ, BADF, NOTSOCK).
    {
        const wasi = std.os.wasi;
        try testing.expect(dstat.inode != 0);

        {
            var peer = try cwd.createFile(io, peer_path, .{});
            peer.close(io);
        }

        var file = try cwd.openFile(io, file_path, .{ .mode = .read_write });
        defer file.close(io);
        const fstat2 = try file.stat(io);
        try testing.expectEqual(dstat.inode, fstat2.inode);

        var path_filestat: wasi.filestat_t = undefined;
        var peer_filestat: wasi.filestat_t = undefined;
        var fd_filestat: wasi.filestat_t = undefined;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.path_filestat_get(cwd.handle, .{}, file_path, file_path.len, &path_filestat));
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.path_filestat_get(cwd.handle, .{}, peer_path, peer_path.len, &peer_filestat));
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_filestat_get(file.handle, &fd_filestat));
        try testing.expectEqual(@as(wasi.device_t, 1), path_filestat.dev);
        try testing.expectEqual(path_filestat.dev, peer_filestat.dev);
        try testing.expectEqual(path_filestat.dev, fd_filestat.dev);

        var nonblocking_fd: wasi.fd_t = -1;
        try testing.expectEqual(
            wasi.errno_t.SUCCESS,
            wasi.path_open(
                cwd.handle,
                .{},
                peer_path,
                peer_path.len,
                .{},
                .{ .FD_READ = true, .FD_FDSTAT_SET_FLAGS = true },
                .{},
                .{ .NONBLOCK = true },
                &nonblocking_fd,
            ),
        );
        defer _ = wasi.fd_close(nonblocking_fd);
        var fdstat: wasi.fdstat_t = undefined;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_get(nonblocking_fd, &fdstat));
        try testing.expect(fdstat.fs_flags.NONBLOCK);

        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_set_flags(file.handle, .{ .NONBLOCK = true }));
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_get(file.handle, &fdstat));
        try testing.expect(fdstat.fs_flags.NONBLOCK);
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_set_flags(file.handle, .{}));
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_get(file.handle, &fdstat));
        try testing.expect(!fdstat.fs_flags.NONBLOCK);

        // Socket syscalls on a regular file fd must return NOTSOCK, and on an invalid fd must return BADF.
        var dummy_fd: wasi.fd_t = -1;
        try testing.expectEqual(wasi.errno_t.NOTSOCK, wasi.sock_accept(file.handle, .{}, &dummy_fd));
        try testing.expectEqual(wasi.errno_t.BADF, wasi.sock_accept(9999, .{}, &dummy_fd));
        try testing.expectEqual(wasi.errno_t.NOTSOCK, wasi.sock_shutdown(file.handle, .{ .RD = true }));
        try testing.expectEqual(wasi.errno_t.BADF, wasi.sock_shutdown(9999, .{ .RD = true }));

        // Invalid UTF-8 path in path_open must return ILSEQ.
        const bad_utf8 = [_]u8{ 'b', 'a', 'd', 0xff, 0xfe };
        var opened_fd: wasi.fd_t = -1;
        try testing.expectEqual(
            wasi.errno_t.ILSEQ,
            wasi.path_open(cwd.handle, .{}, &bad_utf8, bad_utf8.len, .{}, .{}, .{}, .{}, &opened_fd),
        );

        // Verify that absolute paths starting with '/' under a named preopen resolve via
        // std.os.wasi (p3.zig) even when accessed through cwd.
        var prestat: wasi.prestat_t = undefined;
        if (wasi.fd_prestat_get(3, &prestat) == .SUCCESS and prestat.u.dir.pr_name_len <= 128) {
            var name_buf: [128]u8 = undefined;
            if (wasi.fd_prestat_dir_name(3, &name_buf, prestat.u.dir.pr_name_len) == .SUCCESS) {
                var stripped = name_buf[0..prestat.u.dir.pr_name_len];
                while (true) {
                    if (stripped.len >= 1 and stripped[0] == '/') {
                        stripped = stripped[1..];
                    } else if (stripped.len >= 2 and stripped[0] == '.' and stripped[1] == '/') {
                        stripped = stripped[2..];
                    } else if (stripped.len == 1 and stripped[0] == '.') {
                        stripped = stripped[1..];
                    } else {
                        break;
                    }
                }
                while (stripped.len > 0 and (stripped[stripped.len - 1] == '/' or stripped[stripped.len - 1] == 0)) {
                    stripped = stripped[0 .. stripped.len - 1];
                }
                if (stripped.len > 0) {
                    var abs_dir_buf: [256]u8 = undefined;
                    abs_dir_buf[0] = '/';
                    @memcpy(abs_dir_buf[1 .. 1 + stripped.len], stripped);
                    abs_dir_buf[1 + stripped.len] = '/';
                    @memcpy(abs_dir_buf[2 + stripped.len .. 2 + stripped.len + sub_dir.len], sub_dir);
                    const abs_dir_path = abs_dir_buf[0 .. 2 + stripped.len + sub_dir.len];

                    var abs_path_buf: [256]u8 = undefined;
                    abs_path_buf[0] = '/';
                    @memcpy(abs_path_buf[1 .. 1 + stripped.len], stripped);
                    abs_path_buf[1 + stripped.len] = '/';
                    @memcpy(abs_path_buf[2 + stripped.len .. 2 + stripped.len + file_path.len], file_path);
                    const abs_path = abs_path_buf[0 .. 2 + stripped.len + file_path.len];

                    try cwd.access(io, abs_dir_path, .{});
                    try cwd.access(io, abs_path, .{});
                    const abs_stat = try cwd.statFile(io, abs_path, .{});
                    try testing.expectEqual(dstat.inode, abs_stat.inode);
                    const abs_content = try cwd.readFile(io, abs_path, &read_buf);
                    try testing.expectEqualStrings("Hello, WORLDPreview 3!", abs_content);
                }
            }
        }
    }

    try cwd.deleteFile(io, peer_path);
    try cwd.rename(file_path, cwd, renamed_path, io);
    try testing.expectError(error.FileNotFound, cwd.statFile(io, file_path, .{}));

    const renamed_content = try cwd.readFile(io, renamed_path, &read_buf);
    try testing.expectEqualStrings("Hello, WORLDPreview 3!", renamed_content);

    try cwd.deleteFile(io, renamed_path);
    try testing.expectError(error.FileNotFound, cwd.statFile(io, renamed_path, .{}));

    try cwd.deleteDir(io, sub_dir);
    try cwd.deleteDir(io, base_dir);
    try testing.expectError(error.FileNotFound, cwd.statFile(io, base_dir, .{}));
}

/// Files replace standard input, twice. Nothing can restore it, so this has to be the last test.
fn verifyReplacedStdin(io: Io) !void {
    const wasi = std.os.wasi;
    const stdin = Io.File.stdin().handle;
    const path = "wasip3_e2e_stdin.txt";
    const cwd = Io.Dir.cwd();
    defer cwd.deleteFile(io, path) catch {};

    var buffer: [16]u8 = undefined;
    const iovs = [_]wasi.iovec_t{.{ .base = &buffer, .len = buffer.len }};
    var len: usize = undefined;
    var position: wasi.filesize_t = undefined;
    var filestat: wasi.filestat_t = undefined;
    var fdstat: wasi.fdstat_t = undefined;

    try testing.expectEqual(.SPIPE, wasi.fd_tell(stdin, &position));
    try testing.expectEqual(.BADF, wasi.fd_renumber(9999, stdin));
    try testing.expectEqual(.SPIPE, wasi.fd_tell(stdin, &position));
    for ([_][]const u8{ "first", "second" }) |content| {
        const file = try cwd.createFile(io, path, .{ .read = true });
        try file.writeStreamingAll(io, content);
        try testing.expectEqual(.SUCCESS, wasi.fd_renumber(file.handle, stdin));
        try testing.expectEqual(.BADF, wasi.fd_tell(file.handle, &position));

        try testing.expectEqual(.SUCCESS, wasi.fd_tell(stdin, &position));
        try testing.expectEqual(content.len, position);
        try testing.expectEqual(.SUCCESS, wasi.fd_seek(stdin, 1, .SET, &position));
        try testing.expectEqual(.SUCCESS, wasi.fd_read(stdin, &iovs, iovs.len, &len));
        try testing.expectEqualStrings(content[1..], buffer[0..len]);
        const written = [_]wasi.ciovec_t{.{ .base = "+", .len = 1 }};
        try testing.expectEqual(.SUCCESS, wasi.fd_write(stdin, &written, written.len, &len));
        try testing.expectEqual(.SUCCESS, wasi.fd_pwrite(stdin, &written, written.len, 0, &len));
        try testing.expectEqual(.SUCCESS, wasi.fd_pread(stdin, &iovs, iovs.len, content.len - 1, &len));
        try testing.expectEqualStrings(&.{ content[content.len - 1], '+' }, buffer[0..len]);
        try testing.expectEqual(.SUCCESS, wasi.fd_sync(stdin));

        try testing.expectEqual(.SUCCESS, wasi.fd_filestat_get(stdin, &filestat));
        try testing.expectEqual(.REGULAR_FILE, filestat.filetype);
        try testing.expectEqual(content.len + 1, filestat.size);
        try testing.expectEqual(.SUCCESS, wasi.fd_fdstat_set_flags(stdin, .{ .APPEND = true }));
        try testing.expectEqual(.SUCCESS, wasi.fd_fdstat_get(stdin, &fdstat));
        try testing.expectEqual(.REGULAR_FILE, fdstat.fs_filetype);
        try testing.expect(fdstat.fs_flags.APPEND);
        try testing.expectEqual(.NOTSOCK, wasi.sock_shutdown(stdin, .{ .RD = true }));
        try testing.expectEqual(.SUCCESS, try pollInput(stdin));
    }

    try testing.expectEqual(.SUCCESS, wasi.fd_close(stdin));
    try testing.expectEqual(.BADF, wasi.fd_close(stdin));
    try testing.expectEqual(.BADF, wasi.fd_read(stdin, &iovs, iovs.len, &len));
    try testing.expectEqual(.BADF, wasi.fd_pread(stdin, &iovs, iovs.len, 0, &len));
    try testing.expectEqual(.BADF, wasi.fd_tell(stdin, &position));
    try testing.expectEqual(.BADF, wasi.fd_filestat_get(stdin, &filestat));
    try testing.expectEqual(.BADF, wasi.fd_fdstat_get(stdin, &fdstat));
    try testing.expectEqual(.BADF, wasi.fd_renumber(stdin, stdin));
    try testing.expectEqual(.BADF, wasi.sock_shutdown(stdin, .{ .RD = true }));
    try testing.expectEqual(.BADF, try pollInput(stdin));
}

/// Waits for input without a limit, and returns the error of the event.
fn pollInput(fd: std.os.wasi.fd_t) !std.os.wasi.errno_t {
    const wasi = std.os.wasi;
    var subscription = std.mem.zeroes(wasi.subscription_t);
    subscription.u.tag = .FD_READ;
    subscription.u.u.fd_read.fd = fd;
    var event: wasi.event_t = undefined;
    var count: usize = undefined;
    try testing.expectEqual(.SUCCESS, wasi.poll_oneoff(&subscription, &event, 1, &count));
    try testing.expectEqual(1, count);
    return event.@"error";
}

fn verifyWasmAllocator() !void {
    const gpa = std.heap.wasm_allocator;

    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(gpa);

    for (0..512) |i| {
        try list.append(gpa, @as(u64, @intCast(i)) *% 0x0102_0304_0506_0708);
    }
    for (list.items, 0..) |val, i| {
        try testing.expectEqual(@as(u64, @intCast(i)) *% 0x0102_0304_0506_0708, val);
    }

    // Multi-page allocation (128 KiB) to exercise memory.grow.
    const big = try gpa.alignedAlloc(u8, .@"16", 128 * 1024);
    defer gpa.free(big);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(big.ptr) % 16);
    @memset(big, 0xA5);
    try testing.expectEqual(@as(u8, 0xA5), big[0]);
    try testing.expectEqual(@as(u8, 0xA5), big[big.len - 1]);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    try verifyTarget();
    try verifyCabiRealloc();
    try verifyStdio(io);

    // Verify CLI arguments passed via `wasmtime run ... wasip3_e2e.wasm arg_one arg_two`.
    var args_list: std.ArrayList([]u8) = .empty;
    defer {
        for (args_list.items) |arg| gpa.free(arg);
        args_list.deinit(gpa);
    }
    var arg_it = try init.minimal.args.iterateAllocator(gpa);
    defer arg_it.deinit();
    while (arg_it.next()) |arg| {
        try args_list.append(gpa, try gpa.dupe(u8, arg));
    }
    try testing.expect(args_list.items.len >= 3);
    try testing.expectEqualStrings("arg_one", args_list.items[1]);
    try testing.expectEqualStrings("arg_two", args_list.items[2]);

    // Verify environment variables passed via `wasmtime run --env TEST_ENV_KEY=wasip3_val`.
    const env_val = init.environ_map.get("TEST_ENV_KEY") orelse return error.MissingExpectedEnvVar;
    try testing.expectEqualStrings("wasip3_val", env_val);

    var minimal_env_map = try init.minimal.environ.createMap(gpa);
    defer minimal_env_map.deinit();
    try testing.expectEqualStrings("wasip3_val", minimal_env_map.get("TEST_ENV_KEY").?);

    try verifyClocks(io);
    try verifyRandom(io);
    try verifyFilesystem(io);
    try verifyWasmAllocator();
    try verifySocketsZig(io);
    if (!builtin.single_threaded) {
        try verifyZigCoopThreads(io);
    }
    if (builtin.link_libc) {
        try verifyLibcCoopPthreads();
        try verifyLibcSockets();
    }
    try verifyReplacedStdin(io);
}

threadlocal var e2e_tls_counter: u32 = 100;
// Size > 64 bytes ensures passive TLS segment `i32.const group_size` exercises multi-byte SLEB encoding.
threadlocal var e2e_tls_pad: [96]u8 = @splat(0x5A);

fn verifyZigCoopThreads(io: Io) !void {
    if (comptime builtin.single_threaded) return;

    // 1. Spawn/join multiple cooperative threads with yield interleaving, concurrent
    //    async stream I/O, and TLS isolation (including >64-byte TLS segment).
    {
        const WorkerCtx = struct {
            io: Io,
            id: u32,
            main_tid: std.Thread.Id,
            worker_tid: std.Thread.Id = 0,
            tls_observed_init: u32 = 0,
            tls_observed_final: u32 = 0,
            tls_pad_ok: bool = false,
            sum: u32 = 0,
            log_mutex: *Io.Mutex,
            steps: *u32,

            fn run(ctx: *@This()) void {
                ctx.worker_tid = std.Thread.getCurrentId();
                ctx.tls_observed_init = e2e_tls_counter;
                const pad_init_ok = e2e_tls_pad[0] == 0x5A and e2e_tls_pad[95] == 0x5A;
                e2e_tls_counter += ctx.id * 10;
                e2e_tls_pad[ctx.id] = @intCast(ctx.id);

                for (0..4) |i| {
                    ctx.log_mutex.lockUncancelable(ctx.io);
                    ctx.steps.* += 1;
                    ctx.log_mutex.unlock(ctx.io);
                    ctx.sum += @intCast(i + 1);
                    std.Thread.yield() catch {};
                }
                // Concurrent async sleep + stdout stream write across cooperative threads.
                ctx.io.sleep(.fromMilliseconds(2), .awake) catch {};
                var msg_buf: [24]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "", .{}) catch "";
                Io.File.stdout().writeStreamingAll(ctx.io, msg) catch {};
                ctx.tls_observed_final = e2e_tls_counter;
                ctx.tls_pad_ok = pad_init_ok and e2e_tls_pad[ctx.id] == @as(u8, @intCast(ctx.id)) and e2e_tls_pad[95] == 0x5A;
            }
        };

        var log_mutex: Io.Mutex = .init;
        var steps: u32 = 0;
        const main_tid = std.Thread.getCurrentId();
        e2e_tls_counter = 777;
        e2e_tls_pad[0] = 0xAA;

        var ctxs: [3]WorkerCtx = undefined;
        var threads: [3]std.Thread = undefined;
        for (0..3) |i| {
            ctxs[i] = .{
                .io = io,
                .id = @intCast(i + 1),
                .main_tid = main_tid,
                .log_mutex = &log_mutex,
                .steps = &steps,
            };
            threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[i]});
        }
        for (&threads) |*t| t.join();

        try testing.expectEqual(@as(u32, 12), steps);
        try testing.expectEqual(@as(u32, 777), e2e_tls_counter);
        try testing.expectEqual(@as(u8, 0xAA), e2e_tls_pad[0]);
        e2e_tls_pad[0] = 0x5A;
        for (ctxs, 0..) |c, i| {
            try testing.expectEqual(@as(u32, 10), c.sum);
            try testing.expect(c.worker_tid != main_tid);
            if (builtin.zig_backend == .stage2_wasm) {
                try testing.expectEqual(@as(u32, 100), c.tls_observed_init);
                try testing.expectEqual(@as(u32, 100 + (@as(u32, @intCast(i + 1)) * 10)), c.tls_observed_final);
                try testing.expect(c.tls_pad_ok);
            }
        }
    }

    // 2. Producer/consumer synchronization via Io.Mutex + Io.Condition + detached threads.
    {
        const Queue = struct {
            mutex: Io.Mutex = .init,
            cond: Io.Condition = .init,
            ready: bool = false,
            value: u32 = 0,
            detached_done: u32 = 0,

            fn producer(self: *@This(), io_arg: Io) void {
                std.Thread.yield() catch {};
                self.mutex.lockUncancelable(io_arg);
                self.value = 12345;
                self.ready = true;
                self.cond.signal(io_arg);
                self.mutex.unlock(io_arg);
            }

            fn detachedWorker(self: *@This(), io_arg: Io) void {
                std.Thread.yield() catch {};
                self.mutex.lockUncancelable(io_arg);
                self.detached_done += 1;
                if (self.detached_done == 2) {
                    self.cond.broadcast(io_arg);
                }
                self.mutex.unlock(io_arg);
            }
        };

        var q: Queue = .{};
        const prod = try std.Thread.spawn(.{}, Queue.producer, .{ &q, io });
        q.mutex.lockUncancelable(io);
        while (!q.ready) {
            q.cond.waitUncancelable(io, &q.mutex);
        }
        const got = q.value;
        q.mutex.unlock(io);
        prod.join();
        try testing.expectEqual(@as(u32, 12345), got);

        for (0..2) |_| {
            const dt = try std.Thread.spawn(.{}, Queue.detachedWorker, .{ &q, io });
            dt.detach();
        }
        q.mutex.lockUncancelable(io);
        while (q.detached_done < 2) {
            q.cond.waitUncancelable(io, &q.mutex);
        }
        q.mutex.unlock(io);
        try testing.expectEqual(@as(u32, 2), q.detached_done);
    }
}

fn verifyLibcCoopPthreads() !void {
    if (comptime !builtin.link_libc) return;

    const PthreadT = ?*anyopaque;
    const PthreadAttr = extern struct { __u: [if (@sizeOf(c_long) == 8) 14 else 9]c_int = @splat(0) };
    const PthreadMutex = extern struct { __u: [if (@sizeOf(c_long) == 8) 10 else 6]c_int = @splat(0) };
    const PthreadMutexAttr = extern struct { __attr: c_uint = 0 };
    const PthreadCond = extern struct { __u: [12]c_int = @splat(0) };
    const PthreadCondAttr = extern struct { __attr: c_uint = 0 };
    const PthreadRwlock = extern struct { __u: [if (@sizeOf(c_long) == 8) 14 else 8]c_int = @splat(0) };
    const PthreadBarrier = extern struct { __u: [if (@sizeOf(c_long) == 8) 8 else 5]c_int = @splat(0) };
    const Ptcb = extern struct {
        __f: ?*const fn (?*anyopaque) callconv(.c) void,
        __x: ?*anyopaque,
        __next: ?*@This(),
    };
    const Timespec = extern struct { tv_sec: c_longlong, tv_nsec: c_long };
    const ClockId = extern struct { id: u32 };

    const C = struct {
        extern "c" const _CLOCK_REALTIME: ClockId;
        extern "c" const _CLOCK_MONOTONIC: ClockId;
        extern "c" fn clock_gettime(clk: *const ClockId, ts: *Timespec) c_int;
        extern "c" fn sched_yield() c_int;
        extern "c" fn __errno_location() *c_int;
        extern "c" fn __wasilibc_task_context_get() ?*anyopaque;
        extern "c" fn __wasilibc_task_context_set(ctx: ?*anyopaque) void;
        extern "c" fn pthread_create(t: *PthreadT, a: ?*const PthreadAttr, f: *const fn (?*anyopaque) callconv(.c) ?*anyopaque, arg: ?*anyopaque) c_int;
        extern "c" fn pthread_join(t: PthreadT, res: ?*?*anyopaque) c_int;
        extern "c" fn pthread_tryjoin_np(t: PthreadT, res: ?*?*anyopaque) c_int;
        extern "c" fn pthread_detach(t: PthreadT) c_int;
        extern "c" fn pthread_exit(res: ?*anyopaque) noreturn;
        extern "c" fn pthread_self() PthreadT;
        extern "c" fn pthread_equal(a: PthreadT, b: PthreadT) c_int;
        extern "c" fn pthread_attr_init(a: *PthreadAttr) c_int;
        extern "c" fn pthread_attr_setdetachstate(a: *PthreadAttr, s: c_int) c_int;
        extern "c" fn pthread_attr_destroy(a: *PthreadAttr) c_int;
        extern "c" fn _pthread_cleanup_push(cb: *Ptcb, f: *const fn (?*anyopaque) callconv(.c) void, x: ?*anyopaque) void;
        extern "c" fn _pthread_cleanup_pop(cb: *Ptcb, run: c_int) void;
        extern "c" fn pthread_mutexattr_init(a: *PthreadMutexAttr) c_int;
        extern "c" fn pthread_mutexattr_settype(a: *PthreadMutexAttr, t: c_int) c_int;
        extern "c" fn pthread_mutexattr_destroy(a: *PthreadMutexAttr) c_int;
        extern "c" fn pthread_mutex_init(m: *PthreadMutex, a: ?*const PthreadMutexAttr) c_int;
        extern "c" fn pthread_mutex_destroy(m: *PthreadMutex) c_int;
        extern "c" fn pthread_mutex_lock(m: *PthreadMutex) c_int;
        extern "c" fn pthread_mutex_trylock(m: *PthreadMutex) c_int;
        extern "c" fn pthread_mutex_timedlock(m: *PthreadMutex, ts: *const Timespec) c_int;
        extern "c" fn pthread_mutex_unlock(m: *PthreadMutex) c_int;
        extern "c" fn pthread_condattr_init(a: *PthreadCondAttr) c_int;
        extern "c" fn pthread_condattr_setclock(a: *PthreadCondAttr, clk: *const ClockId) c_int;
        extern "c" fn pthread_condattr_destroy(a: *PthreadCondAttr) c_int;
        extern "c" fn pthread_cond_init(cv: *PthreadCond, a: ?*const PthreadCondAttr) c_int;
        extern "c" fn pthread_cond_destroy(cv: *PthreadCond) c_int;
        extern "c" fn pthread_cond_wait(cv: *PthreadCond, m: *PthreadMutex) c_int;
        extern "c" fn pthread_cond_timedwait(cv: *PthreadCond, m: *PthreadMutex, ts: *const Timespec) c_int;
        extern "c" fn pthread_cond_signal(cv: *PthreadCond) c_int;
        extern "c" fn pthread_cond_broadcast(cv: *PthreadCond) c_int;
        extern "c" fn pthread_rwlock_init(rw: *PthreadRwlock, a: ?*const anyopaque) c_int;
        extern "c" fn pthread_rwlock_destroy(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_rwlock_rdlock(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_rwlock_tryrdlock(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_rwlock_wrlock(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_rwlock_trywrlock(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_rwlock_unlock(rw: *PthreadRwlock) c_int;
        extern "c" fn pthread_barrier_init(b: *PthreadBarrier, a: ?*const anyopaque, count: c_uint) c_int;
        extern "c" fn pthread_barrier_wait(b: *PthreadBarrier) c_int;
        extern "c" fn pthread_barrier_destroy(b: *PthreadBarrier) c_int;
        extern "c" fn pthread_once(ctrl: *c_int, init_fn: *const fn () callconv(.c) void) c_int;
        extern "c" fn pthread_key_create(k: *c_uint, dtor: ?*const fn (?*anyopaque) callconv(.c) void) c_int;
        extern "c" fn pthread_key_delete(k: c_uint) c_int;
        extern "c" fn pthread_getspecific(k: c_uint) ?*anyopaque;
        extern "c" fn pthread_setspecific(k: c_uint, val: ?*const anyopaque) c_int;
        extern "c" var stdout: *anyopaque;
        extern "c" fn flockfile(f: *anyopaque) void;
        extern "c" fn funlockfile(f: *anyopaque) void;
        extern "c" fn fflush(f: ?*anyopaque) c_int;
    };

    const EBUSY: c_int = 10;
    const EDEADLK: c_int = 16;
    const ETIMEDOUT: c_int = 73;
    const PTHREAD_MUTEX_RECURSIVE: c_int = 1;
    const PTHREAD_MUTEX_ERRORCHECK: c_int = 2;
    const PTHREAD_BARRIER_SERIAL_THREAD: c_int = -1;
    const PTHREAD_CREATE_DETACHED: c_int = 1;

    // 0. Task context slot 0 get/set round-trip.
    var sentinel_ctx: u32 = 0x55AA;
    try testing.expectEqual(@as(?*anyopaque, null), C.__wasilibc_task_context_get());
    C.__wasilibc_task_context_set(&sentinel_ctx);
    try testing.expectEqual(@as(?*anyopaque, &sentinel_ctx), C.__wasilibc_task_context_get());
    C.__wasilibc_task_context_set(null);
    try testing.expectEqual(@as(?*anyopaque, null), C.__wasilibc_task_context_get());

    // 1. pthread_create + join + self + errno isolation + mutex + condvar + cond_timedwait.
    {
        const SyncCtx = struct {
            mutex: PthreadMutex = .{},
            cond: PthreadCond = .{},
            ready: bool = false,
            shared: u32 = 0,
            child_self: PthreadT = null,
            child_errno_after_yield: c_int = 0,

            fn worker(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.child_self = C.pthread_self();
                C.__errno_location().* = 42;
                _ = C.sched_yield();
                self.child_errno_after_yield = C.__errno_location().*;

                _ = C.pthread_mutex_lock(&self.mutex);
                self.shared += 100;
                self.ready = true;
                _ = C.pthread_cond_signal(&self.cond);
                _ = C.pthread_mutex_unlock(&self.mutex);
                return @ptrFromInt(0xBEEF);
            }
        };

        var ctx: SyncCtx = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_init(&ctx.mutex, null));
        var cattr: PthreadCondAttr = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_condattr_init(&cattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_condattr_setclock(&cattr, &C._CLOCK_MONOTONIC));
        try testing.expectEqual(@as(c_int, 0), C.pthread_cond_init(&ctx.cond, &cattr));
        _ = C.pthread_condattr_destroy(&cattr);

        // Verify cond_timedwait expires with ETIMEDOUT when nobody signals.
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&ctx.mutex));
        var now_ts: Timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        try testing.expectEqual(@as(c_int, 0), C.clock_gettime(&C._CLOCK_MONOTONIC, &now_ts));
        var deadline: Timespec = now_ts;
        deadline.tv_nsec += 5 * std.time.ns_per_ms;
        if (deadline.tv_nsec >= std.time.ns_per_s) {
            deadline.tv_sec += 1;
            deadline.tv_nsec -= std.time.ns_per_s;
        }
        try testing.expectEqual(ETIMEDOUT, C.pthread_cond_timedwait(&ctx.cond, &ctx.mutex, &deadline));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&ctx.mutex));

        // Now spawn worker and wait on condvar while verifying per-thread errno isolation.
        C.__errno_location().* = 17;
        var tid: PthreadT = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_create(&tid, null, SyncCtx.worker, &ctx));
        try testing.expectEqual(@as(c_int, 17), C.__errno_location().*);

        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&ctx.mutex));
        while (!ctx.ready) {
            try testing.expectEqual(@as(c_int, 0), C.pthread_cond_wait(&ctx.cond, &ctx.mutex));
        }
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&ctx.mutex));

        var ret: ?*anyopaque = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_join(tid, &ret));
        try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(0xBEEF)), ret);
        try testing.expectEqual(@as(u32, 100), ctx.shared);
        try testing.expectEqual(@as(c_int, 42), ctx.child_errno_after_yield);
        try testing.expectEqual(@as(c_int, 17), C.__errno_location().*);
        try testing.expectEqual(@as(c_int, 0), C.pthread_equal(C.pthread_self(), ctx.child_self));

        try testing.expectEqual(@as(c_int, 0), C.pthread_cond_destroy(&ctx.cond));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_destroy(&ctx.mutex));
    }

    // 2. Recursive & errorcheck mutexes + pthread_exit + cleanup handler + TSD destructors.
    {
        const DtorState = struct {
            var dtor_sum: usize = 0;
            var cleanup_ran: u32 = 0;
            var tsd_key: c_uint = 0;

            fn dtor(val: ?*anyopaque) callconv(.c) void {
                dtor_sum += @intFromPtr(val);
            }

            fn cleanup(raw: ?*anyopaque) callconv(.c) void {
                const ptr: *u32 = @ptrCast(@alignCast(raw.?));
                ptr.* += 1;
            }

            fn nestedExit(val: usize) noreturn {
                C.pthread_exit(@ptrFromInt(val));
            }

            fn worker(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const val = @intFromPtr(raw);
                _ = C.pthread_setspecific(tsd_key, @ptrFromInt(val));
                var cb: Ptcb = undefined;
                C._pthread_cleanup_push(&cb, cleanup, &cleanup_ran);
                _ = C.sched_yield();
                if (C.pthread_getspecific(tsd_key) != @as(?*anyopaque, @ptrFromInt(val))) {
                    @trap();
                }
                nestedExit(val + 1000);
            }
        };

        var mattr: PthreadMutexAttr = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutexattr_init(&mattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_RECURSIVE));
        var rm: PthreadMutex = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_init(&rm, &mattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&rm));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&rm));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&rm));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&rm));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_destroy(&rm));

        try testing.expectEqual(@as(c_int, 0), C.pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_ERRORCHECK));
        var em: PthreadMutex = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_init(&em, &mattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&em));
        try testing.expectEqual(EDEADLK, C.pthread_mutex_lock(&em));
        try testing.expectEqual(EBUSY, C.pthread_mutex_trylock(&em));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&em));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_destroy(&em));
        _ = C.pthread_mutexattr_destroy(&mattr);

        DtorState.dtor_sum = 0;
        DtorState.cleanup_ran = 0;
        try testing.expectEqual(@as(c_int, 0), C.pthread_key_create(&DtorState.tsd_key, DtorState.dtor));

        var t1: PthreadT = null;
        var t2: PthreadT = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_create(&t1, null, DtorState.worker, @ptrFromInt(11)));
        try testing.expectEqual(@as(c_int, 0), C.pthread_create(&t2, null, DtorState.worker, @ptrFromInt(29)));
        var r1: ?*anyopaque = null;
        var r2: ?*anyopaque = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_join(t1, &r1));
        try testing.expectEqual(@as(c_int, 0), C.pthread_join(t2, &r2));
        try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(1011)), r1);
        try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(1029)), r2);
        try testing.expectEqual(@as(usize, 40), DtorState.dtor_sum);
        try testing.expectEqual(@as(u32, 2), DtorState.cleanup_ran);
        try testing.expectEqual(@as(c_int, 0), C.pthread_key_delete(DtorState.tsd_key));
    }

    // 3. Multi-round pthread_barrier_wait (4 threads x 2 rounds) + pthread_once + rwlock + detached attr.
    {
        const BarrierCtx = struct {
            var once_ctrl: c_int = 0;
            var once_count: u32 = 0;

            barrier: PthreadBarrier = .{},
            rwlock: PthreadRwlock = .{},
            serial_round1: u32 = 0,
            serial_round2: u32 = 0,
            phase1_done: u32 = 0,
            phase2_done: u32 = 0,
            rw_writes: u32 = 0,

            fn onceInit() callconv(.c) void {
                _ = C.sched_yield();
                once_count += 1;
            }

            fn worker(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                _ = C.pthread_once(&once_ctrl, onceInit);

                _ = C.pthread_rwlock_rdlock(&self.rwlock);
                _ = C.sched_yield();
                _ = C.pthread_rwlock_unlock(&self.rwlock);

                self.phase1_done += 1;
                const rc1 = C.pthread_barrier_wait(&self.barrier);
                if (rc1 == PTHREAD_BARRIER_SERIAL_THREAD) self.serial_round1 += 1;

                _ = C.pthread_rwlock_wrlock(&self.rwlock);
                self.rw_writes += 1;
                _ = C.pthread_rwlock_unlock(&self.rwlock);

                self.phase2_done += 1;
                const rc2 = C.pthread_barrier_wait(&self.barrier);
                if (rc2 == PTHREAD_BARRIER_SERIAL_THREAD) self.serial_round2 += 1;
                return null;
            }
        };

        BarrierCtx.once_ctrl = 0;
        BarrierCtx.once_count = 0;
        var bctx: BarrierCtx = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_barrier_init(&bctx.barrier, null, 4));
        try testing.expectEqual(@as(c_int, 0), C.pthread_rwlock_init(&bctx.rwlock, null));

        var tids: [3]PthreadT = @splat(null);
        for (&tids) |*t| {
            try testing.expectEqual(@as(c_int, 0), C.pthread_create(t, null, BarrierCtx.worker, &bctx));
        }

        // Main thread acts as the 4th participant.
        _ = BarrierCtx.worker(&bctx);
        for (tids) |t| {
            try testing.expectEqual(@as(c_int, 0), C.pthread_join(t, null));
        }

        try testing.expectEqual(@as(u32, 1), BarrierCtx.once_count);
        try testing.expectEqual(@as(u32, 4), bctx.phase1_done);
        try testing.expectEqual(@as(u32, 4), bctx.phase2_done);
        try testing.expectEqual(@as(u32, 1), bctx.serial_round1);
        try testing.expectEqual(@as(u32, 1), bctx.serial_round2);
        try testing.expectEqual(@as(u32, 4), bctx.rw_writes);
        try testing.expectEqual(@as(c_int, 0), C.pthread_barrier_destroy(&bctx.barrier));
        try testing.expectEqual(@as(c_int, 0), C.pthread_rwlock_destroy(&bctx.rwlock));

        // Detached pthread_create via PTHREAD_CREATE_DETACHED + pthread_cond_broadcast.
        const DetCtx = struct {
            mutex: PthreadMutex = .{},
            cond: PthreadCond = .{},
            done: u32 = 0,
            fn run(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                _ = C.sched_yield();
                _ = C.pthread_mutex_lock(&self.mutex);
                self.done += 1;
                if (self.done == 2) _ = C.pthread_cond_broadcast(&self.cond);
                _ = C.pthread_mutex_unlock(&self.mutex);
                return null;
            }
        };
        var dctx: DetCtx = .{};
        var dattr: PthreadAttr = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_attr_init(&dattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_attr_setdetachstate(&dattr, PTHREAD_CREATE_DETACHED));
        for (0..2) |_| {
            var dt: PthreadT = null;
            try testing.expectEqual(@as(c_int, 0), C.pthread_create(&dt, &dattr, DetCtx.run, &dctx));
        }
        _ = C.pthread_attr_destroy(&dattr);
        _ = C.pthread_mutex_lock(&dctx.mutex);
        while (dctx.done < 2) {
            _ = C.pthread_cond_wait(&dctx.cond, &dctx.mutex);
        }
        _ = C.pthread_mutex_unlock(&dctx.mutex);
        try testing.expectEqual(@as(u32, 2), dctx.done);
    }

    // 4. Post-activation timed waits (cond_timedwait timeout + wake, mutex_timedlock timeout),
    //    pthread_tryjoin_np (EBUSY -> 0), cooperative stdio flockfile, and immediate barrier destroy.
    {
        var mutex: PthreadMutex = .{};
        var cond: PthreadCond = .{};
        var cattr: PthreadCondAttr = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_init(&mutex, null));
        try testing.expectEqual(@as(c_int, 0), C.pthread_condattr_init(&cattr));
        try testing.expectEqual(@as(c_int, 0), C.pthread_condattr_setclock(&cattr, &C._CLOCK_MONOTONIC));
        try testing.expectEqual(@as(c_int, 0), C.pthread_cond_init(&cond, &cattr));
        _ = C.pthread_condattr_destroy(&cattr);

        // 4a. Post-activation pthread_cond_timedwait ETIMEDOUT (exercises p3.futexTimedWait).
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&mutex));
        var now_ts: Timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        try testing.expectEqual(@as(c_int, 0), C.clock_gettime(&C._CLOCK_MONOTONIC, &now_ts));
        var dl = now_ts;
        dl.tv_nsec += 5 * std.time.ns_per_ms;
        if (dl.tv_nsec >= std.time.ns_per_s) {
            dl.tv_sec += 1;
            dl.tv_nsec -= std.time.ns_per_s;
        }
        try testing.expectEqual(ETIMEDOUT, C.pthread_cond_timedwait(&cond, &mutex, &dl));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&mutex));

        // 4b. Post-activation pthread_cond_timedwait woken before deadline + tryjoin_np + mutex_timedlock.
        const TimedCtx = struct {
            mutex: *PthreadMutex,
            cond: *PthreadCond,
            signaled: bool = false,
            hold_lock: PthreadMutex = .{},
            locked_by_child: bool = false,
            release_child: bool = false,
            child_tls_ok: bool = false,
            stdio_done: bool = false,

            fn worker(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                // Verify Zig TLS isolation inside a pthread_create worker when compiled multi-threaded.
                if (comptime !builtin.single_threaded and builtin.zig_backend == .stage2_wasm) {
                    const init_ok = e2e_tls_counter == 100 and e2e_tls_pad[0] == 0x5A;
                    e2e_tls_counter = 4321;
                    _ = C.sched_yield();
                    self.child_tls_ok = init_ok and e2e_tls_counter == 4321;
                } else {
                    self.child_tls_ok = true;
                }

                // Exercise cooperative stdio locking across suspension points.
                C.flockfile(C.stdout);
                _ = C.sched_yield();
                _ = C.fflush(C.stdout);
                C.funlockfile(C.stdout);
                self.stdio_done = true;

                // Signal condvar before main's deadline.
                _ = C.pthread_mutex_lock(self.mutex);
                self.signaled = true;
                _ = C.pthread_cond_signal(self.cond);
                _ = C.pthread_mutex_unlock(self.mutex);

                // Hold hold_lock while main tests pthread_mutex_timedlock(ETIMEDOUT) and tryjoin_np(EBUSY).
                _ = C.pthread_mutex_lock(&self.hold_lock);
                self.locked_by_child = true;
                while (!self.release_child) {
                    _ = C.sched_yield();
                }
                _ = C.pthread_mutex_unlock(&self.hold_lock);
                return @ptrFromInt(0xCAFE);
            }
        };

        var tctx: TimedCtx = .{ .mutex = &mutex, .cond = &cond };
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_init(&tctx.hold_lock, null));
        e2e_tls_counter = 888;
        var wt: PthreadT = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_create(&wt, null, TimedCtx.worker, &tctx));

        // Wait on cond_timedwait with generous 5-second deadline; worker signals immediately.
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_lock(&mutex));
        try testing.expectEqual(@as(c_int, 0), C.clock_gettime(&C._CLOCK_MONOTONIC, &now_ts));
        var long_dl = now_ts;
        long_dl.tv_sec += 5;
        while (!tctx.signaled) {
            try testing.expectEqual(@as(c_int, 0), C.pthread_cond_timedwait(&cond, &mutex, &long_dl));
        }
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_unlock(&mutex));

        while (!tctx.locked_by_child) _ = C.sched_yield();
        // Worker is still running: tryjoin_np must return EBUSY.
        try testing.expectEqual(EBUSY, C.pthread_tryjoin_np(wt, null));

        // Worker holds hold_lock: mutex_timedlock must expire with ETIMEDOUT.
        var rt_now: Timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
        try testing.expectEqual(@as(c_int, 0), C.clock_gettime(&C._CLOCK_REALTIME, &rt_now));
        var rt_dl = rt_now;
        rt_dl.tv_nsec += 5 * std.time.ns_per_ms;
        if (rt_dl.tv_nsec >= std.time.ns_per_s) {
            rt_dl.tv_sec += 1;
            rt_dl.tv_nsec -= std.time.ns_per_s;
        }
        try testing.expectEqual(ETIMEDOUT, C.pthread_mutex_timedlock(&tctx.hold_lock, &rt_dl));

        tctx.release_child = true;
        var wret: ?*anyopaque = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_join(wt, &wret));
        try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(0xCAFE)), wret);
        try testing.expect(tctx.child_tls_ok);
        try testing.expect(tctx.stdio_done);
        try testing.expectEqual(@as(u32, 888), e2e_tls_counter);
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_destroy(&tctx.hold_lock));
        try testing.expectEqual(@as(c_int, 0), C.pthread_cond_destroy(&cond));
        try testing.expectEqual(@as(c_int, 0), C.pthread_mutex_destroy(&mutex));

        // 4c. Serial thread immediately destroys barrier after pthread_barrier_wait (_b_leaving safety).
        const DestroyBarCtx = struct {
            bar: PthreadBarrier = .{},
            destroyed: bool = false,
            fn run(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (C.pthread_barrier_wait(&self.bar) == PTHREAD_BARRIER_SERIAL_THREAD) {
                    if (C.pthread_barrier_destroy(&self.bar) != 0) @trap();
                    self.destroyed = true;
                }
                return null;
            }
        };
        var dbctx: DestroyBarCtx = .{};
        try testing.expectEqual(@as(c_int, 0), C.pthread_barrier_init(&dbctx.bar, null, 2));
        var bt: PthreadT = null;
        try testing.expectEqual(@as(c_int, 0), C.pthread_create(&bt, null, DestroyBarCtx.run, &dbctx));
        _ = DestroyBarCtx.run(&dbctx);
        try testing.expectEqual(@as(c_int, 0), C.pthread_join(bt, null));
        try testing.expect(dbctx.destroyed);

        // 4d. 3-thread contended flockfile stress (ensures MAYBE_WAITERS is preserved across wakeups).
        {
            const ContendCtx = struct {
                completed: u32 = 0,
                fn run(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
                    const self: *@This() = @ptrCast(@alignCast(raw.?));
                    C.flockfile(C.stdout);
                    _ = C.sched_yield();
                    self.completed += 1;
                    C.funlockfile(C.stdout);
                    return null;
                }
            };
            var cctx: ContendCtx = .{};
            C.flockfile(C.stdout);
            var ct1: PthreadT = null;
            var ct2: PthreadT = null;
            try testing.expectEqual(@as(c_int, 0), C.pthread_create(&ct1, null, ContendCtx.run, &cctx));
            try testing.expectEqual(@as(c_int, 0), C.pthread_create(&ct2, null, ContendCtx.run, &cctx));
            // Let both workers enqueue on stdout's lock before unlocking.
            _ = C.sched_yield();
            _ = C.sched_yield();
            C.funlockfile(C.stdout);
            try testing.expectEqual(@as(c_int, 0), C.pthread_join(ct1, null));
            try testing.expectEqual(@as(c_int, 0), C.pthread_join(ct2, null));
            try testing.expectEqual(@as(u32, 2), cctx.completed);
        }

        // 4e. Unified std.Thread + libc pthread identity when compiled multi-threaded with -lc.
        if (comptime !builtin.single_threaded) {
            const MixCtx = struct {
                main_pt: PthreadT,
                child_pt: PthreadT = null,
                child_errno: c_int = 0,
                fn run(self: *@This()) void {
                    self.child_pt = C.pthread_self();
                    C.__errno_location().* = 91;
                    std.Thread.yield() catch {};
                    self.child_errno = C.__errno_location().*;
                }
            };
            C.__errno_location().* = 23;
            var mctx: MixCtx = .{ .main_pt = C.pthread_self() };
            const th = try std.Thread.spawn(.{}, MixCtx.run, .{&mctx});
            th.join();
            try testing.expectEqual(@as(c_int, 0), C.pthread_equal(mctx.main_pt, mctx.child_pt));
            try testing.expectEqual(@as(c_int, 91), mctx.child_errno);
            try testing.expectEqual(@as(c_int, 23), C.__errno_location().*);
        }
    }
}

test "wasip3 target tags" {
    try verifyTarget();
}

test "wasip3 cabi_realloc" {
    try verifyCabiRealloc();
}

test "wasip3 stdio writes" {
    try verifyStdio(testing.io);
}

test "wasip3 args and environ" {
    if (!builtin.link_libc) {
        const args: std.process.Args = .{ .vector = {} };
        var arg_it = try args.iterateAllocator(testing.allocator);
        defer arg_it.deinit();
        const arg0 = arg_it.next() orelse return error.MissingArgv0;
        try testing.expect(arg0.len > 0);
    }

    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    if (env_map.get("TEST_ENV_KEY")) |val| {
        try testing.expectEqualStrings("wasip3_val", val);
    }
}

test "wasip3 clocks and sleep" {
    try verifyClocks(testing.io);
}

test "wasip3 cryptographic random" {
    try verifyRandom(testing.io);
}

test "wasip3 filesystem operations" {
    try verifyFilesystem(testing.io);
}

test "wasip3 dynamic memory allocation" {
    try verifyWasmAllocator();
}

test "wasip3 cooperative std.Thread" {
    if (builtin.single_threaded) return error.SkipZigTest;
    try verifyZigCoopThreads(testing.io);
}

test "wasip3 cooperative libc pthreads" {
    if (!builtin.link_libc) return error.SkipZigTest;
    try verifyLibcCoopPthreads();
}

test "wasip3 sockets and DNS (Zig std.Io.net & p3)" {
    try verifySocketsZig(testing.io);
}

test "wasip3 sockets and DNS (POSIX libc)" {
    if (!builtin.link_libc) return error.SkipZigTest;
    try verifyLibcSockets();
}

test "wasip3 replaced standard input" {
    try verifyReplacedStdin(testing.io);
}

fn verifySocketsZig(io: Io) !void {
    const wasi = std.os.wasi;
    const p3 = wasi.p3;
    const IpAddress = Io.net.IpAddress;

    // 1. std.Io.net TCP loopback (IPv4 and IPv6)
    const tcp_addrs = [_]IpAddress{
        .{ .ip4 = .loopback(0) },
        .{ .ip6 = .loopback(0) },
    };
    for (tcp_addrs) |bind_addr| {
        var server = IpAddress.listen(&bind_addr, io, .{ .reuse_address = true }) catch |err| {
            // Allow IPv6 skip only if host kernel disables IPv6.
            if (bind_addr == .ip6 and (err == error.AddressUnavailable or err == error.AddressFamilyUnsupported)) continue;
            return err;
        };
        defer server.deinit(io);
        try testing.expect(server.socket.address.getPort() != 0);

        // Verify fd_filestat_get, fd_fdstat_get, and fd_seek(.SPIPE) on socket fd.
        var st: wasi.filestat_t = undefined;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_filestat_get(server.socket.handle, &st));
        try testing.expectEqual(wasi.filetype_t.SOCKET_STREAM, st.filetype);
        var fdstat: wasi.fdstat_t = undefined;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_fdstat_get(server.socket.handle, &fdstat));
        try testing.expectEqual(wasi.filetype_t.SOCKET_STREAM, fdstat.fs_filetype);
        var seek_pos: wasi.filesize_t = 0;
        try testing.expectEqual(wasi.errno_t.SPIPE, wasi.fd_seek(server.socket.handle, 0, .CUR, &seek_pos));

        var client = try IpAddress.connect(&server.socket.address, io, .{ .mode = .stream });
        defer client.close(io);

        var accepted = try server.accept(io);
        defer accepted.close(io);

        // poll_oneoff: timeout fires when no bytes are available yet.
        {
            var subs = [2]wasi.subscription_t{
                std.mem.zeroes(wasi.subscription_t),
                std.mem.zeroes(wasi.subscription_t),
            };
            subs[0].userdata = 101;
            subs[0].u.tag = .FD_READ;
            subs[0].u.u.fd_read.fd = accepted.socket.handle;
            subs[1].userdata = 202;
            subs[1].u.tag = .CLOCK;
            subs[1].u.u.clock.id = .MONOTONIC;
            subs[1].u.u.clock.timeout = 5 * std.time.ns_per_ms;

            var evs: [2]wasi.event_t = undefined;
            var nev: usize = 0;
            try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.poll_oneoff(&subs[0], &evs[0], 2, &nev));
            try testing.expect(nev >= 1);
            try testing.expectEqual(wasi.eventtype_t.CLOCK, evs[0].type);
            try testing.expectEqual(@as(wasi.userdata_t, 202), evs[0].userdata);
        }

        // Write via Stream.writer -> verify poll_oneoff(.FD_READ) readiness -> peek via sock_recv -> read via Stream.reader.
        var wbuf: [64]u8 = undefined;
        var writer = client.writer(io, &wbuf);
        try writer.interface.writeAll("hello-std-io-tcp!");
        try writer.interface.flush();

        {
            var subs = [2]wasi.subscription_t{
                std.mem.zeroes(wasi.subscription_t),
                std.mem.zeroes(wasi.subscription_t),
            };
            subs[0].userdata = 303;
            subs[0].u.tag = .FD_READ;
            subs[0].u.u.fd_read.fd = accepted.socket.handle;
            subs[1].userdata = 404;
            subs[1].u.tag = .CLOCK;
            subs[1].u.u.clock.id = .MONOTONIC;
            subs[1].u.u.clock.timeout = 2 * std.time.ns_per_s;

            var evs: [2]wasi.event_t = undefined;
            var nev: usize = 0;
            try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.poll_oneoff(&subs[0], &evs[0], 2, &nev));
            var saw_read = false;
            for (evs[0..nev]) |ev| {
                if (ev.type == .FD_READ and ev.userdata == 303) {
                    try testing.expectEqual(wasi.errno_t.SUCCESS, ev.@"error");
                    try testing.expect(ev.fd_readwrite.nbytes > 0);
                    saw_read = true;
                }
            }
            try testing.expect(saw_read);
        }

        // Preview 1 sock_recv MSG_PEEK should not consume bytes.
        var peek_buf: [32]u8 = undefined;
        var peek_iov = wasi.iovec_t{ .base = &peek_buf, .len = peek_buf.len };
        var peek_n: usize = 0;
        var peek_flags: wasi.roflags_t = 0;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.sock_recv(accepted.socket.handle, (&peek_iov)[0..1], 1, wasi.SOCK.RECV_PEEK, &peek_n, &peek_flags));
        try testing.expectEqualStrings("hello-std-io-tcp!", peek_buf[0..peek_n]);

        // Stream.reader reads the exact same bytes after peek.
        var rbuf: [64]u8 = undefined;
        var reader = accepted.reader(io, &rbuf);
        var got: [17]u8 = undefined;
        try reader.interface.readSliceAll(&got);
        try testing.expectEqualStrings("hello-std-io-tcp!", &got);

        // Reply via Preview 1 sock_send and read via fd_read.
        const reply = "pong-tcp";
        var reply_iov = wasi.ciovec_t{ .base = reply.ptr, .len = reply.len };
        var sent_n: usize = 0;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.sock_send(accepted.socket.handle, (&reply_iov)[0..1], 1, 0, &sent_n));
        try testing.expectEqual(reply.len, sent_n);

        var reply_buf: [32]u8 = undefined;
        var reply_riov = wasi.iovec_t{ .base = &reply_buf, .len = reply_buf.len };
        var reply_nr: usize = 0;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_read(client.socket.handle, (&reply_riov)[0..1], 1, &reply_nr));
        try testing.expectEqualStrings(reply, reply_buf[0..reply_nr]);

        // Shutdown write half -> peer sees EOF (0 bytes).
        try client.shutdown(io, .send);
        var eof_buf: [8]u8 = undefined;
        var eof_iov = wasi.iovec_t{ .base = &eof_buf, .len = eof_buf.len };
        var eof_n: usize = 99;
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_read(accepted.socket.handle, (&eof_iov)[0..1], 1, &eof_n));
        try testing.expectEqual(@as(usize, 0), eof_n);
    }

    // 2. std.Io.net UDP loopback (IPv4 and IPv6)
    const udp_addrs = [_]IpAddress{
        .{ .ip4 = .loopback(0) },
        .{ .ip6 = .loopback(0) },
    };
    for (udp_addrs) |bind_addr| {
        var sock_a = IpAddress.bind(&bind_addr, io, .{ .mode = .dgram }) catch |err| {
            if (bind_addr == .ip6 and (err == error.AddressUnavailable or err == error.AddressFamilyUnsupported)) continue;
            return err;
        };
        defer sock_a.close(io);
        var sock_b = try IpAddress.bind(&bind_addr, io, .{ .mode = .dgram });
        defer sock_b.close(io);

        try sock_b.send(io, &sock_a.address, "udp-std-io-msg");
        var ubuf: [64]u8 = undefined;
        const incoming = try sock_a.receive(io, &ubuf);
        try testing.expectEqualStrings("udp-std-io-msg", incoming.data);
        try testing.expectEqual(sock_b.address.getPort(), incoming.from.getPort());
    }

    // 3. std.Io.net.HostName.lookup + p3.resolveAddresses
    {
        var ips: [16]p3.IpAddress = undefined;
        var nips: usize = 0;
        try testing.expectEqual(p3.LookupError.success, p3.resolveAddresses("localhost", &ips, &nips));
        try testing.expect(nips >= 1);

        var q_buf: [16]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&q_buf);
        const host = try Io.net.HostName.init("localhost");
        var canon_buf: [Io.net.HostName.max_len]u8 = undefined;
        try host.lookup(io, &queue, .{ .port = 8080, .canonical_name_buffer = &canon_buf });
        var found_addr = false;
        while (queue.getOneUncancelable(io)) |item| {
            switch (item) {
                .address => |a| {
                    try testing.expectEqual(@as(u16, 8080), a.getPort());
                    found_addr = true;
                },
                .canonical_name => |cn| {
                    try testing.expectEqualStrings("localhost", cn.bytes);
                },
            }
        } else |err| switch (err) {
            error.Closed => {},
        }
        try testing.expect(found_addr);
    }

    // 4. Cooperative multi-threaded TCP echo via std.Thread + std.Io.net
    // 4. Cooperative multi-threaded TCP echo + shutdown(SHUT_RD) wakeup via std.Thread + std.Io.net
    if (comptime !builtin.single_threaded) {
        const payload = "coop-thread-echo";
        const EchoCtx = struct {
            io: Io,
            server: *Io.net.Server,
            ok: bool = false,
            fn run(self: *@This()) void {
                var conn = self.server.accept(self.io) catch return;
                defer conn.close(self.io);
                var buf: [payload.len]u8 = undefined;
                var got_n: usize = 0;
                while (got_n < buf.len) {
                    var iov = wasi.iovec_t{ .base = buf[got_n..].ptr, .len = buf.len - got_n };
                    var nr: usize = 0;
                    if (wasi.fd_read(conn.socket.handle, (&iov)[0..1], 1, &nr) != .SUCCESS or nr == 0) return;
                    got_n += nr;
                }
                var sent_n: usize = 0;
                while (sent_n < got_n) {
                    var ciov = wasi.ciovec_t{ .base = buf[sent_n..].ptr, .len = got_n - sent_n };
                    var nw: usize = 0;
                    if (wasi.fd_write(conn.socket.handle, (&ciov)[0..1], 1, &nw) != .SUCCESS or nw == 0) return;
                    sent_n += nw;
                }
                self.ok = true;
            }
        };
        const lo4: IpAddress = .{ .ip4 = .loopback(0) };
        var server = try IpAddress.listen(&lo4, io, .{ .reuse_address = true });
        defer server.deinit(io);
        var ectx: EchoCtx = .{ .io = io, .server = &server };
        const th = try std.Thread.spawn(.{}, EchoCtx.run, .{&ectx});
        std.Thread.yield() catch {};
        var cli = try IpAddress.connect(&server.socket.address, io, .{ .mode = .stream });
        defer cli.close(io);
        var sent_n: usize = 0;
        while (sent_n < payload.len) {
            var ciov = wasi.ciovec_t{ .base = payload.ptr + sent_n, .len = payload.len - sent_n };
            var nw: usize = 0;
            try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_write(cli.socket.handle, (&ciov)[0..1], 1, &nw));
            sent_n += nw;
        }
        var rbuf: [payload.len]u8 = undefined;
        var got_n: usize = 0;
        while (got_n < rbuf.len) {
            var riov = wasi.iovec_t{ .base = rbuf[got_n..].ptr, .len = rbuf.len - got_n };
            var nr: usize = 0;
            try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.fd_read(cli.socket.handle, (&riov)[0..1], 1, &nr));
            try testing.expect(nr > 0);
            got_n += nr;
        }
        try testing.expectEqualStrings(payload, &rbuf);
        th.join();
        try testing.expect(ectx.ok);

        // Regression test: shutdown(SHUT_RD) from another thread wakes a blocked reader without deadlocking.
        var cli2 = try IpAddress.connect(&server.socket.address, io, .{ .mode = .stream });
        defer cli2.close(io);
        var acc2 = try server.accept(io);
        defer acc2.close(io);
        const WakeCtx = struct {
            fd: wasi.fd_t,
            done: bool = false,
            nread: usize = 99,
            err: wasi.errno_t = .IO,
            fn run(self: *@This()) void {
                var b: [16]u8 = undefined;
                var iov = wasi.iovec_t{ .base = &b, .len = b.len };
                self.err = wasi.fd_read(self.fd, (&iov)[0..1], 1, &self.nread);
                self.done = true;
            }
        };
        var wctx: WakeCtx = .{ .fd = acc2.socket.handle };
        const wth = try std.Thread.spawn(.{}, WakeCtx.run, .{&wctx});
        std.Thread.yield() catch {};
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.sock_shutdown(acc2.socket.handle, .{ .RD = true }));
        wth.join();
        try testing.expect(wctx.done);
        try testing.expectEqual(wasi.errno_t.SUCCESS, wctx.err);
        try testing.expectEqual(@as(usize, 0), wctx.nread);

        // Regression test: shutdown(SHUT_RD) from another thread wakes a blocked poll_oneoff(FD_READ).
        var cli3 = try IpAddress.connect(&server.socket.address, io, .{ .mode = .stream });
        defer cli3.close(io);
        var acc3 = try server.accept(io);
        defer acc3.close(io);
        const PollWakeCtx = struct {
            fd: wasi.fd_t,
            done: bool = false,
            nev: usize = 0,
            err: wasi.errno_t = .IO,
            fn run(self: *@This()) void {
                const sub = wasi.subscription_t{
                    .userdata = 99,
                    .u = .{ .tag = .FD_READ, .u = .{ .fd_read = .{ .fd = self.fd } } },
                };
                var ev: wasi.event_t = undefined;
                self.err = wasi.poll_oneoff(&sub, &ev, 1, &self.nev);
                self.done = true;
            }
        };
        var pwctx: PollWakeCtx = .{ .fd = acc3.socket.handle };
        const pwth = try std.Thread.spawn(.{}, PollWakeCtx.run, .{&pwctx});
        std.Thread.yield() catch {};
        try testing.expectEqual(wasi.errno_t.SUCCESS, wasi.sock_shutdown(acc3.socket.handle, .{ .RD = true }));
        pwth.join();
        try testing.expect(pwctx.done);
        try testing.expectEqual(wasi.errno_t.SUCCESS, pwctx.err);
        try testing.expectEqual(@as(usize, 1), pwctx.nev);
    }
}

fn verifyLibcSockets() !void {
    if (comptime !builtin.link_libc) return;

    const c = std.c;
    const SockaddrIn = c.sockaddr.in;
    const SockaddrIn6 = c.sockaddr.in6;
    const SockaddrStorage = c.sockaddr.storage;
    const Addrinfo = c.addrinfo;
    const Timeval = extern struct { tv_sec: i64, tv_usec: i64 };
    const FdSet = extern struct { __nfds: usize = 0, __fds: [1024]c_int = @splat(0) };

    const C = struct {
        extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
        extern "c" fn bind(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
        extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
        extern "c" fn connect(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
        extern "c" fn accept(fd: c_int, addr: ?*anyopaque, addrlen: ?*u32) c_int;
        extern "c" fn accept4(fd: c_int, addr: ?*anyopaque, addrlen: ?*u32, flags: c_int) c_int;
        extern "c" fn getsockname(fd: c_int, addr: *anyopaque, addrlen: *u32) c_int;
        extern "c" fn getpeername(fd: c_int, addr: *anyopaque, addrlen: *u32) c_int;
        extern "c" fn send(fd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
        extern "c" fn sendto(fd: c_int, buf: [*]const u8, len: usize, flags: c_int, addr: ?*const anyopaque, addrlen: u32) isize;
        extern "c" fn sendmsg(fd: c_int, msg: *const c.msghdr_const, flags: c_int) isize;
        extern "c" fn recv(fd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
        extern "c" fn recvfrom(fd: c_int, buf: [*]u8, len: usize, flags: c_int, addr: ?*anyopaque, addrlen: ?*u32) isize;
        extern "c" fn recvmsg(fd: c_int, msg: *c.msghdr, flags: c_int) isize;
        extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
        extern "c" fn getsockopt(fd: c_int, level: c_int, optname: c_int, optval: *anyopaque, optlen: *u32) c_int;
        extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
        extern "c" fn poll(fds: [*]c.pollfd, nfds: usize, timeout: c_int) c_int;
        extern "c" fn select(nfds: c_int, rfds: ?*FdSet, wfds: ?*FdSet, efds: ?*FdSet, tv: ?*Timeval) c_int;
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
        extern "c" fn ioctl(fd: c_int, req: c_int, ...) c_int;
        extern "c" fn close(fd: c_int) c_int;
        extern "c" fn fstat(fd: c_int, st: *c.Stat) c_int;
        extern "c" fn getaddrinfo(node: ?[*:0]const u8, serv: ?[*:0]const u8, hints: ?*const Addrinfo, res: *?*Addrinfo) c_int;
        extern "c" fn freeaddrinfo(res: ?*Addrinfo) void;
        extern "c" fn getnameinfo(sa: *const anyopaque, salen: u32, host: ?[*]u8, hostlen: u32, serv: ?[*]u8, servlen: u32, flags: c_int) c_int;
        extern "c" fn gai_strerror(err: c_int) [*:0]const u8;
        extern "c" fn htons(v: u16) u16;
        extern "c" fn ntohs(v: u16) u16;
        extern "c" fn inet_pton(af: c_int, src: [*:0]const u8, dst: *anyopaque) c_int;
    };

    const FIONREAD: c_int = 1;
    const FIONBIO: c_int = 2;

    // 1. POSIX TCP IPv4: socket, options, bind, getsockname, listen, non-blocking connect,
    //    accept4(SOCK_NONBLOCK), getpeername, send/recv (MSG_PEEK, MSG_WAITALL, sendmsg/recvmsg),
    //    SO_RCVTIMEO, poll, select, fcntl, ioctl, shutdown, fstat.
    {
        const srv = C.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        try testing.expect(srv >= 3);
        defer _ = C.close(srv);

        // fstat identifies socket mode (S_IFSOCK).
        var st: c.Stat = undefined;
        try testing.expectEqual(@as(c_int, 0), C.fstat(srv, &st));
        try testing.expect(c.S.ISSOCK(st.mode));

        // getsockname on unbound socket returns 0.0.0.0:0.
        var unbound_sa: SockaddrIn = undefined;
        var unbound_len: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getsockname(srv, &unbound_sa, &unbound_len));
        try testing.expectEqual(@as(u16, c.AF.INET), unbound_sa.family);
        try testing.expectEqual(@as(u16, 0), unbound_sa.port);

        // Socket options get/set.
        var oval: c_int = 1;
        var olen: u32 = @sizeOf(c_int);
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.SOCKET, c.SO.REUSEADDR, &oval, @sizeOf(c_int)));
        oval = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.TYPE, &oval, &olen));
        try testing.expectEqual(@as(c_int, c.SOCK.STREAM), oval);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.DOMAIN, &oval, &olen));
        try testing.expectEqual(@as(c_int, c.AF.INET), oval);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.PROTOCOL, &oval, &olen));
        try testing.expectEqual(@as(c_int, c.IPPROTO.TCP), oval);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.ACCEPTCONN, &oval, &olen));
        try testing.expectEqual(@as(c_int, 0), oval);

        oval = 1;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.SOCKET, c.SO.KEEPALIVE, &oval, @sizeOf(c_int)));
        oval = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.KEEPALIVE, &oval, &olen));
        try testing.expectEqual(@as(c_int, 1), oval);

        var ttl: c_int = 42;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.IP, c.IP.TTL, &ttl, @sizeOf(c_int)));
        ttl = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.IP, c.IP.TTL, &ttl, &olen));
        try testing.expectEqual(@as(c_int, 42), ttl);

        var ka_idle: c_int = 30;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.TCP, c.TCP.KEEPIDLE, &ka_idle, @sizeOf(c_int)));
        ka_idle = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.TCP, c.TCP.KEEPIDLE, &ka_idle, &olen));
        try testing.expectEqual(@as(c_int, 30), ka_idle);

        var ka_intvl: c_int = 10;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.TCP, c.TCP.KEEPINTVL, &ka_intvl, @sizeOf(c_int)));
        ka_intvl = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.TCP, c.TCP.KEEPINTVL, &ka_intvl, &olen));
        try testing.expectEqual(@as(c_int, 10), ka_intvl);

        var ka_cnt: c_int = 5;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.TCP, c.TCP.KEEPCNT, &ka_cnt, @sizeOf(c_int)));
        ka_cnt = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.TCP, c.TCP.KEEPCNT, &ka_cnt, &olen));
        try testing.expectEqual(@as(c_int, 5), ka_cnt);

        var buf_sz: c_int = 65536;
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.SOCKET, c.SO.RCVBUF, &buf_sz, @sizeOf(c_int)));
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(srv, c.SOL.SOCKET, c.SO.SNDBUF, &buf_sz, @sizeOf(c_int)));
        var got_buf: c_int = 0;
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.RCVBUF, &got_buf, &olen));
        try testing.expect(got_buf > 0);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.SNDBUF, &got_buf, &olen));
        try testing.expect(got_buf > 0);

        // Bind to 127.0.0.1:0 & listen.
        var sin: SockaddrIn = .{ .family = c.AF.INET, .port = 0, .addr = 0 };
        try testing.expectEqual(@as(c_int, 1), C.inet_pton(c.AF.INET, "127.0.0.1", &sin.addr));
        try testing.expectEqual(@as(c_int, 0), C.bind(srv, &sin, @sizeOf(SockaddrIn)));
        var slen: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getsockname(srv, &sin, &slen));
        try testing.expect(C.ntohs(sin.port) != 0);
        try testing.expectEqual(@as(c_int, 0), C.listen(srv, 16));
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(srv, c.SOL.SOCKET, c.SO.ACCEPTCONN, &oval, &olen));
        try testing.expectEqual(@as(c_int, 1), oval);

        // Idle listening socket polled for POLLIN | POLLOUT must time out (no fabricated POLLHUP).
        var idle_lpfd = [1]c.pollfd{.{ .fd = srv, .events = c.POLL.IN | c.POLL.OUT, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 0), C.poll(&idle_lpfd, 1, 5));
        try testing.expectEqual(@as(i16, 0), idle_lpfd[0].revents);

        // Non-blocking connect + poll(POLLIN) must not report spurious POLLIN; poll(POLLOUT) + SO_ERROR == 0.
        const cli = C.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.NONBLOCK, 0);
        try testing.expect(cli >= 3);
        defer _ = C.close(cli);

        const crc = C.connect(cli, &sin, @sizeOf(SockaddrIn));
        if (crc != 0) {
            try testing.expectEqual(@as(c_int, @backingInt(c.E.INPROGRESS)), c._errno().*);
            var cpfd_in = [1]c.pollfd{.{ .fd = cli, .events = c.POLL.IN, .revents = 0 }};
            try testing.expectEqual(@as(c_int, 0), C.poll(&cpfd_in, 1, 10));
            var cpfd = [1]c.pollfd{.{ .fd = cli, .events = c.POLL.OUT, .revents = 0 }};
            try testing.expectEqual(@as(c_int, 1), C.poll(&cpfd, 1, 2000));
            try testing.expect((cpfd[0].revents & c.POLL.OUT) != 0);
        }
        var so_err: c_int = -1;
        olen = @sizeOf(c_int);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(cli, c.SOL.SOCKET, c.SO.ERROR, &so_err, &olen));
        try testing.expectEqual(@as(c_int, 0), so_err);
        // getsockopt fails if the buffer is too small for the option.
        var tiny_opt: [1]u8 = .{0};
        var tiny_len: u32 = 1;
        try testing.expectEqual(@as(c_int, -1), C.getsockopt(cli, c.SOL.SOCKET, c.SO.TYPE, &tiny_opt, &tiny_len));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.INVAL)), c._errno().*);
        try testing.expectEqual(@as(u32, 1), tiny_len);

        // Clear O_NONBLOCK on cli via fcntl(F_SETFL).
        const fl = C.fcntl(cli, c.F.GETFL);
        try testing.expect(fl >= 0);
        try testing.expectEqual(@as(c_int, 0), C.fcntl(cli, c.F.SETFL, fl & ~@as(c_int, 4)));

        // poll(POLLIN) on listening socket detects incoming client.
        var lpfd = [1]c.pollfd{.{ .fd = srv, .events = c.POLL.IN, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 1), C.poll(&lpfd, 1, 2000));
        try testing.expect((lpfd[0].revents & c.POLL.IN) != 0);

        // accept with non-null addr and null addrlen must fail with EINVAL.
        var bad_peer: SockaddrIn = undefined;
        try testing.expectEqual(@as(c_int, -1), C.accept(srv, &bad_peer, null));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.INVAL)), c._errno().*);

        // accept4(..., SOCK_NONBLOCK) returns connected non-blocking socket + peer address.
        var peer_sa: SockaddrIn = undefined;
        var peer_len: u32 = @sizeOf(SockaddrIn);
        const acc = C.accept4(srv, &peer_sa, &peer_len, c.SOCK.NONBLOCK);
        try testing.expect(acc >= 3);
        defer _ = C.close(acc);
        try testing.expectEqual(@as(u16, c.AF.INET), peer_sa.family);
        try testing.expect(C.ntohs(peer_sa.port) != 0);

        var remote_sa: SockaddrIn = undefined;
        var remote_len: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getpeername(cli, &remote_sa, &remote_len));
        try testing.expectEqual(sin.port, remote_sa.port);

        // Non-blocking recv on idle acc returns -1 with EAGAIN.
        var tmp_buf: [32]u8 = undefined;
        try testing.expectEqual(@as(isize, -1), C.recv(acc, &tmp_buf, tmp_buf.len, 0));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.AGAIN)), c._errno().*);

        // Clear non-blocking via ioctl(FIONBIO, 0) and test SO_RCVTIMEO timeout -> EAGAIN.
        var nb_zero: c_int = 0;
        try testing.expectEqual(@as(c_int, 0), C.ioctl(acc, FIONBIO, &nb_zero));
        var rcv_tv: Timeval = .{ .tv_sec = 0, .tv_usec = 10_000 };
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(acc, c.SOL.SOCKET, c.SO.RCVTIMEO, &rcv_tv, @sizeOf(Timeval)));
        var got_tv: Timeval = .{ .tv_sec = 99, .tv_usec = 99 };
        var tv_len: u32 = @sizeOf(Timeval);
        try testing.expectEqual(@as(c_int, 0), C.getsockopt(acc, c.SOL.SOCKET, c.SO.RCVTIMEO, &got_tv, &tv_len));
        try testing.expectEqual(@as(i64, 10_000), got_tv.tv_usec);
        try testing.expectEqual(@as(isize, -1), C.recv(acc, &tmp_buf, tmp_buf.len, 0));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.AGAIN)), c._errno().*);
        rcv_tv = .{ .tv_sec = 0, .tv_usec = 0 };
        try testing.expectEqual(@as(c_int, 0), C.setsockopt(acc, c.SOL.SOCKET, c.SO.RCVTIMEO, &rcv_tv, @sizeOf(Timeval)));

        // sendmsg scatter-gather -> select() -> FIONREAD -> recv(MSG_PEEK) -> recvmsg.
        const part1 = "posix-";
        const part2 = "sockets!";
        var s_iovs = [2]std.posix.iovec_const{
            .{ .base = part1.ptr, .len = part1.len },
            .{ .base = part2.ptr, .len = part2.len },
        };
        const smsg: c.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &s_iovs,
            .iovlen = 2,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        try testing.expectEqual(@as(isize, 14), C.sendmsg(cli, &smsg, c.MSG.NOSIGNAL));

        var rfds: FdSet = .{};
        rfds.__fds[0] = acc;
        rfds.__nfds = 1;
        var efds: FdSet = .{};
        efds.__fds[0] = acc;
        efds.__nfds = 1;
        var sel_tv: Timeval = .{ .tv_sec = 2, .tv_usec = 0 };
        try testing.expectEqual(@as(c_int, 1), C.select(acc + 1, &rfds, null, &efds, &sel_tv));
        try testing.expectEqual(@as(usize, 1), rfds.__nfds);
        try testing.expectEqual(acc, rfds.__fds[0]);
        try testing.expectEqual(@as(usize, 0), efds.__nfds);

        var avail_bytes: c_int = 0;
        try testing.expectEqual(@as(c_int, 0), C.ioctl(acc, FIONREAD, &avail_bytes));
        try testing.expect(avail_bytes > 0 and avail_bytes <= 14);

        const peeked = C.recv(acc, &tmp_buf, 14, c.MSG.PEEK | c.MSG.WAITALL);
        try testing.expectEqual(@as(isize, 14), peeked);
        try testing.expectEqualStrings("posix-sockets!", tmp_buf[0..14]);

        var r1: [6]u8 = undefined;
        var r2: [8]u8 = undefined;
        var r_iovs = [2]std.posix.iovec{
            .{ .base = &r1, .len = r1.len },
            .{ .base = &r2, .len = r2.len },
        };
        var rmsg: c.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &r_iovs,
            .iovlen = 2,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        try testing.expectEqual(@as(isize, 14), C.recvmsg(acc, &rmsg, c.MSG.WAITALL));
        try testing.expectEqualStrings("posix-", &r1);
        try testing.expectEqualStrings("sockets!", &r2);

        // poll on invalid fd with events == 0 reports POLLNVAL; select with invalid fd in exceptfds returns EBADF.
        comptime std.debug.assert(@sizeOf(c.sockaddr.un) == 16);
        var bad_pfd = [1]c.pollfd{.{ .fd = 999, .events = 0, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 1), C.poll(&bad_pfd, 1, 0));
        try testing.expect((bad_pfd[0].revents & c.POLL.NVAL) != 0);
        var bad_efds: FdSet = .{};
        bad_efds.__fds[0] = 999;
        bad_efds.__nfds = 1;
        var zero_tv: Timeval = .{ .tv_sec = 0, .tv_usec = 0 };
        try testing.expectEqual(@as(c_int, -1), C.select(1000, null, null, &bad_efds, &zero_tv));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.BADF)), c._errno().*);

        // Queued write + immediate shutdown(SHUT_WR) returns without blocking, and peer still receives data + EOF.
        try testing.expectEqual(@as(isize, 5), C.send(cli, "final", 5, c.MSG.NOSIGNAL));
        try testing.expectEqual(@as(c_int, 0), C.shutdown(cli, c.SHUT.WR));
        try testing.expectEqual(@as(isize, 5), C.recv(acc, &tmp_buf, 5, c.MSG.WAITALL));
        try testing.expectEqualStrings("final", tmp_buf[0..5]);
        try testing.expectEqual(@as(isize, 0), C.recv(acc, &tmp_buf, tmp_buf.len, 0));
        var half_pfd = [1]c.pollfd{.{ .fd = acc, .events = c.POLL.IN | c.POLL.OUT, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 1), C.poll(&half_pfd, 1, 100));
        try testing.expect((half_pfd[0].revents & c.POLL.IN) != 0);
        try testing.expect((half_pfd[0].revents & c.POLL.OUT) != 0);
    }

    // 1b. Non-blocking refused connect in select(writefds + exceptfds) must report only in writefds.
    {
        const probe = C.socket(c.AF.INET, c.SOCK.STREAM, 0);
        try testing.expect(probe >= 3);
        var unused_sin: SockaddrIn = .{ .family = c.AF.INET, .port = 0, .addr = 0 };
        try testing.expectEqual(@as(c_int, 1), C.inet_pton(c.AF.INET, "127.0.0.1", &unused_sin.addr));
        try testing.expectEqual(@as(c_int, 0), C.bind(probe, &unused_sin, @sizeOf(SockaddrIn)));
        var ulen: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getsockname(probe, &unused_sin, &ulen));
        _ = C.close(probe);

        const nb_cli = C.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.NONBLOCK, 0);
        try testing.expect(nb_cli >= 3);
        defer _ = C.close(nb_cli);
        const crc = C.connect(nb_cli, &unused_sin, @sizeOf(SockaddrIn));
        if (crc < 0 and c._errno().* == @as(c_int, @backingInt(c.E.INPROGRESS))) {
            var wfds: FdSet = .{};
            wfds.__fds[0] = nb_cli;
            wfds.__nfds = 1;
            var efds: FdSet = .{};
            efds.__fds[0] = nb_cli;
            efds.__nfds = 1;
            var tv: Timeval = .{ .tv_sec = 2, .tv_usec = 0 };
            try testing.expectEqual(@as(c_int, 1), C.select(nb_cli + 1, null, &wfds, &efds, &tv));
            try testing.expectEqual(@as(usize, 1), wfds.__nfds);
            try testing.expectEqual(@as(usize, 0), efds.__nfds);
            var so_err: c_int = 0;
            var so_err_len: u32 = @sizeOf(c_int);
            try testing.expectEqual(@as(c_int, 0), C.getsockopt(nb_cli, c.SOL.SOCKET, c.SO.ERROR, &so_err, &so_err_len));
            try testing.expectEqual(@as(c_int, @backingInt(c.E.CONNREFUSED)), so_err);
        }
    }

    // 2. POSIX UDP IPv4 + IPv6: bind, sendto, recvfrom, MSG_PEEK, MSG_TRUNC, connect, disconnect(AF_UNSPEC),
    //    zero-length read, shutdown(SHUT_WR), and reconnect cache invalidation.
    {
        const u_srv = C.socket(c.AF.INET, c.SOCK.DGRAM, c.IPPROTO.UDP);
        const u_cli = C.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        try testing.expect(u_srv >= 3 and u_cli >= 3);
        defer _ = C.close(u_srv);
        defer _ = C.close(u_cli);

        var sin: SockaddrIn = .{ .family = c.AF.INET, .port = 0, .addr = 0 };
        try testing.expectEqual(@as(c_int, 1), C.inet_pton(c.AF.INET, "127.0.0.1", &sin.addr));
        try testing.expectEqual(@as(c_int, 0), C.bind(u_srv, &sin, @sizeOf(SockaddrIn)));
        var slen: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getsockname(u_srv, &sin, &slen));
        try testing.expect(C.ntohs(sin.port) != 0);

        const dgram = "datagram-123456";
        try testing.expectEqual(@as(isize, dgram.len), C.sendto(u_cli, dgram.ptr, dgram.len, 0, &sin, @sizeOf(SockaddrIn)));

        // Zero-length read() on UDP fd must not consume the queued datagram.
        var zero_buf: [1]u8 = undefined;
        var zero_iov = std.os.wasi.iovec_t{ .base = &zero_buf, .len = 0 };
        var zero_nr: usize = 99;
        try testing.expectEqual(std.os.wasi.errno_t.SUCCESS, std.os.wasi.fd_read(u_srv, (&zero_iov)[0..1], 1, &zero_nr));
        try testing.expectEqual(@as(usize, 0), zero_nr);

        // recvfrom with non-null src_addr and null addrlen must fail with EINVAL.
        var small_buf: [4]u8 = undefined;
        var from_sa: SockaddrStorage = undefined;
        try testing.expectEqual(@as(isize, -1), C.recvfrom(u_srv, &small_buf, small_buf.len, 0, &from_sa, null));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.INVAL)), c._errno().*);

        // MSG_PEEK + MSG_TRUNC into a 4-byte buffer returns full datagram length (15) without consuming.
        var from_len: u32 = @sizeOf(SockaddrStorage);
        try testing.expectEqual(@as(isize, dgram.len), C.recvfrom(u_srv, &small_buf, small_buf.len, c.MSG.PEEK | c.MSG.TRUNC, &from_sa, &from_len));
        try testing.expectEqualStrings("data", &small_buf);
        try testing.expectEqual(@as(u16, c.AF.INET), from_sa.family);

        // Full recvfrom consumes datagram.
        var full_buf: [32]u8 = undefined;
        from_len = @sizeOf(SockaddrStorage);
        try testing.expectEqual(@as(isize, dgram.len), C.recvfrom(u_srv, &full_buf, full_buf.len, 0, &from_sa, &from_len));
        try testing.expectEqualStrings(dgram, full_buf[0..dgram.len]);

        // Connected UDP: connect -> getpeername -> send -> recv -> disconnect via AF_UNSPEC -> shutdown(SHUT_WR).
        try testing.expectEqual(@as(c_int, 0), C.connect(u_cli, &sin, @sizeOf(SockaddrIn)));
        var peer_u: SockaddrIn = undefined;
        var peer_ulen: u32 = @sizeOf(SockaddrIn);
        try testing.expectEqual(@as(c_int, 0), C.getpeername(u_cli, &peer_u, &peer_ulen));
        try testing.expectEqual(sin.port, peer_u.port);

        const d2 = "connected-udp";
        try testing.expectEqual(@as(isize, d2.len), C.send(u_cli, d2.ptr, d2.len, 0));
        try testing.expectEqual(@as(isize, d2.len), C.recv(u_srv, &full_buf, full_buf.len, 0));
        try testing.expectEqualStrings(d2, full_buf[0..d2.len]);

        // Verify shutdown(SHUT_WR) blocks subsequent UDP sends with EPIPE.
        try testing.expectEqual(@as(c_int, 0), C.shutdown(u_cli, c.SHUT.WR));
        try testing.expectEqual(@as(isize, -1), C.send(u_cli, d2.ptr, d2.len, 0));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.PIPE)), c._errno().*);

        var unspec: SockaddrIn = .{ .family = c.AF.UNSPEC, .port = 0, .addr = 0 };
        try testing.expectEqual(@as(c_int, 0), C.connect(u_cli, &unspec, @sizeOf(SockaddrIn)));
        try testing.expectEqual(@as(c_int, -1), C.getpeername(u_cli, &peer_u, &peer_ulen));
        try testing.expectEqual(@as(c_int, @backingInt(c.E.NOTCONN)), c._errno().*);

        // IPv6 UDP + IPV6_V6ONLY option check.
        const udp6 = C.socket(c.AF.INET6, c.SOCK.DGRAM, 0);
        if (udp6 >= 3) {
            defer _ = C.close(udp6);
            var v6only: c_int = 0;
            var v6len: u32 = @sizeOf(c_int);
            try testing.expectEqual(@as(c_int, 0), C.getsockopt(udp6, c.SOL.IPV6, c.IPV6.V6ONLY, &v6only, &v6len));
            try testing.expectEqual(@as(c_int, 1), v6only);
            var hops: c_int = 33;
            try testing.expectEqual(@as(c_int, 0), C.setsockopt(udp6, c.SOL.IPV6, c.IPV6.UNICAST_HOPS, &hops, @sizeOf(c_int)));
            hops = 0;
            try testing.expectEqual(@as(c_int, 0), C.getsockopt(udp6, c.SOL.IPV6, c.IPV6.UNICAST_HOPS, &hops, &v6len));
            try testing.expectEqual(@as(c_int, 33), hops);
        }
    }

    // 3. POSIX DNS: getaddrinfo, freeaddrinfo, getnameinfo, gai_strerror
    {
        var hints = std.mem.zeroes(Addrinfo);
        hints.flags = .{ .NUMERICHOST = true, .NUMERICSERV = true, .CANONNAME = true };
        hints.family = c.AF.INET;
        hints.socktype = c.SOCK.STREAM;
        var res: ?*Addrinfo = null;
        try testing.expectEqual(@as(c_int, 0), C.getaddrinfo("127.0.0.1", "8080", &hints, &res));
        defer C.freeaddrinfo(res);
        const ai = res orelse return error.UnexpectedNull;
        try testing.expectEqual(@as(c_int, c.AF.INET), ai.family);
        try testing.expectEqual(@as(c_int, c.SOCK.STREAM), ai.socktype);
        try testing.expectEqual(@as(c_int, c.IPPROTO.TCP), ai.protocol);
        try testing.expectEqual(@as(u32, @sizeOf(SockaddrIn)), ai.addrlen);
        try testing.expectEqualStrings("127.0.0.1", std.mem.span(ai.canonname.?));

        var host_buf: [64]u8 = undefined;
        var serv_buf: [16]u8 = undefined;
        try testing.expectEqual(@as(c_int, 0), C.getnameinfo(
            ai.addr.?,
            ai.addrlen,
            &host_buf,
            host_buf.len,
            &serv_buf,
            serv_buf.len,
            @bitCast(c.NI{ .NUMERICHOST = true, .NUMERICSERV = true }),
        ));
        try testing.expectEqualStrings("127.0.0.1", std.mem.sliceTo(&host_buf, 0));
        try testing.expectEqualStrings("8080", std.mem.sliceTo(&serv_buf, 0));

        // IPv6 literal with %scope_id and TCP service name "http" -> port 80;
        // getnameinfo preserves %scope_id and formats "http" when NI_NUMERICSERV is omitted.
        var h6 = std.mem.zeroes(Addrinfo);
        h6.family = c.AF.INET6;
        h6.socktype = c.SOCK.STREAM;
        var res6: ?*Addrinfo = null;
        try testing.expectEqual(@as(c_int, 0), C.getaddrinfo("fe80::1%7", "http", &h6, &res6));
        defer C.freeaddrinfo(res6);
        const ai6 = res6 orelse return error.UnexpectedNull;
        const sa6: *const SockaddrIn6 = @ptrCast(@alignCast(ai6.addr.?));
        try testing.expectEqual(@as(u16, 80), C.ntohs(sa6.port));
        try testing.expectEqual(@as(u32, 7), sa6.scope_id);
        try testing.expectEqual(@as(c_int, 0), C.getnameinfo(
            ai6.addr.?,
            ai6.addrlen,
            &host_buf,
            host_buf.len,
            &serv_buf,
            serv_buf.len,
            @bitCast(c.NI{ .NUMERICHOST = true, .NUMERICSCOPE = true }),
        ));
        try testing.expectEqualStrings("fe80::1%7", std.mem.sliceTo(&host_buf, 0));
        try testing.expectEqualStrings("http", std.mem.sliceTo(&serv_buf, 0));

        // Malformed %scope_id and incompatible service/socktype (ssh + SOCK_DGRAM) must fail cleanly.
        var res_inv: ?*Addrinfo = null;
        try testing.expectEqual(@as(c_int, @backingInt(c.EAI.NONAME)), C.getaddrinfo("fe80::1%bad", null, &h6, &res_inv));
        var h_udp = std.mem.zeroes(Addrinfo);
        h_udp.socktype = c.SOCK.DGRAM;
        try testing.expectEqual(@as(c_int, @backingInt(c.EAI.SERVICE)), C.getaddrinfo("127.0.0.1", "ssh", &h_udp, &res_inv));

        // Invalid UTF-8 hostname must return EAI_NONAME without trapping.
        const bad_utf8_host = [_:0]u8{ 'b', 'a', 'd', 0xff, 0xfe };
        try testing.expectEqual(@as(c_int, @backingInt(c.EAI.NONAME)), C.getaddrinfo(&bad_utf8_host, null, null, &res_inv));

        // Hostname lookup ("localhost") via wasi:sockets/ip-name-lookup@0.3.0.
        var h_dns = std.mem.zeroes(Addrinfo);
        h_dns.family = c.AF.UNSPEC;
        h_dns.socktype = c.SOCK.STREAM;
        h_dns.flags = .{ .CANONNAME = true };
        var res_dns: ?*Addrinfo = null;
        try testing.expectEqual(@as(c_int, 0), C.getaddrinfo("localhost", "9000", &h_dns, &res_dns));
        defer C.freeaddrinfo(res_dns);
        try testing.expect(res_dns != null);
        try testing.expectEqualStrings("localhost", std.mem.span(res_dns.?.canonname.?));

        // AI_NUMERICHOST rejects non-numeric hostname with EAI_NONAME.
        var h_bad = std.mem.zeroes(Addrinfo);
        h_bad.flags = .{ .NUMERICHOST = true };
        var res_bad: ?*Addrinfo = null;
        try testing.expectEqual(@as(c_int, @backingInt(c.EAI.NONAME)), C.getaddrinfo("localhost", null, &h_bad, &res_bad));
        try testing.expect(std.mem.span(C.gai_strerror(@backingInt(c.EAI.NONAME))).len > 0);
        try testing.expectEqualStrings("Success", std.mem.span(C.gai_strerror(0)));
    }
}
