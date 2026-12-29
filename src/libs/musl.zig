const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const path = std.fs.path;
const assert = std.debug.assert;
const Module = @import("../Module.zig");

const Compilation = @import("../Compilation.zig");
const build_options = @import("build_options");

pub const CrtFile = enum {
    crt1_o,
    rcrt1_o,
    scrt1_o,
    libc_a,
    libc_so,
};

/// TODO replace anyerror with explicit error set, recording user-friendly errors with
/// lockAndSetMiscFailure and returning error.AlreadyReported. see libcxx.zig for example.
pub fn buildCrtFile(comp: *Compilation, in_crt_file: CrtFile, prog_node: std.Progress.Node) anyerror!void {
    if (!build_options.have_llvm) {
        return error.ZigCompilerNotBuiltWithLLVMExtensions;
    }
    const gpa = comp.gpa;
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    const io = comp.io;

    switch (in_crt_file) {
        .crt1_o => {
            var args = std.array_list.Managed([]const u8).init(arena);
            try addCcArgs(comp, arena, &args, false);
            try args.append("-DCRT");
            var files = [_]Compilation.CSourceFile{
                .{
                    .src_path = try comp.dirs.zig_lib.join(arena, &.{
                        "libc", "musl", "crt", "crt1.c",
                    }),
                    .extra_flags = args.items,
                    .owner = undefined,
                },
            };
            return comp.build_crt_file("crt1", .Obj, .@"musl crt1.o", prog_node, &files, .{
                .no_builtin = true,
            });
        },
        .rcrt1_o => {
            var args = std.array_list.Managed([]const u8).init(arena);
            try addCcArgs(comp, arena, &args, false);
            try args.append("-DCRT");
            var files = [_]Compilation.CSourceFile{
                .{
                    .src_path = try comp.dirs.zig_lib.join(arena, &.{
                        "libc", "musl", "crt", "rcrt1.c",
                    }),
                    .extra_flags = args.items,
                    .owner = undefined,
                },
            };
            return comp.build_crt_file("rcrt1", .Obj, .@"musl rcrt1.o", prog_node, &files, .{
                .pic = true,
                .no_builtin = true,
            });
        },
        .scrt1_o => {
            var args = std.array_list.Managed([]const u8).init(arena);
            try addCcArgs(comp, arena, &args, false);
            try args.append("-DCRT");
            var files = [_]Compilation.CSourceFile{
                .{
                    .src_path = try comp.dirs.zig_lib.join(arena, &.{
                        "libc", "musl", "crt", "Scrt1.c",
                    }),
                    .extra_flags = args.items,
                    .owner = undefined,
                },
            };
            return comp.build_crt_file("Scrt1", .Obj, .@"musl Scrt1.o", prog_node, &files, .{
                .pic = true,
                .no_builtin = true,
            });
        },
        .libc_a => {
            // When there is a src/<arch>/foo.* then it should substitute for src/foo.*
            // Even a .s file can substitute for a .c file.
            const target = comp.getTarget();
            const arch_name = std.zig.target.muslArchName(target.cpu.arch, target.abi);
            var source_table: std.array_hash_map.String(Ext) = .empty;
            defer source_table.deinit(gpa);

            try source_table.ensureTotalCapacity(gpa, compat_time32_files.len + long32_files.len + src_files.len);

            for (src_files) |src_file| {
                try addSrcFile(arena, &source_table, src_file);
            }

            for (time32_compat_arch_list) |time32_compat_arch| {
                if (mem.eql(u8, arch_name, time32_compat_arch)) {
                    for (compat_time32_files) |compat_time32_file| {
                        try addSrcFile(arena, &source_table, compat_time32_file);
                    }
                }
            }

            if (target.cTypeBitSize(.long) == 32) {
                for (long32_files) |long32_file| {
                    try addSrcFile(arena, &source_table, long32_file);
                }
            }

            var c_source_files = std.array_list.Managed(Compilation.CSourceFile).init(gpa);
            defer c_source_files.deinit();

            var override_path = std.array_list.Managed(u8).init(gpa);
            defer override_path.deinit();

            const s = path.sep_str;

            var it = source_table.iterator();
            while (it.next()) |entry| {
                const src_file = entry.key_ptr.*;
                const ext = entry.value_ptr.*;

                const dirname = path.dirname(src_file).?;
                const basename = path.basename(src_file);
                const noextbasename = basename[0 .. basename.len - std.fs.path.extension(basename).len];
                const dirbasename = path.basename(dirname);

                var is_arch_specific = false;
                // Architecture-specific implementations are under a <arch>/ folder.
                if (isArchName(dirbasename)) {
                    if (!mem.eql(u8, dirbasename, arch_name))
                        continue; // Not the architecture we're compiling for.
                    is_arch_specific = true;
                }
                if (!is_arch_specific) {
                    // Look for an arch specific override.
                    override_path.shrinkRetainingCapacity(0);
                    try override_path.print("{s}" ++ s ++ "{s}" ++ s ++ "{s}.s", .{
                        dirname, arch_name, noextbasename,
                    });
                    if (source_table.contains(override_path.items))
                        continue;

                    override_path.shrinkRetainingCapacity(0);
                    try override_path.print("{s}" ++ s ++ "{s}" ++ s ++ "{s}.S", .{
                        dirname, arch_name, noextbasename,
                    });
                    if (source_table.contains(override_path.items))
                        continue;

                    override_path.shrinkRetainingCapacity(0);
                    try override_path.print("{s}" ++ s ++ "{s}" ++ s ++ "{s}.c", .{
                        dirname, arch_name, noextbasename,
                    });
                    if (source_table.contains(override_path.items))
                        continue;
                }

                var args = std.array_list.Managed([]const u8).init(arena);
                try addCcArgs(comp, arena, &args, ext == .o3);
                const c_source_file = try c_source_files.addOne();
                c_source_file.* = .{
                    .src_path = try comp.dirs.zig_lib.join(arena, &.{ "libc", src_file }),
                    .extra_flags = args.items,
                    .owner = undefined,
                };
            }
            return comp.build_crt_file("c", .Lib, .@"musl libc.a", prog_node, c_source_files.items, .{
                .no_builtin = true,
                .allow_lto = !comp.queued_jobs.tsan_libc,
                .for_linker = !comp.queued_jobs.tsan_libc,
            });
        },
        .libc_so => {
            const optimize_mode = comp.compilerRtOptMode();
            const strip = comp.compilerRtStrip();
            const output_mode: std.lang.OutputMode = .Lib;
            const config = try Compilation.Config.resolve(.{
                .output_mode = output_mode,
                .link_mode = .dynamic,
                .resolved_target = comp.root_mod.resolved_target,
                .is_test = false,
                .have_zcu = false,
                .emit_bin = true,
                .root_optimize_mode = optimize_mode,
                .root_strip = strip,
                .link_libc = false,
            });

            const target = &comp.root_mod.resolved_target.result;
            const arch_name = std.zig.target.muslArchName(target.cpu.arch, target.abi);
            const time32 = for (time32_compat_arch_list) |time32_compat_arch| {
                if (mem.eql(u8, arch_name, time32_compat_arch)) break true;
            } else false;
            const arch_define = try std.fmt.allocPrint(arena, "-DARCH_{s}", .{arch_name});
            const family_define = switch (target.cpu.arch) {
                .arm, .armeb, .thumb, .thumbeb => "-DFAMILY_arm",
                .aarch64, .aarch64_be => "-DFAMILY_aarch64",
                .hexagon => "-DFAMILY_hexagon",
                .loongarch64 => "-DFAMILY_loongarch",
                .m68k => "-DFAMILY_m68k",
                .mips, .mipsel, .mips64, .mips64el => "-DFAMILY_mips",
                .powerpc, .powerpc64, .powerpc64le => "-DFAMILY_powerpc",
                .riscv32, .riscv64 => "-DFAMILY_riscv",
                .s390x => "-DFAMILY_s390x",
                .x86, .x86_64 => "-DFAMILY_x86",
                else => unreachable,
            };
            const cc_argv: []const []const u8 = if (target.ptrBitWidth() == 64)
                &.{ "-DPTR64", arch_define, family_define }
            else if (time32)
                &.{ "-DTIME32", arch_define, family_define }
            else
                &.{ arch_define, family_define };

            const root_mod = try Module.create(arena, .{
                .paths = .{
                    .root = .zig_lib_root,
                    .root_src_path = "",
                },
                .fully_qualified_name = "root",
                .inherited = .{
                    .resolved_target = comp.root_mod.resolved_target,
                    .strip = strip,
                    .stack_check = false,
                    .stack_protector = 0,
                    .sanitize_c = .off,
                    .sanitize_thread = false,
                    .red_zone = comp.root_mod.red_zone,
                    .omit_frame_pointer = comp.root_mod.omit_frame_pointer,
                    .valgrind = false,
                    .optimize_mode = optimize_mode,
                },
                .global = config,
                .cc_argv = cc_argv,
                .parent = null,
            });

            const misc_task: Compilation.MiscTask = .@"musl libc.so";

            var sub_create_diag: Compilation.CreateDiagnostic = undefined;
            const sub_compilation = Compilation.create(comp.gpa, arena, io, &sub_create_diag, .{
                .thread_limit = comp.thread_limit,
                .dirs = comp.dirs.withoutLocalCache(),
                .self_exe_path = comp.self_exe_path,
                .cache_mode = .whole,
                .config = config,
                .root_mod = root_mod,
                .root_name = "c",
                .libc_installation = comp.libc_installation,
                .emit_bin = .yes_cache,
                .verbose_cc = comp.verbose_cc,
                .verbose_link = comp.verbose_link,
                .verbose_air = comp.verbose_air,
                .verbose_llvm_ir = comp.verbose_llvm_ir,
                .verbose_llvm_cpu_features = comp.verbose_llvm_cpu_features,
                .clang_passthrough_mode = comp.clang_passthrough_mode,
                .c_source_files = &.{
                    .{
                        .src_path = try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "libc.S" }),
                        .owner = root_mod,
                    },
                },
                .skip_linker_dependencies = true,
                .soname = "libc.so",
                .environ_map = comp.environ_map,
            }) catch |err| switch (err) {
                error.CreateFail => {
                    comp.lockAndSetMiscFailure(misc_task, "sub-compilation of {t} failed: {f}", .{ misc_task, sub_create_diag });
                    return error.AlreadyReported;
                },
                else => |e| return e,
            };
            defer sub_compilation.destroy();

            try comp.updateSubCompilation(sub_compilation, misc_task, prog_node);

            const basename = try comp.gpa.dupe(u8, "libc.so");
            errdefer comp.gpa.free(basename);

            const crt_file = try sub_compilation.toCrtFile();
            try comp.queuePrelinkTaskMode(crt_file.full_object_path, false, &config);
            {
                comp.mutex.lockUncancelable(io);
                defer comp.mutex.unlock(io);
                try comp.crt_files.ensureUnusedCapacity(comp.gpa, 1);
                comp.crt_files.putAssumeCapacityNoClobber(basename, crt_file);
            }
        },
    }
}

