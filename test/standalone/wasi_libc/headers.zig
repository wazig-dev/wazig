//! Tests of the C headers for WASI in `lib/libc/include`.

const std = @import("std");

const include_dir = "../../../lib/libc/include";

/// Headers of musl that WASI does not have, and headers that wazig had before.
const absent_headers = [_][]const u8{
    "__errno.h",
    "__wasi_snapshot.h",
    "aio.h",
    "bits/errno.h",
    "bits/ipc.h",
    "bits/kd.h",
    "bits/link.h",
    "bits/msg.h",
    "bits/ptrace.h",
    "bits/sem.h",
    "bits/shm.h",
    "bits/soundcard.h",
    "bits/statfs.h",
    "bits/termios.h",
    "bits/user.h",
    "bits/vt.h",
    "elf.h",
    "grp.h",
    "lastlog.h",
    "libintl.h",
    "link.h",
    "mntent.h",
    "net/ethernet.h",
    "net/if.h",
    "net/if_arp.h",
    "net/route.h",
    "netinet/ether.h",
    "netinet/if_ether.h",
    "paths.h",
    "pty.h",
    "pwd.h",
    "resolv.h",
    "scsi/scsi.h",
    "scsi/scsi_ioctl.h",
    "scsi/sg.h",
    "shadow.h",
    "spawn.h",
    "sys/acct.h",
    "sys/auxv.h",
    "sys/cachectl.h",
    "sys/epoll.h",
    "sys/fanotify.h",
    "sys/fsuid.h",
    "sys/inotify.h",
    "sys/io.h",
    "sys/ipc.h",
    "sys/kd.h",
    "sys/klog.h",
    "sys/membarrier.h",
    "sys/mount.h",
    "sys/msg.h",
    "sys/mtio.h",
    "sys/personality.h",
    "sys/prctl.h",
    "sys/procfs.h",
    "sys/ptrace.h",
    "sys/quota.h",
    "sys/reboot.h",
    "sys/sem.h",
    "sys/sendfile.h",
    "sys/shm.h",
    "sys/signalfd.h",
    "sys/soundcard.h",
    "sys/statfs.h",
    "sys/swap.h",
    "sys/syslog.h",
    "sys/sysmacros.h",
    "sys/termios.h",
    "sys/timerfd.h",
    "sys/ucontext.h",
    "sys/user.h",
    "sys/vfs.h",
    "sys/vt.h",
    "sys/wait.h",
    "sys/xattr.h",
    "syslog.h",
    "termios.h",
    "ucontext.h",
    "ulimit.h",
    "utmp.h",
    "utmpx.h",
    "wait.h",
    "wordexp.h",
};

/// wasi-libc declares these, but does not define them either.
const undefined_in_wasi_libc = [_][]const u8{
    "__wasilibc_enable_futex_busywait_on_current_thread",
    "__wasilibc_openat_nomode",
    "adjtimex",
    "call_once",
    "clock_adjtime",
    "cnd_broadcast",
    "cnd_destroy",
    "cnd_init",
    "cnd_signal",
    "cnd_timedwait",
    "cnd_wait",
    "ctermid",
    "cuserid",
    "endhostent",
    "endnetent",
    "endprotoent",
    "endservent",
    "err",
    "errx",
    "eventfd",
    "eventfd_read",
    "eventfd_write",
    "flock",
    "freeifaddrs",
    "gethostbyaddr_r",
    "gethostbyname2",
    "gethostbyname2_r",
    "gethostbyname_r",
    "gethostent",
    "getifaddrs",
    "getlogin",
    "getlogin_r",
    "getnetbyaddr",
    "getnetbyname",
    "getnetent",
    "getprotobynumber",
    "getprotoent",
    "getservbyname_r",
    "getservbyport_r",
    "getservent",
    "herror",
    "isastream",
    "memfd_create",
    "mincore",
    "mlock",
    "mlock2",
    "mlockall",
    "mq_close",
    "mq_getattr",
    "mq_notify",
    "mq_open",
    "mq_receive",
    "mq_send",
    "mq_setattr",
    "mq_timedreceive",
    "mq_timedsend",
    "mq_unlink",
    "mremap",
    "msync",
    "mtx_unlock",
    "munlock",
    "munlockall",
    "ns_get16",
    "ns_get32",
    "ns_initparse",
    "ns_name_uncompress",
    "ns_parserr",
    "ns_put16",
    "ns_put32",
    "ns_skiprr",
    "pthread_atfork",
    "pthread_attr_setinheritsched",
    "pthread_attr_setschedpolicy",
    "pthread_attr_setscope",
    "pthread_getaffinity_np",
    "pthread_getattr_default_np",
    "pthread_getconcurrency",
    "pthread_mutexattr_getprioceiling",
    "pthread_mutexattr_setprioceiling",
    "pthread_setaffinity_np",
    "pthread_setattr_default_np",
    "recvmmsg",
    "remap_file_pages",
    "renameat2",
    "sem_unlink",
    "sendmmsg",
    "sethostent",
    "setnetent",
    "setprotoent",
    "setservent",
    "shm_open",
    "shm_unlink",
    "sysinfo",
    "system",
    "thrd_create",
    "thrd_exit",
    "tmpfile",
    "tmpnam",
    "tss_create",
    "tss_delete",
    "ualarm",
    "verr",
    "verrx",
    "vwarn",
    "vwarnx",
    "warn",
    "warnx",
};

