const builtin = @import("builtin");
const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const fatal = std.process.fatal;
const fs = std.fs;
const mem = std.mem;
const process = std.process;

/// `lib/libc/include/wazig-wasi/wasi/version.h` defines it for C, too.
const compatible_sdk_version = "34.0";
const lock_name = ".wazig-layout.lock";
const marker_name = ".wazig-layout.incomplete";
const staging_prefix = ".wazig-stage-";

const RunError = error{Reported};

const usage =
    \\Usage: wazig wasi-sdk [options] <directory>
    \\
    \\Write a WASI SDK-compatible directory that uses this wazig executable.
    \\
    \\Options:
    \\  --sdk-version <version>  VERSION first line (default: 34.0)
    \\  --target <target>        Build only this target; may be repeated
    \\                           (wasm32-wasip1, wasm32-wasip2, wasm32-wasip3)
    \\  -h, --help               Print this help and exit
    \\
;

const Target = struct {
    name: []const u8,
    triple: []const u8,
    cmake_triple: []const u8,
};

const targets = [_]Target{
    .{ .name = "wasm32-wasip1", .triple = "wasm32-wasip1", .cmake_triple = "wasm32-wasip1" },
    .{ .name = "wasm32-wasip2", .triple = "wasm32-unknown-wasip2", .cmake_triple = "wasm32-wasip2" },
    .{ .name = "wasm32-wasip3", .triple = "wasm32-wasip3", .cmake_triple = "wasm32-wasip3" },
};

const Variant = enum {
    noeh,
    eh,
};

const BuildJob = struct {
    child: process.Child,
    target: Target,
    variant: Variant,
    global_cache: []const u8,
};

pub fn main(init: process.Init) !void {
    run(init) catch |err| switch (err) {
        error.Reported => process.exit(1),
        else => |e| return e,
    };
}

