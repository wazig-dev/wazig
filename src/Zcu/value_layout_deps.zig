//! Finds the container types whose *layout* decides which bytes a comptime-known value lowers to, and
//! the declarations whose type does.
//!
//! An interned value names struct fields and union fields by index, not by offset. So its index can
//! stay the same while an incremental update changes its bytes: `&global.field` when a field before
//! it grows, or a constant array of structs when the alignment of a field changes. The same goes for
//! `@as(*anyopaque, &global)` when the type of `global` gets or loses its runtime bits, because then
//! its address is not a real one. Units which use such a value must declare dependencies on these
//! layouts and types, because the value itself never compares as changed; and the linker must not reuse
//! the bytes it emitted in an earlier update.

/// Calls these for what it finds, possibly repeatedly:
/// - `visitor.container(ty)` for every struct, union and enum type.
/// - `visitor.nav(nav, child_ty)` for every declaration to which `val` has a pointer to `child_ty`. The
///   type of a declaration can change, so the visitor has to visit that too.
/// - `visitor.pointee(val)` for every anonymous constant which `val` points to. The visitor decides
///   whether to visit that one too: constants can share the ones they point to, so a walk which does not
///   remember them can take exponential time.
/// Types nested in a container are not visited, because its layout already depends on theirs.
/// `val` may be a type, in which case only the values in it matter: comptime-known fields of tuple
/// types and sentinels.
pub fn visit(ip: *const InternPool, val: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    if (val == .none) return;
    switch (ip.indexToKey(val)) {
        // Types
        .array_type => |array| {
            try visit(ip, array.child, visitor);
            try visit(ip, array.sentinel, visitor);
        },
        .opt_type => |child| try visit(ip, child, visitor),
        .error_union_type => |eu| try visit(ip, eu.payload_type, visitor),
        .ptr_type => |ptr| {
            try visit(ip, ptr.child, visitor);
            try visit(ip, ptr.sentinel, visitor);
        },
        .func_type => |func| {
            for (func.param_types.get(ip)) |param_ty| try visit(ip, param_ty, visitor);
            try visit(ip, func.return_type, visitor);
        },
        .tuple_type => |tuple| {
            for (tuple.types.get(ip)) |field_ty| try visit(ip, field_ty, visitor);
            for (tuple.values.get(ip)) |field_val| try visit(ip, field_val, visitor);
        },

        // Values
        .undef => |ty| try visitType(ip, ty, visitor),
        .slice => |slice| try visit(ip, slice.ptr, visitor),
        .opt => |opt| {
            try visitType(ip, opt.ty, visitor);
            try visit(ip, opt.val, visitor);
        },
        .error_union => |eu| {
            try visitType(ip, eu.ty, visitor);
            switch (eu.val) {
                .err_name => {},
                .payload => |payload| try visit(ip, payload, visitor),
            }
        },
        .enum_tag => |enum_tag| try visitor.container(enum_tag.ty),
        .bitpack => |bitpack| try visitor.container(bitpack.ty),
        .un => |un| {
            try visitType(ip, un.ty, visitor);
            try visit(ip, un.val, visitor);
        },
        .aggregate => |aggregate| switch (aggregate.storage) {
            .bytes => {},
            .elems, .repeated_elem => {
                try visitType(ip, aggregate.ty, visitor);
                switch (ip.indexToKey(aggregate.ty)) {
                    .array_type => |array| try visit(ip, array.sentinel, visitor),
                    else => {},
                }
                for (aggregate.storage.values()) |elem| {
                    // Usually, all elements of an array are integers or floats.
                    switch (ip.indexToKey(elem)) {
                        .int, .float => switch (ip.indexToKey(aggregate.ty)) {
                            .array_type, .vector_type => break,
                            else => {},
                        },
                        else => try visit(ip, elem, visitor),
                    }
                }
            },
        },
        .func => |func| try visitType(ip, func.ty, visitor),
        .@"extern" => |@"extern"| try visitType(ip, @"extern".ty, visitor),
        .ptr => |ptr| switch (ptr.base_addr) {
            .int, .comptime_alloc, .comptime_field => {},
            // A pointer to something with no runtime bits is a constant.
            .nav => |nav| try visitor.nav(nav, ip.indexToKey(ptr.ty).ptr_type.child),
            .uav => |uav| {
                try visitType(ip, ip.typeOf(uav.val), visitor);
                try visitor.pointee(uav.val);
            },
            .eu_payload, .opt_payload => |base| try visitBase(ip, base, visitor),
            .arr_elem, .field => |base| try visitBase(ip, base.base, visitor),
        },

        else => {},
    }
}

