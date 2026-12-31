//! The WIT files of a path that `-fwit-path` or `--component-type` names. A folder can have these files:
//!
//!   <path>/*.wit               the package of this path
//!   <path>/deps/<name>.wit     a package that it needs
//!   <path>/deps/<name>/*.wit   the same, in more than one file
//!
//! This is the layout of `wasm-tools`, which also reads packages in the binary format from
//! `deps/<name>.wasm` and `deps/<name>.wat`. Here, these and all other files are ignored, and also a
//! folder `deps` in one of the packages in `deps`.
const WitFiles = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Compilation = @import("../../Compilation.zig");
const link = @import("../../link.zig");
const ast = @import("component/wit/ast.zig");
const parser = @import("component/wit/parser.zig");
const resolver = @import("component/wit/resolver.zig");
const WitSource = resolver.WitSource;

/// The package of the path itself is the first one.
packages: []const Package,
/// If something is added to or removed from one of these folders, the packages can change.
directories: []const []const u8,
/// What could not be read. Then, the other fields only have what was found before.
failure: ?struct { path: []const u8, err: anyerror } = null,

pub const Package = struct {
    /// Of the folder, or of the only file.
    path: []const u8,
    /// Sorted by name.
    files: []const WitSource,
};

/// Finds and reads the files.
pub fn find(arena: Allocator, io: Io, path: []const u8) (Allocator.Error || Io.Cancelable)!WitFiles {
    var finder: Finder = .{ .arena = arena, .io = io, .current = path };
    const failure: @FieldType(WitFiles, "failure") = if (finder.addPath(path)) null else |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| .{ .path = finder.current, .err = e },
    };
    return .{ .packages = finder.packages.items, .directories = finder.directories.items, .failure = failure };
}

const Finder = struct {
    arena: Allocator,
    io: Io,
    packages: std.ArrayList(Package) = .empty,
    directories: std.ArrayList([]const u8) = .empty,
    /// The path that is read at the moment.
    current: []const u8,

    fn addPath(f: *Finder, path: []const u8) !void {
        const stat = try Io.Dir.cwd().statFile(f.io, path, .{});
        if (stat.kind != .directory) return f.addPackage(path, &.{path});

        const main = try f.list(path);
        if (main.files.len == 0) return error.FileNotFound;
        try f.addPackage(path, main.files);
        for (main.directories) |deps_path| {
            if (!std.mem.eql(u8, Io.Dir.path.basename(deps_path), "deps")) continue;
            const deps = try f.list(deps_path);
            for (deps.files) |file| try f.addPackage(file, &.{file});
            for (deps.directories) |dep_path| {
                const dep = try f.list(dep_path);
                if (dep.files.len != 0) try f.addPackage(dep_path, dep.files);
            }
        }
    }

    fn addPackage(f: *Finder, path: []const u8, files: []const []const u8) !void {
        const sources = try f.arena.alloc(WitSource, files.len);
        for (sources, files) |*source, file| {
            f.current = file;
            source.* = .{ .path = file, .text = try Io.Dir.cwd().readFileAlloc(f.io, file, f.arena, .unlimited) };
        }
        try f.packages.append(f.arena, .{ .path = path, .files = sources });
    }

    /// Returns the paths of the WIT files and of the folders in `path`, sorted by name.
    fn list(f: *Finder, path: []const u8) !struct {
        files: []const []const u8,
        directories: []const []const u8,
    } {
        f.current = path;
        var dir = try Io.Dir.cwd().openDir(f.io, path, .{ .iterate = true });
        defer dir.close(f.io);
        try f.directories.append(f.arena, path);
        var files: std.ArrayList([]const u8) = .empty;
        var directories: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(f.io)) |entry| {
            const kind = switch (entry.kind) {
                .sym_link, .unknown => if (dir.statFile(f.io, entry.name, .{})) |stat| stat.kind else |err| switch (err) {
                    error.Canceled => |e| return e,
                    error.FileNotFound => continue,
                    // If this is a WIT file, reading it fails, too.
                    else => entry.kind,
                },
                else => |kind| kind,
            };
            const entries = if (kind == .directory)
                &directories
            else if (std.mem.endsWith(u8, entry.name, ".wit"))
                &files
            else
                continue;
            try entries.append(f.arena, try Io.Dir.path.join(f.arena, &.{ path, entry.name }));
        }
        for ([_][][]const u8{ files.items, directories.items }) |paths| std.mem.sort([]const u8, paths, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return .{ .files = files.items, .directories = directories.items };
    }
};

