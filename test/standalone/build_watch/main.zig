//! Runs `zig build --watch` in an empty directory, and changes the source files. `compiler.zig` writes
//! what it finds in them to `seen`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{
    \\        .name = "app",
    \\        .root_module = b.createModule(.{
    \\            .root_source_file = b.path("src/main.zig"),
    \\            .target = b.graph.host,
    \\        }),
    \\    });
    \\    b.default_step.dependOn(&app.step);
    \\
    \\    const generate = b.addSystemCommand(&.{ b.graph.zig_exe, "generate" });
    \\    generate.addFileInput(b.path("input"));
    \\    generate.has_side_effects = true;
    \\    app.step.dependOn(&generate.step);
    \\}
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const maker, const compiler, const real_compiler, const zig_lib = args[1..5].*;

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/imported.zig", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "src/other", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "input", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "runs", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = "// 1 refuse" });

    try init.environ_map.put("REAL_COMPILER", real_compiler);
    _ = init.environ_map.swapRemove("ZIG_PROGRESS");
    const log = try cwd.createFile(io, "log", .{});
    defer log.close(io);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        maker,                                        "build",
        try arena.print("--zig-lib={s}", .{zig_lib}), try arena.print("--zig={s}", .{compiler}),
        "--global-cache=global-cache",                "--seed=0x0",
        "--watch",
    });
    // With it, the compiler stays alive for the next update. https://github.com/wazig-dev/wazig/issues/270
    if (builtin.os.tag != .windows) try argv.append(arena, "-fincremental");
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = init.environ_map,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    });
    defer child.kill(io);

    // The compiler has not sent any files yet.
    if (!try wasSeen(io, arena, "1 refuse", 3000)) return fail(io, arena, "the first update did not start");
    // `imported.zig` is not a directory, so the second import cannot be watched.
    const import = "const imported = .{ @import(\"imported.zig\"), @import(\"imported.zig/file.zig\") }; ";
    try change(io, arena, "src/main.zig", import ++ "// 2 crash");
    try change(io, arena, "src/imported.zig", "// 3");
    try change(io, arena, "src/main.zig", import ++ "// 4");
    // Now it has. Only the compiler knows that it uses `other`.
    try change(io, arena, "src/main.zig", import ++ "// 5 crash");
    try change(io, arena, "src/other", "// 6");
    try change(io, arena, "src/main.zig", import ++ "// 7 refuse");
    try change(io, arena, "src/other", "// 8");
    try change(io, arena, "src/main.zig", import ++ "// 9");

    // The generator writes a file that `app` used, and fails. That must not start an endless number of
    // updates. `change` may have started more than one.
    try change(io, arena, "input", "10 fail");
    var runs: []const u8 = "";
    for (0..15) |_| {
        try io.sleep(.fromSeconds(2), .awake);
        const old_runs = runs;
        runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
        if (std.mem.eql(u8, runs, old_runs)) break;
    } else return fail(io, arena, "updates without a change");
    try change(io, arena, "input", "11");
}

fn change(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    // `zig build` only notices changes after the last update is done. So if nothing happens, try again.
    for (0..30) |_| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
        if (try wasSeen(io, arena, data, 10)) return;
    }
    return fail(io, arena, try arena.print("no update after a change of {s} to: {s}", .{ path, data }));
}

fn wasSeen(io: Io, arena: std.mem.Allocator, data: []const u8, tenths: usize) !bool {
    for (0..tenths) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        const seen = Io.Dir.cwd().readFileAlloc(io, "seen", arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (std.mem.find(u8, seen, data) != null) return true;
    }
    return false;
}

fn fail(io: Io, arena: std.mem.Allocator, message: []const u8) !void {
    const log = try Io.Dir.cwd().readFileAlloc(io, "log", arena, .unlimited);
    std.debug.print("{s}\n\nThe output of zig build:\n{s}\n", .{ message, log });
    return error.TestFailed;
}
