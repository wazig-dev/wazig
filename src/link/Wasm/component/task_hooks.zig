//! Lets a core module prepare for calls from the host.
//!
//! With the threads of WASI 0.3, `__stack_pointer` and `__tls_base` have the values of the thread that ran last when
//! the host calls a function of the module. If the module exports `__wasm_task_hook`, each function that the host can
//! call gets a wrapper, which calls the hook first, so that it can change them, and again at the end.
//!
//! This is a convention of `wasm-tools`, see `crates/wit-component/src/encoding/fixup.rs` there. It has the wrappers in
//! a module of their own. Here, they are in the core module, so nothing else in the component has to change.

const std = @import("std");
const Allocator = std.mem.Allocator;

const core_module = @import("Module.zig");
const leb128 = @import("leb128.zig");
const Module = core_module.Module;
const ValType = @import("core_types.zig").ValType;

pub const hook_name = "__wasm_task_hook";

/// The parameter of the hook.
const Event = enum(u7) {
    sync_start = 0,
    sync_finish = 1,
    async_start = 2,
    /// The host calls the callback of an async function.
    async_resume = 3,
    /// The async function or its callback returns, but the task has not ended.
    async_block = 4,
    async_finish = 5,
    initialize_start = 6,
    initialize_finish = 7,
    resource_dtor_start = 8,
    resource_dtor_finish = 9,
    realloc_start = 12,
    realloc_finish = 13,
};

const Hooks = struct {
    start: ?Event,
    finish: union(enum) {
        none,
        always: Event,
        /// `async_finish` if the function returns zero, and `async_block` otherwise.
        by_result,
    },
};

pub const Names = struct {
    /// The functions that the WIT world exports: `<interface>#<function>`, or the function if the world itself has it.
    functions: []const []const u8,
    destructors: []const []const u8,
};

pub const Error = error{ OutOfMemory, InvalidCoreModule, InvalidTaskHook };

/// Returns the module with wrappers, or the same one if it has no hook. `module` has to be what `core_bytes` contains.
pub fn wrapExports(arena: Allocator, core_bytes: []u8, module: *const Module, names: Names) Error![]u8 {
    var exports: std.StringHashMapUnmanaged(usize) = .empty;
    for (module.exports.items, 0..) |exp, i| {
        if (exp.kind == .func) try exports.put(arena, exp.name, i);
    }
    const hook = module.exports.items[exports.get(hook_name) orelse return core_bytes].var_.index;
    const hook_type = functionType(module, hook) orelse return error.InvalidCoreModule;
    if (!std.mem.eql(ValType, hook_type.params, &.{.i32}) or hook_type.results.len != 0) return error.InvalidTaskHook;

    var wrappers: Wrappers = .{ .arena = arena, .module = module, .exports = exports, .hook = hook };
    for (names.functions) |name| {
        try wrappers.add("[async-lift]", name, .{ .start = .async_start, .finish = .by_result });
        try wrappers.add("[callback][async-lift]", name, .{ .start = .async_resume, .finish = .by_result });
        try wrappers.add("[async-lift-stackful]", name, .{ .start = .async_start, .finish = .{ .always = .async_finish } });

        var has_post_return = false;
        for ([_][]const u8{ "cabi_post_", "[async-lift]cabi_post_", "[async-lift-stackful]cabi_post_" }) |prefix| {
            const count = wrappers.list.items.len;
            try wrappers.add(prefix, name, .{ .start = null, .finish = .{ .always = .sync_finish } });
            if (wrappers.list.items.len != count) has_post_return = true;
        }
        // The results are still on the stack until the host has called the post-return function.
        try wrappers.add("", name, .{
            .start = .sync_start,
            .finish = if (has_post_return) .none else .{ .always = .sync_finish },
        });
    }
    for (names.destructors) |name| {
        try wrappers.add("", name, .{ .start = .resource_dtor_start, .finish = .{ .always = .resource_dtor_finish } });
    }
    try wrappers.add("", "cabi_realloc", .{ .start = .realloc_start, .finish = .{ .always = .realloc_finish } });
    try wrappers.add("", "_initialize", .{ .start = .initialize_start, .finish = .{ .always = .initialize_finish } });

    return if (wrappers.list.items.len == 0) core_bytes else wrappers.apply(core_bytes);
}