fn visitBase(ip: *const InternPool, base: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    switch (ip.indexToKey(ip.typeOf(base))) {
        .ptr_type => |ptr| try visitType(ip, ptr.child, visitor),
        else => {},
    }
    try visit(ip, base, visitor);
}

/// Visits the containers which decide the size and alignment of `ty`, or whether a function of this
/// type exists at runtime.
fn visitType(ip: *const InternPool, ty: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    switch (ip.indexToKey(ty)) {
        .struct_type, .union_type, .enum_type => try visitor.container(ty),
        .array_type => |array| try visitType(ip, array.child, visitor),
        .vector_type => |vector| try visitType(ip, vector.child, visitor),
        .opt_type => |child| try visitType(ip, child, visitor),
        .error_union_type => |eu| try visitType(ip, eu.payload_type, visitor),
        .tuple_type => |tuple| for (tuple.types.get(ip)) |field_ty| {
            try visitType(ip, field_ty, visitor);
        },
        .func_type => |func| {
            for (func.param_types.get(ip)) |param_ty| try visitType(ip, param_ty, visitor);
            try visitType(ip, func.return_type, visitor);
        },
        else => {},
    }
}

/// The updates in which existing layouts and the types of declarations changed, for the linker. It runs
/// in parallel to the analysis, but uses a constant only after the layouts and types in it are up to date.
pub const Changes = struct {
    mutex: std.Io.Mutex,
    /// The last `Zcu.generation` in which the layout was analyzed again.
    generations: std.array_hash_map.Auto(InternPool.Index, u32),
    /// The last `Zcu.generation` in which the type of the declaration changed.
    nav_generations: std.array_hash_map.Auto(InternPool.Nav.Index, u32),
    latest: u32,

    pub const empty: Changes = .{ .mutex = .init, .generations = .empty, .nav_generations = .empty, .latest = 0 };

    pub fn deinit(changes: *Changes, gpa: Allocator) void {
        changes.generations.deinit(gpa);
        changes.nav_generations.deinit(gpa);
        changes.* = undefined;
    }

    pub fn add(changes: *Changes, gpa: Allocator, io: std.Io, ty: InternPool.Index, generation: u32) Allocator.Error!void {
        changes.mutex.lockUncancelable(io);
        defer changes.mutex.unlock(io);
        try changes.generations.put(gpa, ty, generation);
        changes.latest = generation;
    }

    pub fn addNav(changes: *Changes, gpa: Allocator, io: std.Io, nav: InternPool.Nav.Index, generation: u32) Allocator.Error!void {
        changes.mutex.lockUncancelable(io);
        defer changes.mutex.unlock(io);
        try changes.nav_generations.put(gpa, nav, generation);
        changes.latest = generation;
    }

    /// Whether the bytes of `val`, or of a constant it points to, may have changed after they were
    /// generated in the update `generation`.
    pub fn affect(changes: *Changes, io: std.Io, ip: *const InternPool, val: InternPool.Index, generation: u32) bool {
        changes.mutex.lockUncancelable(io);
        defer changes.mutex.unlock(io);
        if (changes.latest < generation or
            (changes.generations.count() == 0 and changes.nav_generations.count() == 0)) return false;
        var remaining_pointees: u32 = 1000;
        visit(ip, val, Find{
            .ip = ip,
            .changes = changes,
            .generation = generation,
            .remaining_pointees = &remaining_pointees,
        }) catch return true;
        return false;
    }

    const Find = struct {
        ip: *const InternPool,
        changes: *const Changes,
        generation: u32,
        remaining_pointees: *u32,

        pub const Error = error{Found};
        pub fn container(find: Find, ty: InternPool.Index) Error!void {
            const changed = find.changes.generations.get(ty) orelse return;
            if (changed >= find.generation) return error.Found;
        }
        pub fn nav(find: Find, nav_index: InternPool.Nav.Index, _: InternPool.Index) Error!void {
            if (find.changes.nav_generations.get(nav_index)) |changed| {
                if (changed >= find.generation) return error.Found;
            }
            if (find.ip.getNav(nav_index).resolved) |r| try visitType(find.ip, r.type, find);
        }
        pub fn pointee(find: Find, val: InternPool.Index) Error!void {
            // Generating the constant again is better than visiting a huge or shared one for long.
            if (find.remaining_pointees.* == 0) return error.Found;
            find.remaining_pointees.* -= 1;
            try visit(find.ip, val, find);
        }
    };
};

