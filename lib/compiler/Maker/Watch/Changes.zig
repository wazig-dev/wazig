//! Compares the timestamps of inputs with the time when the steps ran, to find changes that
//! - nothing noticed, because the directory was not watched yet: it was used for the first time by the last
//!   build, or the program just started, or `build.zig` changed. Then the step runs again.
//! - steps made themselves. Then they do not run again and again. Timestamps cannot tell this, because somebody else can
//!   save a file at the same time. So see `Memory` for the files that already changed during the build before.

const Changes = @This();

const builtin = @import("builtin");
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
/// What is at each path, or null if nothing is there.
directories: std.array_hash_map.Custom(Cache.Path, ?Stat, Cache.Path.TableAdapter, false) = .empty,

pub const StepSet = std.array_hash_map.Auto(Step.Index, void);
const Hash = std.crypto.auth.siphash.SipHash128(1, 3);
/// For `Memory.File.count`. It is that high because somebody else could save a file each time while the same step runs, for
/// example a script that waits for its output. To build too often is better than to miss a change.
const max_count = 100;

pub const Error = Allocator.Error || Io.Cancelable;

/// The inputs of a step that changed during the last builds.
const History = struct {
    /// Null if there was no change, or if somebody else changed something.
    contents: ?[Hash.mac_length]u8 = null,
    /// How many runs in a row changed something, but not the contents.
    same_count: u8 = 0,
    /// Whether the next run of the step is one of these runs.
    runs_again: bool = false,
    /// The metadata of the files when no timestamp told what changed.
    metadata: ?[Hash.mac_length]u8 = null,
    /// How many times in a row that was so, each time with other metadata.
    metadata_count: u8 = 0,
    has_warned: bool = false,
    /// `start` of the step that the rest is about.
    start: i64 = 0,
};