/// wasi-libc defines these, but wazig does not.
const undefined_in_wazig = [_][]const u8{
    "__wasilibc_futex_wait",
    "__wasilibc_futex_wake",
    "gethostbyaddr",
    "gethostbyname",
    "getprotobyname",
    "getservbyname",
    "getservbyport",
    "hstrerror",
    "mtx_destroy",
    "mtx_init",
    "mtx_lock",
    "mtx_timedlock",
    "mtx_trylock",
    "ppoll",
    "pthread_getcpuclockid",
    "pthread_mutex_setprioceiling",
    "pthread_setconcurrency",
    "pthread_setschedprio",
    "sem_close",
    "sem_destroy",
    "sem_getvalue",
    "sem_init",
    "sem_open",
    "sem_post",
    "sem_timedwait",
    "sem_trywait",
    "sem_wait",
    "thrd_join",
};

const undefined_on_preview1 = [_][]const u8{
    "__wasilibc_random",
    "__wasip3_poll_waitables",
    "pthread_getname_np",
    "pthread_setname_np",
    "thrd_yield",
};

const undefined_on_preview2 = [_][]const u8{
    // Defined, but the Preview 1 adapter of the linker does not have the import that it calls.
    "__wasi_fd_fdstat_set_rights",

    "__wasilibc_random",
    "__wasip3_poll_waitables",
    "bind",
    "connect",
    "freeaddrinfo",
    "gai_strerror",
    "getaddrinfo",
    "getnameinfo",
    "getpeername",
    "getsockname",
    "listen",
    "pthread_getname_np",
    "pthread_setname_np",
    "recvfrom",
    "sendto",
    "setsockopt",
    "socket",
    "thrd_yield",
};

const undefined_on_preview3 = [_][]const u8{
    "__h_errno_location",
    "__wasilibc_random",
};

const emulation_macros = [_][]const u8{
    "_WASI_EMULATED_GETPID",
    "_WASI_EMULATED_MMAN",
    "_WASI_EMULATED_PROCESS_CLOCKS",
    "_WASI_EMULATED_SIGNAL",
};

pub fn addTests(b: *std.Build, step: *std.Build.Step) void {
    for ([_]std.Target.Query{
        .{ .cpu_arch = .wasm32, .os_tag = .wasi },
        .{ .cpu_arch = .wasm32, .os_tag = .wasip2 },
        .{ .cpu_arch = .wasm32, .os_tag = .wasip3 },
        .{ .cpu_arch = .wasm64, .os_tag = .wasip3 },
    }) |query| {
        const os_tag = query.os_tag.?;
        const name = b.fmt("{t}-{t}", .{ query.cpu_arch.?, os_tag });

        const constants = addObject(b, b.fmt("header-constants-{s}", .{name}), query);
        constants.root_module.addCSourceFile(.{
            .file = b.path("header_constants.c"),
            .flags = &.{switch (os_tag) {
                .wasi => "-DPREVIEW=1",
                .wasip2 => "-DPREVIEW=2",
                else => "-DPREVIEW=3",
            }},
        });
        step.dependOn(&constants.step);

        const absent = addObject(b, b.fmt("absent-headers-{s}", .{name}), query);
        absent.root_module.addCSourceFile(.{ .file = absentHeadersFile(b, os_tag) });
        step.dependOn(&absent.step);

        // `setjmp.h` needs exception handling.
        var exceptions_query = query;
        exceptions_query.cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling});

        const headers = listHeaders(b, os_tag);
        for ([_][]const u8{ "c", "cpp" }) |extension| {
            const object = addObject(b, b.fmt("headers-{s}-{s}", .{ name, extension }), exceptions_query);
            if (std.mem.eql(u8, extension, "cpp")) object.root_module.link_libcpp = true;
            for (emulation_macros) |macro| object.root_module.addCMacro(macro, "");
            const files = b.addWriteFiles();
            for (headers) |header| {
                // These use types that they do not declare, also in wasi-libc.
                const first = if (std.mem.eql(u8, header, "wasi/libc-find-relpath.h") or
                    std.mem.eql(u8, header, "wasi/libc-nocwd.h")) "#include <time.h>\n" else "";
                object.root_module.addCSourceFile(.{ .file = files.add(
                    b.fmt("{s}.{s}", .{ header, extension }),
                    b.fmt("{s}#include <{s}>\n", .{ first, header }),
                ) });
            }
            step.dependOn(&object.step);
        }

        addDeclaredFunctionsTest(b, step, name, query, headers);
    }
}

fn addObject(b: *std.Build, name: []const u8, query: std.Target.Query) *std.Build.Step.Compile {
    return b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(query),
            .optimize = .debug,
            .link_libc = true,
        }),
    });
}