pub fn needsCrt0(output_mode: std.lang.OutputMode, link_mode: std.lang.LinkMode, pie: bool) ?CrtFile {
    return switch (output_mode) {
        .Obj, .Lib => null,
        .Exe => switch (link_mode) {
            .dynamic => if (pie) .scrt1_o else .crt1_o,
            .static => if (pie) .rcrt1_o else .crt1_o,
        },
    };
}

const time32_compat_arch_list = [_][]const u8{
    "arm",
    "i386",
    "m68k",
    "microblaze",
    "mips",
    "mipsn32",
    "or1k",
    "powerpc",
    "sh",
};

fn isArchName(name: []const u8) bool {
    const musl_arch_names = [_][]const u8{
        "aarch64",
        "arm",
        "generic",
        "hexagon",
        "i386",
        "loongarch64",
        "m68k",
        "microblaze",
        "mips",
        "mips64",
        "mipsn32",
        "or1k",
        "powerpc",
        "powerpc64",
        "riscv32",
        "riscv64",
        "s390x",
        "sh",
        "x32",
        "x86_64",
    };
    for (musl_arch_names) |musl_arch_name| {
        if (mem.eql(u8, musl_arch_name, name)) {
            return true;
        }
    }
    return false;
}

const Ext = enum {
    assembly,
    o3,
};

fn addSrcFile(arena: Allocator, source_table: *std.array_hash_map.String(Ext), file_path: []const u8) !void {
    const ext: Ext = ext: {
        if (mem.endsWith(u8, file_path, ".c")) {
            if (mem.startsWith(u8, file_path, "musl/src/string/") or
                mem.startsWith(u8, file_path, "musl/src/internal/"))
            {
                break :ext .o3;
            } else {
                break :ext .assembly;
            }
        } else if (mem.endsWith(u8, file_path, ".s") or mem.endsWith(u8, file_path, ".S")) {
            break :ext .assembly;
        } else {
            unreachable;
        }
    };
    // TODO do this at comptime on the comptime data rather than at runtime
    // probably best to wait until self-hosted is done and our comptime execution
    // is faster and uses less memory.
    const key = if (path.sep != '/') blk: {
        const mutable_file_path = try arena.dupe(u8, file_path);
        for (mutable_file_path) |*c| {
            if (c.* == '/') {
                c.* = path.sep;
            }
        }
        break :blk mutable_file_path;
    } else file_path;
    source_table.putAssumeCapacityNoClobber(key, ext);
}

fn addCcArgs(
    comp: *Compilation,
    arena: Allocator,
    args: *std.array_list.Managed([]const u8),
    want_O3: bool,
) error{OutOfMemory}!void {
    const target = comp.getTarget();
    const arch_name = std.zig.target.muslArchName(target.cpu.arch, target.abi);
    const os_name = @tagName(target.os.tag);
    const triple = try std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{
        std.zig.target.muslArchNameHeaders(target.cpu.arch),
        os_name,
        std.zig.target.muslAbiNameHeaders(target.abi),
    });
    const o_arg = if (want_O3) "-O3" else "-Os";

    try args.appendSlice(&[_][]const u8{
        "-std=c99",
        "-ffreestanding",
        "-fexcess-precision=standard",
        "-frounding-math",
        "-ffp-contract=off",
        "-fno-strict-aliasing",
        "-Wa,--noexecstack",
        "-D_XOPEN_SOURCE=700",

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "arch", arch_name }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "arch", "generic" }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "src", "include" }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "src", "internal" }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "musl", "include" }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "include", triple }),

        "-I",
        try comp.dirs.zig_lib.join(arena, &.{ "libc", "include", "generic-musl" }),

        o_arg,

        "-Qunused-arguments",
        "-w", // disable all warnings
    });

    if (target.cpu.arch.isThumb()) {
        try args.append("-mimplicit-it=always");
    }
}

fn start_asm_path(comp: *Compilation, arena: Allocator, basename: []const u8) ![]const u8 {
    const target = comp.getTarget();
    return comp.dirs.zig_lib.join(arena, &.{
        "libc", "musl", "crt", std.zig.target.muslArchName(target.cpu.arch, target.abi), basename,
    });
}

