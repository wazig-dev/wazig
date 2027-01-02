//! Component-Model extern-name parsing and version rewriting.
//!
//! Component imports/exports carry names in the WIT externname grammar:
//!
//!   externname  ::= [ns ":"]? pkg "/" iface ("@" version)?
//!   ns          ::= identifier         (e.g. "wasi", "azure")
//!   pkg         ::= identifier         (e.g. "io", "codegen")
//!   iface       ::= ("/" identifier)+  (e.g. "error", "streams")
//!   version     ::= semver             (e.g. "0.2.6", "0.2.10")
//!
//! `wabt component compose` needs to (a) detect when the same
//! `ns:pkg/iface` appears at multiple versions across the seam and
//! (b) rewrite version strings to a single target. This module
//! provides the parse + compare + rewrite primitives; the conflict
//! detector and byte-level rewriter live in sibling modules.

const std = @import("std");

/// Parsed components of an externname. `version` is null when the
/// name carries no `@x.y.z` suffix.
pub const Parts = struct {
    /// Namespace prefix (e.g. "wasi"). Empty slice when the name has
    /// no `ns:` prefix.
    ns: []const u8,
    /// Package name (e.g. "io"). Always non-empty in well-formed
    /// names — a parse that yields an empty pkg is rejected with
    /// null.
    pkg: []const u8,
    /// Interface path after the first `/` (e.g. "error",
    /// "incoming-handler"). Always non-empty.
    iface: []const u8,
    /// Version suffix without the leading `@`, e.g. "0.2.6". Null if
    /// the name is un-versioned.
    version: ?[]const u8,
};

/// Split an extern name into its `(ns, pkg, iface, version)` parts.
/// Returns null when the name doesn't conform to the
/// `[ns:]pkg/iface[@ver]` shape — callers should treat such names as
/// opaque and skip version-related processing.
pub fn parse(name: []const u8) ?Parts {
    if (name.len == 0) return null;
    var rest = name;

    var ns: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon_idx| {
        ns = rest[0..colon_idx];
        rest = rest[colon_idx + 1 ..];
    }

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash_idx == 0) return null;
    const pkg = rest[0..slash_idx];
    rest = rest[slash_idx + 1 ..];
    if (rest.len == 0) return null;

    var iface = rest;
    var version: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '@')) |at_idx| {
        iface = rest[0..at_idx];
        if (iface.len == 0) return null;
        const v = rest[at_idx + 1 ..];
        if (v.len == 0) return null;
        version = v;
    }

    return .{ .ns = ns, .pkg = pkg, .iface = iface, .version = version };
}

/// A semantic version restricted to the major.minor.patch shape used
/// by the WIT registry. Pre-release / build metadata is rejected —
/// the only versions wabt's compose has to reconcile come from
/// generators (jco / zig-wasm) and runtimes (wasmtime) whose
/// real-world output is strictly three numeric components.
pub const SemVer = struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub fn parse(s: []const u8) ?SemVer {
        var parts: [3]u32 = .{ 0, 0, 0 };
        var seen: usize = 0;
        var it = std.mem.splitScalar(u8, s, '.');
        while (it.next()) |part| {
            if (seen == 3) return null;
            if (part.len == 0) return null;
            for (part) |c| if (c < '0' or c > '9') return null;
            const n = std.fmt.parseInt(u32, part, 10) catch return null;
            parts[seen] = n;
            seen += 1;
        }
        if (seen != 3) return null;
        return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
    }

    /// Order: -1 if a<b, 0 if equal, +1 if a>b.
    pub fn cmp(a: SemVer, b: SemVer) i2 {
        if (a.major != b.major) return if (a.major < b.major) -1 else 1;
        if (a.minor != b.minor) return if (a.minor < b.minor) -1 else 1;
        if (a.patch != b.patch) return if (a.patch < b.patch) -1 else 1;
        return 0;
    }
};

