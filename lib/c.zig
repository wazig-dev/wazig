//! Multi-target implementation of libc, providing ABI compatibility with
//! bundled libcs.
//!
//! mingw-w64 libc is not fully statically linked, so some symbols don't need
//! to be exported.

const builtin = @import("builtin");
const std = @import("std");

// Avoid dragging in the runtime safety mechanisms into this .o file, unless
// we're trying to test zigc.
pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else
    std.debug.no_panic;

/// It is possible that this libc is being linked into a different test
/// compilation, as opposed to being tested itself. In such case,
/// `builtin.link_libc` will be `true` along with `builtin.is_test`.
///
/// When we don't have a complete libc, `builtin.link_libc` will be `false` and
/// we will be missing externally provided symbols, such as `_errno` from
/// ucrtbase.dll. In such case, we must avoid analyzing otherwise exported
/// functions because it would cause undefined symbol usage.
///
/// Unfortunately such logic cannot be automatically done in this function body
/// since `func` will always be analyzed by the time we get here, so `comptime`
/// blocks will need to each check for `builtin.link_libc` and skip exports
/// when the exported functions have libc dependencies not provided by this
/// compilation unit.
pub inline fn symbol(comptime func: *const anyopaque, comptime name: []const u8) void {
    @export(func, .{
        .name = name,
        // Normally, libc goes into a static archive, making all symbols
        // overridable. However, Zig supports including the libc functions as part
        // of the Zig Compilation Unit, so to support this use case we make all
        // symbols weak.
        .linkage = .weak,
        // For WebAssembly, hidden visibility allows the symbol to be resolved to
        // other modules, but will not export it to the host runtime.
        .visibility = .hidden,
    });
}

/// Like `symbol`, for what C files of musl also define as a weak function that does nothing, or as a weak zero.
/// Those are for programs that don't need the real one. The linker takes the first of several weak definitions,
/// so the real one has to be strong. These names are reserved, so a program has no own definition of them.
pub inline fn strongSymbol(comptime pointer: *const anyopaque, comptime name: []const u8) void {
    @export(pointer, .{ .name = name, .linkage = .strong, .visibility = .hidden });
}

/// A function that another one only has to call if the program uses some part of the libc. For example,
/// `exit` calls `__stdio_exit` only if there can be a stream to flush. In musl, that is a weak reference.
/// Here, almost the whole libc is one object file, in which such a reference always finds its function.
/// Then the linker would keep that function in each program, and everything that it needs. So a function
/// that belongs to such a part, and that the program calls before the other one, sets the hook.
pub fn Hook(comptime Function: type) type {
    return struct {
        function: ?*const Function = null,

        const Self = @This();

        // Another thread can call the other function at the same time.
        // Without `volatile`, LLVM would see that there is only one function, and refer to it directly.

        pub inline fn set(hook: *Self, function: *const Function) void {
            @atomicStore(?*const Function, @as(*volatile ?*const Function, &hook.function), function, .release);
        }

        pub inline fn get(hook: *const Self) ?*const Function {
            return @atomicLoad(?*const Function, @as(*const volatile ?*const Function, &hook.function), .acquire);
        }
    };
}

/// With a shorter `long`, some functions with 64-bit times or offsets need other structs and syscalls.
/// Then `long32_files` in `src/libs/musl.zig` has musl's C files for them.
pub const has_64_bit_long = @sizeOf(c_long) == 8;

/// On these 32-bit targets, the plain names of functions with times are for 32-bit times, which old
/// programs and `std.c` use. Most are in `compat_time32_files` in `src/libs/musl.zig`. For C code, the
/// headers use other names, such as `__stat_time64`.
pub const has_time32_names = builtin.target.isMuslLibC() and switch (builtin.cpu.arch) {
    .arm, .armeb, .thumb, .thumbeb, .m68k, .mips, .mipsel, .powerpc, .x86 => true,
    .mips64, .mips64el => builtin.abi == .muslabin32,
    else => false,
};

/// The name of a function with 64-bit times. `other_name` is for `has_time32_names`.
pub fn time64(comptime name: [:0]const u8, comptime other_name: [:0]const u8) [:0]const u8 {
    return if (has_time32_names) other_name else name;
}

/// Given a low-level syscall return value, sets errno and returns `-1`, or on
/// success returns the result.
pub fn errno(syscall_return_value: usize) c_int {
    return switch (builtin.os.tag) {
        .linux => {
            const signed: isize = @bitCast(syscall_return_value);
            const casted: c_int = @intCast(signed);
            if (casted < 0) {
                @branchHint(.unlikely);
                std.c._errno().* = -casted;
                return -1;
            }
            return casted;
        },
        .windows => {
            std.c._errno().* = @backingInt(std.posix.E.NOSYS);
            return -1;
        },
        else => comptime unreachable,
    };
}

/// Like `errno`, but for syscalls that return `ssize_t` (e.g. read, write).
pub fn errnoSize(syscall_return_value: usize) isize {
    return switch (builtin.os.tag) {
        .linux => {
            const signed: isize = @bitCast(syscall_return_value);
            if (signed < 0) {
                @branchHint(.unlikely);
                std.c._errno().* = @intCast(-signed);
                return -1;
            }
            return signed;
        },
        .windows => {
            std.c._errno().* = @backingInt(std.posix.E.NOSYS);
            return -1;
        },
        else => comptime unreachable,
    };
}

