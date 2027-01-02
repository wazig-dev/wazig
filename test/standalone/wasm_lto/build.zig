//! Links LLVM bitcode with wazig's own WebAssembly linker and with `wasm-ld`, which must agree.

const std = @import("std");

const Linker = enum { wazig, lld };

const Kind = enum { native, full, thin };

const Definition = struct { kind: Kind, weak: bool, value: u8 };

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const run_step = b.step("run", "Run the programs of both WebAssembly linkers");
    const link_step = b.step("link", "Link the programs");
    b.default_step = link_step;
    run_step.dependOn(link_step);
    const t: Test = .{
        .b = b,
        .level = switch (optimize) {
            .debug => "-O0",
            .safe, .fast => "-O2",
            .small => "-Os",
        },
        .link_step = link_step,
        .run_step = run_step,
    };

    for ([_]Kind{ .full, .thin }) |kind| {
        // A strong definition wins, and otherwise the first one.
        for ([_][2]Definition{
            .{ .{ .kind = kind, .weak = true, .value = 1 }, .{ .kind = .native, .weak = false, .value = 2 } },
            .{ .{ .kind = .native, .weak = true, .value = 1 }, .{ .kind = kind, .weak = false, .value = 2 } },
            .{ .{ .kind = kind, .weak = true, .value = 1 }, .{ .kind = .native, .weak = true, .value = 2 } },
            .{ .{ .kind = .native, .weak = true, .value = 1 }, .{ .kind = kind, .weak = true, .value = 2 } },
            .{ .{ .kind = .thin, .weak = true, .value = 1 }, .{ .kind = .full, .weak = false, .value = 2 } },
        }) |definitions| {
            const winner = if (definitions[1].weak) definitions[0] else definitions[1];
            for ([_]Kind{ .native, kind }) |main_kind| t.expect("definitions", &.{
                t.compile("main.c", main_kind, &.{}),
                t.define(definitions[0]),
                t.define(definitions[1]),
            }, b.fmt("{d} {d} 0\n", .{ winner.value, winner.value }));
        }

        // An alias keeps a definition that does not win.
        t.expect("alias", &.{
            t.compile("main.c", kind, &.{}),
            t.define(.{ .kind = .native, .weak = true, .value = 1 }),
            t.compile("alias.c", kind, &.{}),
        }, "1 1 2\n");

        // Bitcode and objects need each other, also in static libraries. A weak reference does not
        // link a member, and one that is not needed does not replace a weak definition.
        for ([_][2]Kind{ .{ kind, .native }, .{ .native, kind }, .{ kind, kind } }) |kinds| {
            const main = t.compile("main.c", kind, &.{});
            const caller = t.compile("caller.c", kinds[0], &.{});
            const callee = t.compile("callee.c", kinds[1], &.{});
            t.expect("objects", &.{ main, caller, callee }, "50 6 7\n");
            t.expect("archives", &.{ main, t.archive(caller), t.archive(callee) }, "50 6 7\n");
            t.expect("an archive before other definitions", &.{
                t.archive(caller),
                t.define(.{ .kind = kinds[1], .weak = true, .value = 3 }),
                main,
            }, "3 3 0\n");
            t.expect("unneeded archives", &.{
                main,
                t.define(.{ .kind = kinds[0], .weak = true, .value = 3 }),
                t.archive(caller),
                t.archive(callee),
            }, "3 3 0\n");
        }

        for ([_][2]Kind{ .{ kind, .native }, .{ .native, kind }, .{ kind, kind } }) |kinds| {
            // One member of a library needs another one with the same inline variable.
            const inline_main = t.compile("inline_variable.cpp", kinds[0], &.{"-DMAIN"});
            const inline_next = t.compile("inline_variable.cpp", kinds[1], &.{});
            t.expect("inline variables", &.{ inline_main, inline_next }, "1 2\n");
            t.expect("inline variables in archives", &.{ t.archive(inline_main), t.archive(inline_next) }, "1 2\n");
            t.expect("inline variables in other archives", &.{ t.archive(inline_next), t.archive(inline_main) }, "1 2\n");

            // The first COMDAT group is used, although its symbols are strong.
            t.expect("groups", &.{
                t.compile("main.c", kind, &.{}), t.defineGroup(kinds[0], 1), t.defineGroup(kinds[1], 2),
            }, "1 1 0\n");
        }

        const main = t.compile("main.c", kind, &.{});
        t.expectBitcode(main);
        const strong = t.define(.{ .kind = kind, .weak = false, .value = 4 });
        const constructors = [_]std.Build.LazyPath{
            t.compile("constructor.c", kind, &.{"-DVALUE=1"}),
            t.compile("constructor.c", kind, &.{"-DVALUE=2"}),
        };
        t.expect("constructors", &.{ main, strong, constructors[0], constructors[1] }, "early 1 early 2 1 2 4 4 0\n");
        // A native member of a library comes before the bitcode that needs it.
        t.expect("constructor of a library", &.{
            main,
            strong,
            t.archive(t.compile("constructor.c", .native, &.{ "-DVALUE=3", "-DDEFINES=needed" })),
            constructors[0],
            t.compile("constructor.c", kind, &.{ "-DVALUE=2", "-DNEEDS=needed" }),
        }, "early 3 early 1 early 2 3 1 2 4 4 0\n");
        // LLD runs the constructors of bitcode last.
        const native_constructor = t.compile("constructor.c", .native, &.{"-DVALUE=3"});
        t.expectFrom(&.{.wazig}, "mixed constructors", &.{}, &.{
            t.compile("main.c", .native, &.{}), native_constructor, constructors[0], strong,
        }, "early 3 early 1 3 1 4 4 0\n");

        t.expect("elements of a vector of bool", &.{t.compile("bool_vector.c", kind, &.{})}, "10010010\n");

        // LLVM calls functions of an object that no input needs.
        t.expectFrom(
            &.{ .wazig, .lld },
            "setjmp",
            &.{ "-fwasm-exceptions", "-W", "exceptions" },
            &.{t.compile("setjmp.c", kind, &.{"-fwasm-exceptions"})},
            "3\n",
        );

        // The own linker writes a static library, and merges bitcode with `-r`.
        const library = b.addSystemCommand(&.{ b.graph.zig_exe, "build-lib", "-target", "wasm32-wasi", "-fno-lld" });
        library.addFileArg(strong);
        t.expect("static library", &.{ main, library.addPrefixedOutputFileArg("-femit-bin=", "libvalue.a") }, "4 4 0\n");
        const merge = t.cc(&.{ "-r", "-fuse-ld=wazig" });
        merge.addFileArg(main);
        merge.addFileArg(strong);
        t.expect("merged", &.{merge.addPrefixedOutputFileArg("-o", "merged.o")}, "4 4 0\n");
        // There is nothing to merge.
        const copy = t.cc(&.{ "-r", "-fuse-ld=wazig" });
        copy.addFileArg(main);
        t.expectBitcode(copy.addPrefixedOutputFileArg("-o", "copy.o"));

        // The error names the file that needs the symbol, not the object that LLVM wrote.
        t.expectError(
            &.{ main, t.compile("caller.c", kind, &.{}) },
            b.fmt("caller-{t}.o: undefined function: callee", .{kind}),
        );

        const x86_64 = b.addSystemCommand(&.{
            b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl", "-c", b.fmt("-flto={t}", .{kind}),
        });
        x86_64.addFileArg(b.path("callee.c"));
        t.expectError(
            &.{ main, x86_64.addPrefixedOutputFileArg("-o", "x86_64.o") },
            "failed to parse bitcode: it is for x86_64, not for wasm32",
        );

        // Two exports with the same name, but of different functions.
        const exports = [_]std.Build.LazyPath{
            t.compile("export.c", .native, &.{ "-DFUNCTION=first", "-DVARIABLE=first_data" }),
            t.compile("export.c", kind, &.{ "-DFUNCTION=value", "-DVARIABLE=data" }),
        };
        t.expectError(&.{ main, exports[0], exports[1] }, "symbol collision: exported");
        // LLD writes both exports, which is not valid.
        const library_export = &.{ main, exports[0], t.archive(exports[1]) };
        t.expectFrom(&.{.wazig}, "an export of a library", &.{}, library_export, "8 9 0\n");

        // LLVM replaces an instruction with a call of `fmod`, which no bitcode mentions.
        for (std.enums.values(Linker)) |linker| for ([_]Kind{ .native, kind, .native }, 0..) |fmod_kind, i| {
            // LLVM removed what this object needs.
            if (linker == .lld and fmod_kind == .native) continue;
            const own_scale = if (i == 2) "-DOWN_SCALE" else "-UOWN_SCALE";
            const link = t.cc(&.{ "-nostdlib", "-Wl,--no-entry", b.fmt("-fuse-ld={t}", .{linker}) });
            for ([_]std.Build.LazyPath{
                t.compile("remainder.c", kind, &.{ "-O2", "-ffast-math" }),
                t.archive(t.compile("fmod.c", fmod_kind, &.{ "-O2", "-fno-builtin", own_scale })),
            }) |input| link.addFileArg(input);
            const module = link.addPrefixedOutputFileArg("-o", "remainder.wasm");
            const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "run" });
            run.addFileArg(module);
            run.addArgs(&.{ "7", "4" });
            run.setName(b.fmt("run fmod, {t} and {t}, {t}", .{ kind, fmod_kind, linker }));
            run.expectStdOutEqual("704\n");
            run_step.dependOn(&run.step);
        };

        // Only an option says that the function is needed.
        for ([_][]const u8{ "-Wl,--export=scale", "-Wl,--export-dynamic" }) |option| {
            const link = t.cc(&.{ "-nostdlib", "-Wl,--no-entry", "-fuse-ld=wazig", option });
            link.addFileArg(t.compile("scale.c", kind, &.{"-fvisibility=default"}));
            const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "scale" });
            run.addFileArg(link.addPrefixedOutputFileArg("-o", "scale.wasm"));
            run.addArg("7");
            run.setName(b.fmt("run {t} with {s}", .{ kind, option }));
            run.expectStdOutEqual("700\n");
            run_step.dependOn(&run.step);
        }
    }
}