fn run(init: process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var zig_exe: ?[]const u8 = null;
    var global_cache_dir: ?[]const u8 = null;
    var sdk_version: []const u8 = compatible_sdk_version;
    var destination_arg: ?[]const u8 = null;
    var selected: [targets.len]bool = @splat(false);
    var any_target = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.cutPrefix(u8, arg, "--zig=")) |value| {
            zig_exe = value;
        } else if (mem.cutPrefix(u8, arg, "--global-cache=")) |value| {
            global_cache_dir = value;
        } else if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
            return Io.File.stdout().writeStreamingAll(io, usage);
        } else if (mem.eql(u8, arg, "--sdk-version")) {
            i += 1;
            if (i == args.len) fatal("expected a version after --sdk-version", .{});
            sdk_version = args[i];
        } else if (mem.cutPrefix(u8, arg, "--sdk-version=")) |value| {
            sdk_version = value;
        } else if (mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i == args.len) fatal("expected a target after --target", .{});
            selectTarget(args[i], &selected, &any_target);
        } else if (mem.cutPrefix(u8, arg, "--target=")) |value| {
            selectTarget(value, &selected, &any_target);
        } else if (mem.startsWith(u8, arg, "-")) {
            fatal("unrecognized argument: {s}", .{arg});
        } else if (destination_arg == null) {
            destination_arg = arg;
        } else {
            fatal("unexpected positional argument: {s}", .{arg});
        }
    }

    const zig = zig_exe orelse fatal("internal error: missing wazig executable path", .{});
    const global_cache = global_cache_dir orelse fatal("internal error: missing global cache path", .{});
    const destination_input = destination_arg orelse {
        std.log.info("{s}", .{usage});
        fatal("expected an output directory", .{});
    };
    validateSdkVersion(sdk_version);
    if (!any_target) selected = @splat(true);

    if (!mem.eql(u8, sdk_version, compatible_sdk_version)) {
        std.log.warn(
            "wazig's C++ ABI matches WASI SDK {s}, not {s}; writing the requested version because consumers require an exact match",
            .{ compatible_sdk_version, sdk_version },
        );
    }

    const destination = try fs.path.resolve(arena, &.{destination_input});
    const cwd = Io.Dir.cwd();
    var destination_dir = cwd.openDir(io, destination, .{ .iterate = true }) catch |open_err| switch (open_err) {
        error.FileNotFound => blk: {
            cwd.createDirPath(io, destination) catch |err|
                return fail("unable to create output directory '{s}': {t}", .{ destination, err });
            break :blk cwd.openDir(io, destination, .{ .iterate = true }) catch |err|
                return fail("unable to open output directory '{s}': {t}", .{ destination, err });
        },
        else => |err| return fail("unable to open output directory '{s}': {t}", .{ destination, err }),
    };
    defer destination_dir.close(io);

    var lock_file = destination_dir.createFile(io, lock_name, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return fail("another wasi-sdk command is writing '{s}'", .{destination}),
        else => return fail("unable to lock output directory '{s}': {t}", .{ destination, err }),
    };
    defer {
        lock_file.close(io);
        destination_dir.deleteFile(io, lock_name) catch {};
    }

    try removeStaleStaging(arena, io, destination_dir, destination);
    try inspectDestination(arena, io, destination_dir, destination);

    var staging_nonce: u64 = undefined;
    io.random(mem.asBytes(&staging_nonce));
    const staging_name = try std.fmt.allocPrint(arena, "{s}{x}", .{ staging_prefix, staging_nonce });
    var staging_dir = destination_dir.createDirPathOpen(io, staging_name, .{}) catch |err|
        return fail("unable to create staging directory in '{s}': {t}", .{ destination, err });
    staging_dir.close(io);
    defer destination_dir.deleteTree(io, staging_name) catch {};
    const staging = try fs.path.join(arena, &.{ destination, staging_name });

    const probe_source = try fs.path.join(arena, &.{ staging, "wazig-sdk-probe.cpp" });
    try writeFile(
        io,
        probe_source,
        \\#include <vector>
        \\int main() {
        \\    std::vector<int> values = { 40, 2 };
        \\    return values[0] + values[1] == 42 ? 0 : 1;
        \\}
        \\
    ,
        false,
    );

    try writeLaunchers(arena, io, init.minimal.environ, zig, lock_file, staging);
    try writeCmakeFiles(arena, io, staging);
    try buildLibraries(
        arena,
        io,
        init.minimal.environ,
        zig,
        lock_file,
        global_cache,
        staging,
        probe_source,
        selected,
    );

    cwd.deleteFile(io, probe_source) catch {};
    for (targets, selected) |target, enabled| {
        if (!enabled) continue;
        inline for (.{ Variant.noeh, Variant.eh }) |variant| {
            cwd.deleteFile(
                io,
                try fs.path.join(arena, &.{
                    staging,
                    try std.fmt.allocPrint(arena, "probe-{s}-{s}.wasm", .{ target.name, @tagName(variant) }),
                }),
            ) catch {};
        }
    }

    const llvm = try getLlvmInfo(arena, io, init.minimal.environ, zig);
    const version_text = try std.fmt.allocPrint(
        arena,
        "{s}\nwasi-libc: wazig\nllvm: {s}\nllvm-version: {s}\nwazig: {s}\n",
        .{ sdk_version, llvm.revision, llvm.version, builtin.wazig_version_string },
    );
    try writeFile(io, try fs.path.join(arena, &.{ staging, "VERSION" }), version_text, false);

    installStaging(arena, io, staging, destination, destination_dir, selected) catch |err|
        return fail("unable to install layout in '{s}': {t}", .{ destination, err });
    std.log.info("WASI SDK {s} layout written to {s}", .{
        sdk_version,
        try pathWithTrailingSeparator(arena, destination),
    });
}

fn pathWithTrailingSeparator(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len != 0 and fs.path.isSep(path[path.len - 1])) return path;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ path, fs.path.sep_str });
}

fn selectTarget(value: []const u8, selected: *[targets.len]bool, any_target: *bool) void {
    for (targets, 0..) |target, index| {
        if (mem.eql(u8, value, target.name) or mem.eql(u8, value, target.triple)) {
            selected[index] = true;
            any_target.* = true;
            return;
        }
    }
    fatal("unsupported WASI SDK target: {s}", .{value});
}