/// What the last builds changed. It is kept when `build.zig` changes.
///
/// To find out if a step changes a file, its metadata is read before and after the step runs. But only for files that
/// already changed during the build before, because that would take long if there are many.
pub const Memory = struct {
    configuration: History = .{},
    mutex: Io.Mutex = .init,
    /// The keys are the result of `hashPath`.
    files: std.array_hash_map.Auto(u64, File) = .empty,

    /// For `File.writer`.
    const configuration_writer: Step.Index = @fromBackingInt(std.math.maxInt(u32));

    const File = struct {
        /// `sub_path` is allocated with `gpa`.
        path: Cache.Path,
        /// Whether this is for the names in a directory.
        is_list: bool,
        /// After the last build.
        last: State,
        /// Right after the last step that changed it. Null if none did during this build.
        after: ?State = null,
        /// The last step that changed it.
        writer: Step.Index = configuration_writer,
        /// Whether this step also ran during this build, and did not change it.
        was_kept: bool = false,
        /// How many times in a row that was so.
        kept_count: u8 = 0,
        /// How many times in a row the step ran since the first change, in builds that only started because of such
        /// changes. It can also change several files in turn.
        count: u8 = 0,
        /// Whether it is not known yet if steps change it.
        is_new: bool = true,

        fn resetCount(file: *File) void {
            file.count = 0;
            file.kept_count = 0;
        }

        /// Whether the step does not run again because of a change that it made.
        fn isOverLimit(file: *const File) bool {
            return file.limitedCount() >= max_count;
        }

        fn limitedCount(file: *const File) u8 {
            // Nobody waits for an output of `build.zig`, so 15 times are enough.
            return file.count +| if (file.writer == configuration_writer) @as(u8, max_count - 15) else 0;
        }
    };

    /// A hash of the metadata.
    const State = enum(u64) {
        missing = 0,
        _,

        fn init(stat: ?Stat) State {
            const s = stat orelse return .missing;
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, s.inode);
            std.hash.autoHash(&hasher, s.size);
            std.hash.autoHash(&hasher, s.mtime.nanoseconds);
            // On Windows, a virus scanner also changes this, mostly some milliseconds after the file was written.
            if (builtin.os.tag != .windows) std.hash.autoHash(&hasher, s.ctime.nanoseconds);
            return @fromBackingInt(hasher.final());
        }

        fn read(io: Io, path: Cache.Path) Io.Cancelable!State {
            return .init(try statFile(io, path.root_dir.handle, path.subPathOrDot()));
        }
    };

    /// The files before a step runs.
    pub const Snapshot = struct {
        states: std.array_hash_map.Auto(u64, State) = .empty,
        /// For directories. The keys are the result of `hashPath`.
        names: std.array_hash_map.Auto(u64, void) = .empty,

        pub fn deinit(snapshot: *Snapshot, gpa: Allocator) void {
            snapshot.states.deinit(gpa);
            snapshot.names.deinit(gpa);
        }
    };

    pub fn deinit(memory: *Memory, gpa: Allocator) void {
        memory.clear(gpa);
        memory.files.deinit(gpa);
    }

    fn clear(memory: *Memory, gpa: Allocator) void {
        while (memory.files.count() > 0) memory.removeAt(gpa, memory.files.count() - 1);
    }

    fn removeAt(memory: *Memory, gpa: Allocator, index: usize) void {
        gpa.free(memory.files.values()[index].path.sub_path);
        memory.files.swapRemoveAt(index);
    }

    /// Returns null if it is already there. Sets `path` and `is_list`.
    fn add(memory: *Memory, gpa: Allocator, directory: Cache.Path, name: []const u8, file: File) Allocator.Error!?*File {
        const gop = try memory.files.getOrPut(gpa, hashPath(directory, name));
        if (gop.found_existing) return null;
        errdefer _ = memory.files.pop();
        const is_list = std.mem.eql(u8, name, ".");
        gop.value_ptr.* = file;
        gop.value_ptr.is_list = is_list;
        gop.value_ptr.path = .{
            .root_dir = directory.root_dir,
            .sub_path = if (is_list or name.len == 0)
                try gpa.dupe(u8, directory.sub_path)
            else
                try Io.Dir.path.join(gpa, &.{ directory.sub_path, name }),
        };
        return gop.value_ptr;
    }

    /// Call this right before a step runs.
    pub fn takeSnapshot(memory: *Memory, io: Io, gpa: Allocator) Error!Snapshot {
        try memory.mutex.lock(io);
        defer memory.mutex.unlock(io);
        var snapshot: Snapshot = .{};
        errdefer snapshot.deinit(gpa);
        for (memory.files.keys(), memory.files.values()) |key, file| {
            try snapshot.states.put(gpa, key, try .read(io, file.path));
            if (!file.is_list) continue;
            const directory = try openDirectory(io, file.path) orelse continue;
            defer directory.close(io);
            var it = directory.iterate();
            while (try nextEntry(io, &it)) |entry| try snapshot.names.put(gpa, hashPath(file.path, entry.name), {});
        }
        return snapshot;
    }

    /// Call this right after a step ran.
    fn compare(
        memory: *Memory,
        io: Io,
        gpa: Allocator,
        snapshot: *const Snapshot,
        writer: Step.Index,
        /// False if there was nothing to do.
        has_run: bool,
        /// If a program runs for a long time, it is normal that somebody saves a file each time.
        is_slow: bool,
    ) Error!void {
        try memory.mutex.lock(io);
        defer memory.mutex.unlock(io);
        for (snapshot.states.keys(), snapshot.states.values()) |key, before| {
            const file = memory.files.getPtr(key) orelse continue;
            const after: State = try .read(io, file.path);
            if (after == before) {
                if (has_run and file.writer == writer) file.was_kept = true;
                continue;
            }
            // Otherwise, a step that ran at the same time changed it, and nothing did after that.
            if (file.after != after) {
                file.after = after;
                file.writer = writer;
            }
            if (is_slow) file.resetCount();
            if (!file.is_list) continue;
            // The step can use another name each time.
            const path = file.path;
            const count = file.count;
            const directory = try openDirectory(io, path) orelse continue;
            defer directory.close(io);
            var it = directory.iterate();
            while (try nextEntry(io, &it)) |entry| {
                if (snapshot.names.contains(hashPath(path, entry.name))) continue;
                const new = try memory.add(gpa, path, entry.name, .{
                    .path = undefined,
                    .is_list = undefined,
                    .last = .missing,
                    .writer = writer,
                    .count = count,
                    .is_new = false,
                }) orelse continue;
                new.after = try .read(io, new.path);
            }
        }
    }

    pub fn compareConfiguration(memory: *Memory, io: Io, gpa: Allocator, snapshot: *const Snapshot) Error!void {
        return memory.compare(io, gpa, snapshot, configuration_writer, true, false);
    }

    /// Call this after a build.
    fn countBuild(memory: *Memory) void {
        for (memory.files.values()) |*file| {
            if (file.after != null) {
                file.count +|= 1 +| file.kept_count;
                file.kept_count = 0;
            } else if (file.was_kept) {
                file.kept_count += 1;
                // After the warning, the step is another one now if it changes none of its files.
                if (file.kept_count > 10 or (file.isOverLimit() and !memory.anyOverLimit(file.writer))) file.resetCount();
            }
        }
    }

    /// Whether this step changed a file again after the warning.
    fn anyOverLimit(memory: *const Memory, writer: Step.Index) bool {
        for (memory.files.values()) |*file| {
            if (file.after != null and file.writer == writer and file.isOverLimit()) return true;
        }
        return false;
    }

    /// Somebody can save a file each time when an earlier step is done. Then it looks as if this step changes it. To find
    /// out, it starts later than usual after some builds.
    fn isInDoubt(memory: *Memory, io: Io, writer: Step.Index) Io.Cancelable!bool {
        try memory.mutex.lock(io);
        defer memory.mutex.unlock(io);
        for (memory.files.values()) |file| {
            if (file.writer == writer and file.count >= 5 and file.count < 20) return true;
        }
        return false;
    }
};

