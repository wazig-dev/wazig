const Watch = @This();
const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const fatal = std.process.fatal;
const Configuration = std.Build.Configuration;

pub const Changes = @import("Watch/Changes.zig");
const FsEvents = @import("Watch/FsEvents.zig");
const Step = @import("Step.zig");
const Maker = @import("../Maker.zig");

os: Os,
/// The number to show as the number of directories being watched.
dir_count: usize,
// These fields are common to most implementations so are kept here for simplicity.
// They are `undefined` on implementations which do not utilize then.
dir_table: DirTable,
generation: Generation,
maker: *Maker,
/// Whether `wait` still looks at what changed before the last `update`. Steps could have done that.
after_update: bool = false,
/// Whether the last result of `wait` is about that.
is_result_of_update: bool = false,
changes: Changes,

pub const have_impl = Os != void;

/// Key is the directory to watch which contains one or more files we are
/// interested in noticing changes to.
///
/// Value is generation.
const DirTable = std.array_hash_map.Custom(Cache.Path, void, Cache.Path.TableAdapter, false);

/// Special key of "." means any changes in this directory trigger the steps.
const ReactionSet = std.array_hash_map.String(StepSet);
const StepSet = std.array_hash_map.Auto(Configuration.Step.Index, Generation);

/// The paths of the input directories, and what was there before the steps ran.
fn PathTable(comptime Id: type) type {
    return std.array_hash_map.Custom(Cache.Path, struct {
        dir: Input(Id),
        /// False after the `update` that added it. Nothing noticed changes before that.
        is_new: bool = true,
        steps: StepSet,
    }, Cache.Path.TableAdapter, false);
}

fn Input(comptime Id: type) type {
    return union(enum) {
        /// A key in `handle_table`. Several paths can lead to the same directory.
        id: Id,
        missing,
        /// For example, there is no permission to read it.
        unwatchable,
    };
}

const Kind = enum { input, parent };

const Generation = u8;

/// The names in a directory that are part of the path of an input directory. Allocated with the names.
const Parts = std.array_hash_map.String(void);

fn clearParts(parts: *Parts, gpa: Allocator) void {
    for (parts.keys()) |name| gpa.free(name);
    parts.clearRetainingCapacity();
}

fn addPart(parts: *Parts, gpa: Allocator, part: []const u8) Allocator.Error!void {
    if (parts.contains(part)) return;
    const name = try gpa.dupe(u8, part);
    errdefer gpa.free(name);
    try parts.put(gpa, name, {});
}

/// The symbolic links in a directory.
const Links = struct {
    /// Keys are the names, allocated with `gpa`. Values are the paths that the links contain, which another link can be
    /// at, or null if nobody asked for them yet.
    table: std.array_hash_map.String(?Cache.Path) = .empty,
    /// False if there can be others now.
    is_read: bool = false,

    fn clear(links: *Links, gpa: Allocator) void {
        for (links.table.keys()) |name| gpa.free(name);
        links.table.clearRetainingCapacity();
    }

    fn deinit(links: *Links, gpa: Allocator) void {
        links.clear(gpa);
        links.table.deinit(gpa);
    }
};

fn deinitReactionSet(reaction_set: *ReactionSet, gpa: Allocator) void {
    for (reaction_set.values()) |*step_set| step_set.deinit(gpa);
    reaction_set.deinit(gpa);
}

const Hash = std.hash.Wyhash;
const Cache = std.Build.Cache;