fn validateSdkVersion(version: []const u8) void {
    if (version.len == 0) fatal("WASI SDK version cannot be empty", .{});
    var saw_dot = false;
    for (version) |c| switch (c) {
        '0'...'9' => {},
        '.' => saw_dot = true,
        else => fatal("invalid WASI SDK version: {s}", .{version}),
    };
    if (!saw_dot) fatal("invalid WASI SDK version: {s}", .{version});
}

fn fail(comptime format: []const u8, args: anytype) RunError {
    std.log.err(format, args);
    return error.Reported;
}

fn removeStaleStaging(
    arena: Allocator,
    io: Io,
    destination_dir: Io.Dir,
    destination: []const u8,
) !void {
    var stale: std.ArrayList([]const u8) = .empty;
    var iterator = destination_dir.iterate();
    while (iterator.next(io) catch |err|
        return fail("unable to inspect output directory '{s}': {t}", .{ destination, err })) |entry|
    {
        if (mem.startsWith(u8, entry.name, staging_prefix))
            try stale.append(arena, try arena.dupe(u8, entry.name));
    }
    for (stale.items) |name| {
        destination_dir.deleteTree(io, name) catch |err|
            return fail("unable to remove stale staging directory '{s}{c}{s}': {t}", .{
                destination, fs.path.sep, name, err,
            });
    }
}

fn inspectDestination(
    arena: Allocator,
    io: Io,
    destination_dir: Io.Dir,
    destination: []const u8,
) !void {
    if (destination_dir.openFile(io, marker_name, .{})) |marker| {
        marker.close(io);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return fail("unable to inspect output directory '{s}': {t}", .{ destination, err }),
    }

    var has_user_entry = false;
    var iterator = destination_dir.iterate();
    while (iterator.next(io) catch |err|
        return fail("unable to inspect output directory '{s}': {t}", .{ destination, err })) |entry|
    {
        if (mem.eql(u8, entry.name, lock_name) or mem.startsWith(u8, entry.name, staging_prefix))
            continue;
        has_user_entry = true;
        break;
    }
    if (!has_user_entry) return;

    const version = destination_dir.readFileAlloc(io, "VERSION", arena, .limited(64 * 1024)) catch |err|
        return fail(
            "refusing to write into non-empty directory '{s}': it was not created by this command ({t})",
            .{ destination, err },
        );
    var lines = mem.splitScalar(u8, version, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "wazig:")) return;
    }
    return fail(
        "refusing to write into non-empty directory '{s}': VERSION has no wazig: line",
        .{destination},
    );
}