const Test = struct {
    b: *std.Build,
    level: []const u8,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,

    fn cc(t: Test, options: []const []const u8) *std.Build.Step.Run {
        const command = t.b.addSystemCommand(&.{ t.b.graph.zig_exe, "cc", "-target", "wasm32-wasip1", t.level });
        command.addArgs(options);
        return command;
    }

    fn compile(t: Test, source: []const u8, kind: Kind, options: []const []const u8) std.Build.LazyPath {
        return t.compileFile(t.b.path(source), std.fs.path.stem(source), kind, options);
    }

    fn compileFile(
        t: Test,
        file: std.Build.LazyPath,
        name: []const u8,
        kind: Kind,
        options: []const []const u8,
    ) std.Build.LazyPath {
        const command = t.cc(&.{ "-c", switch (kind) {
            .native => "-fno-lto",
            .full => "-flto",
            .thin => "-flto=thin",
        } });
        command.addArgs(options);
        command.addFileArg(file);
        return command.addPrefixedOutputFileArg("-o", t.b.fmt("{s}-{t}.o", .{ name, kind }));
    }

    fn defineGroup(t: Test, kind: Kind, value: u8) std.Build.LazyPath {
        const source = t.b.addWriteFiles().add("group.ll", t.b.fmt(
            \\$group = comdat any
            \\@data = global i32 {d}, comdat($group)
            \\define i32 @value() comdat($group) {{
            \\  ret i32 {d}
            \\}}
            \\
        , .{ value, value }));
        return t.compileFile(source, "group", kind, &.{});
    }

    fn define(t: Test, definition: Definition) std.Build.LazyPath {
        return t.compile("value.c", definition.kind, &.{
            if (definition.weak) "-DATTRIBUTE=__attribute__((weak))" else "-DATTRIBUTE=",
            t.b.fmt("-DVALUE={d}", .{definition.value}),
        });
    }

    fn archive(t: Test, object: std.Build.LazyPath) std.Build.LazyPath {
        const ar = t.b.addSystemCommand(&.{ t.b.graph.zig_exe, "ar", "rcs" });
        const library = ar.addOutputFileArg("library.a");
        ar.addFileArg(object);
        return library;
    }

    fn expectBitcode(t: Test, file: std.Build.LazyPath) void {
        t.link_step.dependOn(&t.b.addCheckFile(file, .{ .expected_matches = &.{"BC\xc0\xde"} }).step);
    }

    fn expectError(t: Test, inputs: []const std.Build.LazyPath, message: []const u8) void {
        const link = t.cc(&.{"-fuse-ld=wazig"});
        for (inputs) |input| link.addFileArg(input);
        _ = link.addPrefixedOutputFileArg("-o", "program.wasm");
        link.expectExitCode(1);
        link.expectStdErrMatch(message);
        t.link_step.dependOn(&link.step);
    }

    fn expect(t: Test, name: []const u8, inputs: []const std.Build.LazyPath, output: []const u8) void {
        t.expectFrom(&.{ .wazig, .lld }, name, &.{}, inputs, output);
    }

    fn expectFrom(
        t: Test,
        linkers: []const Linker,
        name: []const u8,
        /// The first one is for the linker, and the others are for Wasmtime.
        options: []const []const u8,
        inputs: []const std.Build.LazyPath,
        output: []const u8,
    ) void {
        const b = t.b;
        for (linkers) |linker| {
            const link = t.cc(&.{b.fmt("-fuse-ld={t}", .{linker})});
            if (options.len != 0) link.addArg(options[0]);
            for (inputs) |input| link.addFileArg(input);
            const program = link.addPrefixedOutputFileArg("-o", "program.wasm");
            link.setName(b.fmt("link {s} with {t}", .{ name, linker }));
            t.link_step.dependOn(&link.step);

            const run = b.addSystemCommand(&.{ "wasmtime", "run" });
            if (options.len != 0) run.addArgs(options[1..]);
            run.addFileArg(program);
            run.setName(b.fmt("run {s}, linked with {t}", .{ name, linker }));
            run.expectStdOutEqual(output);
            t.run_step.dependOn(&run.step);
        }
    }
};