/// The arguments with these names of `component.LinkComponentOptions`.
pub const Sources = struct {
    wit_source: ?[]const u8,
    component_types: []const []const u8,
    wit_deps: []const WitSource,
};

/// Returns the sources that decide which WIT world a component has. They are from the start of the
/// update, because the cache has the component for these.
pub fn read(
    comp: *Compilation,
    arena: Allocator,
    wit_path: ?[]const u8,
    component_type_paths: []const []const u8,
) link.Error!Sources {
    var deps: std.ArrayList(WitSource) = .empty;
    const component_types_start = @intFromBool(wit_path != null);
    const wit_source = if (wit_path != null) try addSources(comp, arena, comp.wit_files[0], &deps) else null;
    const component_types = try arena.alloc([]const u8, component_type_paths.len);
    for (component_types, comp.wit_files[component_types_start..]) |*source, wit_files| {
        source.* = try addSources(comp, arena, wit_files, &deps);
    }
    return .{ .wit_source = wit_source, .component_types = component_types, .wit_deps = deps.items };
}

/// Returns the source of the package of the path itself, and appends those of the packages in `deps`.
fn addSources(
    comp: *Compilation,
    arena: Allocator,
    wit_files: WitFiles,
    deps: *std.ArrayList(WitSource),
) link.Error![]const u8 {
    if (wit_files.failure) |failure| return failRead(comp, failure.path, failure.err);
    const packages = try arena.alloc(WitSource, wit_files.packages.len);
    for (packages, wit_files.packages) |*source, package| source.* = .{
        .path = package.path,
        .text = packageSource(arena, package, wit_files.directories.len == 0) catch |err|
            return failRead(comp, package.path, err),
    };
    if (packages.len > 1) try checkNames(comp, arena, packages);
    try deps.appendSlice(arena, packages[1..]);
    return packages[0].text;
}

fn packageSource(arena: Allocator, package: Package, is_single_file: bool) ![]const u8 {
    // Its packages can all be nested.
    if (is_single_file) return package.files[0].text;
    return (try resolver.combineWitSources(arena, package.files, package.path, null)).text;
}

/// A package can only be in one place.
fn checkNames(comp: *Compilation, arena: Allocator, sources: []const WitSource) link.Error!void {
    var found: std.ArrayList(struct { id: ast.PackageId, path: []const u8 }) = .empty;
    for (sources) |source| {
        const document = parser.parse(arena, source.text, null) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue, // It is reported when the package is used.
        };
        var ids: std.ArrayList(ast.PackageId) = .empty;
        if (document.package) |id| try ids.append(arena, id);
        for (document.nested) |nested| if (nested.package) |id| try ids.append(arena, id);
        for (ids.items) |id| {
            for (found.items) |other| {
                if (!std.mem.eql(u8, id.namespace, other.id.namespace) or
                    !std.mem.eql(u8, id.name, other.id.name) or
                    !std.mem.eql(u8, id.version orelse "", other.id.version orelse "")) continue;
                return comp.link_diags.fail("the WIT package '{s}:{s}{s}{s}' is defined in two places: '{s}' and '{s}'", .{
                    id.namespace, id.name,     if (id.version == null) "" else "@", id.version orelse "",
                    other.path,   source.path,
                });
            }
            try found.append(arena, .{ .id = id, .path = source.path });
        }
    }
}

fn failRead(comp: *Compilation, path: []const u8, err: anyerror) link.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => comp.link_diags.fail("failed to read WIT path '{s}': {t}", .{ path, err }),
    };
}