fn writeLaunchers(
    arena: Allocator,
    io: Io,
    environ: process.Environ,
    zig: []const u8,
    lock_file: Io.File,
    staging: []const u8,
) !void {
    const bin_dir = try fs.path.join(arena, &.{ staging, "bin" });
    try Io.Dir.cwd().createDirPath(io, bin_dir);

    if (builtin.os.tag == .windows) {
        const source_path = try fs.path.join(arena, &.{ staging, "wazig-sdk-launcher.zig" });
        const output_path = try fs.path.join(arena, &.{ staging, "wazig-sdk-launcher.exe" });
        const source = try std.fmt.allocPrint(
            arena,
            \\const std = @import("std");
            \\const windows = std.os.windows;
            \\extern "kernel32" fn GetLongPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
            \\/// The name that this was called by. If the path contains a space, some versions of CMake
            \\/// call it by its short name, such as CLANG_~1.EXE, so get the long one.
            \\fn launcherPath(arena: std.mem.Allocator) ![]const u8 {{
            \\    const path = windows.peb().ProcessParameters.ImagePathName.sliceZ();
            \\    var buffer: [windows.PATH_MAX_WIDE]u16 = undefined;
            \\    const len = GetLongPathNameW(path, &buffer, buffer.len);
            \\    const long_path = if (len == 0 or len > buffer.len) path else buffer[0..len];
            \\    return std.unicode.wtf16LeToWtf8Alloc(arena, long_path);
            \\}}
            \\pub fn main(init: std.process.Init) !void {{
            \\    const arena = init.arena.allocator();
            \\    const args = try init.minimal.args.toSlice(arena);
            \\    const stem = std.fs.path.stem(try launcherPath(arena));
            \\    const eql = std.ascii.eqlIgnoreCase;
            \\    const Selection = struct {{ command: []const u8, target: ?[]const u8 }};
            \\    const selection: Selection = if (eql(stem, "clang"))
            \\        .{{ .command = "cc", .target = "wasm32-wasip1" }}
            \\    else if (eql(stem, "clang++") or eql(stem, "wazig-linker"))
            \\        .{{ .command = "c++", .target = "wasm32-wasip1" }}
            \\    else if (eql(stem, "wasm32-wasip1-clang"))
            \\        .{{ .command = "cc", .target = "wasm32-wasip1" }}
            \\    else if (eql(stem, "wasm32-wasip1-clang++"))
            \\        .{{ .command = "c++", .target = "wasm32-wasip1" }}
            \\    else if (eql(stem, "wasm32-wasip2-clang"))
            \\        .{{ .command = "cc", .target = "wasm32-wasip2" }}
            \\    else if (eql(stem, "wasm32-wasip2-clang++"))
            \\        .{{ .command = "c++", .target = "wasm32-wasip2" }}
            \\    else if (eql(stem, "wasm32-wasip3-clang"))
            \\        .{{ .command = "cc", .target = "wasm32-wasip3" }}
            \\    else if (eql(stem, "wasm32-wasip3-clang++"))
            \\        .{{ .command = "c++", .target = "wasm32-wasip3" }}
            \\    else if (eql(stem, "llvm-ar") or eql(stem, "ar"))
            \\        .{{ .command = "ar", .target = null }}
            \\    else if (eql(stem, "llvm-ranlib") or eql(stem, "ranlib"))
            \\        .{{ .command = "ranlib", .target = null }}
            \\    else {{
            \\        std.log.err("unknown wasi-sdk launcher name: {{s}}", .{{stem}});
            \\        std.process.exit(1);
            \\    }};
            \\    var child_args: std.ArrayList([]const u8) = .empty;
            \\    try child_args.append(arena, "{f}");
            \\    try child_args.append(arena, selection.command);
            \\    if (selection.target) |value|
            \\        try child_args.append(arena, try std.fmt.allocPrint(arena, "--target={{s}}", .{{value}}));
            \\    if (selection.target != null) {{
            \\        try child_args.append(arena, "-fno-sanitize=undefined");
            \\        try child_args.append(arena, "-fexceptions");
            \\    }}
            \\    try child_args.appendSlice(arena, args[1..]);
            \\    var child = try std.process.spawn(init.io, .{{ .argv = child_args.items }});
            \\    const term = try child.wait(init.io);
            \\    switch (term) {{
            \\        .exited => |code| std.process.exit(code),
            \\        else => std.process.exit(1),
            \\    }}
            \\}}
            \\
        ,
            .{std.zig.fmtString(zig)},
        );
        try writeFile(io, source_path, source, false);
        try runChecked(arena, io, environ, lock_file, &.{
            zig,
            "build-exe",
            source_path,
            "-OReleaseSmall",
            "-fstrip",
            try std.fmt.allocPrint(arena, "-femit-bin={s}", .{output_path}),
        });
        for ([_][]const u8{
            "clang.exe",
            "clang++.exe",
            "llvm-ar.exe",
            "llvm-ranlib.exe",
            "ar.exe",
            "ranlib.exe",
            "wazig-linker.exe",
            "wasm32-wasip1-clang.exe",
            "wasm32-wasip1-clang++.exe",
            "wasm32-wasip2-clang.exe",
            "wasm32-wasip2-clang++.exe",
            "wasm32-wasip3-clang.exe",
            "wasm32-wasip3-clang++.exe",
        }) |name| {
            try Io.Dir.copyFileAbsolute(
                output_path,
                try fs.path.join(arena, &.{ bin_dir, name }),
                io,
                .{ .replace = true },
            );
        }
        Io.Dir.cwd().deleteFile(io, source_path) catch {};
        Io.Dir.cwd().deleteFile(io, output_path) catch {};
        return;
    }

    const quoted_zig = try shellQuote(arena, zig);
    for ([_]struct { name: []const u8, command: []const u8, target: ?[]const u8 }{
        .{ .name = "clang", .command = "cc", .target = "wasm32-wasip1" },
        .{ .name = "clang++", .command = "c++", .target = "wasm32-wasip1" },
        .{ .name = "llvm-ar", .command = "ar", .target = null },
        .{ .name = "llvm-ranlib", .command = "ranlib", .target = null },
        .{ .name = "ar", .command = "ar", .target = null },
        .{ .name = "ranlib", .command = "ranlib", .target = null },
        .{ .name = "wazig-linker", .command = "c++", .target = "wasm32-wasip1" },
        .{ .name = "wasm32-wasip1-clang", .command = "cc", .target = "wasm32-wasip1" },
        .{ .name = "wasm32-wasip1-clang++", .command = "c++", .target = "wasm32-wasip1" },
        .{ .name = "wasm32-wasip2-clang", .command = "cc", .target = "wasm32-wasip2" },
        .{ .name = "wasm32-wasip2-clang++", .command = "c++", .target = "wasm32-wasip2" },
        .{ .name = "wasm32-wasip3-clang", .command = "cc", .target = "wasm32-wasip3" },
        .{ .name = "wasm32-wasip3-clang++", .command = "c++", .target = "wasm32-wasip3" },
    }) |launcher| {
        const text = if (launcher.target) |target|
            try std.fmt.allocPrint(
                arena,
                "#!/bin/sh\nexec {s} {s} --target={s} -fno-sanitize=undefined -fexceptions \"$@\"\n",
                .{
                    quoted_zig,
                    launcher.command,
                    target,
                },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "#!/bin/sh\nexec {s} {s} \"$@\"\n",
                .{ quoted_zig, launcher.command },
            );
        try writeFile(io, try fs.path.join(arena, &.{ bin_dir, launcher.name }), text, true);
    }
}

