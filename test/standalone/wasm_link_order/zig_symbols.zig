//! Symbols that Zig code and C code share. Without LLVM, the linker gets the Zig code itself instead
//! of an object, and must give the same result.

const std = @import("std");
const Linker = @import("build.zig").Linker;

const Backend = enum {
    own,
    llvm,

    fn flag(backend: Backend) []const u8 {
        return switch (backend) {
            .own => "-fno-llvm",
            .llvm => "-fllvm",
        };
    }
};

const Context = struct {
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    run_step: *std.Build.Step,
    link_step: *std.Build.Step,

    fn link(
        context: Context,
        name: []const u8,
        backend: Backend,
        linker: Linker,
        zig_source: []const u8,
        inputs: []const std.Build.LazyPath,
    ) *std.Build.Step.Run {
        const b = context.b;
        const command = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target",      "wasm32-freestanding",
            "-fno-entry",    "-rdynamic", backend.flag(), linker.flag(),
        });
        command.addArg(b.fmt("-O{t}", .{context.optimize}));
        command.setName(b.fmt("{s} ({t} backend, {t} linker)", .{ name, backend, linker }));
        command.addFileArg(b.addWriteFiles().add("main.zig", zig_source));
        for (inputs) |input| command.addFileArg(input);
        return command;
    }

    fn expectResult(context: Context, command: *std.Build.Step.Run, result: []const u8) void {
        const run = context.b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
        run.setName(context.b.fmt("run: {s}", .{command.step.name}));
        run.addFileArg(command.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"));
        run.expectStdOutEqual(context.b.fmt("{s}\n", .{result}));
        run.expectStdErrMatch("warning: using `--invoke`");
        context.run_step.dependOn(&run.step);
    }

    fn compile(context: Context, name: []const u8, source: []const u8) std.Build.LazyPath {
        const b = context.b;
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-c" });
        command.addArg(if (context.optimize == .debug) "-O0" else "-O2");
        command.addFileArg(b.addWriteFiles().add(b.fmt("{s}.c", .{name}), source));
        command.addArg("-o");
        return command.addOutputFileArg(b.fmt("{s}.o", .{name}));
    }
};