const src_files = [_][]const u8{
    // "musl/src/aio/aio.c", // migrated to lib/c/aio.zig; exports: aio_read,aio_write,aio_fsync,aio_return,aio_error,aio_cancel,__aio_close,__aio_atfork
    // "musl/src/aio/aio_suspend.c", // migrated to lib/c/aio.zig
    // "musl/src/aio/lio_listio.c", // migrated to lib/c/aio.zig
    //"musl/src/complex/cabs.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cabsf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cabsl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacos.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacosf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacosh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacoshf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacoshl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cacosl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/carg.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cargf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cargl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casin.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casinf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casinh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casinhf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casinhl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/casinl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catan.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catanf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catanh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catanhf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catanhl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/catanl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccos.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccosf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccosh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccoshf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccoshl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ccosl.c", // migrated to lib/c/complex.zig
    // "musl/src/complex/__cexp.c", // migrated to lib/c/complex.zig; exports: __ldexp_cexp
    //"musl/src/complex/cexp.c", // migrated to lib/c/complex.zig
    // "musl/src/complex/__cexpf.c", // migrated to lib/c/complex.zig; exports: __ldexp_cexpf
    //"musl/src/complex/cexpf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cexpl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cimag.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cimagf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cimagl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/clog.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/clogf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/clogl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/conj.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/conjf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/conjl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cpow.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cpowf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cpowl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cproj.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cprojf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/cprojl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/creal.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/crealf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/creall.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csin.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csinf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csinh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csinhf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csinhl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csinl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csqrt.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csqrtf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/csqrtl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctan.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctanf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctanh.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctanhf.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctanhl.c", // migrated to lib/c/complex.zig
    //"musl/src/complex/ctanl.c", // migrated to lib/c/complex.zig
    // "musl/src/conf/confstr.c", // migrated to lib/c/conf.zig
    // "musl/src/conf/fpathconf.c", // migrated to lib/c/conf.zig
    // "musl/src/conf/legacy.c", // migrated to lib/c/conf.zig; exports: get_nprocs_conf,get_nprocs,get_phys_pages,get_avphys_pages
    // "musl/src/conf/pathconf.c", // migrated to lib/c/conf.zig
    // "musl/src/conf/sysconf.c", // migrated to lib/c/conf.zig
    // "musl/src/crypt/crypt_blowfish.c",
    // "musl/src/crypt/crypt.c",
    // "musl/src/crypt/crypt_des.c",
    // "musl/src/crypt/crypt_md5.c",
    // "musl/src/crypt/crypt_r.c",
    // "musl/src/crypt/crypt_sha256.c",
    // "musl/src/crypt/crypt_sha512.c",
    // "musl/src/crypt/encrypt.c",
    // "musl/src/ctype/__ctype_b_loc.c",
    // "musl/src/ctype/__ctype_get_mb_cur_max.c",
    // "musl/src/ctype/__ctype_tolower_loc.c",
    // "musl/src/ctype/__ctype_toupper_loc.c",
    // "musl/src/ctype/iswalnum.c",
    // "musl/src/ctype/iswalpha.c",
    // "musl/src/ctype/iswblank.c",
    // "musl/src/ctype/iswcntrl.c",
    // "musl/src/ctype/iswctype.c",
    // "musl/src/ctype/iswdigit.c",
    // "musl/src/ctype/iswgraph.c",
    // "musl/src/ctype/iswlower.c",
    // "musl/src/ctype/iswprint.c",
    // "musl/src/ctype/iswpunct.c",
    // "musl/src/ctype/iswspace.c",
    // "musl/src/ctype/iswupper.c",
    // "musl/src/ctype/iswxdigit.c",
    // "musl/src/ctype/towctrans.c",
    // "musl/src/ctype/wcswidth.c",
    // "musl/src/ctype/wctrans.c",
    // "musl/src/ctype/wcwidth.c",
    // "musl/src/dirent/alphasort.c",
    // "musl/src/dirent/closedir.c",
    // "musl/src/dirent/dirfd.c",
    // "musl/src/dirent/fdopendir.c",
    // "musl/src/dirent/opendir.c",
    // "musl/src/dirent/readdir.c",
    // "musl/src/dirent/readdir_r.c",
    // "musl/src/dirent/rewinddir.c",
    // "musl/src/dirent/scandir.c",
    // "musl/src/dirent/seekdir.c",
    // "musl/src/dirent/telldir.c",
    // "musl/src/dirent/versionsort.c",
    // "musl/src/env/clearenv.c", // migrated to lib/c/env.zig
    // "musl/src/env/__environ.c", // migrated to lib/c/env.zig
    // "musl/src/env/getenv.c", // migrated to lib/c/env.zig
    // "musl/src/env/__init_tls.c", // migrated to lib/c/env.zig; exports: __init_tls,__init_tp,__copy_tls,__thread_list_lock
    // "musl/src/env/__libc_start_main.c", // migrated to lib/c/env.zig
    // "musl/src/env/putenv.c", // migrated to lib/c/env.zig
    // "musl/src/env/__reset_tls.c", // migrated to lib/c/env.zig
    // "musl/src/env/secure_getenv.c", // migrated to lib/c/env.zig
    // "musl/src/env/setenv.c", // migrated to lib/c/env.zig
    // "musl/src/env/__stack_chk_fail.c", // migrated to lib/c/env.zig
    // "musl/src/env/unsetenv.c", // migrated to lib/c/env.zig
    // "musl/src/errno/__errno_location.c",
    // "musl/src/errno/strerror.c",
    // "musl/src/exit/abort.c", // migrated to lib/c/exit.zig
    // "musl/src/exit/abort_lock.c", // migrated to lib/c/exit.zig; exports: __abort_lock
    // "musl/src/exit/arm/__aeabi_atexit.c", // migrated to lib/c/exit.zig; exports: __aeabi_atexit
    // "musl/src/exit/assert.c", // migrated to lib/c/exit.zig; exports: __assert_fail
    // "musl/src/exit/atexit.c", // migrated to lib/c/exit.zig; exports: __funcs_on_exit,__cxa_finalize,__cxa_atexit,atexit,__atexit_lockptr
    // "musl/src/exit/at_quick_exit.c", // migrated to lib/c/exit.zig; exports: __funcs_on_quick_exit,at_quick_exit,__at_quick_exit_lockptr
    // "musl/src/exit/exit.c", // migrated to lib/c/exit.zig; exports: exit,__libc_exit_fini
    // "musl/src/exit/_Exit.c", // migrated to lib/c/exit.zig
    // "musl/src/exit/quick_exit.c", // migrated to lib/c/exit.zig,
    // "musl/src/fcntl/creat.c",
    // "musl/src/fcntl/fcntl.c", // migrated to lib/c/fcntl.zig
    // "musl/src/fcntl/openat.c",
    // "musl/src/fcntl/open.c",
    // "musl/src/fenv/aarch64/fenv.s", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/arm/fenv.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/arm/fenv-hf.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/fegetexceptflag.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/feholdexcept.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/fenv.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/fesetexceptflag.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/fesetround.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/feupdateenv.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/__flt_rounds.c", // migrated to lib/c/fenv.zig
    // "musl/src/fenv/hexagon/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/i386/fenv.s", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/loongarch64/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/loongarch64/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/m68k/fenv.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mips64/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mips64/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mips/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mips/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mipsn32/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/mipsn32/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/powerpc64/fenv.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/powerpc/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/powerpc/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/riscv32/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/riscv32/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/riscv64/fenv.S", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/riscv64/fenv-sf.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/s390x/fenv.c", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/x32/fenv.s", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/fenv/x86_64/fenv.s", // migrated to lib/c/fenv.zig; exports: feclearexcept,feraiseexcept,fetestexcept,fegetround,__fesetround,fegetenv,fesetenv
    // "musl/src/internal/defsysinfo.c",
    "musl/src/internal/emulate_wait4.c",
    "musl/src/internal/floatscan.c",
    "musl/src/internal/i386/defsysinfo.s",
    "musl/src/internal/intscan.c",
    // "musl/src/internal/libc.c",
    // "musl/src/internal/procfdname.c",
    "musl/src/internal/shgetc.c",
    // "musl/src/internal/syscall_ret.c",
    "musl/src/internal/vdso.c",
    // "musl/src/internal/version.c",
    // "musl/src/ipc/ftok.c",
    // "musl/src/ipc/msgctl.c",
    // "musl/src/ipc/msgget.c",
    // "musl/src/ipc/msgrcv.c",
    // "musl/src/ipc/msgsnd.c",
    // "musl/src/ipc/semctl.c", // migrated to lib/c/ipc.zig
    // "musl/src/ipc/semget.c",
    // "musl/src/ipc/semop.c",
    // "musl/src/ipc/semtimedop.c",
    // "musl/src/ipc/shmat.c",
    // "musl/src/ipc/shmctl.c",
    // "musl/src/ipc/shmdt.c",
    // "musl/src/ipc/shmget.c",
    "musl/src/ldso/aarch64/dlsym.s",
    "musl/src/ldso/aarch64/tlsdesc.s",
    "musl/src/ldso/arm/dlsym.s",
    "musl/src/ldso/arm/dlsym_time64.S",
    // "musl/src/ldso/arm/find_exidx.c", // migrated to lib/c/ldso.zig; exports: __gnu_Unwind_Find_exidx
    "musl/src/ldso/arm/tlsdesc.S",
    // "musl/src/ldso/dladdr.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dlclose.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dlerror.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dlinfo.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dl_iterate_phdr.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dlopen.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/__dlsym.c", // migrated to lib/c/ldso.zig
    // "musl/src/ldso/dlsym.c", // migrated to lib/c/ldso.zig
    "musl/src/ldso/i386/dlsym.s",
    "musl/src/ldso/i386/dlsym_time64.S",
    "musl/src/ldso/i386/tlsdesc.s",
    "musl/src/ldso/loongarch64/dlsym.s",
    "musl/src/ldso/m68k/dlsym.s",
    "musl/src/ldso/m68k/dlsym_time64.S",
    "musl/src/ldso/mips64/dlsym.s",
    "musl/src/ldso/mips/dlsym.s",
    "musl/src/ldso/mips/dlsym_time64.S",
    "musl/src/ldso/mipsn32/dlsym.s",
    "musl/src/ldso/mipsn32/dlsym_time64.S",
    "musl/src/ldso/powerpc64/dlsym.s",
    "musl/src/ldso/powerpc/dlsym.s",
    "musl/src/ldso/powerpc/dlsym_time64.S",
    "musl/src/ldso/riscv32/dlsym.s",
    "musl/src/ldso/riscv64/dlsym.s",
    "musl/src/ldso/riscv64/tlsdesc.s",
    "musl/src/ldso/s390x/dlsym.s",
    // "musl/src/ldso/tlsdesc.c", // migrated to lib/c/ldso.zig; exports: __tlsdesc_static
    "musl/src/ldso/x32/dlsym.s",
    "musl/src/ldso/x86_64/dlsym.s",
    "musl/src/ldso/x86_64/tlsdesc.s",
    // "musl/src/legacy/cuserid.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/daemon.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/err.c", // migrated to lib/c/legacy.zig; exports: vwarn,vwarnx,verr,verrx,warn,warnx,err,errx
    // "musl/src/legacy/euidaccess.c", // migrated to lib/c/legacy.zig; exports: euidaccess,eaccess
    // "musl/src/legacy/ftw.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/futimes.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/getdtablesize.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/getloadavg.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/getpagesize.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/getpass.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/getusershell.c", // migrated to lib/c/legacy.zig; exports: endusershell,setusershell,getusershell
    // "musl/src/legacy/lutimes.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/ulimit.c", // migrated to lib/c/legacy.zig
    // "musl/src/legacy/utmpx.c", // migrated to lib/c/legacy.zig; exports: endutxent,endutent,setutxent,setutent,getutxent,getutent,getutxid,getutid,getutline,getutxline,pututline,pututxline,updwtmp,updwtmpx,utmpname,utmpxname
    "musl/src/linux/adjtime.c",
    // "musl/src/linux/adjtimex.c",
    // "musl/src/linux/arch_prctl.c",
    // "musl/src/linux/brk.c",
    // "musl/src/linux/cache.c",
    // "musl/src/linux/clock_adjtime.c",
    // "musl/src/linux/clone.c",
    // "musl/src/linux/copy_file_range.c",
    // "musl/src/linux/epoll.c",
    // "musl/src/linux/eventfd.c",
    // "musl/src/linux/fanotify.c",
    // "musl/src/linux/getdents.c",
    // "musl/src/linux/getrandom.c",
    // "musl/src/linux/gettid.c",
    // "musl/src/linux/inotify.c",
    // "musl/src/linux/ioperm.c",
    // "musl/src/linux/iopl.c",
    // "musl/src/linux/klogctl.c",
    // "musl/src/linux/membarrier.c",
    // "musl/src/linux/memfd_create.c",
    // "musl/src/linux/mlock2.c",
    // "musl/src/linux/module.c",
    // "musl/src/linux/mount.c",
    // "musl/src/linux/name_to_handle_at.c",
    // "musl/src/linux/open_by_handle_at.c",
    // "musl/src/linux/personality.c",
    // "musl/src/linux/pivot_root.c",
    // "musl/src/linux/prctl.c", // migrated to lib/c/linux.zig
    // "musl/src/linux/preadv2.c",
    // "musl/src/linux/prlimit.c",
    // "musl/src/linux/process_vm.c",
    // "musl/src/linux/ptrace.c",
    // "musl/src/linux/pwritev2.c",
    // "musl/src/linux/quotactl.c",
    // "musl/src/linux/readahead.c",
    // "musl/src/linux/remap_file_pages.c",
    // "musl/src/linux/sbrk.c",
    // "musl/src/linux/sendfile.c",
    // "musl/src/linux/setfsgid.c",
    // "musl/src/linux/setfsuid.c",
    // "musl/src/linux/setgroups.c",
    // "musl/src/linux/sethostname.c",
    // "musl/src/linux/setns.c",
    // "musl/src/linux/settimeofday.c",
    // "musl/src/linux/signalfd.c",
    // "musl/src/linux/splice.c",
    // "musl/src/linux/statx.c",
    // "musl/src/linux/stime.c",
    // "musl/src/linux/swap.c",
    // "musl/src/linux/sync_file_range.c",
    // "musl/src/linux/syncfs.c",
    // "musl/src/linux/sysinfo.c",
    // "musl/src/linux/timerfd.c",
    // "musl/src/linux/unshare.c",
    // "musl/src/linux/utimes.c",
    // "musl/src/linux/vhangup.c",
    // "musl/src/linux/vmsplice.c",
    "musl/src/linux/wait3.c",
    "musl/src/linux/wait4.c",
    // "musl/src/linux/x32/sysinfo.c",
    // "musl/src/linux/xattr.c",
    // "musl/src/locale/bind_textdomain_codeset.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/catclose.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/catgets.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/catopen.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/c_locale.c", // migrated to lib/c/locale.zig; exports: __c_dot_utf8,__c_locale,__c_dot_utf8_locale
    // "musl/src/locale/dcngettext.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/duplocale.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/freelocale.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/iconv.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/iconv_close.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/langinfo.c", // migrated to lib/c/locale.zig; exports: nl_langinfo,nl_langinfo_l
    // "musl/src/locale/__lctrans.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/localeconv.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/locale_map.c", // migrated to lib/c/locale.zig; exports: __get_locale,__lctrans_impl
    // "musl/src/locale/__mo_lookup.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/newlocale.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/pleval.c", // migrated to lib/c/locale.zig; exports: __pleval
    // "musl/src/locale/setlocale.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/strfmon.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/strtod_l.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/textdomain.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/uselocale.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/wcscoll.c", // migrated to lib/c/locale.zig
    // "musl/src/locale/wcsxfrm.c", // migrated to lib/c/locale.zig
    //"musl/src/math/aarch64/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/llrint.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/llrintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/llround.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/llroundf.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/lround.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/lroundf.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/nearbyint.c", // migrated to lib/c/math.zig
    //"musl/src/math/aarch64/nearbyintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/acosh.c", // migrated to lib/c/math.zig
    //"musl/src/math/acoshl.c", // migrated to lib/c/math.zig
    //"musl/src/math/acosl.c", // migrated to lib/c/math.zig
    //"musl/src/math/arm/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/arm/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/asinf.c", // migrated to lib/c/math.zig
    //"musl/src/math/asinh.c", // migrated to lib/c/math.zig
    //"musl/src/math/asinhf.c", // migrated to lib/c/math.zig
    //"musl/src/math/asinhl.c", // migrated to lib/c/math.zig
    //"musl/src/math/asinl.c", // migrated to lib/c/math.zig
    //"musl/src/math/atan2.c", // migrated to lib/c/math.zig
    //"musl/src/math/atan2f.c", // migrated to lib/c/math.zig
    //"musl/src/math/atan2l.c", // migrated to lib/c/math.zig
    //"musl/src/math/atanh.c", // migrated to lib/c/math.zig
    //"musl/src/math/atanhf.c", // migrated to lib/c/math.zig
    //"musl/src/math/atanhl.c", // migrated to lib/c/math.zig
    //"musl/src/math/cbrtl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__cos.c", // migrated to lib/c/math.zig; exports: lgamma_r,tgamma
    //"musl/src/math/__cosdf.c", // migrated to lib/c/math.zig; exports: lgammaf_r
    //"musl/src/math/coshl.c", // migrated to lib/c/math.zig
    //"musl/src/math/erf.c", // migrated to lib/c/math.zig
    //"musl/src/math/erff.c", // migrated to lib/c/math.zig
    //"musl/src/math/erfl.c", // migrated to lib/c/math.zig
    //"musl/src/math/exp10l.c", // migrated to lib/c/math.zig
    //"musl/src/math/exp2f_data.c", // migrated to lib/c/math.zig; exports: powf
    //"musl/src/math/exp2l.c", // migrated to lib/c/math.zig
    //"musl/src/math/exp_data.c", // migrated to lib/c/math.zig; exports: pow
    //"musl/src/math/expl.c", // migrated to lib/c/math.zig
    //"musl/src/math/expm1.c", // migrated to lib/c/math.zig
    //"musl/src/math/expm1f.c", // migrated to lib/c/math.zig
    //"musl/src/math/expm1l.c", // migrated to lib/c/math.zig
    //"musl/src/math/__expo2.c", // migrated to lib/c/math.zig; exports: cosh,sinh
    //"musl/src/math/__expo2f.c", // migrated to lib/c/math.zig; exports: coshf,sinhf
    //"musl/src/math/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/fmal.c", // migrated to lib/c/math.zig
    //"musl/src/math/__fpclassify.c", // migrated to lib/c/math.zig
    //"musl/src/math/__fpclassifyf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__fpclassifyl.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/acosl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/asinf.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/asinl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/atan2f.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/atan2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/atan2.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/exp2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/exp_ld.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/expl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/expm1l.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/__invtrigl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/ldexpf.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/ldexpl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/ldexp.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/llrint.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/llrintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/llrintl.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/log10l.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/log1pf.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/log1pl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/log1p.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/log2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/logl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remainder.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remainderf.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remainderl.c", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remquof.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remquol.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/remquo.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalblnf.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalblnl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalbln.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalbnf.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalbnl.s", // migrated to lib/c/math.zig
    //"musl/src/math/i386/scalbn.s", // migrated to lib/c/math.zig
    //"musl/src/math/ilogb.c", // migrated to lib/c/math.zig
    //"musl/src/math/ilogbf.c", // migrated to lib/c/math.zig
    //"musl/src/math/ilogbl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__invtrigl.c", // migrated to lib/c/math.zig; exports: acosl,asinl,atanl
    //"musl/src/math/j0.c", // migrated to lib/c/math.zig
    //"musl/src/math/j0f.c", // migrated to lib/c/math.zig
    //"musl/src/math/j1.c", // migrated to lib/c/math.zig
    //"musl/src/math/j1f.c", // migrated to lib/c/math.zig
    //"musl/src/math/jn.c", // migrated to lib/c/math.zig
    //"musl/src/math/jnf.c", // migrated to lib/c/math.zig
    //"musl/src/math/ldexp.c", // migrated to lib/c/math.zig
    //"musl/src/math/ldexpf.c", // migrated to lib/c/math.zig
    //"musl/src/math/ldexpl.c", // migrated to lib/c/math.zig
    //"musl/src/math/lgamma.c", // migrated to lib/c/math.zig
    //"musl/src/math/lgammaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/lgammaf_r.c", // migrated to lib/c/math.zig; exports: __lgammaf_r
    //"musl/src/math/lgammal.c", // migrated to lib/c/math.zig
    //"musl/src/math/lgamma_r.c", // migrated to lib/c/math.zig; exports: __lgamma_r
    //"musl/src/math/llrint.c", // migrated to lib/c/math.zig
    //"musl/src/math/llrintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/llrintl.c", // migrated to lib/c/math.zig
    //"musl/src/math/llround.c", // migrated to lib/c/math.zig
    //"musl/src/math/llroundf.c", // migrated to lib/c/math.zig
    //"musl/src/math/llroundl.c", // migrated to lib/c/math.zig
    //"musl/src/math/log10l.c", // migrated to lib/c/math.zig
    //"musl/src/math/log1p.c", // migrated to lib/c/math.zig
    //"musl/src/math/log1pf.c", // migrated to lib/c/math.zig
    //"musl/src/math/log1pl.c", // migrated to lib/c/math.zig
    //"musl/src/math/log2l.c", // migrated to lib/c/math.zig
    //"musl/src/math/logb.c", // migrated to lib/c/math.zig
    //"musl/src/math/logbf.c", // migrated to lib/c/math.zig
    //"musl/src/math/logbl.c", // migrated to lib/c/math.zig
    //"musl/src/math/logl.c", // migrated to lib/c/math.zig
    //"musl/src/math/lround.c", // migrated to lib/c/math.zig
    //"musl/src/math/lroundf.c", // migrated to lib/c/math.zig
    //"musl/src/math/lroundl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_divzero.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_divzerof.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_invalid.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_invalidf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_invalidl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_oflow.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_oflowf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_uflow.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_uflowf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_xflow.c", // migrated to lib/c/math.zig
    //"musl/src/math/__math_xflowf.c", // migrated to lib/c/math.zig
    //"musl/src/math/nearbyint.c", // migrated to lib/c/math.zig
    //"musl/src/math/nearbyintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/nearbyintl.c", // migrated to lib/c/math.zig
    //"musl/src/math/nextafter.c", // migrated to lib/c/math.zig
    //"musl/src/math/nextafterf.c", // migrated to lib/c/math.zig
    //"musl/src/math/nextafterl.c", // migrated to lib/c/math.zig
    //"musl/src/math/nexttoward.c", // migrated to lib/c/math.zig
    //"musl/src/math/nexttowardf.c", // migrated to lib/c/math.zig
    //"musl/src/math/nexttowardl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__polevll.c", // migrated to lib/c/math.zig; exports: erfl,expl,expm1l,lgammal,log1pl
    //"musl/src/math/pow.c", // migrated to lib/c/math.zig
    //"musl/src/math/pow_data.c", // migrated to lib/c/math.zig; exports: pow
    //"musl/src/math/powerpc64/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/powerpc64/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/powerpc64/lround.c", // migrated to lib/c/math.zig
    //"musl/src/math/powerpc64/lroundf.c", // migrated to lib/c/math.zig
    //"musl/src/math/powerpc/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/powerpc/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/powf.c", // migrated to lib/c/math.zig
    //"musl/src/math/powf_data.c", // migrated to lib/c/math.zig; exports: powf
    //"musl/src/math/powl.c", // migrated to lib/c/math.zig
    //"musl/src/math/remainder.c", // migrated to lib/c/math.zig
    //"musl/src/math/remainderf.c", // migrated to lib/c/math.zig
    //"musl/src/math/remainderl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__rem_pio2.c", // migrated to lib/c/math.zig; exports: j0,j1,jn
    //"musl/src/math/__rem_pio2f.c", // migrated to lib/c/math.zig; exports: j0f,j1f,jnf
    //"musl/src/math/__rem_pio2_large.c", // migrated to lib/c/math.zig; exports: j0,j1,jn
    //"musl/src/math/__rem_pio2l.c", // migrated to lib/c/math.zig; exports: j0,j1,jn
    //"musl/src/math/remquo.c", // migrated to lib/c/math.zig
    //"musl/src/math/remquof.c", // migrated to lib/c/math.zig
    //"musl/src/math/remquol.c", // migrated to lib/c/math.zig
    //"musl/src/math/riscv32/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/riscv32/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/riscv64/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/riscv64/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/s390x/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/s390x/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/s390x/nearbyint.c", // migrated to lib/c/math.zig
    //"musl/src/math/s390x/nearbyintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/s390x/nearbyintl.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalb.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalbf.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalbln.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalblnf.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalblnl.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalbn.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalbnf.c", // migrated to lib/c/math.zig
    //"musl/src/math/scalbnl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__signbit.c", // migrated to lib/c/math.zig
    //"musl/src/math/__signbitf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__signbitl.c", // migrated to lib/c/math.zig
    //"musl/src/math/signgam.c", // migrated to lib/c/math.zig
    //"musl/src/math/significand.c", // migrated to lib/c/math.zig
    //"musl/src/math/significandf.c", // migrated to lib/c/math.zig
    //"musl/src/math/__sin.c", // migrated to lib/c/math.zig; exports: lgamma_r,tgamma
    //"musl/src/math/__sindf.c", // migrated to lib/c/math.zig; exports: lgammaf_r
    //"musl/src/math/sinh.c", // migrated to lib/c/math.zig
    //"musl/src/math/sinhf.c", // migrated to lib/c/math.zig
    //"musl/src/math/sinhl.c", // migrated to lib/c/math.zig
    //"musl/src/math/__tan.c", // migrated to lib/c/math.zig; exports: j0,j1,jn
    //"musl/src/math/__tandf.c", // migrated to lib/c/math.zig; exports: j0f,j1f,jnf
    //"musl/src/math/tanhl.c", // migrated to lib/c/math.zig
    //"musl/src/math/tgamma.c", // migrated to lib/c/math.zig
    //"musl/src/math/tgammaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/tgammal.c", // migrated to lib/c/math.zig
    //"musl/src/math/x32/acosl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/asinl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/atan2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/exp2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/expl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/expm1l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/x32/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/x32/__invtrigl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/llrintf.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/llrintl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/llrint.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/log10l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/log1pl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/log2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/logl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x32/remainderl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/acosl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/asinl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/atan2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/exp2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/expl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/expm1l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/fma.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/fmaf.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/__invtrigl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/llrint.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/llrintf.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/llrintl.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/log10l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/log1pl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/log2l.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/logl.s", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/remainderl.c", // migrated to lib/c/math.zig
    //"musl/src/math/x86_64/remquol.c", // migrated to lib/c/math.zig
    // "musl/src/misc/a64l.c",
    // "musl/src/misc/basename.c",
    // "musl/src/misc/dirname.c",
    // "musl/src/misc/fmtmsg.c",
    // "musl/src/misc/forkpty.c",
    "musl/src/misc/getauxval.c",
    // "musl/src/misc/get_current_dir_name.c",
    "musl/src/misc/getdomainname.c",
    // "musl/src/misc/getentropy.c",
    // "musl/src/misc/gethostid.c",
    // "musl/src/misc/getopt.c",
    // "musl/src/misc/getopt_long.c",
    // "musl/src/misc/getpriority.c",
    // "musl/src/misc/getresgid.c",
    // "musl/src/misc/getresuid.c",
    // "musl/src/misc/getrlimit.c",
    // "musl/src/misc/getrusage.c",
    // "musl/src/misc/getsubopt.c",
    // "musl/src/misc/initgroups.c",
    // "musl/src/misc/ioctl.c", // migrated to lib/c/misc.zig
    // "musl/src/misc/issetugid.c", // migrated to lib/c/env.zig
    // "musl/src/misc/lockf.c",
    // "musl/src/misc/login_tty.c",
    // "musl/src/misc/mntent.c",
    // "musl/src/misc/nftw.c",
    // "musl/src/misc/openpty.c",
    // "musl/src/misc/ptsname.c",
    // "musl/src/misc/pty.c",
    // "musl/src/misc/realpath.c", // migrated to lib/c/misc.zig
    // "musl/src/misc/setdomainname.c",
    // "musl/src/misc/setpriority.c",
    // "musl/src/misc/setrlimit.c",
    // "musl/src/misc/syscall.c", // migrated to lib/c/misc.zig
    // "musl/src/misc/syslog.c", // migrated to lib/c/misc.zig; exports: setlogmask,closelog,openlog,syslog,vsyslog,__syslog_lockptr
    // "musl/src/misc/wordexp.c",
    // "musl/src/mman/mmap.c",
    "musl/src/mman/mremap.c",
    // "musl/src/mman/msync.c",
    // "musl/src/mman/munmap.c",
    // "musl/src/mman/shm_open.c", // migrated to lib/c/sys/mman.zig; exports: __shm_mapname,shm_open,shm_unlink
    // "musl/src/mq/mq_close.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_getattr.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_notify.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_open.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_receive.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_send.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_setattr.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_timedreceive.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_timedsend.c", // migrated to lib/c/mq.zig
    // "musl/src/mq/mq_unlink.c", // migrated to lib/c/mq.zig
    // "musl/src/multibyte/btowc.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/c16rtomb.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/c32rtomb.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/internal.c", // helper table inlined in lib/c/multibyte.zig
    // "musl/src/multibyte/mblen.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbrlen.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbrtoc16.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbrtoc32.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbrtowc.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbsinit.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbsnrtowcs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbsrtowcs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbstowcs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/mbtowc.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wcrtomb.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wcsnrtombs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wcsrtombs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wcstombs.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wctob.c", // migrated to lib/c/multibyte.zig
    // "musl/src/multibyte/wctomb.c", // migrated to lib/c/multibyte.zig
    "musl/src/network/accept4.c",
    "musl/src/network/accept.c",
    "musl/src/network/bind.c",
    "musl/src/network/connect.c",
    "musl/src/network/dn_comp.c",
    "musl/src/network/dn_expand.c",
    "musl/src/network/dn_skipname.c",
    "musl/src/network/dns_parse.c",
    "musl/src/network/ent.c",
    "musl/src/network/ether.c",
    "musl/src/network/freeaddrinfo.c",
    "musl/src/network/gai_strerror.c",
    "musl/src/network/getaddrinfo.c",
    "musl/src/network/gethostbyaddr.c",
    "musl/src/network/gethostbyaddr_r.c",
    "musl/src/network/gethostbyname2.c",
    "musl/src/network/gethostbyname2_r.c",
    "musl/src/network/gethostbyname.c",
    "musl/src/network/gethostbyname_r.c",
    "musl/src/network/getifaddrs.c",
    "musl/src/network/getnameinfo.c",
    "musl/src/network/getpeername.c",
    "musl/src/network/getservbyname.c",
    "musl/src/network/getservbyname_r.c",
    "musl/src/network/getservbyport.c",
    "musl/src/network/getservbyport_r.c",
    "musl/src/network/getsockname.c",
    "musl/src/network/getsockopt.c",
    "musl/src/network/h_errno.c",
    "musl/src/network/herror.c",
    "musl/src/network/hstrerror.c",
    "musl/src/network/htonl.c",
    "musl/src/network/htons.c",
    "musl/src/network/if_freenameindex.c",
    "musl/src/network/if_indextoname.c",
    "musl/src/network/if_nameindex.c",
    "musl/src/network/if_nametoindex.c",
    "musl/src/network/in6addr_any.c",
    "musl/src/network/in6addr_loopback.c",
    "musl/src/network/inet_addr.c",
    "musl/src/network/inet_aton.c",
    "musl/src/network/inet_legacy.c",
    "musl/src/network/inet_ntoa.c",
    "musl/src/network/inet_ntop.c",
    "musl/src/network/inet_pton.c",
    "musl/src/network/listen.c",
    "musl/src/network/lookup_ipliteral.c",
    "musl/src/network/lookup_name.c",
    "musl/src/network/lookup_serv.c",
    "musl/src/network/netlink.c",
    "musl/src/network/netname.c",
    "musl/src/network/ns_parse.c",
    "musl/src/network/ntohl.c",
    "musl/src/network/ntohs.c",
    "musl/src/network/proto.c",
    "musl/src/network/recv.c",
    "musl/src/network/recvfrom.c",
    "musl/src/network/recvmmsg.c",
    "musl/src/network/recvmsg.c",
    "musl/src/network/res_init.c",
    "musl/src/network/res_mkquery.c",
    "musl/src/network/res_msend.c",
    "musl/src/network/resolvconf.c",
    "musl/src/network/res_query.c",
    "musl/src/network/res_querydomain.c",
    "musl/src/network/res_send.c",
    "musl/src/network/res_state.c",
    "musl/src/network/send.c",
    "musl/src/network/sendmmsg.c",
    "musl/src/network/sendmsg.c",
    "musl/src/network/sendto.c",
    "musl/src/network/serv.c",
    "musl/src/network/setsockopt.c",
    "musl/src/network/shutdown.c",
    "musl/src/network/sockatmark.c",
    "musl/src/network/socket.c",
    "musl/src/network/socketpair.c",
    // "musl/src/passwd/fgetgrent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/fgetpwent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/fgetspent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getgr_a.c", // migrated to lib/c/passwd.zig; exports: __getgr_a
    // "musl/src/passwd/getgrent_a.c", // migrated to lib/c/passwd.zig; exports: __getgrent_a
    // "musl/src/passwd/getgrent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getgrouplist.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getgr_r.c", // migrated to lib/c/passwd.zig; exports: getgrnam_r,getgrgid_r
    // "musl/src/passwd/getpw_a.c", // migrated to lib/c/passwd.zig; exports: __getpw_a
    // "musl/src/passwd/getpwent_a.c", // migrated to lib/c/passwd.zig; exports: __getpwent_a
    // "musl/src/passwd/getpwent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getpw_r.c", // migrated to lib/c/passwd.zig; exports: getpwnam_r,getpwuid_r
    // "musl/src/passwd/getspent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getspnam.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/getspnam_r.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/lckpwdf.c", // migrated to lib/c/passwd.zig; exports: lckpwdf,ulckpwdf
    // "musl/src/passwd/nscd_query.c", // migrated to lib/c/passwd.zig; exports: __nscd_query
    // "musl/src/passwd/putgrent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/putpwent.c", // migrated to lib/c/passwd.zig
    // "musl/src/passwd/putspent.c", // migrated to lib/c/passwd.zig
    // "musl/src/prng/random.c",
    // "musl/src/process/aarch64/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/process/arm/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/process/execl.c", // migrated to lib/c/process.zig
    // "musl/src/process/execle.c", // migrated to lib/c/process.zig
    // "musl/src/process/execlp.c", // migrated to lib/c/process.zig
    // "musl/src/process/execv.c", // migrated to lib/c/process.zig
    // "musl/src/process/execvp.c", // migrated to lib/c/process.zig
    // "musl/src/process/fexecve.c", // migrated to lib/c/unistd.zig
    // "musl/src/process/fork.c", // migrated to lib/c/process.zig
    // "musl/src/process/_Fork.c", // migrated to lib/c/process.zig
    // "musl/src/process/i386/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_destroy.c", // migrated to lib/c/spawn.zig
    // "musl/src/process/posix_spawnattr_getflags.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_getpgroup.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_getsigdefault.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_getsigmask.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_init.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_sched.c", // migrated to lib/c/spawn.zig; exports: posix_spawnattr_getschedparam,posix_spawnattr_setschedparam,posix_spawnattr_getschedpolicy,posix_spawnattr_setschedpolicy
    // "musl/src/process/posix_spawnattr_setflags.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_setpgroup.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_setsigdefault.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnattr_setsigmask.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawn.c", // migrated to lib/c/spawn.zig
    // "musl/src/process/posix_spawn_file_actions_addchdir.c", // migrated to lib/c/process.zig; exports: posix_spawn_file_actions_addchdir_np
    // "musl/src/process/posix_spawn_file_actions_addclose.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawn_file_actions_adddup2.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawn_file_actions_addfchdir.c", // migrated to lib/c/process.zig; exports: posix_spawn_file_actions_addfchdir_np
    // "musl/src/process/posix_spawn_file_actions_addopen.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawn_file_actions_destroy.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawn_file_actions_init.c", // migrated to lib/c/process.zig
    // "musl/src/process/posix_spawnp.c", // migrated to lib/c/spawn.zig
    // "musl/src/process/riscv64/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/process/s390x/vfork.s", // migrated to lib/c/process.zig
    "musl/src/process/system.c",
    // "musl/src/process/vfork.c", // migrated to lib/c/process.zig
    "musl/src/process/wait.c",
    "musl/src/process/waitid.c",
    "musl/src/process/waitpid.c",
    // "musl/src/process/x32/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/process/x86_64/vfork.s", // migrated to lib/c/process.zig
    // "musl/src/regex/fnmatch.c", // migrated to lib/c/regex.zig
    // "musl/src/regex/glob.c", // migrated to lib/c/regex.zig
    // "musl/src/regex/regcomp.c", // migrated to lib/c/regex.zig
    // "musl/src/regex/regerror.c", // migrated to lib/c/regex.zig
    // "musl/src/regex/regexec.c", // migrated to lib/c/regex.zig
    // "musl/src/regex/tre-mem.c", // migrated to lib/c/regex.zig; exports: regcomp,regfree
    "musl/src/sched/affinity.c",
    // "musl/src/sched/sched_cpucount.c",
    // "musl/src/sched/sched_getcpu.c",
    // "musl/src/sched/sched_getparam.c",
    // "musl/src/sched/sched_get_priority_max.c",
    // "musl/src/sched/sched_getscheduler.c",
    // "musl/src/sched/sched_rr_get_interval.c",
    // "musl/src/sched/sched_setparam.c",
    // "musl/src/sched/sched_setscheduler.c",
    // "musl/src/sched/sched_yield.c",
    //"musl/src/search/hsearch.c", // migrated to lib/c/search.zig
    //"musl/src/search/lsearch.c", // migrated to lib/c/search.zig
    //"musl/src/search/tdelete.c", // migrated to lib/c/search.zig
    //"musl/src/search/tdestroy.c", // migrated to lib/c/search.zig
    //"musl/src/search/tfind.c", // migrated to lib/c/search.zig
    //"musl/src/search/tsearch.c", // migrated to lib/c/search.zig
    //"musl/src/search/twalk.c", // migrated to lib/c/search.zig
    // "musl/src/select/poll.c",
    // "musl/src/select/ppoll.c",
    // "musl/src/select/pselect.c",
    // "musl/src/select/select.c",
    // "musl/src/setjmp/aarch64/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/aarch64/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/arm/longjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/arm/setjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    "musl/src/setjmp/hexagon/longjmp.s",
    "musl/src/setjmp/hexagon/setjmp.s",
    // "musl/src/setjmp/i386/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/i386/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/longjmp.c", // empty file
    "musl/src/setjmp/loongarch64/longjmp.S",
    "musl/src/setjmp/loongarch64/setjmp.S",
    "musl/src/setjmp/m68k/longjmp.s",
    "musl/src/setjmp/m68k/setjmp.s",
    "musl/src/setjmp/mips64/longjmp.S",
    "musl/src/setjmp/mips64/setjmp.S",
    "musl/src/setjmp/mips/longjmp.S",
    "musl/src/setjmp/mipsn32/longjmp.S",
    "musl/src/setjmp/mipsn32/setjmp.S",
    "musl/src/setjmp/mips/setjmp.S",
    // "musl/src/setjmp/powerpc64/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/powerpc64/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/powerpc/longjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/powerpc/setjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/riscv32/longjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/riscv32/setjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/riscv64/longjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/riscv64/setjmp.S", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/s390x/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/s390x/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/setjmp.c", // empty file
    // "musl/src/setjmp/x32/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/x32/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/x86_64/longjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/setjmp/x86_64/setjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/aarch64/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/aarch64/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/arm/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/arm/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/block.c", // migrated to lib/c/signal.zig; exports: __block_all_sigs,__block_app_sigs,__restore_sigs
    // "musl/src/signal/getitimer.c", // migrated to lib/c/process.zig
    "musl/src/signal/hexagon/sigsetjmp.s",
    // "musl/src/signal/i386/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/i386/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/kill.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/killpg.c", // migrated to lib/c/signal.zig
    "musl/src/signal/loongarch64/sigsetjmp.s",
    "musl/src/signal/m68k/sigsetjmp.s",
    "musl/src/signal/mips64/sigsetjmp.s",
    "musl/src/signal/mipsn32/sigsetjmp.s",
    "musl/src/signal/mips/sigsetjmp.s",
    // "musl/src/signal/powerpc64/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/powerpc64/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/powerpc/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/powerpc/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/psiginfo.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/psignal.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/raise.c", // migrated to lib/c/process.zig
    // "musl/src/signal/restore.c", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/riscv32/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/riscv64/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/s390x/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/s390x/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/setitimer.c", // migrated to lib/c/process.zig
    // "musl/src/signal/sigaction.c", // migrated to lib/c/signal.zig; exports: __get_handler_set,__eintr_valid_flag,__libc_sigaction,__sigaction,sigaction
    // "musl/src/signal/sigaddset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigaltstack.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigandset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigdelset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigemptyset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigfillset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sighold.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigignore.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/siginterrupt.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigisemptyset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigismember.c", // migrated to lib/c/signal.zig
    "musl/src/signal/siglongjmp.c",
    // "musl/src/signal/signal.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigorset.c", // migrated to lib/c/signal.zig
    "musl/src/signal/sigpause.c",
    // "musl/src/signal/sigpending.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigprocmask.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigqueue.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigrelse.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigrtmax.c", // migrated to lib/c/signal.zig; exports: __libc_current_sigrtmax
    // "musl/src/signal/sigrtmin.c", // migrated to lib/c/signal.zig; exports: __libc_current_sigrtmin
    // "musl/src/signal/sigset.c", // migrated to lib/c/signal.zig
    // "musl/src/signal/sigsetjmp.c", // empty file
    "musl/src/signal/sigsetjmp_tail.c",
    "musl/src/signal/sigsuspend.c",
    "musl/src/signal/sigtimedwait.c",
    "musl/src/signal/sigwait.c",
    "musl/src/signal/sigwaitinfo.c",
    // "musl/src/signal/x32/getitimer.c", // migrated to lib/c/process.zig
    // "musl/src/signal/x32/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/x32/setitimer.c", // migrated to lib/c/process.zig
    // "musl/src/signal/x32/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/signal/x86_64/restore.s", // migrated to lib/c/signal.zig; exports: __restore,__restore_rt
    // "musl/src/signal/x86_64/sigsetjmp.s", // migrated to lib/c/setjmp.zig (global asm)
    // "musl/src/stat/chmod.c",
    // "musl/src/stat/fchmodat.c",
    // "musl/src/stat/fchmod.c",
    // "musl/src/stat/fstatat.c",
    // "musl/src/stat/fstat.c",
    // "musl/src/stat/futimens.c",
    // "musl/src/stat/futimesat.c",
    // "musl/src/stat/lchmod.c",
    // "musl/src/stat/lstat.c",
    // "musl/src/stat/mkdirat.c",
    // "musl/src/stat/mkdir.c",
    // "musl/src/stat/mkfifoat.c",
    // "musl/src/stat/mkfifo.c",
    // "musl/src/stat/mknodat.c",
    // "musl/src/stat/mknod.c",
    // "musl/src/stat/stat.c",
    // "musl/src/stat/statvfs.c",
    // "musl/src/stat/umask.c",
    // "musl/src/stat/utimensat.c",
    // "musl/src/stat/__xstat.c",
    "musl/src/stdio/asprintf.c",
    // "musl/src/stdio/clearerr.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/dprintf.c",
    // "musl/src/stdio/ext2.c", // migrated to lib/c/stdio.zig; exports: __freadahead,__freadptr,__freadptrinc,__fseterr
    // "musl/src/stdio/ext.c", // migrated to lib/c/stdio.zig; exports: _flushlbf,__fsetlocking,__fwriting,__freading,__freadable,__fwritable,__flbf,__fbufsize,__fpending,__fpurge
    "musl/src/stdio/fclose.c",
    // "musl/src/stdio/__fclose_ca.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/__fdopen.c",
    // "musl/src/stdio/feof.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/ferror.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fflush.c",
    // "musl/src/stdio/fgetc.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fgetln.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fgetpos.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fgets.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fgetwc.c",
    "musl/src/stdio/fgetws.c",
    // "musl/src/stdio/fileno.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/flockfile.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fmemopen.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__fmodeflags.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fopen.c",
    // "musl/src/stdio/fopencookie.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__fopen_rb_ca.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fprintf.c",
    // "musl/src/stdio/fputc.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fputs.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fputwc.c",
    "musl/src/stdio/fputws.c",
    // "musl/src/stdio/fread.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/freopen.c",
    "musl/src/stdio/fscanf.c",
    // "musl/src/stdio/fseek.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/fsetpos.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/ftell.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/ftrylockfile.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/funlockfile.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/fwide.c",
    "musl/src/stdio/fwprintf.c",
    // "musl/src/stdio/fwrite.c", // migrated to lib/c/stdio.zig; exports: __fwritex,fwrite
    "musl/src/stdio/fwscanf.c",
    // "musl/src/stdio/getc.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getchar.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getchar_unlocked.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getc_unlocked.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getdelim.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getline.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/gets.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getw.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getwc.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/getwchar.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__lockfile.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/ofl_add.c",
    "musl/src/stdio/ofl.c",
    // "musl/src/stdio/open_memstream.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/open_wmemstream.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__overflow.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/pclose.c",
    // "musl/src/stdio/perror.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/popen.c",
    "musl/src/stdio/printf.c",
    "musl/src/stdio/putc.c",
    // "musl/src/stdio/putchar.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/putchar_unlocked.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/putc_unlocked.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/puts.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/putw.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/putwc.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/putwchar.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/remove.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/rename.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/rewind.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/scanf.c",
    // "musl/src/stdio/setbuf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/setbuffer.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/setlinebuf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/setvbuf.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/snprintf.c",
    "musl/src/stdio/sprintf.c",
    "musl/src/stdio/sscanf.c",
    "musl/src/stdio/stderr.c",
    "musl/src/stdio/stdin.c",
    // "musl/src/stdio/__stdio_close.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/__stdio_exit.c",
    // "musl/src/stdio/__stdio_read.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__stdio_seek.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__stdio_write.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/stdout.c",
    // "musl/src/stdio/__stdout_write.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/swprintf.c",
    "musl/src/stdio/swscanf.c",
    "musl/src/stdio/tempnam.c",
    "musl/src/stdio/tmpfile.c",
    "musl/src/stdio/tmpnam.c",
    // "musl/src/stdio/__toread.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__towrite.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/__uflow.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/ungetc.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/ungetwc.c",
    // "musl/src/stdio/vasprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vdprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vfprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vfscanf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vfwprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vfwscanf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vscanf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vsnprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vsprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vsscanf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vswprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vswscanf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vwprintf.c", // migrated to lib/c/stdio.zig
    // "musl/src/stdio/vwscanf.c", // migrated to lib/c/stdio.zig
    "musl/src/stdio/wprintf.c",
    "musl/src/stdio/wscanf.c",
    // "musl/src/stdlib/atof.c",
    // "musl/src/stdlib/ecvt.c",
    // "musl/src/stdlib/fcvt.c",
    // "musl/src/stdlib/gcvt.c",
    // "musl/src/stdlib/strtod.c",
    // "musl/src/stdlib/wcstod.c",
    // "musl/src/stdlib/wcstol.c",
    // "musl/src/string/strerror_r.c",
    // "musl/src/string/strsignal.c",
    // "musl/src/string/strverscmp.c",
    // "musl/src/string/wcscasecmp.c",
    // "musl/src/string/wcscasecmp_l.c",
    // "musl/src/string/wcsncasecmp.c",
    // "musl/src/string/wcsncasecmp_l.c",
    // "musl/src/temp/mkdtemp.c",
    // "musl/src/temp/mkostemp.c",
    // "musl/src/temp/mkostemps.c",
    // "musl/src/temp/mkstemp.c",
    // "musl/src/temp/mkstemps.c",
    // "musl/src/temp/mktemp.c",
    // "musl/src/temp/__randname.c",
    // "musl/src/termios/cfgetospeed.c",
    // "musl/src/termios/cfmakeraw.c",
    // "musl/src/termios/cfsetospeed.c",
    // "musl/src/termios/tcdrain.c",
    // "musl/src/termios/tcflow.c",
    // "musl/src/termios/tcflush.c",
    // "musl/src/termios/tcgetattr.c",
    // "musl/src/termios/tcgetsid.c",
    // "musl/src/termios/tcgetwinsize.c",
    // "musl/src/termios/tcsendbreak.c",
    // "musl/src/termios/tcsetattr.c",
    // "musl/src/termios/tcsetwinsize.c",
    // "musl/src/thread/aarch64/clone.s", // migrated to lib/c/thread.zig (global asm)
    "musl/src/thread/aarch64/__set_thread_area.s",
    "musl/src/thread/aarch64/syscall_cp.s",
    "musl/src/thread/aarch64/__unmapself.s",
    "musl/src/thread/arm/__aeabi_read_tp.s",
    "musl/src/thread/arm/atomics.s",
    "musl/src/thread/arm/clone.s",
    "musl/src/thread/arm/__set_thread_area.c",
    "musl/src/thread/arm/syscall_cp.s",
    "musl/src/thread/arm/__unmapself.s",
    // "musl/src/thread/call_once.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/clone.c", // disabled; arch-specific __clone is provided by lib/c/thread.zig or musl asm
    // "musl/src/thread/cnd_broadcast.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/cnd_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/cnd_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/cnd_signal.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/cnd_timedwait.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/cnd_wait.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/default_attr.c", // migrated to lib/c/thread.zig; exports: __default_stacksize,__default_guardsize
    "musl/src/thread/hexagon/clone.s",
    "musl/src/thread/hexagon/__set_thread_area.s",
    "musl/src/thread/hexagon/syscall_cp.s",
    "musl/src/thread/hexagon/__unmapself.s",
    // "musl/src/thread/i386/clone.s", // migrated to lib/c/thread.zig (global asm)
    "musl/src/thread/i386/__set_thread_area.s",
    "musl/src/thread/i386/syscall_cp.s",
    "musl/src/thread/i386/tls.s",
    "musl/src/thread/i386/__unmapself.s",
    "musl/src/thread/__lock.c",
    "musl/src/thread/lock_ptc.c",
    "musl/src/thread/loongarch64/clone.s",
    "musl/src/thread/loongarch64/__set_thread_area.s",
    "musl/src/thread/loongarch64/syscall_cp.s",
    "musl/src/thread/loongarch64/__unmapself.s",
    "musl/src/thread/m68k/clone.s",
    "musl/src/thread/m68k/__m68k_read_tp.s",
    "musl/src/thread/m68k/syscall_cp.s",
    "musl/src/thread/mips64/clone.s",
    "musl/src/thread/mips64/syscall_cp.s",
    "musl/src/thread/mips64/__unmapself.s",
    "musl/src/thread/mips/clone.s",
    "musl/src/thread/mipsn32/clone.s",
    "musl/src/thread/mipsn32/syscall_cp.s",
    "musl/src/thread/mipsn32/__unmapself.s",
    "musl/src/thread/mips/syscall_cp.s",
    "musl/src/thread/mips/__unmapself.s",
    // "musl/src/thread/mtx_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/mtx_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/mtx_lock.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/mtx_timedlock.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/mtx_trylock.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/mtx_unlock.c", // migrated to lib/c/thread.zig
    "musl/src/thread/powerpc64/clone.s",
    "musl/src/thread/powerpc64/__set_thread_area.s",
    "musl/src/thread/powerpc64/syscall_cp.s",
    "musl/src/thread/powerpc64/__unmapself.s",
    "musl/src/thread/powerpc/clone.s",
    "musl/src/thread/powerpc/__set_thread_area.s",
    "musl/src/thread/powerpc/syscall_cp.s",
    "musl/src/thread/powerpc/__unmapself.s",
    "musl/src/thread/pthread_atfork.c",
    // "musl/src/thread/pthread_attr_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_get.c", // migrated to lib/c/thread.zig; exports: pthread_attr_getdetachstate,pthread_attr_getguardsize,pthread_attr_getinheritsched,pthread_attr_getschedparam,pthread_attr_getschedpolicy,pthread_attr_getscope,pthread_attr_getstack,pthread_attr_getstacksize,pthread_barrierattr_getpshared,pthread_condattr_getclock,pthread_condattr_getpshared,pthread_mutexattr_getprotocol,pthread_mutexattr_getpshared,pthread_mutexattr_getrobust,pthread_mutexattr_gettype,pthread_rwlockattr_getpshared
    // "musl/src/thread/pthread_attr_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setdetachstate.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setguardsize.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setinheritsched.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setschedparam.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setschedpolicy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setscope.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setstack.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_attr_setstacksize.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrierattr_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrierattr_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrierattr_setpshared.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrier_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrier_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_barrier_wait.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_cancel.c",
    "musl/src/thread/pthread_cleanup_push.c",
    // "musl/src/thread/pthread_condattr_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_condattr_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_condattr_setclock.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_condattr_setpshared.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_cond_broadcast.c",
    "musl/src/thread/pthread_cond_destroy.c",
    "musl/src/thread/pthread_cond_init.c",
    "musl/src/thread/pthread_cond_signal.c",
    "musl/src/thread/pthread_cond_timedwait.c",
    "musl/src/thread/pthread_cond_wait.c",
    "musl/src/thread/pthread_create.c",
    // "musl/src/thread/pthread_detach.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_equal.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_getattr_np.c",
    // "musl/src/thread/pthread_getconcurrency.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_getcpuclockid.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_getname_np.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_getschedparam.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_getspecific.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_join.c",
    "musl/src/thread/pthread_key_create.c",
    // "musl/src/thread/pthread_kill.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_setprotocol.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_setpshared.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_setrobust.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutexattr_settype.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutex_consistent.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutex_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutex_getprioceiling.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_mutex_init.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_mutex_lock.c",
    // "musl/src/thread/pthread_mutex_setprioceiling.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_mutex_timedlock.c",
    "musl/src/thread/pthread_mutex_trylock.c",
    "musl/src/thread/pthread_mutex_unlock.c",
    // "musl/src/thread/pthread_once.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_rwlockattr_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_rwlockattr_init.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_rwlockattr_setpshared.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_rwlock_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_rwlock_init.c", // migrated to lib/c/thread.zig
    "musl/src/thread/pthread_rwlock_rdlock.c",
    "musl/src/thread/pthread_rwlock_timedrdlock.c",
    "musl/src/thread/pthread_rwlock_timedwrlock.c",
    "musl/src/thread/pthread_rwlock_tryrdlock.c",
    "musl/src/thread/pthread_rwlock_trywrlock.c",
    "musl/src/thread/pthread_rwlock_unlock.c",
    "musl/src/thread/pthread_rwlock_wrlock.c",
    // "musl/src/thread/pthread_self.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setattr_default_np.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setcancelstate.c", // migrated to lib/c/thread.zig; exports: __pthread_setcancelstate,pthread_setcancelstate
    // "musl/src/thread/pthread_setcanceltype.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setconcurrency.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setname_np.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setschedparam.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setschedprio.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_setspecific.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_sigmask.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/pthread_testcancel.c", // migrated to lib/c/thread.zig; exports: __pthread_testcancel,pthread_testcancel
    "musl/src/thread/riscv32/clone.s",
    "musl/src/thread/riscv32/__set_thread_area.s",
    "musl/src/thread/riscv32/syscall_cp.s",
    "musl/src/thread/riscv32/__unmapself.s",
    "musl/src/thread/riscv64/clone.s",
    "musl/src/thread/riscv64/__set_thread_area.s",
    "musl/src/thread/riscv64/syscall_cp.s",
    "musl/src/thread/riscv64/__unmapself.s",
    "musl/src/thread/s390x/clone.s",
    "musl/src/thread/s390x/__set_thread_area.s",
    "musl/src/thread/s390x/syscall_cp.s",
    "musl/src/thread/s390x/__tls_get_offset.s",
    "musl/src/thread/s390x/__unmapself.s",
    // "musl/src/thread/sem_destroy.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_getvalue.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_init.c", // migrated to lib/c/thread.zig
    "musl/src/thread/sem_open.c",
    // "musl/src/thread/sem_post.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_timedwait.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_trywait.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_unlink.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/sem_wait.c", // migrated to lib/c/thread.zig
    "musl/src/thread/__set_thread_area.c",
    "musl/src/thread/synccall.c",
    "musl/src/thread/__syscall_cp.c",
    // "musl/src/thread/syscall_cp.c", // empty file
    // "musl/src/thread/thrd_create.c", // migrated to lib/c/thread.zig
    "musl/src/thread/thrd_exit.c",
    // "musl/src/thread/thrd_join.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/thrd_sleep.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/thrd_yield.c", // migrated to lib/c/thread.zig
    "musl/src/thread/__timedwait.c",
    // "musl/src/thread/tls.c", // empty file
    "musl/src/thread/__tls_get_addr.c",
    // "musl/src/thread/tss_create.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/tss_delete.c", // migrated to lib/c/thread.zig
    // "musl/src/thread/tss_set.c", // migrated to lib/c/thread.zig
    "musl/src/thread/__unmapself.c",
    "musl/src/thread/vmlock.c",
    "musl/src/thread/__wait.c",
    // "musl/src/thread/x32/clone.s", // migrated to lib/c/thread.zig (global asm)
    "musl/src/thread/x32/__set_thread_area.s",
    "musl/src/thread/x32/syscall_cp.s",
    "musl/src/thread/x32/__unmapself.s",
    // "musl/src/thread/x86_64/clone.s", // migrated to lib/c/thread.zig (global asm)
    "musl/src/thread/x86_64/__set_thread_area.s",
    "musl/src/thread/x86_64/syscall_cp.s",
    "musl/src/thread/x86_64/__unmapself.s",
    // "musl/src/time/asctime.c", // migrated to lib/c/time.zig
    // "musl/src/time/asctime_r.c", // migrated to lib/c/time.zig
    // "musl/src/time/clock.c", // migrated to lib/c/time.zig
    // "musl/src/time/clock_getcpuclockid.c", // migrated to lib/c/time.zig
    // "musl/src/time/clock_getres.c", // migrated to lib/c/time.zig
    // "musl/src/time/clock_gettime.c", // migrated to lib/c/time.zig
    "musl/src/time/clock_nanosleep.c",
    // "musl/src/time/clock_settime.c", // migrated to lib/c/time.zig
    // "musl/src/time/ctime.c", // migrated to lib/c/time.zig
    // "musl/src/time/ctime_r.c", // migrated to lib/c/time.zig
    // "musl/src/time/difftime.c", // migrated to lib/c/time.zig
    // "musl/src/time/ftime.c", // migrated to lib/c/time.zig
    // "musl/src/time/getdate.c", // migrated to lib/c/time.zig
    // "musl/src/time/gettimeofday.c", // migrated to lib/c/time.zig
    // "musl/src/time/gmtime.c", // migrated to lib/c/time.zig
    // "musl/src/time/gmtime_r.c", // migrated to lib/c/time.zig
    // "musl/src/time/localtime.c", // migrated to lib/c/time.zig
    // "musl/src/time/localtime_r.c", // migrated to lib/c/time.zig
    // "musl/src/time/__map_file.c", // migrated to lib/c/time.zig
    // "musl/src/time/mktime.c", // migrated to lib/c/time.zig
    // "musl/src/time/__month_to_secs.c", // migrated to lib/c/time.zig
    "musl/src/time/nanosleep.c",
    // "musl/src/time/__secs_to_tm.c", // migrated to lib/c/time.zig
    // "musl/src/time/strftime.c", // migrated to lib/c/time.zig
    // "musl/src/time/strptime.c", // migrated to lib/c/time.zig
    // "musl/src/time/time.c", // migrated to lib/c/time.zig
    // "musl/src/time/timegm.c", // migrated to lib/c/time.zig
    "musl/src/time/timer_create.c",
    // "musl/src/time/timer_delete.c", // migrated to lib/c/time.zig
    // "musl/src/time/timer_getoverrun.c", // migrated to lib/c/time.zig
    // "musl/src/time/timer_gettime.c", // migrated to lib/c/time.zig
    // "musl/src/time/timer_settime.c", // migrated to lib/c/time.zig
    // "musl/src/time/times.c", // migrated to lib/c/time.zig
    // "musl/src/time/timespec_get.c", // migrated to lib/c/time.zig
    // "musl/src/time/__tm_to_secs.c", // migrated to lib/c/time.zig
    // "musl/src/time/__tz.c", // migrated to lib/c/time.zig; exports: __secs_to_zone,__tzset,tzset,__tm_to_tzname,__timezone,timezone,__daylight,daylight,__tzname,tzname,__timezone_lockptr
    // "musl/src/time/utime.c", // migrated to lib/c/time.zig
    // "musl/src/time/wcsftime.c", // migrated to lib/c/time.zig
    // "musl/src/time/__year_to_secs.c", // migrated to lib/c/time.zig
    // "musl/src/unistd/alarm.c",
    // "musl/src/unistd/faccessat.c",
    // "musl/src/unistd/fchdir.c",
    // "musl/src/unistd/fchown.c",
    // "musl/src/unistd/fdatasync.c",
    // "musl/src/unistd/fsync.c",
    // "musl/src/unistd/ftruncate.c",
    // "musl/src/unistd/getcwd.c",
    // "musl/src/unistd/gethostname.c",
    // "musl/src/unistd/getlogin.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/getlogin_r.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/isatty.c",
    // "musl/src/unistd/lseek.c",
    // "musl/src/unistd/mipsn32/lseek.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/nice.c", // migrated to lib/c/unistd.zig
    "musl/src/unistd/pause.c",
    // "musl/src/unistd/pipe2.c",
    // "musl/src/unistd/pread.c",
    // "musl/src/unistd/preadv.c",
    // "musl/src/unistd/pwrite.c",
    // "musl/src/unistd/pwritev.c",
    // "musl/src/unistd/read.c",
    // "musl/src/unistd/readlinkat.c",
    // "musl/src/unistd/readlink.c",
    // "musl/src/unistd/readv.c",
    "musl/src/unistd/setegid.c",
    "musl/src/unistd/seteuid.c",
    "musl/src/unistd/setgid.c",
    // "musl/src/unistd/setregid.c",
    "musl/src/unistd/setresgid.c",
    "musl/src/unistd/setresuid.c",
    // "musl/src/unistd/setreuid.c",
    // "musl/src/unistd/setsid.c",
    "musl/src/unistd/setuid.c",
    "musl/src/unistd/setxid.c",
    "musl/src/unistd/sleep.c",
    // "musl/src/unistd/tcgetpgrp.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/tcsetpgrp.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/truncate.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/ttyname.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/ttyname_r.c", // migrated to lib/c/unistd.zig
    // "musl/src/unistd/ualarm.c", // migrated to lib/c/unistd.zig
    "musl/src/unistd/usleep.c",
    // "musl/src/unistd/write.c",
    // "musl/src/unistd/writev.c",
    // "musl/src/unistd/x32/lseek.c", // migrated to lib/c/unistd.zig
};

