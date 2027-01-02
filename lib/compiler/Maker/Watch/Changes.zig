//! Compares the timestamps of inputs with the time when the steps ran, to find changes that
//! - nothing noticed, because the directory was not watched yet: it was used for the first time by the last
//!   build, or the program just started, or `build.zig` changed. Then the step runs again.
//! - a step made itself, after it or a step that it depends on used the file. Then the steps do not run again and
//!   again.

const Changes = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cache = std.Build.Cache;
const Configuration = std.Build.Configuration;
const Step = Configuration.Step;

const Maker = @import("../../Maker.zig");
const MakerStep = @import("../Step.zig");
const Watch = @import("../Watch.zig");

maker: *Maker,
/// The steps whose inputs changed before they were watched.
unwatched: StepSet = .empty,
/// The steps whose inputs changed during the last build, maybe by a step that would run again because of that.
suspects: StepSet = .empty,
/// The steps to run again if nothing changes for a while.
delayed: StepSet = .empty,
/// The steps to run again with the next build, for any reason.
postponed: StepSet = .empty,
histories: std.array_hash_map.Auto(Step.Index, History) = .empty,
/// Null after `reset`.
current: ?Time = null,
/// For the step of the last call of `addNewInput`. Allocated in `arena`.
search: ?struct { Step.Index, Search } = null,
arena: std.heap.ArenaAllocator.State = .{},
/// What is at each path, or null if nothing is there.
directories: std.array_hash_map.Custom(Cache.Path, ?Stat, Cache.Path.TableAdapter, false) = .empty,

pub const StepSet = std.array_hash_map.Auto(Step.Index, void);
const Hash = std.crypto.auth.siphash.SipHash128(1, 3);

pub const Error = Allocator.Error || Io.Cancelable;

/// The inputs of a step that changed during the builds before, since the last change that was certainly not made
/// by a step.
pub const History = struct {
    /// Null if there was no change.
    contents: ?[Hash.mac_length]u8 = null,
    /// How many times in a row the step ran again because builds changed them to something else. Starts that were
    /// delayed only count if nothing else happened for that time.
    count: u8 = 0,
    /// How many of these runs in a row did not change the contents.
    same_count: u8 = 0,
    /// Whether the next run of the step is one of these runs.
    runs_again: bool = false,
    has_warned: bool = false,
    /// `start` of the step that the rest is about.
    start: i64 = 0,
};

/// In nanoseconds. Not related to the timestamps of files.
pub fn now(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .boot).nanoseconds);
}

pub const Time = struct {
    /// The result of `Changes.now` at that time.
    now: i64,
    /// The timestamp that files get if they change now. A file server can have another clock.
    file_system: Io.Timestamp,
    /// The timestamp of a file can be older than the change by up to this duration.
    precision: Io.Duration,

    pub fn get(cache: *const Cache) Io.Cancelable!Time {
        const file_system = fileSystemTime(cache) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => null,
        };
        const real: Io.Timestamp = .now(cache.io, .real);
        // Most systems update the time for files every 1 to 16 ms. Some file systems only count seconds.
        const precise: Io.Duration = .fromMilliseconds(20);
        const is_precise = if (file_system) |timestamp|
            @rem(timestamp.nanoseconds, std.time.ns_per_s) != 0 or
                @abs(timestamp.durationTo(real).nanoseconds) < precise.nanoseconds
        else
            false;
        return .{
            .now = now(cache.io),
            .file_system = file_system orelse real.subDuration(.fromSeconds(2)),
            .precision = if (is_precise) precise else .fromSeconds(2),
        };
    }

    fn fileSystemTime(cache: *const Cache) !Io.Timestamp {
        var file = try cache.manifest_dir.createFile(cache.io, "timestamp", .{ .read = true, .truncate = true });
        defer file.close(cache.io);
        return (try file.stat(cache.io)).mtime;
    }

    /// The timestamps that files can have if they changed while the step ran.
    fn periodOf(current: Time, step: *const MakerStep) Period {
        return .{
            .start = current.toFileSystem(step.start).subDuration(current.precision),
            .end = current.toFileSystem(step.end).addDuration(current.precision),
        };
    }

    fn toFileSystem(current: Time, time: i64) Io.Timestamp {
        return current.file_system.subDuration(.fromNanoseconds(current.now - time));
    }
};