const Os = switch (builtin.os.tag) {
    .linux => struct {
        const posix = std.posix;

        paths: PathTable(FileHandle),
        /// The input directories and their parents.
        handle_table: HandleTable,
        /// fanotify file descriptors are keyed by mount id since marks
        /// are limited to a single filesystem. Parents have their own, because
        /// too many events in them are not a problem.
        poll_fds: std.array_hash_map.Auto(Group, posix.pollfd),
        /// Whether `wait` has to call `watchParents`.
        parents_changed: bool,
        /// False after a limit of the system was reached.
        can_watch_parents: bool,

        const Id = FileHandle;
        const MountId = i32;
        const Group = struct { mount_id: MountId, kind: Kind };
        const HandleTable = std.array_hash_map.Custom(FileHandle, struct {
            /// One of the paths that led to the directory.
            path: Cache.Path,
            marks: std.EnumSet(Kind),
            /// For `removeUnused`.
            is_input: bool,
            /// For `mayHaveChanged`.
            has_changed: bool,
            links: Links = .{},
            reaction_set: ReactionSet,
            /// Empty if it is not a parent of an input directory.
            parts: Parts,
        }, FileHandle.Adapter, false);

        const fan_mask: std.os.linux.fanotify.MarkMask = .{
            .CLOSE_WRITE = true,
            .CREATE = true,
            .DELETE = true,
            .DELETE_SELF = true,
            .EVENT_ON_CHILD = true,
            .MOVED_FROM = true,
            .MOVED_TO = true,
            .MOVE_SELF = true,
            .ONDIR = true,
        };

        const parent_fan_mask: std.os.linux.fanotify.MarkMask = .{
            .CREATE = true,
            .DELETE = true,
            .MOVED_FROM = true,
            .MOVED_TO = true,
            .ONDIR = true,
        };

        const FileHandle = struct {
            /// Two file systems can have directories with the same handle.
            mount_id: MountId,
            handle: *align(1) std.os.linux.file_handle,

            const Buffer = struct {
                bytes: [@sizeOf(std.os.linux.file_handle) + 128]u8 align(@alignOf(std.os.linux.file_handle)),
            };

            /// The result points into `buffer`.
            fn get(path: Cache.Path, buffer: *Buffer) !FileHandle {
                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const adjusted_path = if (path.sub_path.len == 0) "./" else std.mem.print(&path_buffer, "{s}/", .{
                    path.sub_path,
                }) catch return error.NameTooLong;
                const handle: *std.os.linux.file_handle = @ptrCast(&buffer.bytes);
                handle.handle_bytes = buffer.bytes.len - @sizeOf(std.os.linux.file_handle);
                var mount_id: MountId = undefined;
                try posix.name_to_handle_at(path.root_dir.handle.handle, adjusted_path, handle, &mount_id, std.os.linux.AT.HANDLE_FID);
                return .{ .mount_id = mount_id, .handle = handle };
            }

            fn clone(lfh: FileHandle, gpa: Allocator) Allocator.Error!FileHandle {
                const bytes = lfh.slice();
                const new_ptr = try gpa.alignedAlloc(
                    u8,
                    .of(std.os.linux.file_handle),
                    @sizeOf(std.os.linux.file_handle) + bytes.len,
                );
                const new_header: *std.os.linux.file_handle = @ptrCast(new_ptr);
                new_header.* = lfh.handle.*;
                const new: FileHandle = .{ .mount_id = lfh.mount_id, .handle = new_header };
                @memcpy(new.slice(), lfh.slice());
                return new;
            }

            fn destroy(lfh: FileHandle, gpa: Allocator) void {
                const ptr: [*]align(@alignOf(std.os.linux.file_handle)) u8 = @ptrCast(@alignCast(lfh.handle));
                const allocated_slice = ptr[0 .. @sizeOf(std.os.linux.file_handle) + lfh.handle.handle_bytes];
                return gpa.free(allocated_slice);
            }

            fn slice(lfh: FileHandle) []u8 {
                const ptr: [*]u8 = &lfh.handle.f_handle;
                return ptr[0..lfh.handle.handle_bytes];
            }

            fn eql(a: FileHandle, b: FileHandle) bool {
                return a.mount_id == b.mount_id and a.handle.handle_type == b.handle.handle_type and
                    std.mem.eql(u8, a.slice(), b.slice());
            }

            const Adapter = struct {
                pub fn hash(self: Adapter, a: FileHandle) u32 {
                    _ = self;
                    const unsigned_type: u32 = @bitCast(a.handle.handle_type);
                    return @truncate(Hash.hash(unsigned_type, a.slice()));
                }
                pub fn eql(self: Adapter, a: FileHandle, b: FileHandle, b_index: usize) bool {
                    _ = self;
                    _ = b_index;
                    return a.eql(b);
                }
            };
        };

        fn init(maker: *Maker) !Watch {
            return .{
                .dir_table = undefined,
                .dir_count = 0,
                .os = switch (builtin.os.tag) {
                    .linux => .{
                        .paths = .empty,
                        .handle_table = .{},
                        .poll_fds = .{},
                        .parents_changed = false,
                        .can_watch_parents = true,
                    },
                    else => {},
                },
                .generation = 0,
                .maker = maker,
                .changes = .{ .maker = maker },
            };
        }

        fn deinit(w: *Watch) void {
            const gpa = w.maker.gpa;

            for (w.os.paths.values()) |*input| input.steps.deinit(gpa);
            w.os.paths.deinit(gpa);

            while (w.os.handle_table.count() > 0) forget(w, w.os.handle_table.count() - 1);
            w.os.handle_table.deinit(gpa);

            for (w.os.poll_fds.values()) |pollfd| {
                Io.Threaded.closeFd(pollfd.fd);
            }
            w.os.poll_fds.deinit(gpa);

            w.* = undefined;
        }

        /// Returns null if nothing changed that matters.
        fn markDirtySteps(w: *Watch, group: Group, fan_fd: posix.fd_t) !?WaitResult {
            const fanotify = std.os.linux.fanotify;
            const M = fanotify.event_metadata;
            var events_buf: [256 + 4096]u8 = undefined;
            var result: ?WaitResult = null;
            while (true) {
                var len = posix.read(fan_fd, &events_buf) catch |err| switch (err) {
                    error.WouldBlock => return result,
                    else => |e| return e,
                };
                var meta: [*]align(1) M = @ptrCast(&events_buf);
                while (len >= @sizeOf(M) and meta[0].event_len >= @sizeOf(M) and meta[0].event_len <= len) : ({
                    len -= meta[0].event_len;
                    meta = @ptrCast(@as([*]u8, @ptrCast(meta)) + meta[0].event_len);
                }) {
                    assert(meta[0].vers == M.VERSION);
                    if (meta[0].mask.Q_OVERFLOW) {
                        if (group.kind == .parent) {
                            w.os.parents_changed = true;
                            continue;
                        }
                        std.log.warn("file system watch queue overflowed; reconfiguring", .{});
                        return error.MustReconfigure;
                    }
                    const fid: *align(1) fanotify.event_info_fid = @ptrCast(meta + 1);
                    switch (fid.hdr.info_type) {
                        .DFID_NAME => {
                            const file_handle: *align(1) std.os.linux.file_handle = @ptrCast(&fid.handle);
                            const file_name_z: [*:0]u8 = @ptrCast((&file_handle.f_handle).ptr + file_handle.handle_bytes);
                            const file_name = std.mem.span(file_name_z);
                            const lfh: FileHandle = .{ .mount_id = group.mount_id, .handle = file_handle };
                            const dir = w.os.handle_table.getPtr(lfh) orelse continue;
                            if (group.kind == .parent) {
                                if (dir.parts.contains(file_name)) w.os.parents_changed = true;
                                continue;
                            }
                            if (dir.reaction_set.count() == 0) continue;
                            dir.has_changed = true;
                            dir.links.is_read = false;
                            var any_dirty = result == .dirty;
                            if (dir.reaction_set.getPtr(".")) |glob_set|
                                any_dirty = try markStepSetDirty(w, glob_set, any_dirty);
                            if (dir.reaction_set.getPtr(file_name)) |step_set|
                                any_dirty = try markStepSetDirty(w, step_set, any_dirty);
                            result = if (any_dirty) .dirty else .clean;
                        },
                        else => |t| std.log.warn("unexpected fanotify event '{t}'", .{t}),
                    }
                }
            }
        }

        fn isAt(w: *Watch, path: Cache.Path, id: ?FileHandle) !bool {
            _ = w;
            var buffer: FileHandle.Buffer = undefined;
            const dir_handle = FileHandle.get(path, &buffer) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return id == null,
                else => |e| return e,
            };
            return dir_handle.eql(id orelse return false);
        }

        /// Returns the key in `handle_table`, or null if there is no directory.
        fn addDir(w: *Watch, path: Cache.Path, kind: Kind) !?FileHandle {
            if (kind == .parent and !w.os.can_watch_parents) return null;
            return addMark(w, path, kind) catch |err| {
                if (!w.os.can_watch_parents or !isLimit(err)) return err;
                std.log.warn("unable to watch the parents of the input directories, so it can take longer until a " ++
                    "replaced directory is noticed: {t}", .{err});
                stopWatchingParents(w);
                return if (kind == .input) addMark(w, path, .input) else null;
            };
        }

        fn isLimit(err: anyerror) bool {
            return switch (err) {
                error.ProcessFdQuotaExceeded,
                error.SystemFdQuotaExceeded,
                error.SystemResources,
                error.UserMarkQuotaExceeded,
                => true,
                else => false,
            };
        }

        /// The input directories need what is limited more.
        fn stopWatchingParents(w: *Watch) void {
            w.os.can_watch_parents = false;
            w.os.parents_changed = true;
            var i = w.os.poll_fds.count();
            while (i > 0) {
                i -= 1;
                if (w.os.poll_fds.keys()[i].kind != .parent) continue;
                Io.Threaded.closeFd(w.os.poll_fds.values()[i].fd); // This also removes its marks.
                w.os.poll_fds.swapRemoveAt(i);
            }
            for (w.os.handle_table.values()) |*dir| dir.marks.remove(.parent);
        }

        fn addMark(w: *Watch, path: Cache.Path, kind: Kind) !?FileHandle {
            const gpa = w.maker.gpa;
            var buffer: FileHandle.Buffer = undefined;
            const dir_handle = FileHandle.get(path, &buffer) catch |err| switch (err) {
                // For example, the compiler also sends imports that do not exist.
                error.FileNotFound, error.NotDir => return null,
                else => |e| return e,
            };
            const fd_gop = try w.os.poll_fds.getOrPut(gpa, .{ .mount_id = dir_handle.mount_id, .kind = kind });
            if (!fd_gop.found_existing) {
                errdefer w.os.poll_fds.swapRemoveAt(fd_gop.index);
                const fan_fd = posix.fanotify_init(.{
                    .CLASS = .NOTIF,
                    .CLOEXEC = true,
                    .NONBLOCK = true,
                    .REPORT_NAME = true,
                    .REPORT_DIR_FID = true,
                    .REPORT_FID = true,
                    .REPORT_TARGET_FID = true,
                }, 0) catch |err| {
                    if (kind == .parent or (w.os.can_watch_parents and isLimit(err))) return err;
                    switch (err) {
                        error.UnsupportedFlags => fatal("fanotify_init failed due to old kernel; requires 5.17+", .{}),
                        // For example, containers often do not have the permission.
                        else => |e| fatal("unable to watch files: fanotify_init failed: {t}", .{e}),
                    }
                };
                fd_gop.value_ptr.* = .{
                    .fd = fan_fd,
                    .events = std.posix.POLL.IN,
                };
            }
            posix.fanotify_mark(fd_gop.value_ptr.fd, .{
                .ADD = true,
                .ONLYDIR = true,
            }, fanMask(kind), path.root_dir.handle.handle, path.subPathOrDot()) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return null, // Just deleted.
                else => |e| return e,
            };

            if (w.os.handle_table.getEntry(dir_handle)) |entry| {
                entry.value_ptr.marks.insert(kind);
                return entry.key_ptr.*;
            }
            const key = try dir_handle.clone(gpa);
            errdefer key.destroy(gpa);
            const sub_path = try gpa.dupe(u8, path.sub_path);
            errdefer gpa.free(sub_path);
            try w.os.handle_table.putNoClobber(gpa, key, .{
                .path = .{ .root_dir = path.root_dir, .sub_path = sub_path },
                .marks = .initOne(kind),
                .is_input = false,
                .has_changed = false,
                .reaction_set = .empty,
                .parts = .empty,
            });
            return key;
        }

        fn fanMask(kind: Kind) std.os.linux.fanotify.MarkMask {
            return switch (kind) {
                .input => fan_mask,
                .parent => parent_fan_mask,
            };
        }

        fn forget(w: *Watch, index: usize) void {
            const gpa = w.maker.gpa;
            const dir_handle = w.os.handle_table.keys()[index];
            const dir = &w.os.handle_table.values()[index];
            gpa.free(dir.path.sub_path);
            deinitReactionSet(&dir.reaction_set, gpa);
            clearParts(&dir.parts, gpa);
            dir.parts.deinit(gpa);
            dir.links.deinit(gpa);
            w.os.handle_table.swapRemoveAt(index);
            dir_handle.destroy(gpa);
        }

        fn removeUnused(w: *Watch) void {
            var i = w.os.handle_table.count();
            while (i > 0) {
                i -= 1;
                const dir_handle = w.os.handle_table.keys()[i];
                const dir = &w.os.handle_table.values()[i];
                for (std.enums.values(Kind)) |kind| {
                    const is_used = switch (kind) {
                        .input => dir.is_input,
                        .parent => dir.parts.count() > 0,
                    };
                    if (is_used or !dir.marks.contains(kind)) continue;
                    dir.marks.remove(kind);
                    // Another directory that is watched could be at its path now.
                    if (!(isAt(w, dir.path, dir_handle) catch false)) continue;
                    const fan_fd = w.os.poll_fds.get(.{ .mount_id = dir_handle.mount_id, .kind = kind }).?.fd;
                    posix.fanotify_mark(fan_fd, .{
                        .REMOVE = true,
                        .ONLYDIR = true,
                    }, fanMask(kind), dir.path.root_dir.handle.handle, dir.path.subPathOrDot()) catch |err| switch (err) {
                        error.FileNotFound => {}, // Expected, harmless.
                        else => |e| std.log.warn("unable to unwatch {f}: {t}", .{ dir.path, e }),
                    };
                }
                if (dir.marks.count() == 0) forget(w, i);
            }
        }

        fn update(w: *Watch, steps: []const Configuration.Step.Index) !void {
            const maker = w.maker;

            // Add missing marks and note persisted ones.
            for (steps) |step_index| {
                const step = maker.stepByIndex(step_index);
                for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
                    const id = try addInput(w, path, files.items, step_index) orelse continue;
                    try addReactions(w, &w.os.handle_table.getPtr(id).?.reaction_set, files.items, step_index);
                }
            }

            w.dir_count = 0;
            for (w.os.handle_table.values()) |*dir| {
                removeOldReactions(w, &dir.reaction_set);
                if (dir.reaction_set.count() > 0) w.dir_count += 1;
            }
            if (removeOldPaths(w)) w.os.parents_changed = true;
            w.generation +%= 1;
        }

        fn wait(w: *Watch, timeout: Timeout) !WaitResult {
            const io = w.maker.graph.io;
            const deadline = timeout.toDeadline(io);
            if (try markReplaced(w)) |result| return result;
            while (true) {
                if (w.os.parents_changed) {
                    try watchParents(w);
                    if (try markReplaced(w)) |result| return result;
                }

                const timeout_ms: i32 = if (deadline.toDurationFromNow(io)) |duration|
                    @intCast(@max(0, duration.raw.toMilliseconds()))
                else
                    -1;
                var events_len = try std.posix.poll(w.os.poll_fds.values(), 0);
                if (events_len == 0) {
                    if (try finishUpdate(w)) |result| return result;
                    events_len = try std.posix.poll(w.os.poll_fds.values(), timeout_ms);
                }
                if (events_len == 0)
                    return .timeout;
                for (w.os.poll_fds.keys(), w.os.poll_fds.values()) |group, poll_fd| {
                    if (poll_fd.revents & std.posix.POLL.IN != std.posix.POLL.IN) continue;
                    if (try markDirtySteps(w, group, poll_fd.fd)) |result| return result;
                }
            }
        }
    },
    .windows => struct {
        const windows = std.os.windows;

        paths: PathTable(FileId),
        /// The input directories and their parents.
        handle_table: std.array_hash_map.Auto(FileId, *Directory),
        /// Signaled when something changed in one of the directories. In the build server, another
        /// thread waits than the one that starts listening, so this cannot use an APC. Waiting resets
        /// the event, and so does `startListening`. So always look at `iosb` of all directories before
        /// waiting.
        event: windows.HANDLE,
        /// Whether `wait` has to call `watchParents`.
        parents_changed: bool,

        const Id = FileId;
        const FileId = struct {
            volumeSerialNumber: windows.ULONG,
            indexNumber: windows.LARGE_INTEGER,
        };

        const Directory = struct {
            /// For `removeUnused`.
            is_input: bool,
            /// For `mayHaveChanged`.
            has_changed: bool,
            links: Links = .{},
            reaction_set: ReactionSet,
            /// Empty if it is not a parent of an input directory.
            parts: Parts,
            file: Io.File,
            /// The status is `.PENDING` while listening.
            iosb: windows.IO_STATUS_BLOCK,
            // 64 KB is the packet size limit when monitoring over a network.
            // https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-readdirectorychangesw#remarks
            buffer: [64 * 1024]u8 align(@alignOf(windows.FILE.NOTIFY.INFORMATION)),

            /// Start listening for events, buffer field will be overwritten eventually.
            fn startListening(dir: *Directory, w: *Watch) !void {
                assert(dir.file.flags.nonblocking);
                assert(dir.status() != .PENDING);
                dir.iosb = .{ .u = .{ .Status = .PENDING }, .Information = 0 };
                switch (windows.ntdll.NtNotifyChangeDirectoryFileEx(
                    dir.file.handle,
                    w.os.event,
                    null,
                    null,
                    &dir.iosb,
                    &dir.buffer,
                    dir.buffer.len,
                    .{
                        .FILE_NAME = true,
                        .DIR_NAME = true,
                        .SIZE = true,
                        .LAST_WRITE = true,
                        .CREATION = true,
                    },
                    .FALSE,
                    .Notify,
                )) {
                    .SUCCESS, .PENDING => {},
                    .NOTIFY_ENUM_DIR, .DELETE_PENDING => |rc| dir.iosb.u.Status = rc, // for `wait`
                    else => |rc| {
                        dir.iosb.u.Status = rc;
                        if (rc == .ILLEGAL_FUNCTION) return error.ReadDirectoryChangesUnsupported;
                        return windows.unexpectedStatus(rc);
                    },
                }
            }

            fn status(dir: *const Directory) windows.NTSTATUS {
                // The kernel writes the status last.
                return @atomicLoad(windows.NTSTATUS, &dir.iosb.u.Status, .acquire);
            }

            fn open(path: Cache.Path) !windows.HANDLE {
                // The following code is a drawn out NtCreateFile call. (mostly adapted from Io.Dir.makeOpenDirAccessMaskW)
                // It's necessary in order to get the specific flags that are required when calling ReadDirectoryChangesW.
                var dir_handle: windows.HANDLE = undefined;
                const root_fd = path.root_dir.handle.handle;
                const sub_path = path.subPathOrDot();
                const sub_path_w = try Io.Threaded.sliceToPrefixedFileW(root_fd, sub_path, .{}); // TODO eliminate this call
                var iosb: windows.IO_STATUS_BLOCK = undefined;
                switch (windows.ntdll.NtCreateFile(
                    &dir_handle,
                    .{
                        .SPECIFIC = .{ .FILE_DIRECTORY = .{
                            .LIST = true,
                        } },
                        .STANDARD = .{ .SYNCHRONIZE = true },
                        .GENERIC = .{ .READ = true },
                    },
                    &.{
                        .RootDirectory = if (std.fs.path.isAbsoluteWindowsW(sub_path_w.span())) null else root_fd,
                        .ObjectName = @constCast(&sub_path_w.string()),
                    },
                    &iosb,
                    null,
                    .{},
                    .VALID_FLAGS,
                    .OPEN,
                    .{
                        .DIRECTORY_FILE = true,
                        .IO = .ASYNCHRONOUS,
                        .OPEN_FOR_BACKUP_INTENT = true,
                    },
                    null,
                    0,
                )) {
                    .SUCCESS => {},
                    .OBJECT_NAME_INVALID => return error.BadPathName,
                    .OBJECT_NAME_NOT_FOUND, .DELETE_PENDING => return error.FileNotFound,
                    .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
                    .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
                    .NOT_A_DIRECTORY => return error.NotDir,
                    // This can happen if the directory has 'List folder contents' permission set to 'Deny'
                    .ACCESS_DENIED => return error.AccessDenied,
                    .INVALID_PARAMETER => unreachable,
                    else => |rc| return windows.unexpectedStatus(rc),
                }
                assert(dir_handle != windows.INVALID_HANDLE_VALUE);
                return dir_handle;
            }

            fn deinit(dir: *Directory, gpa: Allocator, w: *Watch) void {
                if (dir.status() == .PENDING) {
                    var cancel_iosb: windows.IO_STATUS_BLOCK = undefined;
                    _ = windows.ntdll.NtCancelIoFileEx(dir.file.handle, &dir.iosb, &cancel_iosb);
                    while (dir.status() == .PENDING) _ = windows.ntdll.NtWaitForSingleObject(w.os.event, .FALSE, null);
                }
                windows.CloseHandle(dir.file.handle);
                clearParts(&dir.parts, gpa);
                dir.parts.deinit(gpa);
                dir.links.deinit(gpa);
                deinitReactionSet(&dir.reaction_set, gpa);
                gpa.destroy(dir);
            }
        };

        fn init(maker: *Maker) !Watch {
            var event: windows.HANDLE = undefined;
            switch (windows.ntdll.NtCreateEvent(
                &event,
                windows.ACCESS_MASK.Specific.Event.ALL_ACCESS,
                null,
                .Synchronization,
                .FALSE,
            )) {
                .SUCCESS => {},
                else => |status| return windows.unexpectedStatus(status),
            }
            return .{
                .dir_table = undefined,
                .dir_count = 0,
                .os = switch (builtin.os.tag) {
                    .windows => .{
                        .paths = .empty,
                        .handle_table = .empty,
                        .event = event,
                        .parents_changed = false,
                    },
                    else => {},
                },
                .generation = 0,
                .maker = maker,
                .changes = .{ .maker = maker },
            };
        }

        fn deinit(w: *Watch) void {
            const gpa = w.maker.gpa;

            for (w.os.paths.values()) |*input| input.steps.deinit(gpa);
            w.os.paths.deinit(gpa);

            for (w.os.handle_table.values()) |dir| {
                dir.deinit(gpa, w);
            }
            w.os.handle_table.deinit(gpa);
            windows.CloseHandle(w.os.event);

            w.* = undefined;
        }

        fn getFileId(handle: windows.HANDLE) !FileId {
            var file_id: FileId = undefined;
            var io_status: windows.IO_STATUS_BLOCK = undefined;
            var volume_info: windows.FILE.FS_VOLUME_INFORMATION = undefined;
            switch (windows.ntdll.NtQueryVolumeInformationFile(
                handle,
                &io_status,
                &volume_info,
                @sizeOf(windows.FILE.FS_VOLUME_INFORMATION),
                .Volume,
            )) {
                .SUCCESS => {},
                // Buffer overflow here indicates that there is more information available than was able to be stored in the buffer
                // size provided. This is treated as success because the type of variable-length information that this would be relevant for
                // (name, volume name, etc) we don't care about.
                .BUFFER_OVERFLOW => {},
                else => |rc| return windows.unexpectedStatus(rc),
            }
            file_id.volumeSerialNumber = volume_info.VolumeSerialNumber;
            var internal_info: windows.FILE.INTERNAL_INFORMATION = undefined;
            switch (windows.ntdll.NtQueryInformationFile(
                handle,
                &io_status,
                &internal_info,
                @sizeOf(windows.FILE.INTERNAL_INFORMATION),
                .Internal,
            )) {
                .SUCCESS => {},
                else => |rc| return windows.unexpectedStatus(rc),
            }
            file_id.indexNumber = internal_info.IndexNumber;
            return file_id;
        }

        fn isAt(w: *Watch, path: Cache.Path, id: ?FileId) !bool {
            if (id) |expected| if (!w.os.handle_table.contains(expected)) return false; // It was deleted.
            const handle = Directory.open(path) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return id == null,
                else => |e| return e,
            };
            defer windows.CloseHandle(handle);
            const expected = id orelse return false;
            return std.meta.eql(try getFileId(handle), expected);
        }

        /// Returns the key in `handle_table`, or null if there is no directory.
        fn addDir(w: *Watch, path: Cache.Path, kind: Kind) !?FileId {
            _ = kind;
            const gpa = w.maker.gpa;
            const handle = Directory.open(path) catch |err| switch (err) {
                // For example, the compiler also sends imports that do not exist.
                error.FileNotFound, error.NotDir => return null,
                else => |e| return e,
            };
            const id = id: {
                errdefer windows.CloseHandle(handle);
                break :id try getFileId(handle);
            };
            if (w.os.handle_table.contains(id)) {
                windows.CloseHandle(handle);
                return id;
            }
            const dir = gpa.create(Directory) catch |err| {
                windows.CloseHandle(handle);
                return err;
            };
            dir.* = .{
                .is_input = false,
                .has_changed = false,
                .reaction_set = .empty,
                .parts = .empty,
                .file = .{ .handle = handle, .flags = .{ .nonblocking = true } },
                .iosb = .{ .u = .{ .Status = .CANCELLED }, .Information = 0 },
                .buffer = undefined,
            };
            errdefer dir.deinit(gpa, w);
            try dir.startListening(w);
            try w.os.handle_table.putNoClobber(gpa, id, dir);
            return id;
        }

        fn isPart(dir: *const Directory, name: []const u8) bool {
            if (dir.parts.count() == 0) return false;
            if (isShortName(name)) return true;
            for (dir.parts.keys()) |part| {
                if (isShortName(part) or windows.eqlIgnoreCaseWtf8(part, name)) return true;
            }
            return false;
        }

        /// Whether it can be another name of a directory, such as `FOLDER~1` or `FOLDER~1.ABC`.
        fn isShortName(name: []const u8) bool {
            const dot = std.mem.findScalar(u8, name, '.') orelse name.len;
            const tilde = std.mem.findScalarLast(u8, name[0..dot], '~') orelse return false;
            const extension = name[@min(dot + 1, name.len)..];
            const base_len = std.unicode.calcWtf16LeLen(name[0..dot]) catch return true;
            const extension_len = std.unicode.calcWtf16LeLen(extension) catch return true;
            if (base_len > 8 or extension_len > 3 or tilde + 1 == dot) return false;
            for (name[tilde + 1 .. dot]) |c| if (!std.ascii.isDigit(c)) return false;
            return true;
        }

        fn removeUnused(w: *Watch) void {
            var i = w.os.handle_table.count();
            while (i > 0) {
                i -= 1;
                const dir = w.os.handle_table.values()[i];
                if (dir.is_input or dir.parts.count() > 0) continue;
                w.os.handle_table.swapRemoveAt(i);
                dir.deinit(w.maker.gpa, w);
            }
        }

        /// Whether an input directory is not at one of its paths any more.
        fn isReplaced(w: *Watch, id: FileId) bool {
            for (w.os.paths.keys(), w.os.paths.values()) |path, input| switch (input.dir) {
                .id => |input_id| if (std.meta.eql(input_id, id) and !(isAt(w, path, id) catch false)) return true,
                .missing, .unwatchable => {},
            };
            return false;
        }

        /// Returns null if nothing changed that matters.
        fn markDirtySteps(w: *Watch, dir: *Directory) !?WaitResult {
            dir.has_changed = true;
            dir.links.is_read = false;
            const is_input = dir.reaction_set.count() > 0;
            var any_dirty = false;
            // There were more changes than fit in the buffer.
            if (dir.status() == .NOTIFY_ENUM_DIR or dir.iosb.Information == 0) {
                if (is_input) {
                    std.log.warn("file system watch queue overflowed; reconfiguring", .{});
                    return error.MustReconfigure;
                }
                w.os.parents_changed = true;
                try dir.startListening(w);
                return null;
            }
            var file_name_buf: [std.fs.max_path_bytes]u8 = undefined;
            var offset: usize = 0;
            while (true) {
                const notify: *windows.FILE.NOTIFY.INFORMATION = @ptrCast(@alignCast(&dir.buffer[offset]));
                const file_name = file_name_buf[0..std.unicode.wtf16LeToWtf8(&file_name_buf, notify.fileName())];
                const FILE_ACTION_MODIFIED = 3;
                if (notify.Action != FILE_ACTION_MODIFIED and isPart(dir, file_name)) w.os.parents_changed = true;
                if (dir.reaction_set.getPtr(".")) |glob_set|
                    any_dirty = try markStepSetDirty(w, glob_set, any_dirty);
                if (dir.reaction_set.getPtr(file_name)) |step_set|
                    any_dirty = try markStepSetDirty(w, step_set, any_dirty);
                if (notify.NextEntryOffset == 0)
                    break;

                offset += notify.NextEntryOffset;
            }

            // We call this now since at this point we have finished reading dir.buffer.
            try dir.startListening(w);
            if (!is_input) return null;
            return if (any_dirty) .dirty else .clean;
        }

        fn update(w: *Watch, steps: []const Configuration.Step.Index) !void {
            const maker = w.maker;
            // Add missing marks and note persisted ones.
            for (steps) |step_index| {
                const step = maker.stepByIndex(step_index);
                for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
                    const id = try addInput(w, path, files.items, step_index) orelse continue;
                    // `wait` notices it if the directory was deleted.
                    const dir = w.os.handle_table.get(id) orelse continue;
                    try addReactions(w, &dir.reaction_set, files.items, step_index);
                }
            }

            w.dir_count = 0;
            for (w.os.handle_table.values()) |dir| {
                removeOldReactions(w, &dir.reaction_set);
                if (dir.reaction_set.count() > 0) w.dir_count += 1;
            }
            if (removeOldPaths(w)) w.os.parents_changed = true;
            w.generation +%= 1;
        }

        fn wait(w: *Watch, timeout: Timeout) !WaitResult {
            const maker = w.maker;
            const io = maker.graph.io;

            const deadline = timeout.toDeadline(io);
            var timed_out = false;
            while (true) {
                if (w.os.parents_changed) {
                    try watchParents(w);
                    if (try markReplaced(w)) |result| return result;
                }
                // Starting to listen resets the event, so look at all directories again after that.
                var restarted = false;
                var i = w.os.handle_table.count();
                while (i > 0) {
                    i -= 1;
                    const dir = w.os.handle_table.values()[i];
                    switch (dir.status()) {
                        .PENDING => {},
                        // Windows cancels the requests of a thread that ends.
                        .CANCELLED => {
                            try dir.startListening(w);
                            restarted = true;
                        },
                        .DELETE_PENDING => {
                            // Another one can only get its path when this one is closed.
                            w.os.handle_table.swapRemoveAt(i);
                            dir.deinit(maker.gpa, w);
                            w.os.parents_changed = true;
                            restarted = true;
                        },
                        .SUCCESS, .NOTIFY_ENUM_DIR => {
                            restarted = true;
                            if (isReplaced(w, w.os.handle_table.keys()[i])) {
                                // Its events do not matter. If a step replaces its own input, they would start
                                // a build again and again.
                                w.os.parents_changed = true;
                                continue;
                            }
                            if (try markDirtySteps(w, dir)) |result| return result;
                        },
                        else => |status| return windows.unexpectedStatus(status),
                    }
                }
                if (restarted) continue;
                if (try finishUpdate(w)) |result| return result;
                try io.checkCancel();
                if (timed_out) return .timeout;
                const interval: ?windows.LARGE_INTEGER = if (deadline.toDurationFromNow(io)) |duration|
                    @intCast(@min(0, @divTrunc(-duration.raw.nanoseconds, 100)))
                else
                    null;
                const wait_rc = windows.ntdll.NtWaitForSingleObject(w.os.event, .FALSE, if (interval) |*t| t else null);
                timed_out = wait_rc == .TIMEOUT;
            }
        }
    },
    .dragonfly, .freebsd, .netbsd, .openbsd, .ios, .tvos, .visionos, .watchos => struct {
        const posix = std.posix;

        kq_fd: i32,
        /// Indexes correspond 1:1 with `dir_table`.
        handles: std.MultiArrayList(struct {
            /// The key ".." is for the steps that use a subdirectory. It may be replaced or created
            /// without an event of its own.
            rs: ReactionSet,
            /// Empirically the dir has to stay open or else no events are triggered.
            /// Or one of the values below.
            dir_fd: i32,
            /// As in `PathTable`.
            is_new: bool = true,
        }),

        const missing = -1;
        /// For example, there is no permission to read it.
        const unwatchable = -2;

        const dir_open_flags: posix.O = f: {
            var f: posix.O = .{
                .ACCMODE = .RDONLY,
                .NOFOLLOW = false,
                .DIRECTORY = true,
                .CLOEXEC = true,
            };
            if (@hasField(posix.O, "EVTONLY")) f.EVTONLY = true;
            if (@hasField(posix.O, "PATH")) f.PATH = true;
            break :f f;
        };

        const EV = std.c.EV;
        const NOTE = std.c.NOTE;

        fn init(maker: *Maker) !Watch {
            return .{
                .dir_table = .{},
                .dir_count = 0,
                .os = .{
                    .kq_fd = try Io.Kqueue.createFileDescriptor(),
                    .handles = .empty,
                },
                .generation = 0,
                .maker = maker,
                .changes = .{ .maker = maker },
            };
        }

        fn deinit(w: *Watch) void {
            const gpa = w.maker.gpa;

            for (w.os.handles.items(.rs), w.os.handles.items(.dir_fd)) |*rs, dir_fd| {
                deinitReactionSet(rs, gpa);
                if (dir_fd >= 0) Io.Threaded.closeFd(dir_fd);
            }
            w.os.handles.deinit(gpa);

            Io.Threaded.closeFd(w.os.kq_fd);

            w.dir_table.deinit(gpa);
            w.* = undefined;
        }

        /// Whether the watched directory still is at its path, or there still is none. One that replaced
        /// it has another inode, because the inode of a directory that is open is not used again.
        fn isCurrent(w: *Watch, index: usize) bool {
            const path = w.dir_table.keys()[index];
            const dir_fd = w.os.handles.items(.dir_fd)[index];
            if (dir_fd == unwatchable) {
                const new_fd = openDir(w, path) catch return true;
                if (new_fd >= 0) Io.Threaded.closeFd(new_fd);
                return false;
            }
            const sub_path = posix.toPosixPath(path.subPathOrDot()) catch return true;
            var current: std.c.Stat = undefined;
            const exists = switch (posix.errno(std.c.fstatat(path.root_dir.handle.handle, &sub_path, &current, 0))) {
                .SUCCESS => std.c.S.ISDIR(current.mode),
                .NOENT, .NOTDIR => false,
                else => return false,
            };
            if (dir_fd == missing or !exists) return dir_fd == missing and !exists;
            var watched: std.c.Stat = undefined;
            if (std.c.fstat(dir_fd, &watched) != 0) return false; // For example, it was unmounted.
            return current.dev == watched.dev and current.ino == watched.ino;
        }

        fn forget(w: *Watch, index: usize) void {
            const dir_fd = w.os.handles.items(.dir_fd)[index];
            if (dir_fd >= 0) Io.Threaded.closeFd(dir_fd); // This also removes its events.
            deinitReactionSet(&w.os.handles.items(.rs)[index], w.maker.gpa);
            w.dir_table.swapRemoveAt(index);
            w.os.handles.swapRemove(index);
        }

        /// Returns `missing` if there is no directory.
        fn openDir(w: *Watch, path: Cache.Path) !i32 {
            // The handle of `root_dir` can be `AT.FDCWD`, which kqueue does not accept, so open that too.
            const dir_fd = posix.openat(path.root_dir.handle.handle, path.subPathOrDot(), dir_open_flags, 0) catch |err| switch (err) {
                // For example, the compiler also sends imports that do not exist.
                error.FileNotFound, error.NotDir => return missing,
                else => |e| return e,
            };
            errdefer Io.Threaded.closeFd(dir_fd);
            const changes = [1]posix.Kevent{.{
                .ident = @bitCast(@as(isize, dir_fd)),
                .filter = std.c.EVFILT.VNODE,
                .flags = EV.ADD | EV.ENABLE | EV.CLEAR,
                .fflags = NOTE.DELETE | NOTE.WRITE | NOTE.RENAME | NOTE.REVOKE,
                .data = 0,
                .udata = 0,
            }};
            _ = try Io.Kqueue.kevent(w.os.kq_fd, &changes, &.{}, null);
            return dir_fd;
        }

        /// Returns the index of the directory.
        fn addDir(w: *Watch, path: Cache.Path, kind: Kind) !usize {
            const gpa = w.maker.gpa;
            const gop = try w.dir_table.getOrPut(gpa, path);
            if (gop.found_existing) return gop.index;
            errdefer _ = w.dir_table.pop();
            const dir_fd = openDir(w, path) catch |err| dir_fd: {
                if (kind == .input) warnOrFail(path, err);
                break :dir_fd unwatchable;
            };
            errdefer if (dir_fd >= 0) Io.Threaded.closeFd(dir_fd);
            assert(w.os.handles.len == gop.index);
            try w.os.handles.append(gpa, .{ .rs = .{}, .dir_fd = dir_fd });
            return gop.index;
        }

        fn addReaction(w: *Watch, index: usize, basename: []const u8, step_index: Configuration.Step.Index) !void {
            const gpa = w.maker.gpa;
            const gop = try w.os.handles.items(.rs)[index].getOrPut(gpa, basename);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.put(gpa, step_index, w.generation);
        }

        fn update(w: *Watch, steps: []const Configuration.Step.Index) !void {
            const maker = w.maker;
            const gpa = maker.gpa;
            const handles = &w.os.handles;
            for (steps) |step_index| {
                const step = maker.stepByIndex(step_index);
                for (step.inputs.table.keys(), step.inputs.table.values()) |path, *files| {
                    const index = try addDir(w, path, .input);
                    for (files.items) |basename| try addReaction(w, index, basename, step_index);
                    if (handles.items(.is_new)[index]) try w.changes.addNewInput(path, files.items, step_index);

                    var child = path;
                    while (child.dirname()) |parent| : (child = parent) {
                        const parent_index = try addDir(w, parent, .parent);
                        try addReaction(w, parent_index, "..", step_index);
                    }
                }
            }

            {
                // Remove marks for files that are no longer inputs.
                var i: usize = 0;
                while (i < handles.len) {
                    handles.items(.is_new)[i] = false;
                    {
                        const reaction_set = &handles.items(.rs)[i];
                        var step_set_i: usize = 0;
                        while (step_set_i < reaction_set.entries.len) {
                            const step_set = &reaction_set.values()[step_set_i];
                            var dirent_i: usize = 0;
                            while (dirent_i < step_set.entries.len) {
                                const generations = step_set.values();
                                if (generations[dirent_i] == w.generation) {
                                    dirent_i += 1;
                                    continue;
                                }
                                step_set.swapRemoveAt(dirent_i);
                            }
                            if (step_set.entries.len > 0) {
                                step_set_i += 1;
                                continue;
                            }
                            step_set.deinit(gpa);
                            reaction_set.swapRemoveAt(step_set_i);
                        }
                        if (reaction_set.entries.len > 0) {
                            i += 1;
                            continue;
                        }
                    }

                    forget(w, i);
                }
                w.generation +%= 1;
            }
            w.dir_count = w.dir_table.count();
        }

        fn wait(w: *Watch, timeout: Timeout) !WaitResult {
            // A deletion wakes up `kevent` below.
            const handles = w.os.handles.slice();
            var result: ?WaitResult = null;
            for (w.dir_table.keys(), handles.items(.rs), handles.items(.dir_fd), 0..) |path, *reaction_set, *dir_fd, i| {
                if (isCurrent(w, i)) continue;
                // It can change again while the steps run, so watch it from now on.
                if (dir_fd.* >= 0) Io.Threaded.closeFd(dir_fd.*);
                dir_fd.* = openDir(w, path) catch unwatchable;
                var any_dirty = result == .dirty;
                for (reaction_set.values()) |*step_set| any_dirty = try markStepSetDirty(w, step_set, any_dirty);
                result = if (any_dirty) .dirty else .clean;
            }
            if (result) |r| return r;

            var timespec_buffer: posix.timespec = undefined;
            var event_buffer: [100]posix.Kevent = undefined;
            timespec_buffer = .{ .sec = 0, .nsec = 0 };
            var n = try Io.Kqueue.kevent(w.os.kq_fd, &.{}, &event_buffer, &timespec_buffer);
            if (n == 0) {
                if (try finishUpdate(w)) |r| return r;
                n = try Io.Kqueue.kevent(w.os.kq_fd, &.{}, &event_buffer, timeout.toTimespec(&timespec_buffer));
            }
            if (n == 0) return .timeout;
            var any_dirty = try markDirtySteps(w, event_buffer[0..n], false);
            timespec_buffer = .{ .sec = 0, .nsec = 0 };
            while (n == event_buffer.len) {
                n = try Io.Kqueue.kevent(w.os.kq_fd, &.{}, &event_buffer, &timespec_buffer);
                if (n == 0) break;
                any_dirty = try markDirtySteps(w, event_buffer[0..n], any_dirty);
            }
            return if (any_dirty) .dirty else .clean;
        }

        fn markDirtySteps(w: *Watch, events: []const std.c.Kevent, start_any_dirty: bool) !bool {
            var any_dirty = start_any_dirty;
            for (events) |event| {
                const index = std.mem.findScalar(i32, w.os.handles.items(.dir_fd), @intCast(event.ident)).?;
                const reaction_set = &w.os.handles.items(.rs)[index];
                // If we knew the basename of the changed file, here we would
                // mark only the step set dirty, and possibly the glob set:
                //if (reaction_set.getPtr(".")) |glob_set|
                //    any_dirty = try markStepSetDirty(w, glob_set, any_dirty);
                //if (reaction_set.getPtr(file_name)) |step_set|
                //    any_dirty = try markStepSetDirty(w, step_set, any_dirty);
                // However we don't know the file name so just mark all the
                // sets dirty for this directory. The next `wait` looks at its
                // subdirectories.
                for (reaction_set.keys(), reaction_set.values()) |basename, *step_set| {
                    if (std.mem.eql(u8, basename, "..")) continue;
                    any_dirty = try markStepSetDirty(w, step_set, any_dirty);
                }
            }
            return any_dirty;
        }
    },
    .macos => struct {
        fse: FsEvents,

        fn init(maker: *Maker) !Watch {
            return .{
                .os = .{ .fse = try .init(maker.graph.cache.cwd) },
                .dir_count = 0,
                .dir_table = undefined,
                .generation = undefined,
                .maker = maker,
                .changes = .{ .maker = maker },
            };
        }
        fn deinit(w: *Watch) void {
            const gpa = w.maker.gpa;
            const io = w.maker.graph.io;
            w.os.fse.deinit(gpa, io);
            w.* = undefined;
        }
        fn update(w: *Watch, steps: []const Configuration.Step.Index) !void {
            try w.os.fse.setPaths(w.maker, steps);
            w.dir_count = w.os.fse.watch_roots.len;
        }
        fn wait(w: *Watch, timeout: Timeout) !WaitResult {
            return w.os.fse.wait(w.maker, switch (timeout) {
                .none => null,
                .ms => |ms| @as(u64, ms) * std.time.ns_per_ms,
            });
        }
    },
    else => void,
};