/// These functions have structs or arguments with 64 bits even if `long` has 32 bits, and need other
/// syscalls or conversions then. `lib/c` has them only for targets whose `long` has 64 bits.
const long32_files = [_][]const u8{
    "musl/src/ipc/msgctl.c",
    "musl/src/ipc/semctl.c",
    "musl/src/ipc/semtimedop.c",
    "musl/src/ipc/shmctl.c",
    "musl/src/legacy/futimes.c",
    "musl/src/legacy/lutimes.c",
    "musl/src/linux/adjtimex.c",
    "musl/src/linux/clock_adjtime.c",
    "musl/src/linux/fanotify.c",
    "musl/src/linux/readahead.c",
    "musl/src/linux/settimeofday.c",
    "musl/src/linux/stime.c",
    "musl/src/linux/sync_file_range.c",
    "musl/src/linux/sysinfo.c",
    "musl/src/linux/timerfd.c",
    "musl/src/linux/utimes.c",
    "musl/src/linux/x32/sysinfo.c",
    "musl/src/misc/getrusage.c",
    "musl/src/misc/ioctl.c",
    "musl/src/select/ppoll.c",
    "musl/src/select/pselect.c",
    "musl/src/select/select.c",
    "musl/src/signal/getitimer.c",
    "musl/src/signal/setitimer.c",
    "musl/src/signal/x32/getitimer.c",
    "musl/src/signal/x32/setitimer.c",
    "musl/src/stat/futimens.c",
    "musl/src/stat/futimesat.c",
    "musl/src/stat/statvfs.c",
    "musl/src/stat/utimensat.c",
    "musl/src/thread/cnd_timedwait.c",
    "musl/src/thread/mtx_timedlock.c",
    "musl/src/thread/thrd_sleep.c",
    "musl/src/time/gettimeofday.c",
    "musl/src/unistd/alarm.c",
    "musl/src/unistd/pread.c",
    "musl/src/unistd/pwrite.c",
    "musl/src/unistd/ualarm.c",
};