fn functionType(module: *const Module, function: usize) ?core_module.FuncSignature {
    if (function >= module.funcs.items.len) return null;
    const type_index = module.funcs.items[function].decl.type_var.index;
    if (type_index >= module.module_types.items.len) return null;
    return switch (module.module_types.items[type_index]) {
        .func_type => |func_type| func_type,
        else => null,
    };
}

const Wrappers = struct {
    arena: Allocator,
    module: *const Module,
    exports: std.StringHashMapUnmanaged(usize),
    hook: u32,
    list: std.ArrayList(Wrapper) = .empty,

    const Wrapper = struct {
        /// The index in the exports of the module.
        exp: usize,
        type_index: u32,
        body: []const u8,
    };

    fn add(wrappers: *Wrappers, prefix: []const u8, name: []const u8, hooks: Hooks) Error!void {
        const arena = wrappers.arena;
        const exp = wrappers.exports.get(try std.mem.concat(arena, u8, &.{ prefix, name })) orelse return;
        const function = wrappers.module.exports.items[exp].var_.index;
        const func_type = functionType(wrappers.module, function) orelse return error.InvalidCoreModule;
        // `build_component.zig` reports functions with the wrong type.
        if (hooks.finish == .by_result and !std.mem.eql(ValType, func_type.results, &.{.i32})) return;

        var body: std.ArrayList(u8) = .empty;
        if (hooks.finish == .by_result) {
            try body.appendSlice(arena, &.{ 1, 1, i32_type }); // the result
        } else {
            try body.append(arena, 0);
        }
        if (hooks.start) |event| try wrappers.callHook(&body, event);
        for (0..func_type.params.len) |param| try instruction(arena, &body, local_get, @intCast(param));
        try instruction(arena, &body, call, function);
        switch (hooks.finish) {
            .none => {},
            .always => |event| try wrappers.callHook(&body, event),
            .by_result => {
                const result: u32 = @intCast(func_type.params.len);
                try instruction(arena, &body, local_set, result);
                try instruction(arena, &body, i32_const, @backingInt(Event.async_block));
                try instruction(arena, &body, i32_const, @backingInt(Event.async_finish));
                try instruction(arena, &body, local_get, result);
                try body.append(arena, select);
                try instruction(arena, &body, call, wrappers.hook);
                try instruction(arena, &body, local_get, result);
            },
        }
        try body.append(arena, end);

        try wrappers.list.append(arena, .{
            .exp = exp,
            .type_index = wrappers.module.funcs.items[function].decl.type_var.index,
            .body = body.items,
        });
    }

    fn callHook(wrappers: *const Wrappers, body: *std.ArrayList(u8), event: Event) Allocator.Error!void {
        // Small enough to be the same as a signed number.
        comptime for (std.enums.values(Event)) |value| std.debug.assert(@backingInt(value) < 64);
        try instruction(wrappers.arena, body, i32_const, @backingInt(event));
        try instruction(wrappers.arena, body, call, wrappers.hook);
    }

    fn apply(wrappers: *const Wrappers, core_bytes: []const u8) Error![]u8 {
        const arena = wrappers.arena;
        const first: u32 = @intCast(wrappers.module.funcs.items.len);

        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(arena, core_bytes.len + 64 * wrappers.list.items.len);
        try out.appendSlice(arena, core_bytes[0..8]);
        var r: Reader = .{ .bytes = core_bytes, .pos = 8 };
        while (r.pos < core_bytes.len) {
            const start = r.pos;
            const id = (try r.take(1))[0];
            var section: Reader = .{ .bytes = try r.take(try r.takeU32()) };
            var body: std.ArrayList(u8) = .empty;
            switch (id) {
                function_section => {
                    const count = try section.takeU32();
                    try appendU32(arena, &body, count + @as(u32, @intCast(wrappers.list.items.len)));
                    try body.appendSlice(arena, section.rest());
                    for (wrappers.list.items) |wrapper| try appendU32(arena, &body, wrapper.type_index);
                },
                export_section => {
                    const count = try section.takeU32();
                    try appendU32(arena, &body, count);
                    for (0..count) |exp| {
                        const name_start = section.pos;
                        _ = try section.take(try section.takeU32());
                        _ = try section.take(1);
                        try body.appendSlice(arena, section.bytes[name_start..section.pos]);
                        const index = try section.takeU32();
                        for (wrappers.list.items, first..) |wrapper, function| {
                            if (wrapper.exp == exp) break try appendU32(arena, &body, @intCast(function));
                        } else try appendU32(arena, &body, index);
                    }
                },
                code_section => {
                    // The positions of functions in debug information are relative to the start of this section. They
                    // only stay correct if the number of functions does not need another byte. If there is debug
                    // information, our own linker has used enough bytes for the wrappers.
                    const count = try section.takeU32();
                    const count_len = section.pos;
                    try appendPaddedU32(arena, &body, count + @as(u32, @intCast(wrappers.list.items.len)), count_len);
                    try body.appendSlice(arena, section.rest());
                    for (wrappers.list.items) |wrapper| {
                        try appendU32(arena, &body, @intCast(wrapper.body.len));
                        try body.appendSlice(arena, wrapper.body);
                    }
                },
                custom_section => if (!try wrappers.addNames(&body, &section, first)) {
                    try out.appendSlice(arena, core_bytes[start..r.pos]);
                    continue;
                },
                else => {
                    try out.appendSlice(arena, core_bytes[start..r.pos]);
                    continue;
                },
            }
            try out.append(arena, id);
            try appendU32(arena, &out, @intCast(body.items.len));
            try out.appendSlice(arena, body.items);
        }
        return out.items;
    }

    /// Adds the wrappers to the names of the functions. Returns false if the section does not have these names.
    fn addNames(wrappers: *const Wrappers, body: *std.ArrayList(u8), section: *Reader, first: u32) Error!bool {
        const arena = wrappers.arena;
        if (!std.mem.eql(u8, try section.take(try section.takeU32()), "name")) return false;
        var has_names = false;
        try body.appendSlice(arena, section.bytes[0..section.pos]);
        while (section.pos < section.bytes.len) {
            const start = section.pos;
            const id = (try section.take(1))[0];
            var names: Reader = .{ .bytes = try section.take(try section.takeU32()) };
            if (id != function_names) {
                try body.appendSlice(arena, section.bytes[start..section.pos]);
                continue;
            }
            has_names = true;
            var new: std.ArrayList(u8) = .empty;
            try appendU32(arena, &new, try names.takeU32() + @as(u32, @intCast(wrappers.list.items.len)));
            try new.appendSlice(arena, names.rest());
            for (wrappers.list.items, first..) |wrapper, function| {
                const name = try std.mem.concat(arena, u8, &.{ "hook-", wrappers.module.exports.items[wrapper.exp].name });
                try appendU32(arena, &new, @intCast(function));
                try appendU32(arena, &new, @intCast(name.len));
                try new.appendSlice(arena, name);
            }
            try body.append(arena, id);
            try appendU32(arena, body, @intCast(new.items.len));
            try body.appendSlice(arena, new.items);
        }
        return has_names;
    }
};