pub inline fn syscallArg(value: anytype) std.os.linux.syscall_arg_t {
    const Arg = std.os.linux.syscall_arg_t;
    return switch (@typeInfo(@TypeOf(value))) {
        .int => |int| if (int.signedness == .signed)
            @bitCast(@as(@Int(.signed, @bitSizeOf(Arg)), @intCast(value)))
        else
            @intCast(value),
        .@"enum" => @intCast(@backingInt(value)),
        else => @intCast(value),
    };
}

/// Some CPUs have an old syscall that only uses the lower 16 bits of a user or group, and a new one for all of them.
pub fn idSyscall(comptime name: []const u8) std.os.linux.SYS {
    const SYS = std.os.linux.SYS;
    return if (@hasField(SYS, name ++ "32")) @field(SYS, name ++ "32") else @field(SYS, name);
}

/// Like `linux.syscall6`, but also a cancellation point: `pthread_cancel` can end the thread before the
/// syscall or while it waits. In musl's C files, this is `syscall_cp`.
pub fn syscallCp(number: std.os.linux.SYS, args: anytype) usize {
    const Arg = std.os.linux.syscall_arg_t;
    var a: [6]Arg = @splat(0);
    inline for (args, a[0..args.len]) |arg, *dest| dest.* = arg;
    if (!builtin.link_libc) return std.os.linux.syscall6(number, a[0], a[1], a[2], a[3], a[4], a[5]);
    const __syscall_cp = @extern(*const fn (Arg, Arg, Arg, Arg, Arg, Arg, Arg) callconv(.c) c_long, .{ .name = "__syscall_cp" });
    return @bitCast(@as(isize, __syscall_cp(@backingInt(number), a[0], a[1], a[2], a[3], a[4], a[5])));
}

comptime {
    _ = @import("c/crypt.zig");
    _ = @import("c/ctype.zig");
    _ = @import("c/errno.zig");
    _ = @import("c/inttypes.zig");
    if (!builtin.target.isMinGW()) {
        _ = @import("c/malloc.zig");
    }
    _ = @import("c/math.zig");
    if (builtin.target.isWasiLibC()) {
        _ = @import("c/wasi_math.zig");
        _ = @import("c/wasi_complex.zig");
    }
    _ = @import("c/pthread.zig");
    _ = @import("c/setjmp.zig");
    _ = @import("c/stdlib.zig");
    _ = @import("c/string.zig");
    _ = @import("c/strings.zig");
    _ = @import("c/wchar.zig");

    if (builtin.os.tag == .linux) {
        _ = @import("c/aio.zig");
        _ = @import("c/conf.zig");
        _ = @import("c/dirent.zig");
        _ = @import("c/env.zig");
        _ = @import("c/exit.zig");
        _ = @import("c/fcntl.zig");
        _ = @import("c/fenv.zig");
        _ = @import("c/internal.zig");
        _ = @import("c/ipc.zig");
        _ = @import("c/ldso.zig");
        _ = @import("c/legacy.zig");
        _ = @import("c/linux.zig");
        _ = @import("c/locale.zig");
        _ = @import("c/misc.zig");
        _ = @import("c/mq.zig");
        _ = @import("c/multibyte.zig");
        _ = @import("c/passwd.zig");
        _ = @import("c/process.zig");
        _ = @import("c/regex.zig");
        _ = @import("c/sched.zig");
        _ = @import("c/signal.zig");
        _ = @import("c/spawn.zig");
        _ = @import("c/search.zig");
        _ = @import("c/stat.zig");
        _ = @import("c/stdio.zig");
        _ = @import("c/stropts.zig");
        _ = @import("c/temp.zig");
        _ = @import("c/termios.zig");
        _ = @import("c/thread.zig");
        _ = @import("c/time.zig");
        _ = @import("c/unistd.zig");

        _ = @import("c/sys/capability.zig");
        _ = @import("c/sys/file.zig");
        _ = @import("c/sys/mman.zig");
        _ = @import("c/sys/reboot.zig");
        _ = @import("c/sys/select.zig");
        _ = @import("c/sys/utsname.zig");
    }
    if (builtin.target.isWasiLibC()) {
        _ = @import("c/conf.zig");
        _ = @import("c/dirent.zig");
        _ = @import("c/env.zig");
        _ = @import("c/exit.zig");
        _ = @import("c/fcntl.zig");
        _ = @import("c/fenv.zig");
        _ = @import("c/fts.zig");
        _ = @import("c/internal.zig");
        _ = @import("c/legacy.zig");
        _ = @import("c/locale.zig");
        _ = @import("c/misc.zig");
        _ = @import("c/multibyte.zig");
        _ = @import("c/network.zig");
        _ = @import("c/regex.zig");
        _ = @import("c/search.zig");
        _ = @import("c/stat.zig");
        _ = @import("c/stdio.zig");
        _ = @import("c/time.zig");
        _ = @import("c/unistd.zig");
        _ = @import("c/wasi_cloudlibc.zig");
        _ = @import("c/wasi_sources.zig");
        if (builtin.os.tag == .wasip3) {
            _ = @import("c/wasi_coop_threads.zig");
            _ = @import("c/wasi_sockets.zig");
        } else {
            _ = @import("c/wasi_thread_stub.zig");
            if (builtin.os.tag == .wasip2) {
                _ = @import("c/wasi_sockets.zig");
            }
        }
        _ = @import("c/sys/utsname.zig");
    }

    if (builtin.os.tag == .windows) {
        _ = @import("c/win32/time.zig");
        _ = @import("c/win32/signal.zig");
        _ = @import("c/win32/process.zig");
        _ = @import("c/win32/stubs.zig");
        _ = @import("c/win32/misc.zig");
    }
}