fn shellQuote(arena: Allocator, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    try result.append(arena, '\'');
    for (value) |c| {
        if (c == '\'') {
            try result.appendSlice(arena, "'\"'\"'");
        } else {
            try result.append(arena, c);
        }
    }
    try result.append(arena, '\'');
    return result.items;
}

fn writeCmakeFiles(arena: Allocator, io: Io, staging: []const u8) !void {
    const cmake_dir = try fs.path.join(arena, &.{ staging, "share", "cmake" });
    try Io.Dir.cwd().createDirPath(io, try fs.path.join(arena, &.{ staging, "share", "wasi-sysroot", "include" }));
    try writeFile(
        io,
        try fs.path.join(arena, &.{ cmake_dir, "Platform", "WASI.cmake" }),
        "set(WASI 1)\n",
        false,
    );
    for (targets) |target| {
        const text = try std.fmt.allocPrint(
            arena,
            \\list(APPEND CMAKE_MODULE_PATH "${{CMAKE_CURRENT_LIST_DIR}}")
            \\set(CMAKE_SYSTEM_NAME WASI)
            \\set(CMAKE_SYSTEM_VERSION 1)
            \\set(CMAKE_SYSTEM_PROCESSOR wasm32)
            \\set(CMAKE_EXECUTABLE_SUFFIX .wasm)
            \\set(triple {s})
            \\if(WIN32)
            \\  set(WASI_HOST_EXE_SUFFIX ".exe")
            \\else()
            \\  set(WASI_HOST_EXE_SUFFIX "")
            \\endif()
            \\if(NOT WASI_SDK_PREFIX)
            \\  set(WASI_SDK_PREFIX "${{CMAKE_CURRENT_LIST_DIR}}/../..")
            \\endif()
            \\set(CMAKE_C_COMPILER "${{WASI_SDK_PREFIX}}/bin/clang${{WASI_HOST_EXE_SUFFIX}}")
            \\set(CMAKE_CXX_COMPILER "${{WASI_SDK_PREFIX}}/bin/clang++${{WASI_HOST_EXE_SUFFIX}}")
            \\set(CMAKE_ASM_COMPILER "${{CMAKE_C_COMPILER}}")
            \\set(CMAKE_AR "${{WASI_SDK_PREFIX}}/bin/llvm-ar${{WASI_HOST_EXE_SUFFIX}}")
            \\set(CMAKE_RANLIB "${{WASI_SDK_PREFIX}}/bin/llvm-ranlib${{WASI_HOST_EXE_SUFFIX}}")
            \\set(CMAKE_C_COMPILER_TARGET "${{triple}}")
            \\set(CMAKE_CXX_COMPILER_TARGET "${{triple}}")
            \\set(CMAKE_ASM_COMPILER_TARGET "${{triple}}")
            \\set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
            \\set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
            \\set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
            \\set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
            \\
            \\# .NET runs programs that call getpid to look for /proc/<pid>/ctl and /proc/<pid>/stat.
            \\# CMake can't run them when it cross-compiles, and stops if they link. They don't link with
            \\# the WASI SDK, which needs -lwasi-emulated-getpid for getpid, but they do with wazig.
            \\# WASI has no /proc, so they would exit with 1.
            \\set(HAVE_PROCFS_CTL_EXITCODE 1 CACHE STRING "")
            \\set(HAVE_PROCFS_STAT_EXITCODE 1 CACHE STRING "")
            \\
        ,
            .{target.cmake_triple},
        );
        const suffix = target.name[target.name.len - 2 ..];
        try writeFile(
            io,
            try fs.path.join(arena, &.{
                cmake_dir,
                try std.fmt.allocPrint(arena, "wasi-sdk-{s}.cmake", .{suffix}),
            }),
            text,
            false,
        );
    }
}