const custom_section = 0;
const function_section = 3;
const export_section = 7;
const code_section = 10;
/// In the section `name`.
const function_names = 1;

const i32_type = 0x7f;
const end = 0x0b;
const call = 0x10;
const select = 0x1b;
const local_get = 0x20;
const local_set = 0x21;
const i32_const = 0x41;

fn instruction(arena: Allocator, body: *std.ArrayList(u8), opcode: u8, immediate: u32) Allocator.Error!void {
    try body.append(arena, opcode);
    try appendU32(arena, body, immediate);
}

fn appendU32(arena: Allocator, out: *std.ArrayList(u8), value: u32) Allocator.Error!void {
    return appendPaddedU32(arena, out, value, 1);
}

fn appendPaddedU32(arena: Allocator, out: *std.ArrayList(u8), value: u32, min_len: usize) Allocator.Error!void {
    var rest = value;
    var len: usize = 1;
    while (rest >= 0x80 or len < min_len) : (len += 1) {
        try out.append(arena, @as(u8, @truncate(rest)) | 0x80);
        rest >>= 7;
    }
    try out.append(arena, @intCast(rest));
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, len: usize) Error![]const u8 {
        if (len > r.bytes.len - r.pos) return error.InvalidCoreModule;
        defer r.pos += len;
        return r.bytes[r.pos..][0..len];
    }

    fn takeU32(r: *Reader) Error!u32 {
        const result = leb128.readU32Leb128(r.bytes[r.pos..]) catch return error.InvalidCoreModule;
        r.pos += result.bytes_read;
        return result.value;
    }

    fn rest(r: *const Reader) []const u8 {
        return r.bytes[r.pos..];
    }
};