pub fn hashPath(directory: Cache.Path, name: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ directory.root_dir.path orelse "", directory.sub_path, name }) |part| {
        hasher.update(part);
        hasher.update(&.{0});
    }
    return hasher.final();
}

fn openDirectory(io: Io, path: Cache.Path) Io.Cancelable!?Io.Dir {
    return path.root_dir.handle.openDir(io, path.subPathOrDot(), .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
}

fn nextEntry(io: Io, it: *Io.Dir.Iterator) Io.Cancelable!?Io.Dir.Entry {
    return it.next(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
}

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
pub fn startStep(maker: *const Maker, step_index: Step.Index) Io.Cancelable!Memory.Snapshot {
    const io = maker.graph.io;
    const step = maker.stepByIndex(step_index);
    if (step.extended == .run and try maker.watch_memory.isInDoubt(io, step_index))
        try io.sleep(.fromMilliseconds(250), .awake);
    const has_new_files = now(io) - lastWrite(maker, step_index) < precise;
    step.file_system_start = if (has_new_files) try nextFileSystemTime(&maker.graph.cache) else 0;
    var snapshot: Memory.Snapshot = .{};
    if (canWriteInputs(step)) snapshot = maker.watch_memory.takeSnapshot(io, maker.gpa) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.OutOfMemory => .{}, // The changes count as those of somebody else.
    };
    step.start = now(io);
    return snapshot;
}

/// Call this when the step is done. `has_run` is false if one that it depends on failed.
pub fn endStep(maker: *const Maker, step_index: Step.Index, snapshot: *const Memory.Snapshot, has_run: bool) Io.Cancelable!void {
    const io = maker.graph.io;
    const step = maker.stepByIndex(step_index);
    if (!canWriteInputs(step)) {
        step.end = lastWrite(maker, step_index);
        return;
    }
    step.end = now(io);
    const is_slow = step.end - step.start > 5 * std.time.ns_per_s;
    maker.watch_memory.compare(io, maker.gpa, snapshot, step_index, has_run and !step.result_cached, is_slow) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.OutOfMemory => {},
    };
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
    inode: Io.File.INode,
    size: u64,
};