pub fn init(maker: *Maker) !Watch {
    return Os.init(maker);
}

pub const Match = struct {
    /// Relative to the watched directory, the file path that triggers this
    /// match.
    basename: []const u8,
    /// The step to re-run when file corresponding to `basename` is changed.
    step_index: Configuration.Step.Index,

    pub const Context = struct {
        pub fn hash(self: Context, a: Match) u32 {
            _ = self;
            var hasher = Hash.init(@backingInt(a.step_index));
            hasher.update(a.basename);
            return @truncate(hasher.final());
        }
        pub fn eql(self: Context, a: Match, b: Match, b_index: usize) bool {
            _ = self;
            _ = b_index;
            return a.step_index == b.step_index and std.mem.eql(u8, a.basename, b.basename);
        }
    };
};

/// Whether the error is about this directory. Otherwise, nothing can be watched, or not that much.
fn isAboutDirectory(err: anyerror) bool {
    return switch (err) {
        error.CrossDevice,
        error.NotAssociatedWithFileSystem,
        error.OperationUnsupported,
        error.OutOfMemory,
        error.ProcessFdQuotaExceeded,
        error.ReadDirectoryChangesUnsupported,
        error.SystemFdQuotaExceeded,
        error.SystemResources,
        error.UserMarkQuotaExceeded,
        => false,
        else => true,
    };
}

