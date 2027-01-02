//! Compares the timestamps of inputs with the time when the steps ran, to find changes that
//! - nothing noticed, because the directory was not watched yet: it was used for the first time by the last
//!   build, or the program just started, or `build.zig` changed. Then the step runs again.
//! - steps made themselves. Then they do not run again and again.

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
/// The steps whose inputs changed during the last build, maybe by one of the steps.
suspects: StepSet = .empty,
/// The steps to run again if nothing changes for a while.
delayed: StepSet = .empty,
/// The steps to run again with the next build, for any reason.
postponed: StepSet = .empty,
histories: std.array_hash_map.Auto(Step.Index, History) = .empty,
/// Null after `reset`.
current: ?Time = null,
/// For the step of the last call of `addNewInput`.
search: ?struct { Step.Index, Search } = null,
arena: std.heap.ArenaAllocator.State = .{},
/// The result of `getWriters`. Allocated in `arena`.
writers: ?[]const Period = null,
/// What is at each path, or null if nothing is there.
directories: std.array_hash_map.Custom(Cache.Path, ?Stat, Cache.Path.TableAdapter, false) = .empty,

pub const StepSet = std.array_hash_map.Auto(Step.Index, void);
const Hash = std.crypto.auth.siphash.SipHash128(1, 3);
/// For `History.count`.
const max_count = 15;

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
    /// Whether some of the last changes were at a time when no step ran that can have made them.
    has_others: bool = false,
    has_warned: bool = false,
    /// Since the warning, the files that steps change each time. Changes of others come from somebody else.
    usual_files: Files = .{},
    /// `start` of the step that the rest is about.
    start: i64 = 0,

    fn resetCount(history: *History) void {
        if (!history.has_warned) history.count = 0;
    }
};

/// In nanoseconds. Not related to the timestamps of files.
pub fn now(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .boot).nanoseconds);
}

/// In nanoseconds. Most systems update the time for files every 1 to 16 ms.
const precise = 20 * std.time.ns_per_ms;