pub fn add(b: *std.Build, optimize: std.builtin.OptimizeMode, run_step: *std.Build.Step, link_step: *std.Build.Step) void {
    const context: Context = .{ .b = b, .optimize = optimize, .run_step = run_step, .link_step = link_step };
    const both = [_]struct { Backend, Linker }{ .{ .own, .own }, .{ .llvm, .lld } };
    const all = both ++ .{.{ .llvm, .own }};

    // The tens digit tells who defines the function, and the last one who defines the variable. The
    // digits before them are what C code sees.
    const definitions = [_]struct { zig: []const u8, c: []const u8, winner: ?[]const u8 }{
        .{ .zig = "weak", .c = "__attribute__((weak))", .winner = "2" },
        .{ .zig = "weak", .c = "", .winner = "2" },
        .{ .zig = "strong", .c = "__attribute__((weak))", .winner = "1" },
        .{ .zig = "strong", .c = "", .winner = null },
    };
    for (definitions) |definition| for ([_]bool{ false, true }) |has_c_user| {
        const zig_source = b.fmt(
            \\fn f() callconv(.c) c_int {{
            \\    return 1;
            \\}}
            \\var v: c_int = 1;
            \\comptime {{
            \\    @export(&f, .{{ .name = "f", .linkage = .{s} }});
            \\    @export(&v, .{{ .name = "v", .linkage = .{s} }});
            \\}}
            \\const c = struct {{
            \\    extern fn f() c_int;
            \\    extern var v: c_int;
            \\    extern fn user() c_int;
            \\}};
            \\export fn run() c_int {{
            \\    const result = c.f() * 10 + c.v;
            \\    return if ({}) c.user() * 100 + result else result;
            \\}}
            \\
        , .{ definition.zig, definition.zig, has_c_user });
        const definer = context.compile("definer", b.fmt(
            \\{s} int f(void) {{ return 2; }}
            \\{s} int v = 2;
        , .{ definition.c, definition.c }));
        const user = context.compile("user",
            \\int f(void);
            \\extern int v;
            \\int user(void) { return f() * 10 + v; }
        );
        for (both) |backend_and_linker| {
            const backend, const linker = backend_and_linker;
            const command = context.link(b.fmt("{s} in Zig, {s} in C, {s} C user", .{
                definition.zig,
                if (definition.c.len == 0) "strong" else "weak",
                if (has_c_user) "with a" else "without a",
            }), backend, linker, zig_source, if (has_c_user) &.{ definer, user } else &.{definer});
            if (definition.winner) |winner| {
                const digits = b.fmt("{s}{s}", .{ winner, winner });
                context.expectResult(command, if (has_c_user) b.fmt("{s}{s}", .{ digits, digits }) else digits);
            } else {
                command.expectExitCode(1);
                for ([_][]const u8{ "f", "v" }) |name| command.expectStdErrMatch(b.fmt("{s}: {s}\n", .{
                    if (linker == .own) "symbol collision" else "duplicate symbol", name,
                }));
                link_step.dependOn(&command.step);
            }
        }
    };

    for (std.enums.values(Backend)) |backend| {
        // LLD makes an invalid module.
        context.expectResult(context.link("a variable that has the name of another export", backend, .own,
            \\export var memory: c_int = 7;
            \\export fn run() c_int {
            \\    return @as(*volatile c_int, &memory).*;
            \\}
        , &.{}), "7");
    }

    const weak_extern =
        \\const Function = fn () callconv(.c) c_int;
        \\const maybe_f = @extern(?*const Function, .{ .name = "maybe_f", .linkage = .weak });
        \\const maybe_v = @extern(?*c_int, .{ .name = "maybe_v", .linkage = .weak });
        \\fn ten() callconv(.c) c_int {
        \\    return 10;
        \\}
        \\var functions = [_]?*const Function{ maybe_f, &ten };
        \\var variables = [_]?*c_int{maybe_v};
        \\export fn run() c_int {
        \\    var result: c_int = 0;
        \\    const functions_ptr: *volatile [2]?*const Function = &functions;
        \\    const variables_ptr: *volatile [1]?*c_int = &variables;
        \\    for (0..2) |i| if (functions_ptr[i]) |function| {
        \\        result += function();
        \\    };
        \\    if (variables_ptr[0]) |variable| result += variable.*;
        \\    var address: usize = @intFromPtr(maybe_f);
        \\    const address_ptr: *volatile usize = &address;
        \\    if (address_ptr.* != 0) result += 400;
        \\    if ((maybe_f == null) != (functions_ptr[0] == null)) result += 1000;
        \\    if ((maybe_v == null) != (variables_ptr[0] == null)) result += 2000;
        \\    return result;
        \\}
        \\export fn call() c_int {
        \\    return maybe_f.?();
        \\}
    ;
    const maybe = context.compile("maybe",
        \\int maybe_f(void) { return 1; }
        \\int maybe_v = 2;
    );
    const maybe_library = library: {
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        const library = command.addOutputFileArg("libmaybe.a");
        command.addFileArg(maybe);
        break :library library;
    };
    // On Preview 3, the linker exports the function table if there is one.
    const no_table = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-exe", "-target", "wasm32-wasip3", "-mexec-model=reactor", "-fno-entry", "-rdynamic", "-OReleaseSmall", "-fllvm", "-fno-lld",
    });
    no_table.setName("no indirect call, no table");
    no_table.addFileArg(b.addWriteFiles().add("no_table.zig", "export fn run() i32 {\n    return 42;\n}\n"));
    const check_no_table = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    check_no_table.addFileArg(b.path("check_strings.zig"));
    check_no_table.addArg("--");
    check_no_table.addFileArg(no_table.addPrefixedOutputFileArg("-femit-bin=", "no_table.wasm"));
    check_no_table.addArg("!__indirect_function_table");
    link_step.dependOn(&check_no_table.step);

    const shared_weak_extern =
        \\const hook = @extern(?*const fn () callconv(.c) c_int, .{ .name = "hook", .linkage = .weak });
        \\extern fn user() c_int;
        \\export fn run() c_int {
        \\    return user() + hook.?();
        \\}
    ;
    const shared_user = context.compile("shared_user",
        \\int hook(void);
        \\int user(void) { return hook(); }
    );
    const shared_definer = context.compile("shared_definer",
        \\__attribute__((visibility("default"))) int hook(void) { return 37; }
    );
    const shared_library = library: {
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        const library = command.addOutputFileArg("libshared.a");
        command.addFileArg(shared_user);
        command.addFileArg(shared_definer);
        break :library library;
    };
    const host = host: {
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-target", "wasm32-freestanding", "-fno-entry", "--export=hook" });
        command.addFileArg(shared_definer);
        break :host command.addPrefixedOutputFileArg("-femit-bin=", "host.wasm");
    };
    for (both) |backend_and_linker| {
        const backend, const linker = backend_and_linker;
        const undefined_extern = context.link("undefined weak extern", backend, linker, weak_extern, &.{});
        const call = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "call" });
        call.addFileArg(undefined_extern.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"));
        call.expectExitCode(if (b.graph.host.result.os.tag == .windows) 3 else 134);
        call.expectStdErrMatch("wasm `unreachable` instruction executed");
        run_step.dependOn(&call.step);

        context.expectResult(context.link("no definition of a weak extern", backend, linker, weak_extern, &.{}), "10");
        context.expectResult(context.link("weak extern and an object", backend, linker, weak_extern, &.{maybe}), "413");
        // Like a weak reference in C, it does not link a member.
        context.expectResult(context.link("weak extern and a library", backend, linker, weak_extern, &.{maybe_library}), "10");

        // No function is in the table, but the code has an indirect call. The code for safety checks
        // needs other functions.
        const only_null_source =
            \\const Function = fn () callconv(.c) c_int;
            \\var functions = [_]?*const Function{@extern(?*const Function, .{ .name = "maybe_f", .linkage = .weak })};
            \\export fn run() c_int {
            \\    const functions_ptr: *volatile [1]?*const Function = &functions;
            \\    return if (functions_ptr[0]) |function| function() else 42;
            \\}
        ;
        const only_null = context.link("only a null function", backend, linker, only_null_source, &.{});
        only_null.addArgs(&.{ "-fno-compiler-rt", "-OReleaseSmall" });
        context.expectResult(only_null, "42");

        const only_null_object = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", "-OReleaseSmall", backend.flag(),
        });
        only_null_object.addFileArg(b.addWriteFiles().add("only_null.zig", only_null_source));
        const relink = context.link("an object with only a null function", backend, linker, "", &.{
            only_null_object.addPrefixedOutputFileArg("-femit-bin=", "only_null.o"),
        });
        relink.addArgs(&.{ "-fno-compiler-rt", "-OReleaseSmall", "--export-table" });
        context.expectResult(relink, "42");

        // The definition is only known after the references in Zig and C.
        const shared_extern = context.link("weak extern and a strong reference in C", backend, linker, shared_weak_extern, &.{shared_library});
        context.expectResult(shared_extern, "74");

        // The host provides the function instead.
        const imported_extern = context.link("weak extern and an imported function", backend, linker, shared_weak_extern, &.{shared_user});
        imported_extern.addArg("--import-symbols");
        const run_imported = b.addSystemCommand(&.{ "wasmtime", "run" });
        run_imported.addPrefixedFileArg("--preload=env=", host);
        run_imported.addArgs(&.{ "--invoke", "run" });
        run_imported.addFileArg(imported_extern.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"));
        run_imported.expectStdOutEqual("74\n");
        run_imported.expectStdErrMatch("warning: using `--invoke`");
        run_step.dependOn(&run_imported.step);

        context.expectResult(context.link("weak reference in C to a Zig function", backend, linker,
            \\export fn hook() c_int {
            \\    return 5;
            \\}
        , &.{context.compile("weak_address",
            \\__attribute__((weak)) int hook(void);
            \\static int (*volatile pointer)(void) = hook;
            \\__attribute__((export_name("run"))) int run(void) { return pointer ? pointer() : 1000; }
        )}), "5");
    }

    const kinds = [_]struct { zig: []const u8, c: []const u8 }{
        .{ .zig = "export fn f() void {}", .c = "int f = 1;" },
        .{ .zig = "export fn f() void {}", .c = "extern int f; int *user(void) { return &f; }" },
        .{ .zig = "export var f: c_int = 1;", .c = "int f(void); int user(void) { return f(); }" },
        .{ .zig = "extern fn f() void; export fn user() void { f(); }", .c = "int f = 1;" },
        .{ .zig = "extern var f: c_int; export fn user() c_int { return f; }", .c = "int f(void) { return 1; }" },
    };
    for (kinds, 0..) |kind, i| {
        const object = context.compile(b.fmt("kind{d}", .{i}), kind.c);
        for (all) |backend_and_linker| {
            const backend, const linker = backend_and_linker;
            const command = context.link(b.fmt("function and variable with one name, {d}", .{i}), backend, linker, kind.zig, &.{object});
            command.expectExitCode(1);
            command.expectStdErrMatch("symbol type mismatch: f\n");
            link_step.dependOn(&command.step);
        }
    }

    // A weak and a strong reference are a strong one, whichever is first.
    for ([_][]const u8{ "weak_f.?() + f() + weak_v.?.* + v", "f() + weak_f.?() + v + weak_v.?.*" }) |uses| {
        for (all) |backend_and_linker| {
            const backend, const linker = backend_and_linker;
            const object = b.addSystemCommand(&.{ b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", backend.flag() });
            object.addFileArg(b.addWriteFiles().add("references.zig", b.fmt(
                \\extern fn f() c_int;
                \\extern var v: c_int;
                \\const weak_f = @extern(?*const fn () callconv(.c) c_int, .{{ .name = "f", .linkage = .weak }});
                \\const weak_v = @extern(?*c_int, .{{ .name = "v", .linkage = .weak }});
                \\export fn run() c_int {{
                \\    return {s};
                \\}}
            , .{uses})));
            const output = object.addPrefixedOutputFileArg("-femit-bin=", "references.o");

            const missing_variable = context.link("a strong reference to a variable", backend, linker, "", &.{output});
            missing_variable.expectExitCode(1);
            missing_variable.expectStdErrMatch(if (linker == .own) "undefined data: v" else "undefined symbol: v");
            link_step.dependOn(&missing_variable.step);

            // An `extern fn` of Zig code is an import if nothing defines it.
            const missing_function = context.link("a strong reference to a function", backend, linker, "export var v: c_int = 0;", &.{output});
            const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
            run.addFileArg(missing_function.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"));
            run.expectExitCode(1);
            run.expectStdErrMatch("unknown import: `env::f`");
            run_step.dependOn(&run.step);
        }
    }

    const exported_global = context.compile("exported_global",
        \\asm(".globl exported_global\n.globaltype exported_global, i32\nexported_global:\n");
        \\int get(void) {
        \\    int value;
        \\    asm("global.get exported_global\nlocal.set %0" : "=r"(value));
        \\    return value;
        \\}
    );
    for ([_]Linker{ .own, .lld }) |linker| {
        const command = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target", "wasm32-freestanding", "-fno-entry", "-fstrip", "--export=get", "--export=exported_global", linker.flag(),
        });
        command.setName(b.fmt("export a global that its object uses ({t})", .{linker}));
        command.addFileArg(exported_global);
        const check = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
        check.addFileArg(b.path("check_strings.zig"));
        check.addArg("--");
        check.addFileArg(command.addPrefixedOutputFileArg("-femit-bin=", "exported_global.wasm"));
        check.addArg("exported_global");
        link_step.dependOn(&check.step);
    }

    // A component can't have an import twice.
    const same_import = context.compile("same_import",
        \\#define IMPORT __attribute__((import_module("wasi:clocks/monotonic-clock@0.2.6"), import_name("now")))
        \\IMPORT unsigned long long first(void);
        \\IMPORT unsigned long long second(void);
        \\unsigned long long user(void) {
        \\    unsigned long long start = first();
        \\    return second() - start;
        \\}
    );
    for (all) |backend_and_linker| {
        const backend, const linker = backend_and_linker;
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-target", "wasm32-wasip2", backend.flag(), linker.flag() });
        command.setName(b.fmt("symbols for the same import ({t} backend, {t} linker)", .{ backend, linker }));
        command.addFileArg(b.addWriteFiles().add("same_import.zig",
            \\extern "wasi:clocks/monotonic-clock@0.2.6" fn now() u64;
            \\extern fn user() u64;
            \\pub fn main() u8 {
            \\    const start = now();
            \\    return if (user() < 1 << 40 and now() >= start) 0 else 1;
            \\}
        ));
        command.addFileArg(same_import);
        const run = b.addSystemCommand(&.{ "wasmtime", "run" });
        run.addFileArg(command.addPrefixedOutputFileArg("-femit-bin=", "same_import.wasm"));
        run.expectExitCode(0);
        run_step.dependOn(&run.step);
    }
}