/// Looks for changes after a step started.
const Search = struct {
    is_configuration: bool,
    period: Period,
    /// To find out who made the changes.
    memory: ?*Memory = null,
    /// Without it, a file of `memory` only has to be another one than after the last build.
    use_timestamps: bool = true,
    any: bool = false,
    /// Whether somebody else changed a file.
    any_others: bool = false,
    /// Whether a step or somebody else changed a file.
    any_unknown: bool = false,
    /// The lowest `Memory.File.limitedCount` of the changes that steps made.
    count: u8 = std.math.maxInt(u8),
};

/// `stat` is null if the file does not exist. Then `timestamps` are those of the directory.
fn addStat(c: *Changes, s: *Search, directory: Cache.Path, name: []const u8, timestamps: Stat, stat: ?Stat) Allocator.Error!void {
    if (s.use_timestamps and !s.period.contains(timestamps.ctime) and !s.period.contains(timestamps.mtime)) return;
    const memory = s.memory orelse {
        s.any = true;
        return;
    };
    const state: Memory.State = .init(stat);
    const new = try memory.add(c.maker.gpa, directory, name, .{
        .path = undefined,
        .is_list = undefined,
        .last = state,
    });
    const file = new orelse memory.files.getPtr(hashPath(directory, name)).?;
    if (file.is_new) {
        s.any_unknown = true;
    } else if (file.after == state) {
        s.count = @min(s.count, file.limitedCount());
    } else if (file.after != null or file.last != state) {
        if (file.after == null) file.resetCount();
        s.any_others = true;
    } else return;
    s.any = true;
}

pub fn deinit(c: *Changes) void {
    const gpa = c.maker.gpa;
    c.unwatched.deinit(gpa);
    c.suspects.deinit(gpa);
    c.delayed.deinit(gpa);
    c.postponed.deinit(gpa);
    c.histories.deinit(gpa);
    c.directories.deinit(gpa);
}