pub const Set = std.array_hash_map.Auto(InternPool.Index, void);

/// Whether `val`, interned in an earlier update, does not fit its type anymore, for example because
/// a struct has another number of fields now. Only units and constants which nothing references
/// anymore can have such values. Asserts that the layouts of the containers in `val` are up to date.
/// `val` may be a type, in which case only the values that it directly has matter.
/// `fresh` remembers constants which are not stale. It is valid for one update.
/// If `complete` is given, values are also stale if it does not have the containers in their type,
/// because these types do not exist anymore, or the analysis of their layout failed.
pub fn isStale(gpa: Allocator, ip: *const InternPool, fresh: *Set, val: InternPool.Index, complete: ?*const Set) Allocator.Error!bool {
    // Linked lists can be long, so this does not recurse.
    var todo: std.ArrayList(InternPool.Index) = .empty;
    defer todo.deinit(gpa);
    const stale: Stale = .{ .gpa = gpa, .ip = ip, .fresh = fresh, .todo = &todo, .complete = complete };
    if (ip.typeOf(val) != .type_type and stale.isIncomplete(ip.typeOf(val))) return true;
    var next = val;
    while (!try stale.check(next)) next = todo.pop() orelse return false;
    fresh.clearRetainingCapacity(); // it can have constants which were not checked completely
    return true;
}

const Stale = struct {
    gpa: Allocator,
    ip: *const InternPool,
    fresh: *Set,
    /// The parts that `check` still has to look at.
    todo: *std.ArrayList(InternPool.Index),
    complete: ?*const Set,

    /// Returns whether `val` is stale, without the parts that it adds to `todo`.
    fn check(stale: Stale, val: InternPool.Index) Allocator.Error!bool {
        const ip = stale.ip;
        switch (ip.indexToKey(val)) {
            // Types
            .array_type => |array| return stale.addConstant(array.sentinel),
            .ptr_type => |ptr| return stale.addConstant(ptr.sentinel),
            .tuple_type => |tuple| for (tuple.values.get(ip)) |field_val| {
                if (try stale.addConstant(field_val)) return true;
            },

            // Values
            .slice => |slice| try stale.add(slice.ptr),
            .opt => |opt| if (opt.val != .none) try stale.add(opt.val),
            .error_union => |eu| switch (eu.val) {
                .err_name => {},
                .payload => |payload| try stale.add(payload),
            },
            .enum_tag => |enum_tag| return isEnumTagStale(ip, enum_tag),
            .bitpack => |bitpack| return ip.typeOf(bitpack.backing_int_val) != switch (ip.indexToKey(bitpack.ty)) {
                .struct_type => ip.loadStructType(bitpack.ty).packed_backing_int_type,
                .union_type => ip.loadUnionType(bitpack.ty).packed_backing_int_type,
                else => unreachable,
            },
            .un => |un| {
                const loaded_union = ip.loadUnionType(un.ty);
                // These are the bytes of an extern union.
                if (un.tag == .none) return ip.indexToKey(ip.typeOf(un.val)).array_type.len != loaded_union.size;
                const tag = ip.indexToKey(un.tag).enum_tag;
                if (tag.ty != loaded_union.enum_tag_type or isEnumTagStale(ip, tag)) return true;
                const field_index = ip.loadEnumType(tag.ty).tagValueIndex(ip, tag.int) orelse return true;
                const field_types = loaded_union.field_types.get(ip);
                if (field_index >= field_types.len or ip.typeOf(un.val) != field_types[field_index]) return true;
                try stale.add(un.val);
            },
            .aggregate => |aggregate| {
                if (aggregate.storage == .bytes) return false;
                const elems = aggregate.storage.values();
                switch (ip.indexToKey(aggregate.ty)) {
                    .struct_type => {
                        const field_types = ip.loadStructType(aggregate.ty).field_types.get(ip);
                        if (aggregate.storage == .elems and elems.len != field_types.len) return true;
                        for (field_types, 0..) |field_ty, i| {
                            if (ip.typeOf(elems[@min(i, elems.len - 1)]) != field_ty) return true;
                        }
                    },
                    .array_type, .vector_type => if (elems.len > 0) switch (ip.indexToKey(elems[0])) {
                        .int, .float => return false,
                        else => {},
                    },
                    else => {},
                }
                try stale.todo.ensureUnusedCapacity(stale.gpa, elems.len);
                for (elems) |elem| stale.todo.appendAssumeCapacity(elem);
            },
            .ptr => |ptr| switch (ptr.base_addr) {
                .nav, .int, .comptime_alloc, .comptime_field => {},
                .uav => |uav| {
                    if ((try stale.fresh.getOrPut(stale.gpa, uav.val)).found_existing) return false;
                    return stale.addConstant(uav.val);
                },
                .eu_payload, .opt_payload => |base| try stale.add(base),
                .arr_elem => |elem| try stale.add(elem.base),
                .field => |field| {
                    const fields_len = switch (ip.indexToKey(ip.typeOf(field.base))) {
                        .ptr_type => |base_ptr| switch (ip.indexToKey(base_ptr.child)) {
                            .struct_type => ip.loadStructType(base_ptr.child).field_types.len,
                            .union_type => ip.loadUnionType(base_ptr.child).field_types.len,
                            else => std.math.maxInt(u32),
                        },
                        else => std.math.maxInt(u32),
                    };
                    if (field.index >= fields_len) return true;
                    try stale.add(field.base);
                },
            },
            else => {},
        }
        return false;
    }

    fn add(stale: Stale, val: InternPool.Index) Allocator.Error!void {
        try stale.todo.append(stale.gpa, val);
    }

    /// For a value which the layout of the surrounding type does not depend on. It can be `.none`.
    fn addConstant(stale: Stale, val: InternPool.Index) Allocator.Error!bool {
        if (val == .none) return false;
        if (stale.isIncomplete(stale.ip.typeOf(val))) return true;
        try stale.add(val);
        return false;
    }

    fn isIncomplete(stale: Stale, ty: InternPool.Index) bool {
        if (stale.complete == null or stale.ip.isFunctionType(ty)) return false;
        visitType(stale.ip, ty, stale) catch return true;
        return false;
    }

    pub const Error = error{Incomplete};
    pub fn container(stale: Stale, ty: InternPool.Index) Error!void {
        if (!stale.complete.?.contains(ty)) return error.Incomplete;
    }
};