fn buildLibraries(
    arena: Allocator,
    io: Io,
    environ: process.Environ,
    zig: []const u8,
    lock_file: Io.File,
    global_cache_base: []const u8,
    staging: []const u8,
    probe_source: []const u8,
    selected: [targets.len]bool,
) !void {
    // Another version of the compiler at the same path must not find these libraries.
    const compiler_cache_key = try std.fmt.allocPrint(arena, "{s}-{x}", .{
        builtin.wazig_version_string, std.hash.Wyhash.hash(0, zig),
    });
    for (targets, selected) |target, enabled| {
        if (!enabled) continue;
        var jobs: std.ArrayList(BuildJob) = .empty;
        defer for (jobs.items) |*job| job.child.kill(io);
        inline for (.{ Variant.noeh, Variant.eh }) |variant| {
            const cache_root = try fs.path.join(arena, &.{
                global_cache_base,
                "wasi-sdk-layout",
                compiler_cache_key,
                target.name,
                @tagName(variant),
            });
            const global_cache = try fs.path.join(arena, &.{ cache_root, "global" });
            const local_cache = try fs.path.join(arena, &.{ cache_root, "local" });
            var env = try environ.createMap(arena);
            try env.put("ZIG_GLOBAL_CACHE_DIR", global_cache);
            try env.put("ZIG_LOCAL_CACHE_DIR", local_cache);

            const output = try fs.path.join(arena, &.{
                staging,
                try std.fmt.allocPrint(arena, "probe-{s}-{s}.wasm", .{ target.name, @tagName(variant) }),
            });
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{
                zig,
                "c++",
                try std.fmt.allocPrint(arena, "--target={s}", .{target.triple}),
                "-O2",
            });
            switch (variant) {
                .noeh => try argv.append(arena, "-fno-exceptions"),
                .eh => try argv.appendSlice(arena, &.{
                    "-mcpu=generic+exception_handling",
                    "-fwasm-exceptions",
                }),
            }
            try argv.appendSlice(arena, &.{
                probe_source,
                "-o",
                output,
            });
            std.log.info("building {s}/{s} C++ libraries", .{ target.name, @tagName(variant) });
            const child = process.spawn(io, .{
                .argv = argv.items,
                .environ_map = &env,
                .stdin = .ignore,
                .stdout = .inherit,
                .stderr = .inherit,
                .inherit_files = &.{lock_file},
            }) catch |err| return fail("unable to start wazig for {s}/{s}: {t}", .{
                target.name, @tagName(variant), err,
            });
            try jobs.append(arena, .{
                .child = child,
                .target = target,
                .variant = variant,
                .global_cache = global_cache,
            });
        }

        for (jobs.items) |*job| {
            const term = try job.child.wait(io);
            if (!term.success()) return fail("building {s}/{s} libraries {f}", .{
                job.target.name, @tagName(job.variant), term,
            });
            const library_dir = try fs.path.join(arena, &.{
                staging,
                "share",
                "wasi-sysroot",
                "lib",
                job.target.name,
                @tagName(job.variant),
            });
            for ([_][]const u8{ "libc++.a", "libc++abi.a" }) |library| {
                try copyCachedArchive(arena, io, job.global_cache, library, library_dir);
                if (job.variant == .noeh) {
                    try copyCachedArchive(
                        arena,
                        io,
                        job.global_cache,
                        library,
                        fs.path.dirname(library_dir).?,
                    );
                }
            }
            if (job.variant == .eh)
                try copyCachedArchive(arena, io, job.global_cache, "libunwind.a", library_dir);
        }
    }
}

