//! Which members of static libraries are linked. Every program exports `run`, which returns a number.

const std = @import("std");
const Linker = @import("build.zig").Linker;

const Case = struct {
    name: []const u8,
    /// Names of `sources` in the order of the command line. Those in brackets become the members of
    /// a static library, and those in braces are merged into one object.
    inputs: []const []const u8,
    archive_options: []const []const u8 = &.{"rcs"},
    link_options: []const []const u8 = &.{},
    linkers: []const Linker = &.{ .own, .lld },
    expect: union(enum) {
        result: []const u8,
        /// The message of wazig's own linker.
        failure: []const u8,
    },
    /// Strings that the module has, or lacks if they start with an exclamation mark.
    strings: []const []const u8 = &.{},
};

const cases = [_]Case{
    .{
        .name = "a member that nothing needs does not replace a weak function",
        .inputs = &.{ "weak_hook", "[needed strong_hook]" },
        .expect = .{ .result = "12" },
        .strings = &.{"!in strong_hook"},
    },
    .{
        .name = "two libraries define the same symbol in members that nothing needs",
        .inputs = &.{ "weak_hook", "[needed strong_hook]", "[strong_hook]" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "a weak reference does not link a member",
        .inputs = &.{ "weak_reference", "[strong_hook]" },
        .expect = .{ .result = "1000" },
    },
    .{
        .name = "--export links a member",
        .inputs = &.{ "weak_reference", "[strong_hook]" },
        .link_options = &.{"--export=hook"},
        .expect = .{ .result = "7" },
    },
    .{
        .name = "a weak definition comes before a library",
        .inputs = &.{ "needs_hook", "weak_hook_only", "[strong_hook]" },
        .expect = .{ .result = "3" },
    },
    .{
        .name = "a library comes before a weak definition",
        .inputs = &.{ "needs_hook", "[strong_hook]", "weak_hook_only" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "a library comes before another strong definition",
        .inputs = &.{ "needs_hook", "[strong_hook]", "other_hook" },
        .linkers = &.{.own},
        .expect = .{ .failure = "symbol collision: hook" },
    },
    .{
        .name = "a member that nothing needs has another signature and SIMD",
        .inputs = &.{ "needs_hook", "[strong_hook simd wrong_signature]" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "a member needs one of an earlier library",
        .inputs = &.{ "[strong_hook needed]", "needs_wrapper", "[wrapper]" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "an export_name does not link a member",
        .inputs = &.{ "needs_hook", "[strong_hook exported]" },
        .expect = .{ .result = "7" },
        .strings = &.{"!the_export_name"},
    },
    .{
        .name = "--force_undefined links a member",
        .inputs = &.{ "needs_hook", "[strong_hook exported]" },
        .link_options = &.{ "--force_undefined", "exported" },
        .expect = .{ .result = "7" },
        .strings = &.{"the_export_name"},
    },
    .{
        .name = "used functions and data",
        .inputs = &.{ "needs_hook", "[strong_hook used unused]" },
        .expect = .{ .result = "7" },
        .strings = &.{ "!in used", "!in unused" },
    },
    .{
        .name = "used functions and data of a member that is needed",
        .inputs = &.{ "needs_hook", "[strong_hook used unused]" },
        .link_options = &.{ "--force_undefined", "in_used", "--force_undefined", "in_unused" },
        .expect = .{ .result = "7" },
        .strings = &.{ "in used", "!in unused" },
    },
    .{
        .name = "--no-gc-sections",
        .inputs = &.{ "needs_hook", "unused", "[strong_hook used]" },
        .link_options = &.{"--no-gc-sections"},
        .expect = .{ .result = "7" },
        .strings = &.{ "in unused", "!in used" },
    },
    .{
        .name = "-rdynamic with --no-gc-sections exports the strong definition",
        .inputs = &.{ "strong_run", "weak_run" },
        .link_options = &.{ "-rdynamic", "--no-gc-sections" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "-rdynamic with variables that have the names of other exports",
        .inputs = &.{"variables_like_exports"},
        .link_options = &.{"-rdynamic"},
        .linkers = &.{.own}, // LLD makes an invalid module.
        .expect = .{ .result = "7" },
    },
    .{
        .name = "--export of a variable that has the name of another export",
        .inputs = &.{"variables_like_exports"},
        .link_options = &.{"--export=memory"},
        .linkers = &.{.own},
        .expect = .{ .failure = "export name 'memory' is used by a global and by the memory" },
    },
    .{
        .name = "a merged object does not need what its unused functions need",
        .inputs = &.{"{needs_hook strong_hook needs_missing}"},
        .expect = .{ .result = "7" },
    },
    .{
        .name = "the memory limit of an object does not count",
        .inputs = &.{ "[needed strong_hook:limited]", "needs_hook" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "constructors of a member that nothing needs",
        .inputs = &.{ "trace", "[constructor_2 constructor_3]" },
        .expect = .{ .result = "1" },
    },
    .{
        .name = "constructors of a library before the object that needs it",
        .inputs = &.{ "[constructor_2 constructor_3]", "trace_and_use" },
        .expect = .{ .result = "21" },
    },
    .{
        .name = "constructors of a library after the object that needs it",
        .inputs = &.{ "trace_and_use", "[constructor_2 constructor_3]" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "no symbol table",
        .inputs = &.{ "weak_hook", "[needed strong_hook]" },
        .archive_options = &.{"rcS"},
        .expect = .{ .result = "12" },
    },
    .{
        .name = "BSD archive",
        .inputs = &.{ "weak_hook", "[needed strong_hook]" },
        .archive_options = &.{ "--format=bsd", "rcs" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "Darwin archive",
        .inputs = &.{ "weak_hook", "[needed strong_hook]" },
        .archive_options = &.{ "--format=darwin", "rcs" },
        // LLD crashes.
        .linkers = &.{.own},
        .expect = .{ .result = "12" },
    },
    .{
        .name = "a member that is not an object",
        .inputs = &.{ "weak_hook", "[needed module strong_hook]" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "empty archive",
        .inputs = &.{ "weak_hook", "[]", "[needed]" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "bitcode that nothing needs",
        .inputs = &.{ "weak_hook", "[needed strong_hook:lto]" },
        .expect = .{ .result = "12" },
    },
    .{
        .name = "bitcode that is needed",
        .inputs = &.{ "needs_hook", "[needed strong_hook:lto]" },
        .expect = .{ .result = "7" },
    },
    .{
        .name = "bitcode without a symbol table",
        .inputs = &.{ "needs_hook", "[strong_hook:lto]", "weak_hook_only" },
        .archive_options = &.{"rcS"},
        .expect = .{ .result = "7" },
    },
};

const sources = struct {
    pub const weak_hook =
        \\__attribute__((weak)) int hook(void) { return 2; }
        \\int needed(void);
        \\__attribute__((export_name("run"))) int run(void) { return needed() + hook(); }
    ;
    pub const weak_hook_only =
        \\__attribute__((weak)) int hook(void) { return 3; }
    ;
    pub const needed =
        \\int needed(void) { return 10; }
    ;
    pub const strong_hook =
        \\__attribute__((used)) static const char text[] = "in strong_hook";
        \\int hook(void) { return 7; }
    ;
    pub const other_hook =
        \\int hook(void) { return 8; }
    ;
    pub const strong_run =
        \\__attribute__((visibility("default"))) int run(void) { return 7; }
    ;
    pub const weak_run =
        \\__attribute__((visibility("default"), weak)) int run(void) { return 2; }
    ;
    pub const needs_missing =
        \\int missing(void);
        \\int calls_missing(void) { return missing(); }
    ;
    pub const weak_reference =
        \\__attribute__((weak)) int hook(void);
        \\__attribute__((export_name("run"))) int run(void) { return hook ? hook() : 1000; }
    ;
    pub const needs_hook =
        \\int hook(void);
        \\__attribute__((export_name("run"))) int run(void) { return hook(); }
    ;
    pub const divide =
        \\unsigned __int128 __udivti3(unsigned __int128 a, unsigned __int128 b) { return 70; }
    ;
    pub const hook_value =
        \\int value = 3;
        \\int hook(void) { return value; }
    ;
    pub const initialize =
        \\extern int value;
        \\void _initialize(void) { value = 7; }
    ;
    pub const wrong_signature =
        \\int hook(int);
        \\int calls_hook(void) { return hook(1); }
    ;
    pub const simd =
        \\#include <wasm_simd128.h>
        \\__attribute__((target("simd128"))) v128_t add(v128_t a, v128_t b) { return wasm_i32x4_add(a, b); }
    ;
    pub const needs_wrapper =
        \\int wrapper(void);
        \\__attribute__((export_name("run"))) int run(void) { return wrapper(); }
    ;
    pub const wrapper =
        \\int hook(void);
        \\int wrapper(void) { return hook(); }
    ;
    pub const call_wrapper =
        \\int wrapper(void);
        \\int call_wrapper(void) { return wrapper(); }
    ;
    pub const exported =
        \\__attribute__((export_name("the_export_name"))) int exported(void) { return 1; }
    ;
    pub const variables_like_exports =
        \\__attribute__((visibility("default"))) int memory[2] = {3, 4}, other;
        \\__attribute__((export_name("other"))) int function(void) { return other; }
        \\__attribute__((export_name("run"))) int run(void) { return memory[0] + memory[1]; }
    ;
    pub const used =
        \\void in_used(void) {}
        \\__attribute__((used)) const char *used_function(void) { return "in used"; }
    ;
    pub const unused =
        \\void in_unused(void) {}
        \\const char *unused_function(void) { return "in unused"; }
    ;
    pub const trace =
        \\volatile int trace;
        \\__attribute__((constructor)) static void init(void) { trace = trace * 10 + 1; }
        \\void __wasm_call_ctors(void);
        \\__attribute__((export_name("run"))) int run(void) { __wasm_call_ctors(); return trace; }
    ;
    pub const trace_and_use = "void use_2(void);\n" ++ trace ++
        \\
        \\__attribute__((export_name("use"))) void use(void) { use_2(); }
    ;
    pub const constructor_2 = constructor("2");
    pub const constructor_3 = constructor("3");

    fn constructor(comptime digit: []const u8) []const u8 {
        return "extern volatile int trace;\nvoid use_" ++ digit ++ "(void) {}\n" ++
            "__attribute__((constructor)) static void init(void) { trace = trace * 10 + " ++ digit ++ "; }\n";
    }
};

pub fn add(b: *std.Build, optimize: std.builtin.OptimizeMode, run_step: *std.Build.Step, link_step: *std.Build.Step) void {
    for (cases) |case| for (case.linkers) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe",                 "-target",     "wasm32-freestanding",
            "-fno-entry",    b.fmt("-O{t}", .{optimize}), linker.flag(),
        });
        link.setName(b.fmt("{s} ({t})", .{ case.name, linker }));
        link.addArgs(case.link_options);
        for (case.inputs) |input| {
            if (std.mem.cutPrefix(u8, input, "[")) |rest| {
                link.addFileArg(archive(b, optimize, case.archive_options, rest[0 .. rest.len - 1]));
            } else if (std.mem.cutPrefix(u8, input, "{")) |rest| {
                const merge = b.addSystemCommand(&.{
                    b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", "-fno-lld",
                });
                var it = std.mem.tokenizeScalar(u8, rest[0 .. rest.len - 1], ' ');
                while (it.next()) |object| merge.addFileArg(compile(b, optimize, object));
                link.addFileArg(merge.addPrefixedOutputFileArg("-femit-bin=", "merged.o"));
            } else {
                link.addFileArg(compile(b, optimize, input));
            }
        }
        const module = link.addPrefixedOutputFileArg("-femit-bin=", "program.wasm");
        switch (case.expect) {
            .failure => |message| {
                link.expectExitCode(1);
                link.expectStdErrMatch(message);
                link_step.dependOn(&link.step);
            },
            .result => |result| {
                const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
                run.setName(b.fmt("run: {s}", .{link.step.name}));
                run.addFileArg(module);
                run.expectStdOutEqual(b.fmt("{s}\n", .{result}));
                run.expectStdErrMatch("warning: using `--invoke`");
                run_step.dependOn(&run.step);
            },
        }
        if (case.strings.len != 0) {
            const check = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
            check.addFileArg(b.path("check_strings.zig"));
            check.addArg("--");
            check.addFileArg(module);
            check.addArgs(case.strings);
            check.setName(b.fmt("strings: {s}", .{link.step.name}));
            link_step.dependOn(&check.step);
        }
    };

    for ([_][2][]const u8{ .{ "-fno-llvm", "-fno-lld" }, .{ "-fllvm", "-fno-lld" }, .{ "-fllvm", "-flld" } }) |flags| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target", "wasm32-freestanding", "-fno-entry", "--export=run",
        });
        link.setName(b.fmt("Zig code that needs a library ({s} {s})", .{ flags[0], flags[1] }));
        link.addArg(b.fmt("-O{t}", .{optimize}));
        link.addArgs(&flags);
        link.addFileArg(b.path("needs_library.zig"));
        link.addFileArg(archive(b, optimize, &.{"rcs"}, "needed strong_hook call_wrapper"));
        const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
        run.setName(b.fmt("run: {s}", .{link.step.name}));
        run.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"));
        run.expectStdOutEqual("120\n");
        run.expectStdErrMatch("warning: using `--invoke`");
        run_step.dependOn(&run.step);
    }

    // The code of a relocatable output needs a compiler builtin, which the library defines.
    const relocatable = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", "-fno-llvm", "-fno-lld",
    });
    relocatable.addFileArg(b.addWriteFiles().add("divide.zig",
        \\var divisor: u128 = 1 << 70;
        \\export fn run() c_int {
        \\    const divisor_ptr: *volatile u128 = &divisor;
        \\    return @intCast((@as(u128, 7) << 70) / divisor_ptr.*);
        \\}
        \\
    ));
    relocatable.addFileArg(archive(b, optimize, &.{"rcs"}, "divide needed"));
    const divide = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-exe", "-target", "wasm32-freestanding", "-fno-lld", "-fno-entry", "-fno-compiler-rt", "--export=run",
    });
    divide.setName("a library in a relocatable output");
    divide.addFileArg(relocatable.addPrefixedOutputFileArg("-femit-bin=", "divide.o"));
    const run_divide = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
    run_divide.addFileArg(divide.addPrefixedOutputFileArg("-femit-bin=", "divide.wasm"));
    run_divide.expectStdOutEqual("70\n");
    run_divide.expectStdErrMatch("warning: using `--invoke`");
    run_step.dependOn(&run_divide.step);

    // Nothing refers to the functions of the library. The world has the name of the exec model.
    for (std.enums.values(Linker)) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,        "build-exe",  "-target",     "wasm32-wasip2",
            "-mexec-model=reactor", "-fno-entry", linker.flag(),
        });
        link.setName(b.fmt("a component from a library ({t})", .{linker}));
        link.addPrefixedFileArg("-fwit-path=", b.addWriteFiles().add("worlds.wit",
            \\package test:worlds;
            \\world command { export ping: func() -> s32; }
            \\world reactor { export hook: func() -> s32; }
            \\
        ));
        link.addFileArg(archive(b, optimize, &.{"rcs"}, "hook_value initialize"));
        const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "hook()" });
        run.setName(b.fmt("run: {s}", .{link.step.name}));
        run.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "component.wasm"));
        run.expectStdOutEqual("7\n");
        run_step.dependOn(&run.step);
    }

    const thin = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    thin.addFileArg(b.path("thin_archive.zig"));
    thin.addArg("--");
    thin.addArg(b.graph.zig_exe);
    thin.addFileArg(compile(b, optimize, "needs_hook"));
    thin.addFileArg(compile(b, optimize, "strong_hook"));
    thin.addFileArg(compile(b, optimize, "other_hook"));
    thin.expectStdOutEqual("7 8 7 8\n");
    run_step.dependOn(&thin.step);
}