pub const Time = struct {
    /// The result of `Changes.now` at that time.
    now: i64,
    /// The timestamp that files get if they change now. A file server can have another clock.
    file_system: Io.Timestamp,
    /// The timestamp of a file can be older than the change by up to this duration.
    precision: Io.Duration,

    pub fn get(cache: *const Cache) Io.Cancelable!Time {
        const file_system = try fileSystemTime(cache);
        const real: Io.Timestamp = .now(cache.io, .real);
        // Some file systems only count seconds.
        const is_precise = if (file_system) |timestamp|
            @rem(timestamp.nanoseconds, std.time.ns_per_s) != 0 or
                @abs(timestamp.durationTo(real).nanoseconds) < precise
        else
            false;
        return .{
            .now = now(cache.io),
            .file_system = file_system orelse real.subDuration(.fromSeconds(2)),
            .precision = if (is_precise) .fromNanoseconds(precise) else .fromSeconds(2),
        };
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

/// The timestamp that files get if they change now.
fn fileSystemTime(cache: *const Cache) Io.Cancelable!?Io.Timestamp {
    var file = cache.manifest_dir.createFile(cache.io, "timestamp", .{ .read = true, .truncate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
    defer file.close(cache.io);
    const stat = file.stat(cache.io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
    return stat.mtime;
}

/// Call this right before the step looks at its inputs. If a step that it depends on has just written files, they can
/// have the same timestamp as changes after the start. So this waits for the next one, mostly for about 1 ms.
pub fn startStep(maker: *const Maker, step_index: Step.Index) Io.Cancelable!void {
    const step = maker.stepByIndex(step_index);
    const has_new_files = now(maker.graph.io) - lastWrite(maker, step_index) < precise;
    step.file_system_start = if (has_new_files) try nextFileSystemTime(&maker.graph.cache) else 0;
    step.start = now(maker.graph.io);
}

/// Call this when the step is done.
pub fn endStep(maker: *const Maker, step_index: Step.Index) void {
    const step = maker.stepByIndex(step_index);
    step.end = if (canWriteInputs(step)) now(maker.graph.io) else lastWrite(maker, step_index);
}

/// When the last of the steps was done that this one depends on, also through others, and that can write files.
fn lastWrite(maker: *const Maker, step_index: Step.Index) i64 {
    const configuration = &maker.scanned_config.configuration;
    var last: i64 = 0;
    for (step_index.ptr(configuration).deps.slice(configuration)) |dependency|
        last = @max(last, maker.stepByIndex(dependency).end);
    return last;
}

/// Returns 0 if the next one is too late, for example if the file system only counts seconds.
fn nextFileSystemTime(cache: *const Cache) Io.Cancelable!i64 {
    const start = now(cache.io);
    const old = try fileSystemTime(cache) orelse return 0;
    while (true) {
        const new = try fileSystemTime(cache) orelse return 0;
        if (new.nanoseconds > old.nanoseconds) return @intCast(new.nanoseconds);
        if (now(cache.io) - start > precise) return 0;
        try cache.io.sleep(.fromMilliseconds(1), .awake);
    }
}

const Period = struct {
    start: Io.Timestamp,
    end: Io.Timestamp,

    fn contains(period: Period, timestamp: Io.Timestamp) bool {
        // Some file systems only count seconds, and FAT only every other second. The cache can be on a better one.
        const is_coarse = @rem(timestamp.nanoseconds, std.time.ns_per_s) == 0;
        const latest = timestamp.nanoseconds + @as(i96, if (is_coarse) 2 * std.time.ns_per_s - 1 else 0);
        return latest >= period.start.nanoseconds and timestamp.nanoseconds <= period.end.nanoseconds;
    }

    fn lessThan(_: void, a: Period, b: Period) bool {
        return a.start.nanoseconds < b.start.nanoseconds;
    }
};

const Stat = struct {
    /// The last change of the metadata, for example when it was moved here. For a symbolic link, the later one of
    /// the link and what it leads to.
    ctime: Io.Timestamp,
    mtime: Io.Timestamp,
};

/// If there are more than it can have, `contains` is always true.
const Files = struct {
    hashes: [8]u64 = undefined,
    len: usize = 0,

    fn hash(path: Cache.Path, name: []const u8) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ path.root_dir.path orelse "", path.sub_path, name }) |part| {
            hasher.update(part);
            hasher.update(&.{0});
        }
        return hasher.final();
    }

    fn add(files: *Files, file: u64) void {
        if (files.len < files.hashes.len) files.hashes[files.len] = file;
        files.len +|= 1;
    }

    fn contains(files: *const Files, file: u64) bool {
        return files.len > files.hashes.len or std.mem.findScalar(u64, files.hashes[0..files.len], file) != null;
    }
};

/// Looks for changes after a step started.
const Search = struct {
    is_configuration: bool,
    period: Period,
    /// When the steps ran that may have made the changes.
    writers: []const Period = &.{},
    usual_files: ?*const Files = null,
    any: bool = false,
    /// The files that changed at the time of `writers`.
    files: Files = .{},
    /// Whether there are changes at another time, or of a file that is not in `usual_files`.
    any_others: bool = false,

    fn add(s: *Search, stat: Stat, path: Cache.Path, name: []const u8) void {
        var has_changed = false;
        var is_other = false;
        for ([_]Io.Timestamp{ stat.ctime, stat.mtime }) |timestamp| {
            if (!s.period.contains(timestamp)) continue;
            has_changed = true;
            for (s.writers) |period| {
                if (period.contains(timestamp)) break;
            } else is_other = true;
        }
        if (!has_changed) return;
        s.any = true;
        const file = Files.hash(path, name);
        if (!is_other) s.files.add(file);
        if (s.usual_files) |usual| {
            if (!usual.contains(file)) is_other = true;
        }
        if (is_other) s.any_others = true;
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
    c.writers = null;
    var arena = c.arena.promote(c.maker.gpa);
    _ = arena.reset(.free_all);
    c.arena = arena.state;
    c.directories.clearRetainingCapacity();
}

/// For a directory that is watched since now. The special name "." is for everything in it.
pub fn addNewInput(c: *Changes, path: Cache.Path, basenames: []const []const u8, step_index: Step.Index) Error!void {
    if (c.unwatched.contains(step_index)) return;
    if (c.search == null or c.search.?[0] != step_index) {
        c.search = .{ step_index, try c.startSearch(step_index) };
    }
    const search = &c.search.?[1];
    try c.find(path, basenames, search);
    if (search.any) try c.unwatched.put(c.maker.gpa, step_index, {});
}

fn getCurrent(c: *Changes) Io.Cancelable!Time {
    if (c.current == null) c.current = try .get(&c.maker.graph.cache);
    return c.current.?;
}

fn startSearch(c: *Changes, step_index: Step.Index) Error!Search {
    const current = try c.getCurrent();
    const step = c.maker.stepByIndex(step_index);
    const start = current.periodOf(step).start;
    // It is too late if the clock went back since then.
    const is_exact = step.file_system_start != 0 and
        step.file_system_start <= start.nanoseconds + 2 * current.precision.nanoseconds;
    return .{
        .is_configuration = c.isConfiguration(step_index),
        .period = .{
            .start = if (is_exact) .fromNanoseconds(step.file_system_start) else start,
            // Later ones do not come from a change.
            .end = current.file_system.addDuration(.fromSeconds(2)),
        },
    };
}

/// For a change during the last build. `judge` has to tell if the step must run again, after all changes are known.
pub fn addSuspect(c: *Changes, step_index: Step.Index) Allocator.Error!void {
    try c.suspects.put(c.maker.gpa, step_index, {});
}

/// Steps come after the ones that they depend on.
pub fn sortSuspects(c: *Changes) void {
    const Order = struct {
        c: *const Changes,

        pub fn lessThan(order: @This(), a: usize, b: usize) bool {
            const keys = order.c.suspects.keys();
            return order.c.maker.stepByIndex(keys[a]).start < order.c.maker.stepByIndex(keys[b]).start;
        }
    };
    c.suspects.sort(Order{ .c = c });
}

/// Returns when the steps ran that may have changed inputs. A step can also write the input of one that does not depend
/// on it. They are in order, and do not overlap.
fn getWriters(c: *Changes) Error![]const Period {
    if (c.writers) |writers| return writers;
    const current = try c.getCurrent();
    var arena = c.arena.promote(c.maker.gpa);
    defer c.arena = arena.state;
    var periods: std.ArrayList(Period) = .empty;
    try periods.append(arena.allocator(), current.periodOf(c.maker.stepByIndex(c.configurationIndex())));
    for (c.maker.step_stack.keys()) |step_index| {
        const step = c.maker.stepByIndex(step_index);
        if (canWriteInputs(step)) try periods.append(arena.allocator(), current.periodOf(step));
    }
    std.mem.sort(Period, periods.items, {}, Period.lessThan);
    var len: usize = 0;
    for (periods.items) |period| {
        if (len > 0 and period.start.nanoseconds <= periods.items[len - 1].end.nanoseconds) {
            const end = &periods.items[len - 1].end;
            end.nanoseconds = @max(end.nanoseconds, period.end.nanoseconds);
        } else {
            periods.items[len] = period;
            len += 1;
        }
    }
    c.writers = periods.items[0..len];
    return c.writers.?;
}

/// For a change that was certainly not made by a step.
pub fn addOther(c: *Changes, step_index: Step.Index) void {
    const history = c.getHistory(step_index) orelse return;
    history.contents = null;
    history.resetCount();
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

/// Call this after `judge` was called for all suspects. `is_last` tells if none of them has to run again because of it.
pub fn finish(c: *Changes, is_last: bool) void {
    // Before that, the histories are necessary: steps can also change the inputs of each other in turn.
    if (is_last) {
        // The inputs of the other steps that ran did not change.
        if (c.suspects.contains(c.configurationIndex()) or
            c.maker.configuration_history.start == c.maker.configuration_start.?.now)
        {
            c.maker.configuration_history.resetCount();
        } else {
            c.maker.configuration_history.* = .{};
        }
        var i = c.histories.count();
        while (i > 0) {
            i -= 1;
            const step_index = c.histories.keys()[i];
            const history = &c.histories.values()[i];
            if (c.suspects.contains(step_index) or history.start == c.maker.stepByIndex(step_index).start) {
                history.resetCount();
            } else {
                c.histories.swapRemoveAt(i);
                c.removeWaiting(step_index);
            }
        }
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
/// also change the inputs each time while the steps run. So try it some more times when nothing else changes. That is
/// also so if no step can have done it, because a file server can have another clock.
pub fn judge(c: *Changes, w: *Watch, step_index: Step.Index) Error!bool {
    const gpa = c.maker.gpa;
    var search = try c.startSearch(step_index);
    search.writers = try c.getWriters();
    const current = c.current.?;

    if (!c.isConfiguration(step_index)) {
        const gop = try c.histories.getOrPut(gpa, step_index);
        if (!gop.found_existing) gop.value_ptr.* = .{};
    }
    const history = c.getHistory(step_index).?;
    const step = c.maker.stepByIndex(step_index);
    if (history.has_warned) search.usual_files = &history.usual_files;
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
    // For example, a program opened a file for writing but wrote nothing, or it changed before the step started, or a
    // file server has another clock. Then the metadata tells if there was a change since the last time.
    const only_metadata = changed_path == null;
    if (only_metadata) {
        hash.update("metadata");
        for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
            if (!w.mayHaveChanged(path)) continue;
            changed_path = path;
            try c.hashFiles(path, files.items, &search, &hash);
        }
    }
    const path = changed_path orelse return true;
    var contents: [Hash.mac_length]u8 = undefined;
    hash.final(&contents);

    const is_same = if (history.contents) |*old| std.mem.eql(u8, old, &contents) else false;
    const had_others = history.has_others;
    history.contents = contents;
    history.start = step.start;
    history.has_others = search.any_others;
    if (is_same and only_metadata) {
        if (has_run) history.runs_again = false;
        return false;
    }
    // Only steps wrote the same again, after this one ran.
    if (is_same and !search.any_others and !has_run) return false;
    const ran_again = history.runs_again;
    history.runs_again = true;
    if (is_same and !search.any_others) {
        history.same_count = if (ran_again) history.same_count + 1 else 1;
        switch (history.same_count) {
            1 => return true,
            2 => try c.delayed.put(gpa, step_index, {}),
            else => history.runs_again = false,
        }
        return false;
    }
    history.same_count = 0;
    // If a program runs for a long time, it is normal that the source files change each time. But `build.zig` can take
    // that long on a slow computer, and somebody changes its files less often.
    if (!search.is_configuration and current.now - step.start > 5 * std.time.ns_per_s) {
        history.count = 0;
        return true;
    }
    // After the warning, only changes by somebody else are a reason to run again.
    if (history.has_warned and !search.any_others) history.count = max_count;
    if (history.count < 10) {
        history.count += 1;
        return true;
    }
    if (history.count < max_count) {
        try c.delayed.put(gpa, step_index, {});
        return false;
    }
    if (!history.has_warned) {
        history.has_warned = true;
        history.usual_files = search.files;
        const name = if (c.isConfiguration(step_index)) "build.zig" else name: {
            const configuration = &c.maker.scanned_config.configuration;
            break :name step_index.ptr(configuration).name.slice(configuration);
        };
        std.log.warn("each build changes something in {f}, and '{s}' uses it; waiting for another change", .{ path, name });
    }
    if (search.any_others and !had_others) {
        history.count = 10; // If that happens again in the next build, the one after it is delayed, but not left out.
        return true;
    }
    try c.postponed.put(gpa, step_index, {});
    history.runs_again = false;
    return false;
}

fn configurationIndex(c: *const Changes) Step.Index {
    return @fromBackingInt(@intCast(c.maker.steps.len - 1));
}

fn isConfiguration(c: *const Changes, step_index: Step.Index) bool {
    return step_index == c.configurationIndex();
}

/// Whether the step ran, and may have written files that are inputs of another step or of itself.
fn canWriteInputs(step: *const MakerStep) bool {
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
            search.add(try statFile(io, directory, basename) orelse missing: {
                // It can have been there before.
                if (search.is_configuration and c.maker.configuration_files.wasMissing(path, basename)) continue;
                break :missing directory_stat;
            }, path, basename);
            continue;
        }
        search.add(directory_stat, path, basename);
        var it = directory.iterate();
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => null,
        }) |entry| {
            if (entry.kind == .directory) continue; // It is an input of its own.
            if (try statFile(io, directory, entry.name)) |stat| search.add(stat, path, entry.name);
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
    search.add(.{ .ctime = stat.ctime, .mtime = stat.ctime }, path, "");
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