fn warnOrFail(path: Cache.Path, err: anyerror) void {
    if (!isAboutDirectory(err)) fatal("unable to watch {f}: {t}", .{ path, err });
    std.log.warn("unable to watch {f}: {t}", .{ path, err });
}

/// Returns the key in `handle_table`, or null if there is no directory that can be watched.
fn addInput(
    w: *Watch,
    path: Cache.Path,
    basenames: []const []const u8,
    step_index: Configuration.Step.Index,
) Changes.Error!?Os.Id {
    const gpa = w.maker.gpa;
    const gop = try w.os.paths.getOrPut(gpa, path);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{ .dir = findInput(w, path), .steps = .empty };
        w.os.parents_changed = true;
    }
    try gop.value_ptr.steps.put(gpa, step_index, w.generation);
    if (gop.value_ptr.is_new) try w.changes.addNewInput(path, basenames, step_index);
    return switch (gop.value_ptr.dir) {
        .id => |id| id,
        .missing => null,
        .unwatchable => {
            w.os.parents_changed = true; // `wait` has to try it again.
            return null;
        },
    };
}

fn findInput(w: *Watch, path: Cache.Path) Input(Os.Id) {
    const id = Os.addDir(w, path, .input) catch |err| {
        warnOrFail(path, err);
        return .unwatchable;
    } orelse return .missing;
    getDir(w, id).has_changed = true;
    return .{ .id = id };
}