const testing = std.testing;
const build_component = @import("build_component.zig");
const core_imports = @import("adapter/core_imports.zig");

const test_wit =
    \\package t:t;
    \\world w {
    \\  export plain: func(x: u32) -> u32;
    \\  export text: func() -> string;
    \\  export wait: async func(x: u32);
    \\  export block: async func();
    \\  export things: interface { resource thing; }
    \\}
;

fn testFunctions(comptime hook: ?build_component.ExportTestFunc) []const build_component.ExportTestFunc {
    const functions: []const build_component.ExportTestFunc = &.{
        .{ .name = "plain", .params = &.{.i32}, .results = &.{.i32} },
        .{ .name = "text", .params = &.{}, .results = &.{.i32} },
        .{ .name = "cabi_post_text", .params = &.{.i32}, .results = &.{} },
        .{ .name = "[async-lift]wait", .params = &.{.i32}, .results = &.{.i32} },
        .{ .name = "[callback][async-lift]wait", .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} },
        .{ .name = "[async-lift-stackful]block", .params = &.{}, .results = &.{} },
        .{ .name = "things#[dtor]thing", .params = &.{.i32}, .results = &.{} },
        .{ .name = "cabi_realloc", .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} },
        .{ .name = "_initialize", .params = &.{}, .results = &.{} },
        .{ .name = "other", .params = &.{}, .results = &.{} },
    };
    return if (hook) |function| functions ++ .{function} else functions;
}

fn testCore(comptime hook: ?build_component.ExportTestFunc) ![]u8 {
    return build_component.buildExportTestCoreWithOptions(testing.allocator, test_wit, "w", &.{}, testFunctions(hook), .{ .export_memory = true });
}

test "a module without the hook does not change" {
    const core_bytes = try testCore(null);
    defer testing.allocator.free(core_bytes);
    var core = try core_imports.extract(testing.allocator, core_bytes);
    defer core.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try wrapExports(arena.allocator(), core_bytes, &core.module, .{
        .functions = &.{ "plain", "text", "wait", "block" },
        .destructors = &.{"things#[dtor]thing"},
    });
    try testing.expectEqual(core_bytes.ptr, result.ptr);
    try testing.expectEqual(core_bytes.len, result.len);
}