fn isEnumTagStale(ip: *const InternPool, enum_tag: InternPool.Key.EnumTag) bool {
    const loaded_enum = ip.loadEnumType(enum_tag.ty);
    if (ip.typeOf(enum_tag.int) != loaded_enum.int_tag_type) return true;
    return !loaded_enum.nonexhaustive and loaded_enum.tagValueIndex(ip, enum_tag.int) == null;
}

/// Remembers the results during one update, because large tables are used all over a program.
pub const Cache = struct {
    generation: u32,
    values: std.array_hash_map.Auto(InternPool.Index, Deps),
    /// See `getType`. Has parts of `containers`.
    types: std.array_hash_map.Auto(InternPool.Index, Range),
    containers: std.ArrayList(InternPool.Index),
    navs: std.ArrayList(InternPool.Nav.Index),
    /// See `isStale`.
    fresh: Set,

    pub const empty: Cache = .{ .generation = 0, .values = .empty, .types = .empty, .containers = .empty, .navs = .empty, .fresh = .empty };

    pub fn deinit(cache: *Cache, gpa: Allocator) void {
        cache.values.deinit(gpa);
        cache.types.deinit(gpa);
        cache.containers.deinit(gpa);
        cache.navs.deinit(gpa);
        cache.fresh.deinit(gpa);
        cache.* = undefined;
    }

    pub const Range = struct { start: u32, len: u32 };

    pub const Deps = struct {
        /// A part of `Cache.containers`.
        containers: Range,
        /// A part of `Cache.navs`.
        navs: Range,
    };

    /// Returns the containers and the declarations which `visit` finds in `val` and in all constants it
    /// points to. The containers in the types of these declarations are not included, see `getType`.
    /// The result indexes `containers.items` and `navs.items`, which grow when this is called again.
    pub fn get(cache: *Cache, gpa: Allocator, ip: *const InternPool, generation: u32, val: InternPool.Index) Allocator.Error!Deps {
        if (cache.generation != generation) {
            cache.values.clearRetainingCapacity();
            cache.types.clearRetainingCapacity();
            cache.containers.clearRetainingCapacity();
            cache.navs.clearRetainingCapacity();
            cache.fresh.clearRetainingCapacity();
            cache.generation = generation;
        }
        return cache.getInner(gpa, ip, val);
    }

    /// Returns the containers which decide the size of `ty`, the type of a declaration that `get`
    /// returned in the same update. The result indexes `containers.items`, too.
    pub fn getType(cache: *Cache, gpa: Allocator, ip: *const InternPool, ty: InternPool.Index) Allocator.Error!Range {
        if (cache.types.get(ty)) |range| return range;
        var found: Set = .empty;
        defer found.deinit(gpa);
        try visitType(ip, ty, CollectType{ .gpa = gpa, .found = &found });
        const range = try cache.addContainers(gpa, &found);
        try cache.types.put(gpa, ty, range);
        return range;
    }

    fn addContainers(cache: *Cache, gpa: Allocator, found: *const Set) Allocator.Error!Range {
        try cache.containers.appendSlice(gpa, found.keys());
        return .{
            .start = @intCast(cache.containers.items.len - found.count()),
            .len = @intCast(found.count()),
        };
    }

    fn getInner(cache: *Cache, gpa: Allocator, ip: *const InternPool, val: InternPool.Index) Allocator.Error!Deps {
        if (cache.values.get(val)) |deps| return deps;

        var found: Set = .empty;
        defer found.deinit(gpa);
        var found_navs: std.array_hash_map.Auto(InternPool.Nav.Index, void) = .empty;
        defer found_navs.deinit(gpa);
        const collect: Collect = .{ .cache = cache, .gpa = gpa, .ip = ip, .found = &found, .found_navs = &found_navs };
        try visit(ip, val, collect);
        // Values in its type can be used through `val` too.
        const ty = ip.typeOf(val);
        if (ty != .type_type) try visit(ip, ty, collect);

        const deps: Deps = .{
            .containers = try cache.addContainers(gpa, &found),
            .navs = .{
                .start = @intCast(cache.navs.items.len),
                .len = @intCast(found_navs.count()),
            },
        };
        try cache.navs.appendSlice(gpa, found_navs.keys());
        try cache.values.put(gpa, val, deps);
        return deps;
    }

    const CollectType = struct {
        gpa: Allocator,
        found: *Set,

        pub const Error = Allocator.Error;
        pub fn container(collect: CollectType, ty: InternPool.Index) Error!void {
            try collect.found.put(collect.gpa, ty, {});
        }
    };

    const Collect = struct {
        cache: *Cache,
        gpa: Allocator,
        ip: *const InternPool,
        found: *Set,
        found_navs: *std.array_hash_map.Auto(InternPool.Nav.Index, void),

        pub const Error = Allocator.Error;
        pub fn container(collect: Collect, ty: InternPool.Index) Error!void {
            try collect.found.put(collect.gpa, ty, {});
        }
        pub fn nav(collect: Collect, nav_index: InternPool.Nav.Index, child_ty: InternPool.Index) Error!void {
            const nav_ty = if (collect.ip.getNav(nav_index).resolved) |resolved| resolved.type else .none;
            // Tables can have thousands of functions, so do not depend on them. If the type of a function
            // changes, the type of a pointer to it usually changes too, and so the value.
            if (nav_ty == child_ty and collect.ip.isFunctionType(child_ty)) return visitType(collect.ip, child_ty, collect);
            try collect.found_navs.put(collect.gpa, nav_index, {});
        }
        pub fn pointee(collect: Collect, val: InternPool.Index) Error!void {
            const deps = try collect.cache.getInner(collect.gpa, collect.ip, val);
            for (collect.cache.containers.items[deps.containers.start..][0..deps.containers.len]) |ty| {
                try collect.found.put(collect.gpa, ty, {});
            }
            for (collect.cache.navs.items[deps.navs.start..][0..deps.navs.len]) |nav_index| {
                try collect.found_navs.put(collect.gpa, nav_index, {});
            }
        }
    };
};

const std = @import("std");
const Allocator = std.mem.Allocator;

const InternPool = @import("../InternPool.zig");