fn addReactions(
    w: *Watch,
    reaction_set: *ReactionSet,
    basenames: []const []const u8,
    step_index: Configuration.Step.Index,
) Allocator.Error!void {
    const gpa = w.maker.gpa;
    for (basenames) |basename| {
        const gop = try reaction_set.getOrPut(gpa, basename);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        try gop.value_ptr.put(gpa, step_index, w.generation);
    }
}

/// Marks the steps of paths that do not lead to the same directory as before. Returns null if there are none.
fn markReplaced(w: *Watch) MarkError!?WaitResult {
    var result: ?WaitResult = null;
    for (w.os.paths.keys(), w.os.paths.values()) |path, *input| {
        const is_current = switch (input.dir) {
            .id => |id| Os.isAt(w, path, id) catch false,
            .missing => Os.isAt(w, path, null) catch false,
            .unwatchable => if (Os.addDir(w, path, .input)) |_| false else |_| true,
        };
        if (is_current) continue;
        // It can change again while the steps run, so watch it from now on.
        input.dir = findInput(w, path);
        w.os.parents_changed = true;
        // If that does not start a build, there is no `update` that adds the reactions to the new directory.
        if (input.dir == .id) for (input.steps.keys()) |step_index| {
            const files = w.maker.stepByIndex(step_index).inputs.table.get(path) orelse continue;
            try addReactions(w, &getDir(w, input.dir.id).reaction_set, files.items, step_index);
        };
        const any_dirty = try markStepSetDirty(w, &input.steps, result == .dirty);
        result = if (any_dirty) .dirty else .clean;
    }
    return result;
}