const Period = struct {
    start: Io.Timestamp,
    end: Io.Timestamp,

    fn contains(period: Period, timestamp: Io.Timestamp) bool {
        return timestamp.nanoseconds >= period.start.nanoseconds and timestamp.nanoseconds <= period.end.nanoseconds;
    }
};

const Stat = struct {
    /// The last change of the metadata, for example when it was moved here. For a symbolic link, the later one of
    /// the link and what it leads to.
    ctime: Io.Timestamp,
    mtime: Io.Timestamp,
};

/// Looks for changes after a step started.
const Search = struct {
    period: Period,
    /// When the steps ran that this one depends on. What they wrote can have the timestamp of the start.
    earlier: std.ArrayList(Period) = .empty,
    /// When the steps ran that may have made the changes.
    writers: std.ArrayList(Period) = .empty,
    any: bool = false,
    /// Whether there are changes at another time than `writers`.
    any_others: bool = false,

    fn add(s: *Search, stat: Stat) void {
        for ([_]Io.Timestamp{ stat.ctime, stat.mtime }) |timestamp| {
            if (!s.period.contains(timestamp)) continue;
            if (isInAny(s.earlier.items, timestamp)) continue;
            s.any = true;
            if (!isInAny(s.writers.items, timestamp)) s.any_others = true;
        }
    }

    fn isInAny(periods: []const Period, timestamp: Io.Timestamp) bool {
        for (periods) |period| if (period.contains(timestamp)) return true;
        return false;
    }
};

pub fn deinit(c: *Changes) void {
    const gpa = c.maker.gpa;
    c.unwatched.deinit(gpa);
    c.suspects.deinit(gpa);
    c.delayed.deinit(gpa);
    c.postponed.deinit(gpa);
    c.histories.deinit(gpa);
    c.directories.deinit(gpa);
    c.arena.promote(gpa).deinit();
}

/// The metadata that was read before can be out of date now.
pub fn reset(c: *Changes) void {
    c.current = null;
    c.search = null;
    var arena = c.arena.promote(c.maker.gpa);
    _ = arena.reset(.free_all);
    c.arena = arena.state;
    c.directories.clearRetainingCapacity();
}

/// For a directory that is watched since now. The special name "." is for everything in it.
pub fn addNewInput(c: *Changes, path: Cache.Path, basenames: []const []const u8, step_index: Step.Index) Error!void {
    if (c.unwatched.contains(step_index)) return;
    if (c.search == null or c.search.?[0] != step_index) {
        var arena = c.arena.promote(c.maker.gpa);
        defer c.arena = arena.state;
        c.search = .{ step_index, try c.startSearch(step_index) };
        var earlier: StepSet = .empty;
        try c.addDependencies(arena.allocator(), step_index, &earlier);
        for (earlier.keys()) |other| {
            if (!c.canWriteInputs(other)) continue;
            try c.search.?[1].earlier.append(arena.allocator(), c.current.?.periodOf(c.maker.stepByIndex(other)));
        }
    }
    const search = &c.search.?[1];
    try c.find(path, basenames, search);
    if (search.any) try c.unwatched.put(c.maker.gpa, step_index, {});
}

fn startSearch(c: *Changes, step_index: Step.Index) Error!Search {
    if (c.current == null) c.current = try .get(&c.maker.graph.cache);
    const current = c.current.?;
    const step = c.maker.stepByIndex(step_index);
    return .{
        .period = .{
            .start = if (c.isConfiguration(step_index))
                c.maker.configuration_start.?.file_system
            else
                current.periodOf(step).start,
            // Later ones do not come from a change.
            .end = current.file_system.addDuration(.fromSeconds(2)),
        },
    };
}