/// The metadata that was read before can be out of date now.
pub fn reset(c: *Changes) void {
    c.current = null;
    c.search = null;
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

/// Call this before `judge`. Steps come after the ones that they depend on.
pub fn sortSuspects(c: *Changes) void {
    const Order = struct {
        c: *const Changes,

        pub fn lessThan(order: @This(), a: usize, b: usize) bool {
            const keys = order.c.suspects.keys();
            return order.c.maker.stepByIndex(keys[a]).start < order.c.maker.stepByIndex(keys[b]).start;
        }
    };
    c.suspects.sort(Order{ .c = c });
    c.maker.watch_memory.countBuild();
}

/// For a change that was certainly not made by a step.
pub fn addOther(c: *Changes, step_index: Step.Index) void {
    // The steps can be others now.
    if (c.isConfiguration(step_index)) c.maker.watch_memory.clear(c.maker.gpa);
    const history = c.getHistory(step_index) orelse return;
    history.contents = null;
}

fn getHistory(c: *Changes, step_index: Step.Index) ?*History {
    return if (c.isConfiguration(step_index)) &c.maker.watch_memory.configuration else c.histories.getPtr(step_index);
}

/// Call this after `judge` was called for all suspects. `is_last` tells if none of them has to run again because of it.
pub fn finish(c: *Changes, is_last: bool) Io.Cancelable!void {
    const gpa = c.maker.gpa;
    const memory = c.maker.watch_memory;
    // Before that, all of it is necessary: steps can also change the inputs of each other in turn.
    if (is_last) {
        // The inputs of the other steps that ran did not change.
        const configuration = &memory.configuration;
        if (!c.suspects.contains(c.configurationIndex()) and configuration.start != c.maker.configuration_start.?.now)
            configuration.* = .{};
        configuration.metadata_count = 0;
        var i = c.histories.count();
        while (i > 0) {
            i -= 1;
            const step_index = c.histories.keys()[i];
            const history = &c.histories.values()[i];
            history.metadata_count = 0;
            if (c.suspects.contains(step_index) or history.start == c.maker.stepByIndex(step_index).start) continue;
            c.histories.swapRemoveAt(i);
            c.removeWaiting(step_index);
        }
    }
    var i = memory.files.count();
    while (i > 0) {
        i -= 1;
        const file = &memory.files.values()[i];
        // After the warning, the next builds also are about the files that steps changed in turn.
        if (is_last and c.postponed.count() > 0 and file.count >= max_count / 2) file.count = max_count;
        if (is_last and !file.isOverLimit()) {
            memory.removeAt(gpa, i);
            continue;
        }
        file.last = try .read(c.maker.graph.io, file.path);
        file.after = null;
        file.was_kept = false;
        file.is_new = false;
    }
    c.suspects.clearRetainingCapacity();
    c.reset();
}

/// For a step that ran again for another reason.
fn removeWaiting(c: *Changes, step_index: Step.Index) void {
    _ = c.delayed.swapRemove(step_index);
    _ = c.postponed.swapRemove(step_index);
}

/// Returns whether the step has to run again now, or adds it to `delayed` or `postponed`. It only does the latter if steps
/// made the last changes. If that is not known, the step runs again.
///
/// If the contents are the same as before the step ran, it does not have to. But somebody else could also have changed them
/// while it ran, and then changed them back after it read them. So the same has to happen in two more runs, the second one
/// when nothing else changes.
///
/// If the contents are others each time, it would never end. So it stops after many builds, the last ones when nothing else
/// changes.
pub fn judge(c: *Changes, w: *Watch, step_index: Step.Index) Error!bool {
    const gpa = c.maker.gpa;
    var search = try c.startSearch(step_index);
    search.memory = c.maker.watch_memory;

    if (!c.isConfiguration(step_index)) {
        const gop = try c.histories.getOrPut(gpa, step_index);
        if (!gop.found_existing) gop.value_ptr.* = .{};
    }
    const history = c.getHistory(step_index).?;
    const step = c.maker.stepByIndex(step_index);
    const has_run = history.start != step.start;
    history.start = step.start;
    if (has_run) c.removeWaiting(step_index);

    var hash: Hash = .init(&@splat(0));
    const path = try c.findChanges(w, step, &search, &hash) orelse path: {
        // For example, a program opened a file for writing but wrote nothing, or it changed before the step started, or a
        // file server has another clock. Then the metadata tells if there was a change since the last time.
        var any_directory = false;
        for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
            if (!w.mayHaveChanged(path)) continue;
            any_directory = true;
            try c.hashFiles(path, files.items, &search, &hash);
        }
        if (!any_directory) return true;
        var metadata: [Hash.mac_length]u8 = undefined;
        hash.final(&metadata);
        if (history.metadata) |*old| if (std.mem.eql(u8, old, &metadata)) {
            if (has_run) history.runs_again = false;
            return false;
        };
        history.metadata = metadata;
        history.metadata_count +|= 1;
        if (history.metadata_count < 3) {
            history.contents = null;
            return true;
        }
        // This is slower if there are many files.
        search.use_timestamps = false;
        hash = .init(&@splat(0));
        break :path try c.findChanges(w, step, &search, &hash) orelse return false;
    };
    if (search.use_timestamps) history.metadata_count = 0;
    // The steps can be others now.
    if (search.is_configuration and (search.any_others or search.any_unknown)) {
        for (c.maker.watch_memory.files.values()) |*file| file.resetCount();
    }
    if (search.any_others) {
        history.contents = null;
        return true;
    }

    var contents: [Hash.mac_length]u8 = undefined;
    hash.final(&contents);
    const is_same = if (history.contents) |*old| std.mem.eql(u8, old, &contents) else false;
    history.contents = contents;
    // The same was written again, after this step ran.
    if (is_same and !has_run) return false;
    const ran_again = history.runs_again;
    history.runs_again = true;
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
    if (search.any_unknown or search.count < max_count - 5) return true;
    if (search.count < max_count) {
        try c.delayed.put(gpa, step_index, {});
        return false;
    }
    if (!history.has_warned) {
        history.has_warned = true;
        const name = if (c.isConfiguration(step_index)) "build.zig" else name: {
            const configuration = &c.maker.scanned_config.configuration;
            break :name step_index.ptr(configuration).name.slice(configuration);
        };
        std.log.warn("each build changes something in {f}, and '{s}' uses it; waiting for another change", .{ path, name });
    }
    try c.postponed.put(gpa, step_index, {});
    history.runs_again = false;
    return false;
}