/// Removes the steps that were not added in this generation.
fn removeOldSteps(w: *Watch, steps: *StepSet) void {
    var i = steps.count();
    while (i > 0) {
        i -= 1;
        if (steps.values()[i] != w.generation) steps.swapRemoveAt(i);
    }
}

fn removeOldReactions(w: *Watch, reaction_set: *ReactionSet) void {
    var i = reaction_set.count();
    while (i > 0) {
        i -= 1;
        const step_set = &reaction_set.values()[i];
        removeOldSteps(w, step_set);
        if (step_set.count() > 0) continue;
        step_set.deinit(w.maker.gpa);
        reaction_set.swapRemoveAt(i);
    }
}

/// For the end of `update`. Returns whether there were any.
fn removeOldPaths(w: *Watch) bool {
    const paths = &w.os.paths;
    var any = false;
    var i = paths.count();
    while (i > 0) {
        i -= 1;
        const input = &paths.values()[i];
        input.is_new = false;
        removeOldSteps(w, &input.steps);
        if (input.steps.count() > 0) continue;
        input.steps.deinit(w.maker.gpa);
        paths.swapRemoveAt(i);
        any = true;
    }
    return any;
}

/// Watches each directory that has a part of one of the paths, also behind symbolic links. If a part is
/// replaced or created, the directories below it do not have an event. Also stops to watch what is not
/// used any more.
fn watchParents(w: *Watch) !void {
    const gpa = w.maker.gpa;
    w.os.parents_changed = false;
    for (w.os.handle_table.keys()) |id| {
        const dir = getDir(w, id);
        dir.is_input = false;
        clearParts(&dir.parts, gpa);
    }
    for (w.os.paths.values()) |*input| switch (input.dir) {
        // It was deleted if it is not in the table. Then, `markReplaced` notices it.
        .id => |id| if (w.os.handle_table.contains(id)) {
            getDir(w, id).is_input = true;
        },
        .missing, .unwatchable => {},
    };
    for (w.os.handle_table.keys()) |id| {
        const dir = getDir(w, id);
        if (dir.is_input) continue;
        deinitReactionSet(&dir.reaction_set, gpa);
        dir.reaction_set = .empty;
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var walk: ParentWalk = .{ .w = w, .arena = arena.allocator() };
    for (w.os.paths.keys()) |path| _ = try walk.follow(path);

    Os.removeUnused(w);
}

/// The result is valid until `handle_table` changes.
fn getDir(w: *Watch, id: Os.Id) switch (builtin.os.tag) {
    .windows => *Os.Directory,
    else => *@FieldType(Os.HandleTable.KV, "value"),
} {
    return switch (builtin.os.tag) {
        .windows => w.os.handle_table.get(id).?,
        else => w.os.handle_table.getPtr(id).?,
    };
}

const ParentWalk = struct {
    w: *Watch,
    arena: Allocator,
    /// The paths without symbolic links, or null if nothing is there.
    real_paths: std.array_hash_map.Custom(Cache.Path, ?Cache.Path, Cache.Path.TableAdapter, false) = .empty,
    /// The directories at the real paths of parents, or null if they cannot be watched.
    parents: std.array_hash_map.Custom(Cache.Path, ?Os.Id, Cache.Path.TableAdapter, false) = .empty,

    /// Returns the path without symbolic links, or null if nothing is there.
    fn follow(walk: *ParentWalk, path: Cache.Path) (Allocator.Error || Io.Cancelable)!?Cache.Path {
        if (path.sub_path.len == 0) return path;
        const parent: Cache.Path = .{
            .root_dir = path.root_dir,
            .sub_path = Io.Dir.path.dirname(path.sub_path) orelse
                if (Io.Dir.path.isAbsolute(path.sub_path)) return path else "",
        };
        const gop = try walk.real_paths.getOrPut(walk.arena, path);
        if (gop.found_existing) return gop.value_ptr.*;
        gop.value_ptr.* = null; // For links that lead to themselves.

        const real_parent = try walk.follow(parent) orelse return null;
        try walk.addPartOf(real_parent, path.basename());
        const unlinked_path = try real_parent.join(walk.arena, path.basename());
        const target = readLink(walk.w, walk.arena, unlinked_path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.FileNotFound, error.NotDir => return null,
            // It is not a link, or a kind of link that cannot be read.
            else => {
                walk.real_paths.getPtr(path).?.* = unlinked_path;
                return unlinked_path;
            },
        };
        const target_path: Cache.Path = if (Io.Dir.path.isAbsolute(target))
            .{ .root_dir = path.root_dir, .sub_path = target }
        else
            try real_parent.join(walk.arena, target);
        const real_path = try walk.follow(target_path);
        walk.real_paths.getPtr(path).?.* = real_path;
        return real_path;
    }

    fn addPartOf(walk: *ParentWalk, parent: Cache.Path, part: []const u8) Allocator.Error!void {
        const gop = try walk.parents.getOrPut(walk.arena, parent);
        if (!gop.found_existing) gop.value_ptr.* = Os.addDir(walk.w, parent, .parent) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => null, // For example, there is no permission to read it.
        };
        const id = gop.value_ptr.* orelse return;
        try addPart(&getDir(walk.w, id).parts, walk.w.maker.gpa, part);
    }
};