fn copyCachedArchive(
    arena: Allocator,
    io: Io,
    global_cache: []const u8,
    basename: []const u8,
    destination_dir: []const u8,
) !void {
    const cwd = Io.Dir.cwd();
    var cache_dir = try cwd.openDir(io, global_cache, .{ .iterate = true });
    defer cache_dir.close(io);
    var walker = try cache_dir.walk(arena);
    defer walker.deinit();

    var found: ?[]const u8 = null;
    var found_mtime: i96 = std.math.minInt(i96);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !mem.eql(u8, entry.basename, basename)) continue;
        var file = try entry.dir.openFile(io, entry.basename, .{});
        defer file.close(io);
        const mtime = (try file.stat(io)).mtime.nanoseconds;
        if (mtime >= found_mtime) {
            found = try arena.dupe(u8, entry.path);
            found_mtime = mtime;
        }
    }
    const source = found orelse return fail("wazig did not produce {s}", .{basename});
    try cache_dir.copyFile(
        source,
        cwd,
        try fs.path.join(arena, &.{ destination_dir, basename }),
        io,
        .{ .make_path = true, .replace = true },
    );
}

const LlvmInfo = struct {
    version: []const u8,
    revision: []const u8,
};

fn getLlvmInfo(
    arena: Allocator,
    io: Io,
    environ: process.Environ,
    zig: []const u8,
) !LlvmInfo {
    var env = try environ.createMap(arena);
    const result = process.run(arena, io, .{
        .argv = &.{ zig, "clang", "--version" },
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| return fail("unable to query the bundled LLVM version: {t}", .{err});
    if (!result.term.success())
        return fail("unable to query the bundled LLVM version: {f}", .{result.term});
    const prefix = "clang version ";
    const start = mem.indexOf(u8, result.stdout, prefix) orelse
        return fail("unrecognized clang --version output", .{});
    const rest = result.stdout[start + prefix.len ..];
    const end = mem.indexOfAny(u8, rest, " \r\n") orelse rest.len;
    const revision = revision: {
        const revision_prefix = "llvm-project ";
        const revision_start = mem.indexOf(u8, result.stdout, revision_prefix) orelse
            break :revision "bundled with wazig";
        const revision_rest = result.stdout[revision_start + revision_prefix.len ..];
        const revision_end = mem.indexOfAny(u8, revision_rest, " )\r\n") orelse revision_rest.len;
        break :revision revision_rest[0..revision_end];
    };
    return .{
        .version = try arena.dupe(u8, rest[0..end]),
        .revision = try arena.dupe(u8, revision),
    };
}

fn runChecked(
    arena: Allocator,
    io: Io,
    environ: process.Environ,
    lock_file: Io.File,
    argv: []const []const u8,
) !void {
    var env = try environ.createMap(arena);
    var child = process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
        .inherit_files = &.{lock_file},
    }) catch |err| return fail("unable to run {s}: {t}", .{ argv[0], err });
    const term = try child.wait(io);
    if (!term.success()) return fail("{s} {f}", .{ argv[0], term });
}