const compat_time32_files = [_][]const u8{
    "musl/compat/time32/adjtime32.c",
    "musl/compat/time32/adjtimex_time32.c",
    // "musl/compat/time32/aio_suspend_time32.c", // migrated to lib/c/aio.zig
    "musl/compat/time32/clock_adjtime32.c",
    "musl/compat/time32/clock_getres_time32.c",
    "musl/compat/time32/clock_gettime32.c",
    "musl/compat/time32/clock_nanosleep_time32.c",
    "musl/compat/time32/clock_settime32.c",
    "musl/compat/time32/cnd_timedwait_time32.c",
    "musl/compat/time32/ctime32.c",
    "musl/compat/time32/ctime32_r.c",
    "musl/compat/time32/difftime32.c",
    "musl/compat/time32/fstatat_time32.c",
    "musl/compat/time32/fstat_time32.c",
    "musl/compat/time32/ftime32.c",
    "musl/compat/time32/futimens_time32.c",
    "musl/compat/time32/futimesat_time32.c",
    "musl/compat/time32/futimes_time32.c",
    "musl/compat/time32/getitimer_time32.c",
    "musl/compat/time32/getrusage_time32.c",
    "musl/compat/time32/gettimeofday_time32.c",
    "musl/compat/time32/gmtime32.c",
    "musl/compat/time32/gmtime32_r.c",
    "musl/compat/time32/localtime32.c",
    "musl/compat/time32/localtime32_r.c",
    "musl/compat/time32/lstat_time32.c",
    "musl/compat/time32/lutimes_time32.c",
    "musl/compat/time32/mktime32.c",
    // "musl/compat/time32/mq_timedreceive_time32.c", // migrated to lib/c/mq.zig
    // "musl/compat/time32/mq_timedsend_time32.c", // migrated to lib/c/mq.zig
    "musl/compat/time32/mtx_timedlock_time32.c",
    "musl/compat/time32/nanosleep_time32.c",
    "musl/compat/time32/ppoll_time32.c",
    "musl/compat/time32/pselect_time32.c",
    "musl/compat/time32/pthread_cond_timedwait_time32.c",
    "musl/compat/time32/pthread_mutex_timedlock_time32.c",
    "musl/compat/time32/pthread_rwlock_timedrdlock_time32.c",
    "musl/compat/time32/pthread_rwlock_timedwrlock_time32.c",
    "musl/compat/time32/pthread_timedjoin_np_time32.c",
    "musl/compat/time32/recvmmsg_time32.c",
    "musl/compat/time32/sched_rr_get_interval_time32.c",
    "musl/compat/time32/select_time32.c",
    "musl/compat/time32/semtimedop_time32.c",
    "musl/compat/time32/sem_timedwait_time32.c",
    "musl/compat/time32/setitimer_time32.c",
    "musl/compat/time32/settimeofday_time32.c",
    "musl/compat/time32/sigtimedwait_time32.c",
    "musl/compat/time32/stat_time32.c",
    "musl/compat/time32/stime32.c",
    "musl/compat/time32/thrd_sleep_time32.c",
    "musl/compat/time32/time32.c",
    "musl/compat/time32/time32gm.c",
    "musl/compat/time32/timerfd_gettime32.c",
    "musl/compat/time32/timerfd_settime32.c",
    "musl/compat/time32/timer_gettime32.c",
    "musl/compat/time32/timer_settime32.c",
    "musl/compat/time32/timespec_get_time32.c",
    "musl/compat/time32/utimensat_time32.c",
    "musl/compat/time32/utimes_time32.c",
    "musl/compat/time32/utime_time32.c",
    "musl/compat/time32/wait3_time32.c",
    "musl/compat/time32/wait4_time32.c",
    "musl/compat/time32/__xstat.c",
};
