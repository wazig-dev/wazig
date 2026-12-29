//! Options of `wasm-ld` that `zig cc` accepts. Both linkers must give the same result.

const std = @import("std");

const Linker = enum { wazig, lld };

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link the programs without running them");
    const run_step = b.step("run", "Run the programs of both WebAssembly linkers");
    // Only link by default, because running needs Wasmtime.
    b.default_step = link_step;
    run_step.dependOn(link_step);

    for (std.enums.values(Linker)) |linker| {
        const context: Context = .{ .b = b, .linker = linker, .optimize = optimize, .link_step = link_step, .run_step = run_step };
        context.addTests();
    }

    const elf = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "x86_64-linux-musl", "-Wl,--export-all" });
    elf.addFileArg(b.path("options.c"));
    _ = elf.addPrefixedOutputFileArg("-o", "program");
    elf.expectStdErrMatch("unsupported linker arg: --export-all");
    elf.expectExitCode(1);
    link_step.dependOn(&elf.step);
}

const Context = struct {
    b: *std.Build,
    linker: Linker,
    optimize: std.builtin.OptimizeMode,
    link_step: *std.Build.Step,
    run_step: *std.Build.Step,

    fn addTests(c: Context) void {
        const all = c.link(&.{"-Wl,--export-all"}, &.{"options.c"});
        c.expect(all, &.{}, "hidden", "7\n");
        c.expect(c.b.path("all_user.wat"), &.{.{ "program", all }}, "stack", "65536\n");

        // This also links members of static libraries, and `-flto` keeps the function.
        const archive = c.b.addSystemCommand(&.{ c.b.graph.zig_exe, "ar", "rcs" });
        const library = archive.addOutputFileArg("liboptions.a");
        archive.addFileArg(c.compile("options.c", "-fno-lto"));
        for ([_][]const u8{ "-fno-lto", "-flto" }) |lto| {
            const command = c.linkCommand(&.{ lto, "-Wl,--export-if-defined=hidden,--export-if-defined=nothing,--export-if-defined=__wasm_init_tls" }, &.{});
            if (lto.len == "-flto".len) command.addFileArg(c.b.path("options.c")) else command.addFileArg(library);
            c.expect(c.output(command), &.{}, "hidden", "7\n");
        }

        // Clang splits the argument of `-Wl` at commas.
        const imported = c.link(&.{ "-Xlinker", "--import-memory=host,linear" }, &.{"options.c"});
        c.expect(imported, &.{.{ "host", c.b.path("host.wat") }}, "pages", "20\n");
        const exported = c.link(&.{"-Wl,--export-memory=linear"}, &.{"options.c"});
        c.expect(c.b.path("memory_user.wat"), &.{.{ "program", exported }}, "size", "2\n");

        const base = c.link(&.{"-Wl,--global-base=131072,--export-all"}, &.{"options.c"});
        c.expect(base, &.{}, "pages", "3\n");
        c.expect(c.b.path("all_user.wat"), &.{.{ "program", base }}, "stack", "65536\n");
        c.expectLinkError(&.{"-Wl,--global-base=2048"}, "options.c", "--stack-first");
        c.expectLinkError(&.{"-Wl,-z,stack-size=65537"}, "options.c", "16-byte aligned");
        // Without `--stack-first`, the stack comes after the data.
        const stack_last = c.b.addSystemCommand(&.{
            c.b.graph.zig_exe, "build-exe",    "-target",            "wasm32-freestanding", if (c.linker == .lld) "-flld" else "-fno-lld",
            "-fno-entry",      "--export=get", "--global-base=1024",
        });
        stack_last.addFileArg(c.b.path("options.c"));
        c.link_step.dependOn(&stack_last.step);
        c.expect(stack_last.addPrefixedOutputFileArg("-femit-bin=", "program.wasm"), &.{}, "get", "5\n");

        _ = c.link(&.{}, &.{"mutable_global.c"});
        // A CPU without mutable globals.
        c.expectLinkError(&.{"-mcpu=mvp"}, "mutable_global.c", "mutable global");
        c.expectLinkError(&.{ "-mcpu=mvp", "-Wl,--export=__stack_pointer" }, "options.c", "mutable global");
        const unchecked = c.link(&.{ "-mcpu=mvp", "-Wl,--export=__stack_pointer,--export=__heap_base,--no-check-features" }, &.{"options.c"});
        c.expect(c.b.path("all_user.wat"), &.{.{ "program", unchecked }}, "stack", "65536\n");
        const without_stack_pointer = c.link(&.{ "-mcpu=mvp", "-Wl,--export-all" }, &.{"options.c"});
        const missing_import = c.invoke(c.b.path("all_user.wat"), &.{.{ "program", without_stack_pointer }}, "stack");
        missing_import.expectStdErrMatch("unknown import: `program::__stack_pointer`");
        missing_import.expectExitCode(1);

        // One import: of a global, or of a table.
        c.expectText(c.link(&.{}, &.{"equal_imports.c"}), &.{"\x01\x03env\x06import\x03\x7f\x00"});
        c.expectText(c.link(&.{ "-DTABLES", "-mreference-types" }, &.{"equal_imports.c"}), &.{"\x01\x03env\x06import\x01\x6f\x00\x00"});

        const heap = c.link(&.{"-Wl,--initial-heap=196608,--no-growable-memory"}, &.{"options.c"});
        c.expect(heap, &.{}, "pages", "5\n");
        c.expect(heap, &.{}, "cannot_grow", "1\n");

        const allowed = c.linkCommand(&.{}, &.{"undefined_function.c"});
        allowed.addPrefixedFileArg("-Wl,--allow-undefined-file=", c.b.path("allowed.txt"));
        c.expect(c.output(allowed), &.{.{ "env", c.b.path("host.wat") }}, "call", "5\n");

        // `--export` of a name that nothing defines
        const undefined_export = c.link(&.{"-Wl,--export=missing,--allow-undefined"}, &.{"options.c"});
        c.expect(undefined_export, &.{}, "get", "5\n");

        const ignored = c.link(&.{"-Wl,--unresolved-symbols=ignore-all"}, &.{"undefined.c"});
        c.expect(ignored, &.{}, "addresses", "11\n");
        const trap = c.invoke(ignored, &.{}, "call");
        trap.expectStdErrMatch("wasm `unreachable` instruction executed");
        trap.expectExitCode(134);

        const warned = c.linkCommand(&.{"-Wl,--warn-unresolved-symbols"}, &.{"undefined.c"});
        warned.expectStdErrMatch(if (c.linker == .lld) "undefined symbol: missing" else "undefined function: missing");
        warned.expectExitCode(0);
        c.expect(c.output(warned), &.{}, "addresses", "11\n");
        const fatal = c.linkCommand(&.{"-Wl,--warn-unresolved-symbols,--fatal-warnings"}, &.{"undefined.c"});
        fatal.expectStdErrMatch(if (c.linker == .lld) "undefined symbol: missing" else "undefined function: missing");
        fatal.expectExitCode(1);
        _ = c.output(fatal);

        const imported_function = c.link(&.{"-Wl,--experimental-pic,--unresolved-symbols=import-dynamic"}, &.{"undefined_function.c"});
        c.expect(imported_function, &.{.{ "env", c.b.path("host.wat") }}, "call", "5\n");
        for ([_][]const []const u8{
            &.{ "-fPIE", "-Wl,--experimental-pic,--warn-unresolved-symbols,--fatal-warnings,--export=missing" },
            &.{"-Wl,--import-undefined,--export=missing"},
        }) |options| {
            const missing_export = c.linkCommand(options, &.{"options.c"});
            missing_export.expectStdErrMatch(if (c.linker == .lld) "--export not found: missing" else "export name 'missing' undefined");
            missing_export.expectExitCode(1);
            _ = c.output(missing_export);
        }
        for ([_][]const u8{ "--allow-undefined", "--warn-unresolved-symbols" }) |option| {
            const undefined_tls = c.linkCommand(&.{ "-mcpu=generic+atomics+bulk_memory", "-Wl,--shared-memory", c.b.fmt("-Wl,{s}", .{option}) }, &.{"undefined_thread_local.c"});
            undefined_tls.expectStdErrMatch(if (c.linker == .lld) "cannot be used against an undefined symbol" else "undefined thread-local data: missing");
            undefined_tls.expectExitCode(1);
            _ = c.output(undefined_tls);
        }
        const same_name = c.linkCommand(&.{"-Wl,--export-table,--export-memory=__indirect_function_table"}, &.{"undefined.c"});
        same_name.addArg("-Wl,--allow-undefined");
        same_name.expectExitCode(if (c.linker == .lld) 0 else 1);
        if (c.linker == .wazig) same_name.expectStdErrMatch("__indirect_function_table");
        _ = c.output(same_name);

        // The first definition wins, also for code in the object of another one.
        c.expect(c.link(&.{"-Wl,--allow-multiple-definition"}, &.{ "first.c", "second.c" }), &.{}, "get", "11\n");
        for ([_][3][]const u8{
            .{ "first.c", "second.c", "11\n" },
            .{ "second.c", "first.c", "22\n" },
        }) |case| for ([_][]const u8{ "-flto", "-flto=thin" }) |lto| for (1..4) |bits| {
            const command = c.linkCommand(&.{ lto, "-Wl,--allow-multiple-definition" }, &.{});
            for (case[0..2], 0..) |source, i| {
                command.addFileArg(c.compile(source, if (bits >> @intCast(i) & 1 != 0) lto else "-fno-lto"));
            }
            c.expect(c.output(command), &.{}, "get", case[2]);
        };
        c.expect(c.link(&.{"-Wl,-z,muldefs"}, &.{ "second.c", "first.c" }), &.{}, "get", "22\n");

        c.addReportTests();
        c.addHostSymbolTests();
        for ([_][]const u8{ "-fno-lto", "-flto" }) |lto| {
            const command = c.linkCommand(&.{ lto, "-Wl,--allow-multiple-definition,--start-lib" }, &.{});
            command.addFileArg(c.compile("second.c", lto));
            command.addFileArg(c.compile("unused.c", lto));
            command.addArg("-Wl,--end-lib");
            command.addFileArg(c.compile("uses_value.c", lto));
            command.addFileArg(c.compile("first.c", lto));
            const program = c.output(command);
            // `uses_value.c` needs `second.c` because it comes before `first.c`.
            c.expect(program, &.{}, "get_value", "2\n");
        }

        const stripped = c.link(&.{"-Wl,--strip-all,--keep-section=name"}, &.{"options.c"});
        c.expectText(stripped, &.{"\x04name"});

        for ([_][]const u8{ "--export-memory=memory", "--import-memory" }) |memory| {
            const small_pages = c.link(&.{c.b.fmt("-Wl,--page-size=1,{s}", .{memory})}, &.{"page_size.c"});
            const preload: Preload = .{ "env", c.b.path("small_pages.wat") };
            const preloads: []const Preload = if (memory[2] == 'i') &.{preload} else &.{};
            c.expect(small_pages, preloads, "first_page_end", "1\n");
            c.expect(small_pages, preloads, "grow_by_one", "1\n");
        }

        const large_memory = c.link(&.{"-Wl,--page-size=1,--max-memory=4294967295"}, &.{"page_size.c"});
        c.expect(large_memory, &.{}, "grow_by_one", "1\n");
        const too_large = c.linkCommand(&.{"-Wl,--page-size=1,--max-memory=4294967296"}, &.{"page_size.c"});
        if (c.linker == .wazig) {
            too_large.expectStdErrMatch("exceeds maximum 4294967295");
            too_large.expectExitCode(1);
        }
        _ = c.output(too_large);
        const library_command = c.linkCommand(&.{ "-shared", "-fPIC", "-fvisibility=default", "-Wl,--experimental-pic,--page-size=1" }, &.{"first.c"});
        const shared_library = library_command.addPrefixedOutputFileArg("-o", "library.so");
        const uses_library = c.linkCommand(&.{ "-fPIE", "-Wl,--experimental-pic,--page-size=1" }, &.{"uses_value.c"});
        uses_library.addFileArg(shared_library);
        _ = c.output(uses_library);

        const object = c.compile("thread_local.c", "-fno-lto");
        for ([_][]const u8{ "--check-features", "--no-check-features" }) |option| {
            const is_checked = std.mem.eql(u8, option, "--check-features");
            const command = c.linkCommand(&.{ "-mcpu=generic+atomics+bulk_memory", "-Wl,--shared-memory,--max-memory=1048576" }, &.{});
            if (!is_checked) command.addArg("-Wl,--no-check-features");
            command.addFileArg(object);
            if (is_checked) {
                command.expectStdErrMatch(if (c.linker == .lld) "--shared-memory is disallowed by" else "object forbids shared-mem");
                command.expectExitCode(1);
            }
            const program = c.output(command);
            if (!is_checked) c.expect(program, &.{}, "get", "3\n");
        }
    }

    /// Options that show what the linker did.
    fn addReportTests(c: Context) void {
        const b = c.b;
        const archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        const library = archive.addOutputFileArg("libvalue.a");
        archive.addFileArg(c.compile("second.c", "-fno-lto"));
        archive.addFileArg(c.compile("unused.c", "-fno-lto"));

        // Without a data section, `wasm-ld` leaves out the zeros.
        if (c.linker == .wazig) {
            const zeros = c.linkCommand(&.{}, &.{"zeros.c"});
            const zeros_map = zeros.addPrefixedOutputFileArg("-Wl,-Map=", "zeros.map");
            _ = c.output(zeros);
            c.expectText(zeros_map, &.{ "   10000        0        4 .bss", ":(.bss.zero)\n" });
        }

        for ([_][]const u8{ "-fno-lto", "-flto" }) |lto| {
            const command = c.linkCommand(&.{ lto, "-Wl,--trace,--trace-symbol=value,-y,unused" }, &.{});
            const map = command.addPrefixedOutputFileArg("-Wl,-Map=", "program.map");
            const why_extract = command.addPrefixedOutputFileArg("-Wl,--why-extract=", "why.txt");
            command.addFileArg(c.compile("uses_value.c", lto));
            command.addFileArg(library);
            const program = c.output(command);
            c.expect(program, &.{}, "get_value", "2\n");

            for ([_][]const u8{
                "object.o\n",
                "libvalue.a(object.o)\n",
                "object.o: reference to value\n",
                "libvalue.a(object.o): definition of value\n",
                "libvalue.a(object.o): lazy definition of unused\n",
            }) |line| command.expectStdOutMatch(line);
            c.expectText(why_extract, &.{ "reference\textracted\tsymbol\n", "object.o\t", "libvalue.a(object.o)\tvalue\n" });
            c.expectText(map, &.{ " CODE\n", " DATA\n", "libvalue.a(object.o):(value)\n", "libvalue.a(object.o):(.data.result)\n" });
        }
    }

    /// Files that say what the host defines, and data that it defines.
    fn addHostSymbolTests(c: Context) void {
        const b = c.b;
        for ([_][]const u8{ "-fno-lto", "-flto" }) |lto| {
            const archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
            const library = archive.addOutputFileArg("libvalue.a");
            archive.addFileArg(c.compile("second.c", lto));
            archive.addFileArg(c.compile("unused.c", lto));

            // The host needs a function that only a static library has.
            const files = b.addWriteFiles();
            const stub = files.add("libhost.so", "#STUB\n# comment\nmissing: value,__stack_pointer\nunneeded: not_defined\n");
            const stub_command = c.linkCommand(&.{ lto, "-Wl,-y,missing" }, &.{});
            for ([_]std.Build.LazyPath{ c.compile("undefined_function.c", lto), stub, library }) |file| stub_command.addFileArg(file);
            stub_command.expectStdOutMatch("libhost.so: importing missing\n");
            const program = c.output(stub_command);
            const host: Preload = .{ "env", b.path("host.wat") };
            c.expect(program, &.{host}, "call", "5\n");
            c.expect(program, &.{host}, "value", "2\n");

            const without_library = c.linkCommand(&.{lto}, &.{});
            for ([_]std.Build.LazyPath{ c.compile("undefined_function.c", lto), stub }) |file| without_library.addFileArg(file);
            without_library.expectStdErrMatch("undefined symbol: value");
            without_library.expectExitCode(1);
            _ = c.output(without_library);

            const with_imports = b.addWriteFiles();
            const imports_library = with_imports.addCopyFile(library, "libvalue.a");
            _ = with_imports.add("libvalue.imports", "# comment\nmissing\n");
            const imports_command = c.linkCommand(&.{lto}, &.{});
            for ([_]std.Build.LazyPath{ c.compile("undefined_function.c", lto), imports_library }) |file| imports_command.addFileArg(file);
            c.expect(c.output(imports_command), &.{host}, "call", "5\n");
        }

        const options: []const []const u8 = &.{"-Wl,--experimental-pic,--unresolved-symbols=import-dynamic"};
        for ([_][]const u8{ "-fPIC", "-DONLY_POINTERS" }) |flag| {
            const command = c.linkCommand(options, &.{});
            command.addFileArg(c.compile("imported_data.c", flag));
            const preloads: []const Preload = &.{ .{ "GOT.mem", b.path("got_mem.wat") }, .{ "program", c.output(command) } };
            c.expect(b.path("data_user.wat"), preloads, "check", "7\n");
        }
        // For this program, `wasm-ld` makes code that is not position-independent.
        if (c.linker == .wazig) {
            const lto = c.link(&.{ "-flto", "-fPIC", options[0] }, &.{"imported_data.c"});
            const preloads: []const Preload = &.{ .{ "GOT.mem", b.path("got_mem.wat") }, .{ "program", lto } };
            c.expect(b.path("data_user.wat"), preloads, "check", "7\n");
        }
        // Code that is not position-independent needs the address at link time.
        c.expectLinkError(options, "imported_data.c", "recompile with -fPIC");
    }

    fn expectText(c: Context, file: std.Build.LazyPath, expected: []const []const u8) void {
        const check = c.b.addCheckFile(file, .{ .expected_matches = expected });
        c.link_step.dependOn(&check.step);
    }

    fn compile(c: Context, source: []const u8, flag: []const u8) std.Build.LazyPath {
        const command = c.b.addSystemCommand(&.{ c.b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-fno-sanitize=undefined", "-c", flag });
        command.addFileArg(c.b.path(source));
        return command.addPrefixedOutputFileArg("-o", "object.o");
    }

    fn linkCommand(c: Context, options: []const []const u8, sources: []const []const u8) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{
            c.b.graph.zig_exe,
            "cc",
            "-target",
            "wasm32-freestanding",
            "-nostdlib",
            "-fno-sanitize=undefined",
            c.b.fmt("-fuse-ld={t}", .{c.linker}),
            if (c.optimize == .debug) "-O0" else "-O2",
            // Options without an effect.
            "-Wl,--no-entry,--stack-first,--threads=2,-z,stack-size=65536",
        });
        command.addArgs(options);
        for (sources) |source| command.addFileArg(c.b.path(source));
        command.setName(c.b.fmt("link {s} with {t}", .{ if (options.len != 0) options[options.len - 1] else "names in a file", c.linker }));
        return command;
    }

    fn output(c: Context, command: *std.Build.Step.Run) std.Build.LazyPath {
        c.link_step.dependOn(&command.step);
        return command.addPrefixedOutputFileArg("-o", "program.wasm");
    }

    fn expectLinkError(c: Context, options: []const []const u8, source: []const u8, message: []const u8) void {
        const command = c.linkCommand(options, &.{source});
        command.expectStdErrMatch(message);
        command.expectExitCode(1);
        _ = c.output(command);
    }

    fn link(c: Context, options: []const []const u8, sources: []const []const u8) std.Build.LazyPath {
        return c.output(c.linkCommand(options, sources));
    }

    const Preload = struct { []const u8, std.Build.LazyPath };

    fn invoke(c: Context, program: std.Build.LazyPath, preloads: []const Preload, function: []const u8) *std.Build.Step.Run {
        const command = c.b.addSystemCommand(&.{ "wasmtime", "run", "-Wthreads=y,shared-memory=y,custom-page-sizes=y", "--invoke", function });
        for (preloads) |preload| command.addPrefixedFileArg(c.b.fmt("--preload={s}=", .{preload[0]}), preload[1]);
        command.addFileArg(program);
        c.run_step.dependOn(&command.step);
        return command;
    }

    fn expect(c: Context, program: std.Build.LazyPath, preloads: []const Preload, function: []const u8, stdout: []const u8) void {
        const command = c.invoke(program, preloads, function);
        command.expectStdErrMatch("warning: using `--invoke`");
        command.expectStdOutEqual(stdout);
    }
};