fn archive(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    options: []const []const u8,
    members: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "ar" });
    command.addArgs(options);
    const output = command.addOutputFileArg("lib.a");
    var it = std.mem.tokenizeScalar(u8, members, ' ');
    while (it.next()) |member| command.addFileArg(compile(b, optimize, member));
    return output;
}

fn compile(b: *std.Build, optimize: std.builtin.OptimizeMode, input: []const u8) std.Build.LazyPath {
    if (std.mem.eql(u8, input, "module")) return b.addWriteFiles().add("module.wasm", "\x00asm\x01\x00\x00\x00");
    if (std.mem.cutSuffix(u8, input, ":limited")) |name| {
        const limit = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", "-fno-lld", "--max-memory=65536",
        });
        limit.addFileArg(compile(b, optimize, name));
        return limit.addPrefixedOutputFileArg("-femit-bin=", b.fmt("{s}.o", .{name}));
    }
    const lto = std.mem.endsWith(u8, input, ":lto");
    const name = if (lto) input[0 .. input.len - ":lto".len] else input;
    const source = inline for (@typeInfo(sources).@"struct".decl_names) |decl_name| {
        if (std.mem.eql(u8, decl_name, name)) break @as([]const u8, @field(sources, decl_name));
    } else std.debug.panic("no source '{s}'", .{name});
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-c" });
    command.addArg(switch (optimize) {
        .debug => "-O0",
        else => "-O2",
    });
    if (lto) command.addArg("-flto");
    command.addFileArg(b.addWriteFiles().add(b.fmt("{s}.c", .{name}), source));
    command.addArg("-o");
    return command.addOutputFileArg(b.fmt("{s}.o", .{name}));
}