fn readLink(w: *Watch, arena: Allocator, path: Cache.Path) ![]const u8 {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try path.root_dir.handle.readLink(w.maker.graph.io, path.sub_path, &buffer);
    return arena.dupe(u8, buffer[0..len]);
}

const MarkError = Changes.Error || error{MustReconfigure};

fn markStepSetDirty(w: *Watch, step_set: *StepSet, any_dirty: bool) MarkError!bool {
    var this_any_dirty = false;
    for (step_set.keys()) |step_index| {
        if (try markStepDirty(w, step_index)) this_any_dirty = true;
    }
    return any_dirty or this_any_dirty;
}

/// Returns false if the step already was dirty, or if only `finishUpdate` can tell.
fn markStepDirty(w: *Watch, step_index: Configuration.Step.Index) MarkError!bool {
    const step = w.maker.stepByIndex(step_index);
    if (w.after_update) {
        if (step.state != .precheck_done) try w.changes.addSuspect(step_index);
        return false;
    }
    w.changes.addOther(step_index);
    return w.maker.invalidateResult(step);
}

/// For `wait`, when it knows all changes that were made before `update`. Returns null if they do not matter.
fn finishUpdate(w: *Watch) MarkError!?WaitResult {
    if (!w.after_update) return null;
    w.after_update = false;
    w.is_result_of_update = true;
    const any_dirty = markSuspectsDirty(w);
    const is_delayed = w.changes.delayed.count() > 0;
    const is_last = if (any_dirty) |any| !any and !is_delayed else |_| false;
    try w.changes.finish(is_last);
    switch (builtin.os.tag) {
        .linux, .windows => for (w.os.handle_table.keys()) |id| {
            getDir(w, id).has_changed = false;
        },
        else => {},
    }
    if (try any_dirty) return .dirty;
    if (is_delayed) return .clean; // `wait` has to use another timeout.
    w.is_result_of_update = false;
    return null;
}