test "wrappers call the hook at the start and at the end" {
    const core_bytes = try testCore(.{ .name = hook_name, .params = &.{.i32}, .results = &.{} });
    defer testing.allocator.free(core_bytes);
    const component = try build_component.buildComponent(testing.allocator, core_bytes);
    defer testing.allocator.free(component);

    // The core module is the first one in the component.
    const start = 8 + std.mem.indexOf(u8, component[8..], "\x00asm\x01\x00\x00\x00").?;
    var r: Reader = .{ .bytes = component, .pos = 8 };
    const core_module_bytes = while (true) {
        _ = try r.take(1);
        const section = try r.take(try r.takeU32());
        if (r.pos > start) break section;
    };
    var core = try core_imports.extract(testing.allocator, core_module_bytes);
    defer core.deinit();
    const module = &core.module;

    const hook = 10;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "plain", &.{ i32_const, 0, call, hook, local_get, 0, call, 0, i32_const, 1, call, hook, end } },
        // The task ends after the post-return function.
        .{ "text", &.{ i32_const, 0, call, hook, call, 1, end } },
        .{ "cabi_post_text", &.{ local_get, 0, call, 2, i32_const, 1, call, hook, end } },
        .{ "[async-lift]wait", &.{
            i32_const, 2,   call,      hook, local_get, 0, call,   3,    local_set, 1,
            i32_const, 4,   i32_const, 5,    local_get, 1, select, call, hook,      local_get,
            1,         end,
        } },
        .{ "[callback][async-lift]wait", &.{
            i32_const, 3, call,      hook, local_get, 0, local_get, 1,    local_get, 2,         call, 4,   local_set, 3,
            i32_const, 4, i32_const, 5,    local_get, 3, select,    call, hook,      local_get, 3,    end,
        } },
        .{ "[async-lift-stackful]block", &.{ i32_const, 2, call, hook, call, 5, i32_const, 5, call, hook, end } },
        .{ "things#[dtor]thing", &.{ i32_const, 8, call, hook, local_get, 0, call, 6, i32_const, 9, call, hook, end } },
        .{ "cabi_realloc", &.{
            i32_const, 12, call,      hook, local_get, 0,    local_get, 1, local_get, 2, local_get, 3,
            call,      7,  i32_const, 13,   call,      hook, end,
        } },
        .{ "_initialize", &.{ i32_const, 6, call, hook, call, 8, i32_const, 7, call, hook, end } },
    }) |case| {
        const name, const expected = case;
        const index = for (module.exports.items) |exp| {
            if (std.mem.eql(u8, exp.name, name)) break exp.var_.index;
        } else return error.TestUnexpectedResult;
        try testing.expect(index > hook);
        try testing.expectEqualSlices(u8, expected, module.funcs.items[index].code_bytes);
    }

    // The host can't call this.
    for (module.exports.items) |exp| {
        if (std.mem.eql(u8, exp.name, "other")) try testing.expectEqual(@as(u32, 9), exp.var_.index);
    }
    try testing.expectEqual(@as(usize, 11 + 9), module.funcs.items.len);
}

test "a hook with a wrong type is an error" {
    const core_bytes = try testCore(.{ .name = hook_name, .params = &.{}, .results = &.{} });
    defer testing.allocator.free(core_bytes);
    var diagnostic: []const u8 = "";
    defer testing.allocator.free(diagnostic);
    try testing.expectError(error.InvalidWorldExport, build_component.buildComponentWithOptions(
        testing.allocator,
        core_bytes,
        .{ .diagnostic = &diagnostic },
    ));
    try testing.expectEqualStrings(
        "core export '__wasm_task_hook' has the wrong signature: expected one i32 parameter and no result",
        diagnostic,
    );
}

test "wrappers have names, and the number of functions keeps its length" {
    // A module with one function, `(func (export "f"))`, and the hook, and with their names. The number of functions
    // in the code section has two bytes.
    const core_bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x08\x02\x60\x00\x00\x60\x01\x7f\x00" ++
        "\x03\x03\x02\x00\x01" ++
        "\x07\x18\x02\x01f\x00\x00\x10__wasm_task_hook\x00\x01" ++
        "\x0a\x08\x82\x00\x02\x00\x0b\x02\x00\x0b" ++
        "\x00\x12\x04name\x01\x08\x02\x00\x01a\x01\x02bc\x07\x01\x00";
    var core = try core_imports.extract(testing.allocator, core_bytes);
    defer core.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try arena.allocator().dupe(u8, core_bytes);
    const result = try wrapExports(arena.allocator(), bytes, &core.module, .{ .functions = &.{"f"}, .destructors = &.{} });
    try testing.expectEqualStrings("\x00asm\x01\x00\x00\x00" ++
        "\x01\x08\x02\x60\x00\x00\x60\x01\x7f\x00" ++
        "\x03\x04\x03\x00\x01\x00" ++
        "\x07\x18\x02\x01f\x00\x02\x10__wasm_task_hook\x00\x01" ++
        "\x0a\x15\x83\x00\x02\x00\x0b\x02\x00\x0b\x0c\x00\x41\x00\x10\x01\x10\x00\x41\x01\x10\x01\x0b" ++
        "\x00\x1a\x04name\x01\x10\x03\x00\x01a\x01\x02bc\x02\x06hook-f\x07\x01\x00", result);
}