fn installStaging(
    arena: Allocator,
    io: Io,
    staging: []const u8,
    destination: []const u8,
    destination_dir: Io.Dir,
    selected: [targets.len]bool,
) !void {
    const cwd = Io.Dir.cwd();
    var marker = try destination_dir.createFile(io, marker_name, .{});
    marker.close(io);

    var source = try cwd.openDir(io, staging, .{ .iterate = true });
    defer source.close(io);
    // Moving files out of a directory while it is iterated could skip entries.
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try source.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (mem.eql(u8, entry.path, "VERSION")) continue;
        switch (entry.kind) {
            .directory => try cwd.createDirPath(io, try fs.path.join(arena, &.{ destination, entry.path })),
            .file => try files.append(arena, try arena.dupe(u8, entry.path)),
            else => return fail("unexpected file type in generated layout: {s}", .{entry.path}),
        }
    }
    for (files.items) |path| {
        try moveStagedFile(io, source, path, cwd, try fs.path.join(arena, &.{ destination, path }));
    }

    for (targets, selected) |target, enabled| {
        if (!enabled) try removeGeneratedTarget(arena, io, destination_dir, target);
    }

    try moveStagedFile(
        io,
        source,
        "VERSION",
        cwd,
        try fs.path.join(arena, &.{ destination, "VERSION" }),
    );
    try destination_dir.deleteFile(io, marker_name);
}

fn moveStagedFile(
    io: Io,
    source_dir: Io.Dir,
    source_path: []const u8,
    destination_dir: Io.Dir,
    destination_path: []const u8,
) !void {
    source_dir.rename(source_path, destination_dir, destination_path, io) catch |err| switch (err) {
        error.CrossDevice => {
            try source_dir.copyFile(source_path, destination_dir, destination_path, io, .{
                .make_path = true,
                .replace = true,
            });
            try source_dir.deleteFile(io, source_path);
        },
        else => |e| return e,
    };
}

fn removeGeneratedTarget(arena: Allocator, io: Io, destination_dir: Io.Dir, target: Target) !void {
    const target_dir = try fs.path.join(arena, &.{ "share", "wasi-sysroot", "lib", target.name });
    for ([_][]const u8{
        "libc++.a",
        "libc++abi.a",
        "eh/libc++.a",
        "eh/libc++abi.a",
        "eh/libunwind.a",
        "noeh/libc++.a",
        "noeh/libc++abi.a",
    }) |name| {
        destination_dir.deleteFile(io, try fs.path.join(arena, &.{ target_dir, name })) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
    for ([_][]const u8{ "eh", "noeh" }) |variant| {
        destination_dir.deleteDir(io, try fs.path.join(arena, &.{ target_dir, variant })) catch |err| switch (err) {
            error.FileNotFound, error.DirNotEmpty => {},
            else => |e| return e,
        };
    }
    destination_dir.deleteDir(io, target_dir) catch |err| switch (err) {
        error.FileNotFound, error.DirNotEmpty => {},
        else => |e| return e,
    };
}

fn writeFile(io: Io, path: []const u8, contents: []const u8, executable: bool) !void {
    var atomic_file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = if (executable) .executable_file else .default_file,
        .make_path = true,
        .replace = true,
    });
    defer atomic_file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic_file.file.writer(io, &buffer);
    try writer.interface.writeAll(contents);
    try writer.interface.flush();
    try atomic_file.replace(io);
}