/// For a change during the last build. If this returns true, `judge` has to tell if the step must run again, after
/// all changes are known.
pub fn addSuspect(c: *Changes, step_index: Step.Index) Error!bool {
    if (c.suspects.contains(step_index)) return true;
    var arena: std.heap.ArenaAllocator = .init(c.maker.gpa);
    defer arena.deinit();
    var later: StepSet = .empty;
    try c.addDependants(arena.allocator(), step_index, &later);
    for (later.keys()) |other| {
        if (c.canWriteInputs(other)) break;
    } else return false;
    try c.suspects.put(c.maker.gpa, step_index, {});
    return true;
}

/// For a change that was certainly not made by a step.
pub fn addOther(c: *Changes, step_index: Step.Index) void {
    const history = c.getHistory(step_index) orelse return;
    history.contents = null;
    if (!history.has_warned) history.count = 0;
}

/// Nothing changed for a while.
pub fn countDelayed(c: *Changes) void {
    for (c.delayed.keys()) |step_index| {
        if (c.getHistory(step_index)) |history| history.count += 1;
    }
}

fn getHistory(c: *Changes, step_index: Step.Index) ?*History {
    return if (c.isConfiguration(step_index)) c.maker.configuration_history else c.histories.getPtr(step_index);
}

/// Call this after `judge` was called for all suspects.
pub fn finish(c: *Changes) void {
    // The inputs of the other steps that ran did not change.
    if (!c.suspects.contains(c.configurationIndex()) and
        c.maker.configuration_history.start != c.maker.configuration_start.?.now) c.maker.configuration_history.* = .{};
    var i = c.histories.count();
    while (i > 0) {
        i -= 1;
        const step_index = c.histories.keys()[i];
        if (c.suspects.contains(step_index) or c.histories.values()[i].start == c.maker.stepByIndex(step_index).start) continue;
        c.histories.swapRemoveAt(i);
        c.removeWaiting(step_index);
    }
    c.suspects.clearRetainingCapacity();
    c.reset();
}

/// For a step that ran again for another reason.
fn removeWaiting(c: *Changes, step_index: Step.Index) void {
    _ = c.delayed.swapRemove(step_index);
    _ = c.postponed.swapRemove(step_index);
}

/// Returns whether the step has to run again now, or adds it to `delayed` or `postponed`.
///
/// If only steps can have changed its inputs, and the contents are the same as before the step ran, it does not have
/// to. But somebody else could also have changed them while it ran, and then changed them back after it read them. So
/// the same has to happen in two more runs, the second one when nothing else changes.
///
/// If the contents are others each time, a step could do that, and it would never end. But somebody else could
/// also change the inputs each time while the steps run. So try it some more times when nothing else changes.
pub fn judge(c: *Changes, w: *Watch, step_index: Step.Index) Error!bool {
    const gpa = c.maker.gpa;
    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var search = try c.startSearch(step_index);
    const current = c.current.?;
    var later: StepSet = .empty;
    try c.addDependants(arena, step_index, &later);
    for (later.keys()) |other| {
        if (c.canWriteInputs(other)) try search.writers.append(arena, current.periodOf(c.maker.stepByIndex(other)));
    }

    if (!c.isConfiguration(step_index)) {
        const gop = try c.histories.getOrPut(gpa, step_index);
        if (!gop.found_existing) gop.value_ptr.* = .{};
    }
    const history = c.getHistory(step_index).?;
    const step = c.maker.stepByIndex(step_index);
    const has_run = history.start != step.start;
    if (has_run) c.removeWaiting(step_index);
    var hash: Hash = .init(&@splat(0));
    var changed_path: ?Cache.Path = null;
    for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
        if (!w.mayHaveChanged(path)) continue;
        search.any = false;
        try c.find(path, files.items, &search);
        if (!search.any) continue;
        changed_path = path;
        try c.hashFiles(path, files.items, &search, &hash);
    }
    if (changed_path == null) {
        // For example, it changed before the step started, or a file server has another clock.
        history.* = .{ .start = step.start };
        return true;
    }
    var contents: [Hash.mac_length]u8 = undefined;
    hash.final(&contents);

    const is_same = if (history.contents) |*old| std.mem.eql(u8, old, &contents) else false;
    history.contents = contents;
    history.start = step.start;
    // Only steps that depend on this one wrote the same again.
    if (is_same and !search.any_others and !has_run) return false;
    const ran_again = history.runs_again;
    history.runs_again = true;
    if (search.any_others) {
        history.same_count = 0;
        if (!history.has_warned) history.count = 0;
        return true;
    }
    if (is_same) {
        history.same_count = if (ran_again) history.same_count + 1 else 1;
        switch (history.same_count) {
            1 => return true,
            2 => try c.delayed.put(gpa, step_index, {}),
            else => history.runs_again = false,
        }
        return false;
    }
    history.same_count = 0;
    // If a program runs for a long time, it is normal that the source files change each time.
    if (current.now - step.start > 5 * std.time.ns_per_s) {
        history.count = 0;
        return true;
    }
    if (history.count < 10) {
        history.count += 1;
        return true;
    }
    if (history.count < 15) {
        try c.delayed.put(gpa, step_index, {});
        return false;
    }
    try c.postponed.put(gpa, step_index, {});
    history.runs_again = false;
    if (history.has_warned) return false;
    history.has_warned = true;
    const configuration = &c.maker.scanned_config.configuration;
    const name = if (c.isConfiguration(step_index)) "build.zig" else step_index.ptr(configuration).name.slice(configuration);
    std.log.warn("each build changes something in {f}, and '{s}' uses it; waiting for another change", .{
        changed_path.?, name,
    });
    return false;
}