/// The part of an interface name that all compatible versions have, such as `wasi:io/poll@0.2` of
/// `wasi:io/poll@0.2.6`. Like `PackageName::version_compat_track` of wit-parser: 1.0.0 and 1.2.0 are compatible, and
/// 0.2.0 and 0.2.6, but not 0.1.0 and 0.2.0, 0.0.1 and 0.0.2, or a pre-release and another version.
pub fn compatiblePart(name: []const u8) []const u8 {
    const start = (std.mem.findScalar(u8, name, '@') orelse return name) + 1;
    const version = std.SemanticVersion.parse(name[start..]) catch return name;
    const end = if (version.pre == null and version.major != 0)
        std.mem.findScalarPos(u8, name, start, '.')
    else if (version.pre == null and version.minor != 0)
        std.mem.findScalarPos(u8, name, start + "0.".len, '.')
    else
        std.mem.findScalarPos(u8, name, start, '+');
    return name[0 .. end orelse name.len];
}

/// Whether two names are for the same interface, in the same version or in compatible ones.
pub fn isCompatible(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, compatiblePart(a), compatiblePart(b));
}

/// Whether `a` has a newer version than `b`, which has to be compatible.
pub fn isNewer(a: []const u8, b: []const u8) bool {
    const a_version = parseVersion(a) orelse return false;
    const b_version = parseVersion(b) orelse return true;
    return switch (a_version.order(b_version)) {
        .gt => true,
        .lt => false,
        // Which one it is does not matter, but it has to be the same one as in wit-component.
        .eq => isNewerBuild(a_version.build orelse return false, b_version.build orelse return true),
    };
}

/// Like the order of `BuildMetadata` of the Rust crate `semver`. The specification does not define one.
fn isNewerBuild(a: []const u8, b: []const u8) bool {
    var a_it = std.mem.splitScalar(u8, a, '.');
    var b_it = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const a_part = a_it.next() orelse return false;
        const b_part = b_it.next() orelse return true;
        const a_digits = std.mem.findNone(u8, a_part, "0123456789") == null;
        const b_digits = std.mem.findNone(u8, b_part, "0123456789") == null;
        if (a_digits != b_digits) return b_digits;
        if (a_digits) {
            const a_number = std.mem.trimStart(u8, a_part, "0");
            const b_number = std.mem.trimStart(u8, b_part, "0");
            if (a_number.len != b_number.len) return a_number.len > b_number.len;
            if (!std.mem.eql(u8, a_number, b_number)) return std.mem.lessThan(u8, b_number, a_number);
            if (a_part.len != b_part.len) return a_part.len > b_part.len;
        } else if (!std.mem.eql(u8, a_part, b_part)) return std.mem.lessThan(u8, b_part, a_part);
    }
}

fn parseVersion(name: []const u8) ?std.SemanticVersion {
    const parts = parse(name) orelse return null;
    return std.SemanticVersion.parse(parts.version orelse return null) catch null;
}

/// One rewrite rule. `from_version == null` is treated as a wildcard
/// — any version of the matching `(ns, pkg)` is rewritten to
/// `to_version`. `iface` is null to apply to every interface within
/// the package (the common case — the wasi patch-compat contract is
/// per-package, not per-interface).
pub const Rule = struct {
    ns: []const u8,
    pkg: []const u8,
    /// Optional iface filter. `null` matches every iface in `pkg`.
    iface: ?[]const u8 = null,
    /// Optional source-version filter. `null` matches every version.
    from_version: ?[]const u8 = null,
    to_version: []const u8,
};