fn absentHeadersFile(b: *std.Build, os_tag: std.Target.Os.Tag) std.Build.LazyPath {
    var contents: std.ArrayList(u8) = .empty;
    const arena = b.graph.arena;
    for (absent_headers) |header| appendAbsentHeader(arena, &contents, header);
    if (os_tag == .wasi) appendAbsentHeader(arena, &contents, "netdb.h");
    return b.addWriteFiles().add("absent_headers.c", contents.items);
}

fn appendAbsentHeader(arena: std.mem.Allocator, contents: *std.ArrayList(u8), header: []const u8) void {
    contents.print(arena,
        \\#if __has_include(<{s}>)
        \\#error {s}
        \\#endif
        \\
    , .{ header, header }) catch @panic("OOM");
}

/// All headers that programs for this version of WASI can include.
fn listHeaders(b: *std.Build, os_tag: std.Target.Os.Tag) []const []const u8 {
    const arena = b.graph.arena;
    const io = b.graph.io;
    var headers: std.array_hash_map.String(void) = .empty;
    for ([_][]const u8{ "wazig-wasi", "generic-wasi", "generic-wasip2" }) |dir_name| {
        if (os_tag == .wasi and std.mem.eql(u8, dir_name, "generic-wasip2")) continue;
        const dir_path = b.pathJoin(&.{ include_dir, dir_name });
        b.dependOnDirectoryContents(b.path(dir_path));
        var dir = b.root.openDir(io, dir_path, .{ .iterate = true }) catch |err|
            std.debug.panic("unable to open {s}: {t}", .{ dir_path, err });
        defer dir.close(io);
        var it = dir.walk(arena) catch @panic("OOM");
        while (it.next(io) catch |err| std.debug.panic("unable to read {s}: {t}", .{ dir_path, err })) |entry| {
            const path = arena.dupe(u8, entry.path) catch @panic("OOM");
            std.mem.replaceScalar(u8, path, '\\', '/');
            switch (entry.kind) {
                .directory => b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ dir_path, path }))),
                // Only other headers include these.
                .file => if (!std.mem.startsWith(u8, path, "bits/") and !std.mem.startsWith(u8, path, "__")) {
                    headers.put(arena, path, {}) catch @panic("OOM");
                },
                else => {},
            }
        }
    }
    std.mem.sortUnstable([]const u8, headers.keys(), {}, struct {
        fn lessThan(_: void, a: []const u8, b_: []const u8) bool {
            return std.mem.lessThan(u8, a, b_);
        }
    }.lessThan);
    return headers.keys();
}

/// Links a program that uses the address of every function that the headers declare.
fn addDeclaredFunctionsTest(
    b: *std.Build,
    step: *std.Build.Step,
    name: []const u8,
    query: std.Target.Query,
    headers: []const []const u8,
) void {
    var contents: std.ArrayList(u8) = .empty;
    contents.appendSlice(b.graph.arena, "#define _GNU_SOURCE\n") catch @panic("OOM");
    for (emulation_macros) |macro| {
        contents.print(b.graph.arena, "#define {s}\n", .{macro}) catch @panic("OOM");
    }
    // `wasi/libc-find-relpath.h` and `wasi/libc-nocwd.h` need it.
    contents.appendSlice(b.graph.arena, "#include <time.h>\n") catch @panic("OOM");
    for (headers) |header| {
        // `setjmp.h` needs exception handling, and `translate-c` does not support `tgmath.h`.
        if (std.mem.eql(u8, header, "setjmp.h") or std.mem.eql(u8, header, "tgmath.h")) continue;
        contents.print(b.graph.arena, "#include <{s}>\n", .{header}) catch @panic("OOM");
    }
    const files = b.addWriteFiles();
    const all_headers = files.add("all_headers.h", contents.items);

    const translated = b.addTranslateC(.{
        .root_source_file = all_headers,
        .target = b.resolveTargetQuery(query),
        .optimize = .debug,
    });

    const generate = b.addRunArtifact(b.addExecutable(.{
        .name = "declared_functions",
        .root_module = b.createModule(.{
            .root_source_file = b.path("declared_functions.zig"),
            .target = b.graph.host,
        }),
    }));
    generate.addFileArg(translated.getOutput());
    const source = generate.addOutputFileArg("declared_functions.c");
    generate.addArg("alloca"); // Clang does not allow to use its address.
    generate.addArgs(&undefined_in_wasi_libc);
    generate.addArgs(&undefined_in_wazig);
    generate.addArgs(switch (query.os_tag.?) {
        .wasi => &undefined_on_preview1,
        .wasip2 => &undefined_on_preview2,
        else => &undefined_on_preview3,
    });

    // wazig's own linker also fails if the type of a function differs from its declaration,
    // unless it is declared as `void f(void)`.
    for ([_]bool{ true, false }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = b.fmt("declared-functions-{s}-{s}", .{ name, if (use_lld) "lld" else "no-lld" }),
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(query),
                .optimize = .debug,
                .link_libc = true,
            }),
            .use_lld = use_lld,
        });
        exe.root_module.addCSourceFile(.{ .file = source });
        exe.root_module.addIncludePath(files.getDirectory());
        // Without this, the program is not linked.
        _ = exe.getEmittedBin();
        step.dependOn(&exe.step);
    }
}