/// Also adds the step itself. All steps run again after a change of `build.zig`.
fn addDependants(c: *Changes, arena: Allocator, step_index: Step.Index, set: *StepSet) Allocator.Error!void {
    if (c.isConfiguration(step_index)) {
        for (c.maker.step_stack.keys()) |other| try set.put(arena, other, {});
        return;
    }
    const gop = try set.getOrPut(arena, step_index);
    if (gop.found_existing) return;
    for (c.maker.stepByIndex(step_index).dependants.items) |dependant| try c.addDependants(arena, dependant, set);
}

/// Does not add the step itself.
fn addDependencies(c: *Changes, arena: Allocator, step_index: Step.Index, set: *StepSet) Allocator.Error!void {
    if (c.isConfiguration(step_index)) return;
    const configuration = &c.maker.scanned_config.configuration;
    for (step_index.ptr(configuration).deps.slice(configuration)) |dependency| {
        const gop = try set.getOrPut(arena, dependency);
        if (!gop.found_existing) try c.addDependencies(arena, dependency, set);
    }
}

fn configurationIndex(c: *const Changes) Step.Index {
    return @fromBackingInt(@intCast(c.maker.steps.len - 1));
}

fn isConfiguration(c: *const Changes, step_index: Step.Index) bool {
    return step_index == c.configurationIndex();
}

/// Whether the step ran, and may have written files that are inputs of another step or of itself.
fn canWriteInputs(c: *const Changes, step_index: Step.Index) bool {
    if (c.isConfiguration(step_index)) return false;
    const step = c.maker.stepByIndex(step_index);
    if (step.start == 0) return false;
    return switch (step.extended) {
        .fmt, .install_artifact, .install_dir, .install_file, .obj_copy, .run, .update_source_files, .write_file => true,
        .check_file, .compile, .config_header, .fail, .find_program, .options, .top_level, .translate_c => false,
    };
}

fn find(c: *Changes, path: Cache.Path, basenames: []const []const u8, search: *Search) Error!void {
    const graph = c.maker.graph;
    // Only builds write there.
    for ([_]Cache.Directory{ graph.local_cache_root, graph.global_cache_root }) |cache_root| {
        if (path.root_dir.eql(cache_root)) return;
    }
    try c.findReplaced(path, search);

    const io = graph.io;
    const directory_stat = try c.statDirectory(path) orelse return;
    const directory = path.root_dir.handle.openDir(io, path.subPathOrDot(), .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return,
    };
    defer directory.close(io);
    for (basenames) |basename| {
        if (!std.mem.eql(u8, basename, ".")) {
            // If it does not exist, it can have been there before.
            search.add(try statFile(io, directory, basename) orelse directory_stat);
            continue;
        }
        search.add(directory_stat);
        var it = directory.iterate();
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => null,
        }) |entry| {
            if (entry.kind == .directory) continue; // It is an input of its own.
            if (try statFile(io, directory, entry.name)) |stat| search.add(stat);
        }
    }
}