/// Apply the first matching rule to `name`. Returns either an
/// arena-allocated rewritten copy or `name` unchanged when no rule
/// matches. The returned slice may alias `name`; callers must not
/// mutate it.
pub fn rewrite(arena: std.mem.Allocator, name: []const u8, rules: []const Rule) ![]const u8 {
    const parts = parse(name) orelse return name;
    const cur_ver = parts.version orelse return name;

    for (rules) |rule| {
        if (!std.mem.eql(u8, rule.ns, parts.ns)) continue;
        if (!std.mem.eql(u8, rule.pkg, parts.pkg)) continue;
        if (rule.iface) |want_iface| {
            if (!std.mem.eql(u8, want_iface, parts.iface)) continue;
        }
        if (rule.from_version) |want_ver| {
            if (!std.mem.eql(u8, want_ver, cur_ver)) continue;
        }
        if (std.mem.eql(u8, rule.to_version, cur_ver)) return name;

        const prefix_len = name.len - cur_ver.len;
        var buf = try arena.alloc(u8, prefix_len + rule.to_version.len);
        @memcpy(buf[0..prefix_len], name[0..prefix_len]);
        @memcpy(buf[prefix_len..], rule.to_version);
        return buf;
    }
    return name;
}

// ── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parse: standard wasi-style name with version" {
    const p = parse("wasi:io/error@0.2.6").?;
    try testing.expectEqualStrings("wasi", p.ns);
    try testing.expectEqualStrings("io", p.pkg);
    try testing.expectEqualStrings("error", p.iface);
    try testing.expectEqualStrings("0.2.6", p.version.?);
}

test "parse: multi-segment iface preserved verbatim" {
    const p = parse("wasi:http/incoming-handler@0.2.10").?;
    try testing.expectEqualStrings("incoming-handler", p.iface);
    try testing.expectEqualStrings("0.2.10", p.version.?);
}

test "parse: no version yields null version" {
    const p = parse("wasi:cli/stdout").?;
    try testing.expect(p.version == null);
    try testing.expectEqualStrings("stdout", p.iface);
}

test "parse: no namespace prefix" {
    const p = parse("docs:adder/add@0.1.0").?;
    try testing.expectEqualStrings("docs", p.ns);

    const q = parse("pkg/iface@1.0.0").?;
    try testing.expectEqualStrings("", q.ns);
    try testing.expectEqualStrings("pkg", q.pkg);
    try testing.expectEqualStrings("iface", q.iface);
    try testing.expectEqualStrings("1.0.0", q.version.?);
}

test "parse: rejects malformed names" {
    try testing.expect(parse("") == null);
    try testing.expect(parse("no-slash") == null);
    try testing.expect(parse("ns:") == null);
    try testing.expect(parse("ns:pkg") == null);
    try testing.expect(parse("/iface") == null);
    try testing.expect(parse("pkg/") == null);
    try testing.expect(parse("pkg/iface@") == null);
    try testing.expect(parse("pkg/@1.0.0") == null);
}

test "SemVer.parse + cmp: 0.2.6 < 0.2.10" {
    const a = SemVer.parse("0.2.6").?;
    const b = SemVer.parse("0.2.10").?;
    try testing.expectEqual(@as(i2, -1), a.cmp(b));
    try testing.expectEqual(@as(i2, 1), b.cmp(a));
    try testing.expectEqual(@as(i2, 0), a.cmp(a));
}

test "SemVer.parse: rejects malformed" {
    try testing.expect(SemVer.parse("") == null);
    try testing.expect(SemVer.parse("1.2") == null);
    try testing.expect(SemVer.parse("1.2.3.4") == null);
    try testing.expect(SemVer.parse("1.2.x") == null);
    try testing.expect(SemVer.parse("1..3") == null);
    try testing.expect(SemVer.parse("-1.2.3") == null);
}