/// Returns a directory with changes, or null if there are none. Adds the contents to `hash`, but not if `any_others`.
fn findChanges(c: *Changes, w: *Watch, step: *const MakerStep, search: *Search, hash: *Hash) Error!?Cache.Path {
    var changed_path: ?Cache.Path = null;
    for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
        if (!w.mayHaveChanged(path)) continue;
        search.any = false;
        try c.find(path, files.items, search);
        if (!search.any) continue;
        changed_path = path;
        if (!search.any_others) try c.hashFiles(path, files.items, search, hash);
    }
    return changed_path;
}

fn configurationIndex(c: *const Changes) Step.Index {
    return @fromBackingInt(@intCast(c.maker.steps.len - 1));
}

fn isConfiguration(c: *const Changes, step_index: Step.Index) bool {
    return step_index == c.configurationIndex();
}

/// Whether the step can write files that are inputs of another step or of itself.
fn canWriteInputs(step: *const MakerStep) bool {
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
    const directory = try openDirectory(io, path) orelse return;
    defer directory.close(io);
    for (basenames) |basename| {
        if (!std.mem.eql(u8, basename, ".")) {
            const stat = try statFile(io, directory, basename);
            // It can have been missing before.
            if (stat == null and search.is_configuration and c.maker.configuration_files.wasMissing(path, basename)) continue;
            try c.addStat(search, path, basename, stat orelse directory_stat, stat);
            continue;
        }
        try c.addStat(search, path, basename, directory_stat, directory_stat);
        var it = directory.iterate();
        while (try nextEntry(io, &it)) |entry| {
            if (entry.kind == .directory) continue; // It is an input of its own.
            if (try statFile(io, directory, entry.name)) |stat| try c.addStat(search, path, entry.name, stat, stat);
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
    const stat = try c.statDirectory(path);
    var timestamps = stat orelse parent_stat;
    timestamps.mtime = timestamps.ctime;
    try c.addStat(search, path, "", timestamps, stat);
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
    const unknown: Stat = .{ .ctime = .zero, .mtime = .zero, .inode = 0, .size = 0 };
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
    return .{ .ctime = ctime, .mtime = stat.mtime, .inode = stat.inode, .size = stat.size };
}

/// Only reads the files that changed.
fn hashFiles(c: *Changes, path: Cache.Path, basenames: []const []const u8, search: *const Search, hash: *Hash) Error!void {
    const gpa = c.maker.gpa;
    const io = c.maker.graph.io;
    hash.update(path.sub_path);
    hash.update(&.{0});
    const directory = try openDirectory(io, path) orelse return;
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
        while (try nextEntry(io, &it)) |entry| try names.put(arena, try arena.dupe(u8, entry.name), {});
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
