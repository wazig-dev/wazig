const std = @import("std");
const Io = std.Io;

/// With `-j1`, other threads are never first.
const thread_options = [_][]const u8{ "-j1", "-j4", "-j8" };
/// Debug info for macOS is in another file.
const paths = [_][]const u8{ "app", "app.dSYM/Contents/Resources/DWARF/app" };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const command = args[3];

    var first: [paths.len][]const u8 = undefined;
    for (thread_options, 0..) |threads, i| {
        // Compiler-rt has to be built first, which is much faster without optimization.
        const argv = try std.mem.concat(arena, []const u8, &.{
            &.{ args[1], command, args[4], "-fno-llvm", "-fno-lld", "--debug-rt", threads, "-femit-bin=app" },
            &.{ "--zig-lib-dir", args[2], "--cache-dir", "cache" },
            @ptrCast(args[5..]),
        });
        for (paths) |path| Io.Dir.cwd().deleteFile(init.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        const result = try std.process.run(arena, init.io, .{ .argv = argv, .environ_map = init.environ_map });
        if (!result.term.success()) {
            std.debug.print("{s}", .{result.stderr});
            return error.TestFailed;
        }
        // `app.zig` has the error set.
        var has_error_set = !std.mem.eql(u8, command, "build-exe");
        for (paths, &first) |path, *expected| {
            const contents = Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |err| switch (err) {
                error.FileNotFound => "",
                else => |e| return e,
            };
            // The type in the debug info of `main`. If the linker does not know it, it writes `anyerror`.
            // There is no debug info for WebAssembly.
            if (std.mem.find(u8, contents, "error{OnlyInLate}") != null or
                std.mem.startsWith(u8, contents, &std.wasm.magic)) has_error_set = true;
            if (i == 0) {
                expected.* = contents;
            } else if (!std.mem.eql(u8, contents, expected.*)) {
                const offset = std.mem.findDiff(u8, contents, expected.*).?;
                std.debug.print("{s} is different with {s} at 0x{x}\n", .{ path, threads, offset });
                return error.TestFailed;
            }
        }
        if (!has_error_set) {
            std.debug.print("no debug info for the error set of `late`\n", .{});
            return error.TestFailed;
        }
    }
}