test "compatible versions" {
    const names = struct {
        fn get(comptime version: []const u8) []const u8 {
            return "a:b/c@" ++ version;
        }
    };
    // Each list starts with the oldest version. Versions of different lists are not compatible.
    const tracks = [_][]const []const u8{
        &.{ names.get("0.2.0"), names.get("0.2.9"), names.get("0.2.10") },
        &.{
            names.get("1.0.0"),      names.get("1.9.9"),      names.get("1.10.0"),     names.get("1.10.0+0"),
            names.get("1.10.0+00"),  names.get("1.10.0+9"),   names.get("1.10.0+9.z"), names.get("1.10.0+09"),
            names.get("1.10.0+010"), names.get("1.10.0+11"),  names.get("1.10.0+X"),   names.get("1.10.0+x"),
            names.get("1.10.0+x.9"), names.get("1.10.0+x.a"),
        },
        &.{ names.get("10.0.0"), names.get("10.2.0") },
        &.{names.get("0.20.0")},
        &.{names.get("0.3.0")},
        &.{names.get("0.0.1")},
        &.{names.get("0.0.2")},
        &.{names.get("0.2.0-rc-2024-10-28")},
        &.{ names.get("1.0.0-rc.1"), names.get("1.0.0-rc.1+x") },
        &.{names.get("1.0.0-rc.2")},
        &.{names.get("x")},
        &.{"a:b/c"},
        &.{"a:b/d@0.2.0"},
        &.{"a:x/c@0.2.0"},
        &.{"c"},
    };
    for (tracks, 0..) |a_track, a_idx| for (a_track, 0..) |a, i| for (tracks, 0..) |b_track, b_idx| for (b_track, 0..) |b, j| {
        errdefer std.debug.print("{s} {s}\n", .{ a, b });
        try testing.expectEqual(a_idx == b_idx, isCompatible(a, b));
        if (a_idx == b_idx) try testing.expectEqual(i > j, isNewer(a, b));
    };
}

test "rewrite: matching rule replaces version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .to_version = "0.2.6" },
    };
    const out = try rewrite(arena.allocator(), "wasi:io/error@0.2.10", &rules);
    try testing.expectEqualStrings("wasi:io/error@0.2.6", out);
}

test "rewrite: iface filter scopes the substitution" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .iface = "streams", .to_version = "0.2.6" },
    };
    try testing.expectEqualStrings(
        "wasi:io/streams@0.2.6",
        try rewrite(arena.allocator(), "wasi:io/streams@0.2.10", &rules),
    );
    try testing.expectEqualStrings(
        "wasi:io/error@0.2.10",
        try rewrite(arena.allocator(), "wasi:io/error@0.2.10", &rules),
    );
}

test "rewrite: from_version filter scopes by source version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .from_version = "0.2.10", .to_version = "0.2.6" },
    };
    try testing.expectEqualStrings(
        "wasi:io/error@0.2.6",
        try rewrite(arena.allocator(), "wasi:io/error@0.2.10", &rules),
    );
    try testing.expectEqualStrings(
        "wasi:io/error@0.2.8",
        try rewrite(arena.allocator(), "wasi:io/error@0.2.8", &rules),
    );
}

test "rewrite: no matching rule returns input unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .to_version = "0.2.6" },
    };
    const in = "wasi:cli/stdout@0.2.10";
    const out = try rewrite(arena.allocator(), in, &rules);
    try testing.expectEqualStrings(in, out);
    try testing.expectEqual(in.ptr, out.ptr);
}

test "rewrite: unversioned name passes through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .to_version = "0.2.6" },
    };
    const in = "wasi:io/error";
    const out = try rewrite(arena.allocator(), in, &rules);
    try testing.expectEqualStrings(in, out);
    try testing.expectEqual(in.ptr, out.ptr);
}

test "rewrite: target == current is a no-op (no alloc)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .to_version = "0.2.6" },
    };
    const in = "wasi:io/error@0.2.6";
    const out = try rewrite(arena.allocator(), in, &rules);
    try testing.expectEqual(in.ptr, out.ptr);
}

test "rewrite: extends the encoded name length (0.2.6 -> 0.2.10)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = [_]Rule{
        .{ .ns = "wasi", .pkg = "io", .to_version = "0.2.10" },
    };
    const out = try rewrite(arena.allocator(), "wasi:io/error@0.2.6", &rules);
    try testing.expectEqualStrings("wasi:io/error@0.2.10", out);
}