fn markSuspectsDirty(w: *Watch) MarkError!bool {
    const changes = &w.changes;
    var any_dirty = false;
    // If a step has to run again, the ones that depend on it also do. They do not need a reason of their own.
    changes.sortSuspects();
    for (changes.suspects.keys()) |step_index| {
        const step = w.maker.stepByIndex(step_index);
        if (step.state == .precheck_done or !try changes.judge(w, step_index)) continue;
        any_dirty = true;
        _ = try w.maker.invalidateResult(step);
    }
    return any_dirty;
}

/// Returns false if nothing changed in the directory since the last call of `finishUpdate`.
pub fn mayHaveChanged(w: *Watch, path: Cache.Path) bool {
    switch (builtin.os.tag) {
        .linux, .windows => {},
        else => return true,
    }
    const input = w.os.paths.get(path) orelse return true;
    return switch (input.dir) {
        .id => |id| !w.os.handle_table.contains(id) or getDir(w, id).has_changed,
        .missing, .unwatchable => true,
    };
}

/// If a source file is a symbolic link, the file that it leads to also is an input. This adds them to the inputs of the
/// steps, and returns whether there are new ones. It only reads directories that are watched and that changed, and not each
/// file, because that would take long if there are many.
fn addLinkedFiles(w: *Watch, steps: []const Configuration.Step.Index) Changes.Error!bool {
    switch (builtin.os.tag) {
        .linux, .windows => {},
        else => return false,
    }
    var any_links = false;
    for (w.os.paths.keys(), w.os.paths.values()) |path, input| {
        const links = getLinks(w, input.dir) orelse continue;
        if (!links.is_read) try readLinks(w, path, links);
        if (links.table.count() > 0) any_links = true;
    }
    if (!any_links) return false;

    const gpa = w.maker.gpa;
    const arena = w.maker.graph.arena; // TODO don't leak into the process arena
    // The inputs of the step, if it uses a link. The keys are the result of `Changes.hashPath`.
    var known: std.array_hash_map.Auto(u64, void) = .empty;
    defer known.deinit(gpa);
    var any_new = false;
    for (steps) |step_index| {
        const step = w.maker.stepByIndex(step_index);
        known.clearRetainingCapacity();
        var i: usize = 0;
        while (i < step.inputs.table.count()) : (i += 1) {
            const path = step.inputs.table.keys()[i];
            const input = w.os.paths.get(path) orelse continue;
            const links = getLinks(w, input.dir) orelse continue;
            if (links.table.count() == 0) continue;
            var file_i: usize = 0;
            while (file_i < step.inputs.table.values()[i].items.len) : (file_i += 1) {
                const name = step.inputs.table.values()[i].items[file_i];
                const linked_path = links.table.getPtr(name) orelse continue;
                if (linked_path.* == null) linked_path.* = try findLinkedFile(w, arena, path, name);
                if (known.count() == 0) {
                    for (step.inputs.table.keys(), step.inputs.table.values()) |directory, *files| {
                        for (files.items) |file| try known.put(gpa, Changes.hashPath(directory, file), {});
                    }
                }
                const target = linked_path.*.?;
                const directory: Cache.Path = .{
                    .root_dir = target.root_dir,
                    .sub_path = Io.Dir.path.dirname(target.sub_path) orelse "",
                };
                const gop = try known.getOrPut(gpa, Changes.hashPath(directory, target.basename()));
                if (gop.found_existing) continue;
                try step.addWatchInputPath(w.maker, target);
                any_new = true;
            }
        }
    }
    return any_new;
}

/// Returns the path of the link itself if it cannot be read, for example if it is another kind of link.
fn findLinkedFile(w: *Watch, arena: Allocator, path: Cache.Path, name: []const u8) Changes.Error!Cache.Path {
    const link = try path.join(arena, name);
    const target = readLink(w, arena, link) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return link,
    };
    if (Io.Dir.path.isAbsolute(target)) return .{ .root_dir = path.root_dir, .sub_path = target };
    if (builtin.os.tag != .windows) return path.join(arena, target);
    // If the directory also is a link, `..` is the parent of the one that it leads to. Windows would use the other one.
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = path.root_dir.handle.realPathFile(w.maker.graph.io, path.subPathOrDot(), &buffer) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return path.join(arena, target),
    };
    return .{ .root_dir = path.root_dir, .sub_path = try Io.Dir.path.resolve(arena, &.{ buffer[0..len], target }) };
}

/// Returns null if the directory is not watched.
fn getLinks(w: *Watch, input: Input(Os.Id)) ?*Links {
    return switch (input) {
        .id => |id| if (w.os.handle_table.contains(id)) &getDir(w, id).links else null,
        .missing, .unwatchable => null,
    };
}

fn readLinks(w: *Watch, path: Cache.Path, links: *Links) Changes.Error!void {
    const gpa = w.maker.gpa;
    const io = w.maker.graph.io;
    links.clear(gpa);
    links.is_read = true;
    const directory = path.root_dir.handle.openDir(io, path.subPathOrDot(), .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return,
    };
    defer directory.close(io);
    var it = directory.iterate();
    while (it.next(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return,
    }) |entry| switch (entry.kind) {
        .sym_link, .unknown => {
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            try links.table.put(gpa, name, null);
        },
        else => {},
    };
}

pub fn update(w: *Watch, steps: []const Configuration.Step.Index) !void {
    _ = try addLinkedFiles(w, steps);
    try Os.update(w, steps);
    // Links to links, and links in directories that were not watched before.
    while (try addLinkedFiles(w, steps)) try Os.update(w, steps);
    w.changes.reset();
    w.after_update = true;
}

pub const Timeout = union(enum) {
    none,
    ms: u16,

    fn toDeadline(t: Timeout, io: Io) Io.Timeout {
        return switch (t) {
            .none => .none,
            .ms => |ms| .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake }) },
        };
    }

    pub fn toTimespec(t: Timeout, buf: *std.posix.timespec) ?*std.posix.timespec {
        return switch (t) {
            .none => null,
            .ms => |ms_u16| {
                const ms: isize = ms_u16;
                buf.* = .{
                    .sec = @divTrunc(ms, std.time.ms_per_s),
                    .nsec = @rem(ms, std.time.ms_per_s) * std.time.ns_per_ms,
                };
                return buf;
            },
        };
    }
};

pub const WaitResult = enum {
    timeout,
    /// File system watching triggered on files that were marked as inputs to at least one Step.
    /// Relevant steps have been marked dirty.
    dirty,
    /// File system watching triggered but none of the events were relevant to
    /// what we are listening to. There is nothing to do.
    clean,
};

/// May return `error.MustReconfigure`.
pub fn wait(w: *Watch, timeout: Timeout) !WaitResult {
    const unwatched = &w.changes.unwatched;
    if (unwatched.count() > 0) {
        defer unwatched.clearRetainingCapacity();
        var any_dirty = false;
        for (unwatched.keys()) |step_index| {
            if (try markStepDirty(w, step_index)) any_dirty = true;
        }
        return if (any_dirty) .dirty else .clean;
    }
    const delayed = &w.changes.delayed;
    const is_delayed = timeout == .none and delayed.count() > 0;
    w.is_result_of_update = false;
    var result = try Os.wait(w, if (is_delayed) .{ .ms = 5000 } else timeout);
    if (is_delayed and result == .timeout) result = .dirty;
    if (result == .dirty and !w.is_result_of_update) for ([_]*Changes.StepSet{ delayed, &w.changes.postponed }) |steps| {
        defer steps.clearRetainingCapacity();
        for (steps.keys()) |step_index| _ = try w.maker.invalidateResult(w.maker.stepByIndex(step_index));
    };
    return result;
}

pub fn deinit(w: *Watch) void {
    w.changes.deinit();
    Os.deinit(w);
}