/// Finds out if there can have been another directory at the path. What is in the new one can be old.
fn findReplaced(c: *Changes, path: Cache.Path, search: *Search) Error!void {
    const parent = path.dirname() orelse return;
    // The build creates folders in its own one, such as `.zig-cache`.
    const graph = c.maker.graph;
    if (path.root_dir.path == null and
        std.mem.eql(u8, path.sub_path, graph.build_root_directory.path orelse graph.cache.cwd)) return;
    try c.findReplaced(parent, search);
    const parent_stat = try c.statDirectory(parent) orelse return;
    if (!search.period.contains(parent_stat.ctime)) return;
    const stat = try c.statDirectory(path) orelse parent_stat;
    search.add(.{ .ctime = stat.ctime, .mtime = stat.ctime });
}

fn statDirectory(c: *Changes, path: Cache.Path) Error!?Stat {
    const gop = try c.directories.getOrPut(c.maker.gpa, path);
    if (!gop.found_existing) {
        errdefer _ = c.directories.pop();
        gop.value_ptr.* = try statFile(c.maker.graph.io, path.root_dir.handle, path.subPathOrDot());
    }
    return gop.value_ptr.*;
}

/// Returns null if nothing is there.
fn statFile(io: Io, directory: Io.Dir, sub_path: []const u8) Io.Cancelable!?Stat {
    const unknown: Stat = .{ .ctime = .zero, .mtime = .zero };
    var stat = directory.statFile(io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.FileNotFound, error.NotDir => return null,
        else => return unknown,
    };
    var ctime = stat.ctime;
    if (stat.kind == .sym_link) {
        stat = directory.statFile(io, sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.FileNotFound, error.NotDir => return null,
            else => return unknown,
        };
        ctime.nanoseconds = @max(ctime.nanoseconds, stat.ctime.nanoseconds);
    }
    return .{ .ctime = ctime, .mtime = stat.mtime };
}

/// Only reads the files that changed.
fn hashFiles(c: *Changes, path: Cache.Path, basenames: []const []const u8, search: *const Search, hash: *Hash) Error!void {
    const gpa = c.maker.gpa;
    const io = c.maker.graph.io;
    hash.update(path.sub_path);
    hash.update(&.{0});
    const directory = path.root_dir.handle.openDir(io, path.subPathOrDot(), .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return,
    };
    defer directory.close(io);

    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var names: std.array_hash_map.String(void) = .empty;
    for (basenames) |basename| {
        if (!std.mem.eql(u8, basename, ".")) {
            try names.put(arena, basename, {});
            continue;
        }
        var it = directory.iterate();
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => null,
        }) |entry| try names.put(arena, try arena.dupe(u8, entry.name), {});
    }
    std.mem.sort([]const u8, names.keys(), {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (names.keys()) |name| {
        hash.update(name);
        hash.update(&.{0});
        hashFile(io, directory, name, search.period, hash) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => hash.update("\x00error"), // For example, it does not exist.
        };
    }
}

fn hashFile(io: Io, directory: Io.Dir, name: []const u8, period: Period, hash: *Hash) !void {
    const stat = try directory.statFile(io, name, .{});
    // To open something else could wait for another program.
    if (stat.kind != .file) return hash.update("\x00other");
    if (!period.contains(stat.ctime) and !period.contains(stat.mtime)) {
        const metadata: [2]i128 = .{ stat.size, stat.mtime.nanoseconds };
        return hash.update(std.mem.asBytes(&metadata));
    }
    const file = try directory.openFile(io, name, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var size: u64 = 0;
    while (true) {
        const len = try file.readPositionalAll(io, &buffer, size);
        hash.update(buffer[0..len]);
        size += len;
        if (len < buffer.len) break;
    }
    hash.update(std.mem.asBytes(&size));
}
