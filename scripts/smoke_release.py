#!/usr/bin/env python3
"""Run a packaged wazig, wazigb, or wazigi release archive on this host, exactly as shipped.

CI also passes the prefix of a `zig build` instead of an archive.
"""

from __future__ import annotations

import argparse
import ctypes
import errno
import logging
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

import tzst

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
log = logging.getLogger(__name__)

ZIG_VERSION = "0.17.1"
FLAVORS = ("wazig", "wazigb", "wazigi")
WASI_TARGETS = ("wasm32-wasi", "wasm32-wasip2", "wasm32-wasip3")
P3_RUN_FLAGS = [
    "-W",
    "component-model-async=y,component-model-more-async-builtins=y",
    "-S",
    "p3=y",
]

# Packages select code paths with `builtin.zig_version`, so it must stay at the Zig release that
# this compiler is based on whatever the version of the compiler itself is.
HELLO_ZIG = """\
const std = @import("std");
const builtin = @import("builtin");
comptime {
    if (!std.mem.eql(u8, builtin.zig_version_string, "@ZIG_VERSION@")) @compileError(builtin.zig_version_string);
    if (!std.mem.eql(u8, builtin.wazig_version_string, "@VERSION@")) @compileError(builtin.wazig_version_string);
    const version = std.SemanticVersion.parse("@VERSION@") catch unreachable;
    if (builtin.wazig_version.order(version) != .eq) @compileError("wazig_version does not match its string");
}
pub fn main() void {
    std.debug.print("hello from zig\\n", .{});
}
test "arithmetic" {
    try std.testing.expectEqual(@as(u32, 42), 6 * 7);
}
"""

MIXED_ZIG = """\
const std = @import("std");
extern fn c_twice(x: c_int) c_int;
extern fn cxx_sum(x: c_int) c_int;
pub fn main() void {
    std.debug.print("c={d} c++={d}\\n", .{ c_twice(21), cxx_sum(4) });
}
"""
# Uses functions that libzigc implements in assembly, and `fork`, which takes the locks of others.
STATIC_LIBC_ZIG = """\
const std = @import("std");
extern "c" fn setjmp(buf: *[64]usize) c_int;
extern "c" fn longjmp(buf: *[64]usize, value: c_int) noreturn;
extern "c" fn fork() c_int;
extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;
var buf: [64]usize = undefined;
fn onExit() callconv(.c) void {}
fn worker(out: *u32) void {
    out.* = 7;
}
pub fn main() !void {
    _ = atexit(onExit);
    var result: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&result});
    thread.join();
    const jumps = setjmp(&buf);
    if (jumps < 3) longjmp(&buf, jumps + 1);
    const pid = fork();
    if (pid == 0) std.c._exit(5);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    std.debug.print("thread={d} jumps={d} child={d}\\n", .{ result, jumps, status >> 8 });
}
"""

# The thread uses default attributes, and the large variable needs memory before libc is ready.
STATIC_LIBC_C = """\
#include <pthread.h>
#include <stdio.h>
static _Thread_local char large[100000] = {3};
static void *worker(void *arg) { *(int *)arg = large[0]; return arg; }
int main(void) {
    pthread_attr_t attributes;
    pthread_t thread;
    int result = 0;
    if (pthread_attr_init(&attributes) || pthread_create(&thread, &attributes, worker, &result)) return 1;
    pthread_join(thread, NULL);
    printf("result=%d\\n", result);
}
"""

WASM_C_ZIG = """\
const std = @import("std");
extern fn c_twice(x: c_int) c_int;
pub fn main() void {
    std.debug.print("wasm c={d}\\n", .{c_twice(21)});
}
"""
WASM_CXX_ZIG = """\
const std = @import("std");
extern fn cxx_sum(x: c_int) c_int;
pub fn main() void {
    std.debug.print("wasm c++={d}\\n", .{cxx_sum(4)});
}
"""
# A world with a function of its own and one in an interface.
COMPONENT_WIT = """\
package example:math@0.1.0;
interface ops {
    mul: func(a: s32, b: s32) -> s32;
}
world calculator {
    export add: func(a: s32, b: s32) -> s32;
    export ops;
}
"""
COMPONENT_ZIG = """\
export fn add(a: i32, b: i32) i32 {
    return a + b;
}
export fn @"example:math/ops@0.1.0#mul"(a: i32, b: i32) i32 {
    return a * b;
}
"""
# With libc, only `_initialize` runs constructors. The libc calls use the preview1 adapter on Preview 2.
COMPONENT_C = """\
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static int *answer;
__attribute__((constructor)) static void init(void) {
    answer = malloc(sizeof(int));
    *answer = getenv("SMOKE_UNSET") == NULL && time(NULL) > 0 ? 42 : 1;
}
int c_answer(void) { return printf("from C\\n") > 0 ? *answer : 2; }
"""
COMPONENT_WITH_C_ZIG = """\
extern fn c_answer() c_int;
export fn add(a: i32, b: i32) i32 {
    return a + b;
}
export fn @"example:math/ops@0.1.0#mul"(_: i32, _: i32) i32 {
    return c_answer();
}
"""
INCOMPLETE_COMPONENT_ZIG = """\
export fn add(a: i32, b: i32) i32 {
    return a + b;
}
"""
MIXED_C = """\
#include <stdlib.h>
int c_twice(int x) { return abs(-x) * 2; }
"""
CXX11_VECTOR = """\
#include <vector>
extern "C" int cxx11_vector() {
    std::vector<int> values(3, 14);
    return values[0];
}
"""
MIXED_CXX = """\
#include <cstdint>
#include <cstring>
#include <numeric>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>
#ifdef __wasi__
static_assert(std::is_same_v<std::string, std::__2::string>);
#else
static_assert(std::is_same_v<std::string, std::__1::string>);
#endif
extern "C" int cxx_sum(int x) {
    std::vector<int> values(x);
    std::iota(values.begin(), values.end(), 1);
#ifdef __wasi__
    static_assert(sizeof(values) == 3 * sizeof(std::uintptr_t));
    std::uintptr_t layout[3];
    std::memcpy(layout, &values, sizeof(layout));
    if (layout[1] != values.size() || layout[2] != values.capacity()) return -1;
    return std::accumulate(values.begin(), values.end(), 0);
#else
    try {
        throw std::runtime_error(std::to_string(std::accumulate(values.begin(), values.end(), 0)));
    } catch (const std::exception &err) {
        return std::stoi(err.what());
    }
#endif
}
"""
# These WASI headers need support from the C parser for `wint_t` and `__BIGGEST_ALIGNMENT__`.
TRANSLATE_H = """\
#include <wchar.h>
#include <sys/socket.h>
typedef unsigned int unaligned_u32 __attribute__((aligned(1)));
struct packet { char tag; unaligned_u32 value; char payload[3]; };
static inline unsigned int packet_value(const struct packet *p) {
    return __builtin_rotateleft32(p->value, 8);
}
static inline int packet_compare(const struct packet *p, const char *other) {
    return __builtin_memcmp(p->payload, other, sizeof(p->payload));
}
"""
TRANSLATE_ZIG = """\
const std = @import("std");
const c = @import("c");
pub fn main() void {
    const p: c.struct_packet = .{ .tag = 1, .value = 0x12345678, .payload = "abc".* };
    if (c.packet_compare(&p, "abc") != 0) @panic("wrong payload");
    std.debug.print("size={d} align={d} value={x}\\n", .{
        @sizeOf(c.struct_packet), @alignOf(c.struct_sockaddr), c.packet_value(&p),
    });
}
"""
P3_TLS_DEFS_C = """\
#include <stdint.h>
_Thread_local int tls_initialized = 3;
_Thread_local int tls_zeroed;
_Alignas(16) _Thread_local uint64_t tls_wide = UINT64_C(0x1020304050607080);
_Alignas(32) _Thread_local unsigned char tls_aligned = 5;
_Thread_local int *tls_pointer;
"""
P3_TLS_USE_C = """\
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
extern _Thread_local int tls_initialized;
extern _Thread_local int tls_zeroed;
extern _Thread_local uint64_t tls_wide;
extern _Thread_local unsigned char tls_aligned;
extern _Thread_local int *tls_pointer;
static int main_value;
static int worker_value;
static void check(int ok) {
    if (!ok) abort();
}
static void *worker(void *arg) {
    (void)arg;
    check(tls_initialized == 3);
    check(tls_zeroed == 0);
    check(tls_wide == UINT64_C(0x1020304050607080));
    check(tls_aligned == 5);
    check(tls_pointer == NULL);
    tls_initialized = 99;
    tls_zeroed = 11;
    tls_wide = UINT64_C(0x8877665544332211);
    tls_aligned = 17;
    tls_pointer = &worker_value;
    return NULL;
}
int main(void) {
    check(tls_initialized == 3);
    check(tls_zeroed == 0);
    check(tls_wide == UINT64_C(0x1020304050607080));
    check(tls_aligned == 5);
    check(tls_pointer == NULL);
    tls_initialized = 50;
    tls_zeroed = 7;
    tls_wide = UINT64_C(0xa0b0c0d0e0f00112);
    tls_aligned = 9;
    tls_pointer = &main_value;
    pthread_t thread;
    check(pthread_create(&thread, NULL, worker, NULL) == 0);
    check(pthread_join(thread, NULL) == 0);
    check(tls_initialized == 50);
    check(tls_zeroed == 7);
    check(tls_wide == UINT64_C(0xa0b0c0d0e0f00112));
    check(tls_aligned == 9);
    check(tls_pointer == &main_value);
    puts("tls ok");
    return 0;
}
"""


def extract(archive: Path, dest: Path) -> None:
    with tzst.reader(archive) as tf:
        tf.extractall(dest, filter="data")


def sidecar_command(sidecar: Path, bundle: Path) -> list[str]:
    """Expand the ghr sidecar into the command its shim would run."""
    text = sidecar.read_text(encoding="utf-8")
    runtime = re.search(r'\.runtime = "([^"]+)"', text)
    args = re.search(r"\.runtimeArgs = \.\{(.*?)\n    \}", text, re.DOTALL)
    if runtime is None or args is None:
        raise ValueError(f"Unrecognized sidecar: {sidecar}")
    expanded = [arg.replace("${GHR_TOOL_DIR}", str(bundle)) for arg in re.findall(r'"([^"]*)"', args[1])]
    return [runtime[1], *expanded, str(bundle / "wazigi.wasm")]


class Smoke:
    def __init__(self, flavor: str, compiler: list[str], work: Path, version: str) -> None:
        self.flavor = flavor
        self.compiler = compiler
        self.work = work
        self.version = version
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("ZIG_")}

    def run(self, cmd: list[str], cwd: Path | None = None) -> str:
        """Run cmd and return its combined output."""
        log.info("$ %s", " ".join(cmd))
        result = subprocess.run(
            cmd, cwd=cwd or self.work, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        if result.returncode != 0:
            raise RuntimeError(f"Exit status {result.returncode} from {cmd}:\n{result.stdout}")
        return result.stdout

    def run_failing(self, cmd: list[str], cwd: Path | None = None) -> str:
        """Run cmd, which has to fail, and return its combined output."""
        log.info("$ %s", " ".join(cmd))
        result = subprocess.run(
            cmd, cwd=cwd or self.work, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        if result.returncode == 0:
            raise RuntimeError(f"Expected {cmd} to fail:\n{result.stdout}")
        return result.stdout

    def expect(self, output: str, needle: str) -> None:
        if needle not in output:
            raise RuntimeError(f"Expected {needle!r} in output:\n{output}")

    def identity(self) -> None:
        actual = self.run([*self.compiler, "version"]).strip()
        if actual != ZIG_VERSION:
            raise RuntimeError(f"Expected version {ZIG_VERSION!r}, got {actual!r}")
        env = self.run([*self.compiler, "env"])
        self.expect(env, f'.version = "{ZIG_VERSION}"')
        self.expect(env, f'.wazig_version = "{self.version}"')
        source = HELLO_ZIG.replace("@ZIG_VERSION@", ZIG_VERSION).replace("@VERSION@", self.version)
        (self.work / "hello.zig").write_text(source, encoding="utf-8")

    def linux_executable(self) -> None:
        """Cross-compile to this Linux host from the sandbox, where the compiler cannot run the result."""
        target = f"{platform.machine()}-linux"
        self.run([*self.compiler, "build-exe", "hello.zig", "-target", target, "-femit-bin=hello"])
        (self.work / "hello").chmod(0o755)  # WASI cannot set the executable bit.
        self.expect(self.run([str(self.work / "hello")]), "hello from zig")

    def concurrent_processes(self) -> None:
        """WASI has no file locks, but processes with the same new cache must not use files that are not finished."""
        folder = self.work / "concurrent"
        folder.mkdir()
        shutil.copy(self.work / "hello.zig", folder)
        cmd = [*self.compiler, "build-exe", "hello.zig", "-target", "x86_64-linux"]
        log.info("$ %s (4 processes)", " ".join(cmd))
        processes = [
            subprocess.Popen(
                [*cmd, f"-femit-bin=hello{i}"],
                cwd=folder,
                env=self.env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            for i in range(4)
        ]
        outputs = [process.communicate()[0] for process in processes]
        for process, output in zip(processes, outputs, strict=True):
            if process.returncode != 0:
                raise RuntimeError(f"Exit status {process.returncode} from {process.args}:\n{output}")

    def native(self) -> None:
        exe = "hello.exe" if os.name == "nt" else "hello"
        self.run([*self.compiler, "build-exe", "hello.zig", f"-femit-bin={exe}"])
        self.expect(self.run([str(self.work / exe)]), "hello from zig")
        self.run([*self.compiler, "test", "hello.zig"])
        if os.name == "nt":
            # Wazig's own linkers map their output file, which Windows has to close to move it into the cache.
            for target, linker in (("x86_64-windows", []), ("x86_64-linux", ["-fnew-linker", "--test-no-exec"])):
                self.run([*self.compiler, "test", "hello.zig", "-fno-llvm", "-target", target, *linker])

        project = self.work / "project"
        project.mkdir()
        self.run([*self.compiler, "init"], cwd=project)
        manifest = (project / "build.zig.zon").read_text(encoding="utf-8")
        self.expect(manifest, f'.minimum_zig_version = "{ZIG_VERSION}"')
        self.expect(self.run([*self.compiler, "build", "run"], cwd=project), "codebase")
        self.run([*self.compiler, "build", "test"], cwd=project)

    def static_libc(self) -> None:
        (self.work / "static.zig").write_text(STATIC_LIBC_ZIG, encoding="utf-8")
        for mode in ("Debug", "ReleaseSafe"):
            self.run(
                [*self.compiler, "build-exe", "static.zig", "-lc", "-target", f"{platform.machine()}-linux-musl"]
                + [f"-O{mode}", "-femit-bin=static"]
            )
            self.expect(self.run([str(self.work / "static")]), "thread=7 jumps=3 child=5")

        (self.work / "static.c").write_text(STATIC_LIBC_C, encoding="utf-8")
        self.run([*self.compiler, "cc", "-target", f"{platform.machine()}-linux-musl", "static.c", "-o", "static"])
        self.expect(self.run([str(self.work / "static")]), "result=3")

        for target, mode in (("arm-linux-musleabihf", "ReleaseSmall"), ("x86-linux-musl", "Debug")):
            self.run([*self.compiler, "build-exe", "hello.zig", "-lc", "-target", target, f"-O{mode}", "-femit-bin=hello"])
        if platform.machine() == "x86_64":
            try:
                self.expect(self.run([str(self.work / "hello")]), "hello from zig")
            except OSError as error:
                if error.errno != errno.ENOEXEC:  # Some kernels cannot run 32-bit programs.
                    raise

    def mixed_languages(self, wasmtime: str | None) -> None:
        (self.work / "mixed.zig").write_text(MIXED_ZIG, encoding="utf-8")
        (self.work / "mixed.c").write_text(MIXED_C, encoding="utf-8")
        (self.work / "mixed.cpp").write_text(MIXED_CXX, encoding="utf-8")
        (self.work / "cxx11.cpp").write_text(CXX11_VECTOR, encoding="utf-8")
        self.run([*self.compiler, "c++", "-std=c++11", "-c", "cxx11.cpp", "-o", "cxx11.o"])
        exe = "mixed.exe" if os.name == "nt" else "mixed"
        for mode in ("Debug", "ReleaseFast"):
            self.run(
                [*self.compiler, "build-exe", "mixed.zig", "mixed.c", "mixed.cpp", "-lc", "-lc++", f"-O{mode}"]
                + [f"-femit-bin={exe}"]
            )
            self.expect(self.run([str(self.work / exe)]), "c=42 c++=10")

        # `wasi` below covers the self-hosted backend. These use the defaults: LLVM and libc.
        (self.work / "wasm.zig").write_text(WASM_C_ZIG, encoding="utf-8")
        (self.work / "wasm-cxx.zig").write_text(WASM_CXX_ZIG, encoding="utf-8")
        for target in WASI_TARGETS:
            self.run(
                [
                    *self.compiler,
                    "c++",
                    "-target",
                    target,
                    "-std=c++11",
                    "-fno-exceptions",
                    "-c",
                    "cxx11.cpp",
                    "-o",
                    "cxx11.o",
                ]
            )
            for sources, expected in (
                (["hello.zig"], "hello from zig"),
                (["wasm.zig", "mixed.c", "-lc"], "wasm c=42"),
                (["wasm-cxx.zig", "-lc++", "-cflags", "-fno-exceptions", "--", "mixed.cpp"], "wasm c++=10"),
            ):
                self.run(
                    [*self.compiler, "build-exe", *sources, "-target", target, "-OReleaseSafe", "-femit-bin=default.wasm"]
                )
                self.run_wasm(wasmtime, target, "default.wasm", expected)

    def translate_c(self, wasmtime: str | None) -> None:
        (self.work / "translate.h").write_text(TRANSLATE_H, encoding="utf-8")
        (self.work / "translate.zig").write_text(TRANSLATE_ZIG, encoding="utf-8")
        for target in WASI_TARGETS:
            cmd = [*self.compiler, "translate-c", "translate.h", "-lc", "-target", target]
            log.info("$ %s > c.zig", " ".join(cmd))
            with (self.work / "c.zig").open("wb") as output:
                subprocess.run(cmd, cwd=self.work, env=self.env, stdout=output, check=True)
            self.run(
                [*self.compiler, "build-exe", "-target", target, "-fno-llvm", "-fno-lld", "-femit-bin=translate.wasm"]
                + ["--dep", "c", "-Mroot=translate.zig", "-Mc=c.zig"]
            )
            self.run_wasm(wasmtime, target, "translate.wasm", "size=8 align=16 value=34567812")

    def cc_cache(self) -> None:
        """The cache must not reuse an object if the language, or a file with options, changed."""
        folder = self.work / "cache"
        folder.mkdir()
        (folder / "language.c").write_text(
            '#ifdef __cplusplus\nextern "C" int is_cxx;\nint is_cxx;\n#else\nint is_c;\n#endif\n', encoding="utf-8"
        )
        for language, symbol in (("c", b"is_c\0"), ("c++", b"is_cxx\0"), ("c", b"is_c\0")):
            self.run([*self.compiler, "cc", "-x", language, "-c", "language.c", "-o", "language.o"], cwd=folder)
            if symbol not in (folder / "language.o").read_bytes():
                raise RuntimeError(f"-x {language} reused the object of another language")

        (folder / "name.c").write_text("int NAME;\n#ifdef OTHER\nint OTHER;\nint THIRD;\n#endif\n", encoding="utf-8")
        (folder / "outer.rsp").write_text("@inner.rsp\n", encoding="utf-8")
        # Names in a configuration file are relative to its folder. The comment has no newline.
        (folder / "config").mkdir()
        (folder / "outer.cfg").write_text("@config/middle.cfg\n# end", encoding="utf-8")
        (folder / "config" / "middle.cfg").write_text(
            "@inner.cfg @<CFGDIR>other.cfg -Wp,@<CFGDIR>third.rsp\n", encoding="utf-8"
        )
        (folder / "named.rsp").write_text("--config-user-dir=config --config=named.cfg\n", encoding="utf-8")
        target = ["-target", "x86_64-linux-musl"]
        with_response = ["build-obj", *target, "-cflags", "@outer.rsp", "--", "name.c", "-femit-bin=name.o"]
        with_name = ["build-obj", *target, "-cflags", "@named.rsp", "--", "name.c", "-femit-bin=name.o"]
        cc = ["cc", *target, "-c", "name.c", "-o", "name.o"]
        with_config = [*cc, "--config=./outer.cfg"]
        options = (
            ("inner.rsp", "NAME", with_response),
            ("direct.rsp", "NAME", [*cc, "-Xclang=@direct.rsp"]),
            ("config/inner.cfg", "NAME", with_config),
            ("config/other.cfg", "OTHER", with_config),
            ("config/third.rsp", "THIRD", with_config),
            ("config/named.cfg", "NAME", with_name),
        )
        for path, macro, _ in options:
            (folder / path).write_text(f"-D{macro}=before\n", encoding="utf-8")
        for path, macro, command in options:
            self.run([*self.compiler, *command], cwd=folder)
            (folder / path).write_text(f"-D{macro}=after_{macro}\n", encoding="utf-8")
            self.run([*self.compiler, *command], cwd=folder)
            if f"after_{macro}".encode() not in (folder / "name.o").read_bytes():
                raise RuntimeError(f"{command} reused the object from before {path} changed")

        # `run` also reuses the program.
        (folder / "main.c").write_text(
            '#include <stdio.h>\nint main(void) { printf("value=%s\\n", VALUE); }\n', encoding="utf-8"
        )
        for value in ("first", "second"):
            (folder / "inner.rsp").write_text(f"'-DVALUE=\"{value}\"'\n", encoding="utf-8")
            command = [*self.compiler, "run", "-lc", "-cflags", "@outer.rsp", "--", "main.c"]
            self.expect(self.run(command, cwd=folder), f"value={value}")

        # A change of `other.c` compiles the program again, but takes `main.c` from the cache. The
        # program still depends on the header.
        (folder / "main.c").write_text(
            '#include <stdio.h>\n#include "value.h"\nint other(void);\n'
            'int main(void) { printf("header=%d other=%d\\n", VALUE, other()); }\n',
            encoding="utf-8",
        )
        for header, other in ((1, 1), (1, 2), (2, 2)):
            (folder / "value.h").write_text(f"#define VALUE {header}\n", encoding="utf-8")
            (folder / "other.c").write_text(f"int other(void) {{ return {other}; }}\n", encoding="utf-8")
            command = [*self.compiler, "run", "-lc", "main.c", "other.c"]
            self.expect(self.run(command, cwd=folder), f"header={header} other={other}")

    def cc_wasi_target_names(self) -> None:
        (self.work / "target.c").write_text("int value;\n", encoding="utf-8")
        (self.work / "target.cpp").write_text("int value;\n", encoding="utf-8")
        (self.work / "target-link.c").write_text("int main(void) { return 0; }\n", encoding="utf-8")
        (self.work / "target.rsp").write_text(
            "--target=wasm32-unknown-wasip2 -c target.c -o target-rsp.o\n",
            encoding="utf-8",
        )
        self.run([*self.compiler, "cc", "@target.rsp"])
        self.run(
            [*self.compiler, "c++", "--target=wasm64-unknown-wasip3", "-E", "target.cpp", "-o", "target.i"]
        )
        self.run([*self.compiler, "cc", "--target=wasm32-wasip1", "-S", "target.c", "-o", "target.s"])
        self.run([*self.compiler, "cc", "--target=wasm64-unknown-wasi-musl", "-c", "target.c", "-o", "target.o"])
        self.run([*self.compiler, "cc", "--target=wasm32-unknown-wasip2", "--version"])
        threads = "--target=wasm32-wasip1-threads"
        self.run([*self.compiler, "cc", threads, "--target=wasm32-wasip2", "-c", "target.c", "-o", "target.o"])
        error_output = self.run_failing(
            [*self.compiler, "cc", threads, "-c", "target.c"]
        )
        self.expect(error_output, "threads on WASI Preview 1 are not supported")
        for target in ("wasm32-wasip1", "wasm32-wasip2", "wasm32-wasip3"):
            self.run([*self.compiler, "cc", f"--target={target}", "target-link.c", "-lm", "-o", "target-link.wasm"])

        (self.work / "empty.rsp").write_text("# no arguments\n", encoding="utf-8")
        self.run([*self.compiler, "cc", "@empty.rsp", "-c", "target.c", "-o", "empty-top.o"])
        (self.work / "empty-first.rsp").write_text(
            "@empty.rsp -c target.c -o empty-first.o\n",
            encoding="utf-8",
        )
        self.run([*self.compiler, "cc", "@empty-first.rsp"])
        (self.work / "empty-last.rsp").write_text(
            "target.c -c -o empty-last.o @empty.rsp\n",
            encoding="utf-8",
        )
        self.run([*self.compiler, "cc", "@empty-last.rsp"])

        (self.work / "output-option.rsp").write_text("-c target.c -o\n", encoding="utf-8")
        self.run([*self.compiler, "cc", "@output-option.rsp", "output-after.rsp.o"])
        (self.work / "only-output-option.rsp").write_text("-o\n", encoding="utf-8")
        self.run([*self.compiler, "cc", "-c", "target.c", "@only-output-option.rsp", "only-output.o"])
        (self.work / "output-value.rsp").write_text("nested-output.o\n", encoding="utf-8")
        self.run(
            [
                *self.compiler,
                "cc",
                "-c",
                "target.c",
                "@only-output-option.rsp",
                "@output-value.rsp",
            ]
        )
        (self.work / "only-xlinker.rsp").write_text("-Xlinker\n", encoding="utf-8")
        self.run(
            [
                *self.compiler,
                "cc",
                "--target=wasm32-wasip1",
                "target-link.c",
                "@only-xlinker.rsp",
                "--gc-sections",
                "-o",
                "xlinker-after.rsp.wasm",
            ]
        )

        (self.work / "recursive.rsp").write_text("@recursive.rsp\n", encoding="utf-8")
        self.expect(
            self.run_failing([*self.compiler, "cc", "@recursive.rsp"]),
            "recursive expansion of: recursive.rsp",
        )
        (self.work / "recursive-a.rsp").write_text("@recursive-b.rsp\n", encoding="utf-8")
        (self.work / "recursive-b.rsp").write_text("@recursive-a.rsp\n", encoding="utf-8")
        self.expect(
            self.run_failing([*self.compiler, "cc", "@recursive-a.rsp"]),
            "recursive expansion of: recursive-a.rsp",
        )

        (self.work / "missing-value.rsp").write_text("-MF\n", encoding="utf-8")
        self.run(
            [
                *self.compiler,
                "cc",
                "-MD",
                "@missing-value.rsp",
                "deps.d",
                "-c",
                "target.c",
                "-o",
                "deps.o",
            ]
        )
        if not (self.work / "deps.d").is_file():
            raise FileNotFoundError("deps.d")
        self.expect(self.run_failing([*self.compiler, "cc", "-MF"]), 'expected parameter after "-MF"')

        # A value that starts with @ is only a response file if that file exists.
        self.run(
            [
                *self.compiler,
                "cc",
                "--target=aarch64-macos",
                "-shared",
                "target.c",
                "-install_name",
                "@rpath/libvalue.dylib",
                "-Xlinker",
                "-rpath",
                "-Xlinker",
                "@loader_path/value",
                "-o",
                "libvalue.dylib",
            ]
        )
        library = (self.work / "libvalue.dylib").read_bytes()
        for value in (b"@rpath/libvalue.dylib", b"@loader_path/value"):
            if value not in library:
                raise RuntimeError(f"libvalue.dylib does not contain {value!r}")

    def cc_headers(self, wasmtime: str | None) -> None:
        """-nostdlib and -nostdlib++ only matter for linking, and -nostdinc only for the headers."""
        (self.work / "nostdlib.c").write_text(
            "#include <stdlib.h>\n#include <string.h>\n"
            "int parse(const char *text) { char copy[16]; strcpy(copy, text); return atoi(copy); }\n",
            encoding="utf-8",
        )
        (self.work / "nostdlib.cpp").write_text(
            '#include <cstdio>\n#include <vector>\nextern "C" int parse(const char *);\n'
            'int main() { std::vector<int> n = {parse("40"), 2}; std::printf("nostdlib=%d\\n", n[0] + n[1]); }\n',
            encoding="utf-8",
        )
        (self.work / "nostdlib.zig").write_text(
            'comptime { if (@import("builtin").link_libc) @compileError("-nostdlib linked libc"); }\n',
            encoding="utf-8",
        )
        (self.work / "builtin-headers.c").write_text(
            "#include <limits.h>\n#include <stddef.h>\n#include <stdint.h>\nsize_t size = INT_MAX;\n", encoding="utf-8"
        )
        # A program can bring its own libraries, which may not work together with other headers.
        for path, text in (
            ("own-libc/stdlib.h", "enum { own_libc = 1 };\n"),
            ("own-libc/features.h", "#error for the own libc only\n"),
            ("own-libcxx/cstddef", "#include <stddef.h>\n"),
            (
                "own-libcxx/vector",
                "#include <cstddef>\n#include <stdlib.h>\nenum { own_libcxx = 1 };\n"
                "#ifdef _LIBCPP_VERSION\n#error found libc++\n#endif\n",
            ),
        ):
            (self.work / path).parent.mkdir(exist_ok=True)
            (self.work / path).write_text(text, encoding="utf-8")
        (self.work / "own-libc.c").write_text(
            "#include <limits.h>\n#include <stdlib.h>\nint value = own_libc;\n", encoding="utf-8"
        )
        (self.work / "own-libcxx.cpp").write_text("#include <vector>\nint value = own_libcxx;\n", encoding="utf-8")

        wasi_targets = ("wasm32-wasip1", "wasm32-wasip2", "wasm32-wasip3")
        for target in (*wasi_targets, "x86_64-linux-musl", "aarch64-macos", "x86_64-windows-gnu"):
            objects = []
            for source, compiler, option, hidden in (
                ("nostdlib.c", ["cc"], "-nostdlib", ("-nostdinc", "-nostdlibinc")),
                ("nostdlib.cpp", ["c++", "-fno-exceptions"], "-nostdlib", ("-nostdinc", "-nostdlibinc", "-nostdinc++")),
                ("nostdlib.cpp", ["c++", "-fno-exceptions"], "-nostdlib++", ("-nostdinc++",)),
            ):
                command = [*self.compiler, *compiler, f"--target={target}", source]
                for mode in ("-S", "-E", "-c") if target in wasi_targets else ("-c",):
                    output = f"{source}{option}{mode}.o"
                    self.run([*command, option, mode, "-o", output])
                objects.append(output)
                for hide_headers in hidden:
                    for options in ([option, hide_headers], [hide_headers]):
                        self.expect(self.run_failing([*command, "-c", *options]), "file not found")
            command = [*self.compiler, "cc", f"--target={target}", "-c", "-o", "headers.o"]
            self.run([*command, "-nostdinc", "builtin-headers.c"])
            if target not in (*wasi_targets, "aarch64-macos"):  # libc is always linked for macOS.
                self.run([*command, "-nostdlib", "-isystem", "own-libc", "own-libc.c"])
            command[len(self.compiler)] = "c++"
            self.run([*command, "-nostdinc++", "nostdlib.c"])
            self.run([*command, "-nostdlib++", "-I", "own-libcxx", "own-libcxx.cpp"])

            if target in ("aarch64-macos", "x86_64-windows-gnu"):
                continue
            # The functions of the stack protector are in compiler_rt, which -nostdlib leaves out of a program.
            for options, expected in (
                (["-nostdlib"], False),
                (["-nostdlib", "-fstack-protector"], True),
                (["-nostdlib++"], True),
            ):
                command = [*self.compiler, "cc", f"--target={target}", *options, "-c", "nostdlib.c", "-o", "protector.o"]
                self.run(command)
                if (b"__stack_chk" in (self.work / "protector.o").read_bytes()) != expected:
                    raise RuntimeError(f"Stack protector with {options} for {target}: expected {expected}")
            self.run([*self.compiler, "cc", f"--target={target}", "-c", "-nostdlib", "nostdlib.zig", "-o", "zig.o"])

            link = [*self.compiler, "c++", f"--target={target}", "-fno-exceptions", "-o", "nostdlib.wasm"]
            if target in wasi_targets:
                for cxx_object in objects[1:]:
                    self.run([*link, objects[0], cxx_object])
                    self.run_wasm(wasmtime, target, "nostdlib.wasm", "nostdlib=42")
                # -nostdinc hides the headers, but libc is still linked.
                self.run([*link, "-nostdinc", *objects[:2], "builtin-headers.c"])
                self.run_wasm(wasmtime, target, "nostdlib.wasm", "nostdlib=42")
            # Compiling and linking with one command gives the same errors.
            keep_parse = "-Wl,--no-entry,--export=parse" if target in wasi_targets else "-Wl,-e,parse"
            for inputs in (objects[:2], ["nostdlib.c", "nostdlib.cpp"]):
                self.expect(self.run_failing([*link, *inputs, "-nostdlib", keep_parse]), ": atoi")
                self.expect(self.run_failing([*link, *inputs, "-nostdlib++"]), ": operator new")

    def cc_preprocess_several_files(self) -> None:
        """-E and -M write the results of several files to stdout, in the order of the files."""
        for name, header in (("first.cpp", "vector"), ("second.cpp", "stdlib.h"), ("broken.cpp", "missing.h")):
            (self.work / name).write_text(
                f"#include <{header}>\nint in_{name.removesuffix('.cpp')};\n", encoding="utf-8"
            )
        for target in ("wasm32-wasip2", "x86_64-linux-musl", "x86_64-windows-gnu"):
            command = [*self.compiler, "c++", f"--target={target}", "-fno-exceptions"]
            for mode, first, second in (("-E", "int in_first;", "int in_second;"), ("-M", "first.o:", "second.o:")):
                output = self.run([*command, mode, "first.cpp", "second.cpp", "-lmissing"])
                if not -1 < output.find(first) < output.find(second):
                    raise RuntimeError(f"Expected {first!r} before {second!r} in output:\n{output}")
            # Like Clang, go on after a failure.
            for broken, error in (("broken.cpp", "'missing.h' file not found"), ("missing.cpp", "no such file")):
                output = self.run_failing([*command, "-E", broken, "second.cpp"])
                self.expect(output, error)
                self.expect(output, "int in_second;")
            for path in ("several.i", "/dev/null"):
                self.expect(
                    self.run_failing([*command, "-E", "first.cpp", "second.cpp", "-o", path]),
                    "cannot specify -o when generating multiple output files",
                )

    def cc_compile_several_files(self) -> None:
        """-c and -S write one output file for each input file."""
        folder = self.work / "several"
        folder.mkdir()
        (folder / "one.c").write_text("#include <stdlib.h>\nint symbol_one(void) { return 1; }\n", encoding="utf-8")
        (folder / "two.cpp").write_text('extern "C" int symbol_two() { return 2; }\n', encoding="utf-8")
        (folder / "broken.c").write_text("#error broken\n", encoding="utf-8")
        (folder / "asm.S").write_text("symbol_asm = 1\n", encoding="utf-8")

        (folder / "one.h").write_text("int symbol_header(void);\n", encoding="utf-8")
        sources = {path.name for path in folder.iterdir()}

        def outputs(options: list[str], status: str = "") -> dict[str, bytes]:
            for path in folder.iterdir():
                if path.name not in sources:
                    path.unlink()
            command = [*self.compiler, "cc", *options]
            if status:
                result = subprocess.run(command, cwd=folder, env=self.env, capture_output=True, text=True)
                if result.returncode == 0:
                    raise RuntimeError(f"Expected {command} to fail")
                self.expect(result.stderr, status)
            else:
                self.run(command, cwd=folder)
            names = {path.name for path in folder.iterdir()} - sources
            return {name: (folder / name).read_bytes() for name in sorted(names)}

        for target, ext in (
            ("wasm32-wasip2", "o"),
            ("x86_64-linux-musl", "o"),
            ("aarch64-macos", "o"),
            ("x86_64-windows-gnu", "obj"),
        ):
            command = [f"--target={target}", "one.c", "two.cpp"]
            for options, extensions in (
                (["-c"], [ext]),
                (["-c", "-MD", "-lmissing"], ["d", ext]),
                (["-S"], ["s"]),
                (["-S", "-emit-llvm"], ["ll"]),
                (["-c", "-emit-llvm"], ["bc"]),
            ):
                files = outputs([*command, *options])
                if list(files) != [f"{name}.{extension}" for name in ("one", "two") for extension in extensions]:
                    raise RuntimeError(f"Unexpected outputs of {options} for {target}: {list(files)}")
                for name in ("one", "two"):
                    symbols = files[f"{name}.{extensions[-1]}"]
                    other = "two" if name == "one" else "one"
                    if f"symbol_{name}".encode() not in symbols or f"symbol_{other}".encode() in symbols:
                        raise RuntimeError(f"Wrong content of {name}.{extensions[-1]} with {options} for {target}")
            files = outputs([f"--target={target}", "-c", "one.c", "broken.c", "two.cpp"], "error: broken")
            if list(files) != [f"one.{ext}", f"two.{ext}"]:
                raise RuntimeError(f"A broken file must not stop the others for {target}")
            outputs([*command, "-S", "-o", "both.s"], "cannot specify -o when generating multiple output files")
            for options in (["-c", "two.cpp"], ["-S", "two.cpp"], ["-S"], ["-E"]):
                if outputs([f"--target={target}", "one.c", *options, "-o", "/dev/null"]):
                    raise RuntimeError(f"{options} with /dev/null must not write a file")
            if self.run([*self.compiler, "cc", f"--target={target}", "-E", "one.c", "-o", "/dev/null"], cwd=folder):
                raise RuntimeError("-E with /dev/null must not print anything")
        for target in ("wasm32-wasip2", "x86_64-linux-musl"):
            both = outputs([f"--target={target}", "one.c", "two.cpp", "-c", "-o", "both.o"])["both.o"]
            if b"symbol_one" not in both or b"symbol_two" not in both:
                raise RuntimeError(f"both.o does not contain both objects for {target}")
        # `asm.s` can be the same file as `asm.S`.
        for files in (["asm.S"], ["one.c", "asm.S"]):
            self.expect(self.run([*self.compiler, "cc", "-S", *files], cwd=folder), "symbol_asm")
            if (folder / "asm.S").read_text(encoding="utf-8") != "symbol_asm = 1\n":
                raise RuntimeError("asm.S was overwritten")
        # Clang only preprocesses assembly for -S, and -emit-llvm has no effect on it.
        (folder / "asm.S").write_text('.error "symbol_asm"\n', encoding="utf-8")
        outputs(["-S", "asm.S", "-o", "/dev/null"])
        (folder / "asm.S").write_text("symbol_asm = 1\n", encoding="utf-8")
        files = outputs(["--target=x86_64-linux-musl", "-c", "-emit-llvm", "one.c", "asm.S"])
        if list(files) != ["asm.o", "one.bc"]:
            raise RuntimeError(f"Unexpected outputs for assembly: {list(files)}")
        if outputs(["-S", "one.c", "--output=named.s", "-o", "/dev/null"]):
            raise RuntimeError("The last -o must win")
        link = ["--target=x86_64-linux-musl", "-nostdlib", "-shared", "one.c"]
        if list(outputs([*link, "--output=/dev/null", "-o", "named.so"])) != ["named.so"]:
            raise RuntimeError("The last -o must win when linking")
        self.expect(self.run([*self.compiler, "cc", "-S", "one.c", "-o", "-"], cwd=folder), "symbol_one")
        if (folder / "-").exists():
            raise RuntimeError("`-o -` must not write a file")
        subprocess.run(
            [*self.compiler, "cc", "--target=x86_64-linux-musl", "-c", "one.c", "-xc", "-"],
            cwd=folder,
            env=self.env,
            input=b"int symbol_stdin;\n",
            check=True,
        )
        if b"symbol_stdin" not in (folder / "-.o").read_bytes():
            raise RuntimeError("-.o does not have the symbol from stdin")
        # The precompiled header must not replace the object.
        files = outputs(["--target=wasm32-wasip2", "-c", "one.c", "one.h"])
        if b"symbol_one" not in files["one.o"] or len(files) != 2:
            raise RuntimeError(f"Unexpected outputs for a header: {list(files)}")
        (folder / "a.o").write_text("keep", encoding="utf-8")
        self.run([*self.compiler, "cc", "--target=aarch64-macos", "--version"], cwd=folder)
        if (folder / "a.o").read_text(encoding="utf-8") != "keep":
            raise RuntimeError("--version overwrote a.o")
        # On Linux and macOS, -S wrote nothing. On Windows, the dependency files were in the cache.
        for options, expected in (
            (["-c", "-o", "named.o"], ["named.d", "named.o"]),
            (["-S", "--output=named.s"], ["named.d", "named.s"]),
            (["-c", "-MF", "other.d", "-o", "named.o"], ["named.o", "other.d"]),
            (["-E", "-o", "named.i"], ["named.d", "named.i"]),
        ):
            files = outputs(["-MD", "one.c", *options])
            if list(files) != expected or b"one.c" not in next(files[name] for name in expected if ".d" in name):
                raise RuntimeError(f"Unexpected outputs of -MD with {options}: {list(files)}")
        for options in ([], ["-c"], ["-S"], ["-o", "named.o"]):
            if outputs(["-fsyntax-only", "one.c", "two.cpp", *options]):
                raise RuntimeError(f"-fsyntax-only wrote a file with {options}")
        outputs(["-fsyntax-only", "one.c", "broken.c"], "error: broken")
        if list(outputs(["-fsyntax-only", "-MD", "one.c", "-o", "named.o"])) != ["named.d"]:
            raise RuntimeError("-fsyntax-only with -MD must write only the dependency file")
        cache = self.work / "several cache"
        for files in (["one.c"], ["one.c", "two.cpp"]):
            subprocess.run(
                [*self.compiler, "cc", "-c", "-MD", *files],
                cwd=folder,
                env={**self.env, "ZIG_LOCAL_CACHE_DIR": str(cache)},
                check=True,
            )
        if left := list((cache / "tmp").iterdir()):
            raise RuntimeError(f"Temporary folders are left: {left}")

    def wasi_sdk_cmake(self, layout: Path) -> None:
        """CMake stops at a check that has to run a program, unless the toolchain file has its exit code."""
        cmake = shutil.which("cmake")
        ninja = shutil.which("ninja")
        # Without Ninja, CMake uses Make, but on Windows it uses Visual Studio, which needs its own compiler.
        if cmake is None or (os.name == "nt" and ninja is None):
            log.warning("Skipped the CMake toolchain files: CMake or Ninja is missing")
            return
        project = self.work / "cmake project"
        project.mkdir()
        (project / "CMakeLists.txt").write_text(
            """cmake_minimum_required(VERSION 3.26)
project(procfs CXX)
include(CheckCXXSourceRuns)
foreach(name HAVE_PROCFS_CTL HAVE_PROCFS_STAT)
  check_cxx_source_runs("int main(void) { return 1; }" ${name})
  if(NOT ${name}_COMPILED OR ${name})
    message(FATAL_ERROR "${name}: compiled '${${name}_COMPILED}', result '${${name}}'")
  endif()
endforeach()
""",
            encoding="utf-8",
        )
        for preview in ("p1", "p2", "p3"):
            toolchain = layout / "share" / "cmake" / f"wasi-sdk-{preview}.cmake"
            self.run(
                [cmake, *(["-G", "Ninja"] if ninja else []), f"-DCMAKE_TOOLCHAIN_FILE={toolchain}"]
                + ["-S", str(project), "-B", str(project / preview)]
            )

    def wasi_sdk_layout(self, wasmtime: str | None) -> None:
        layout = self.work / "WASI SDK layout"
        self.run(
            [
                *self.compiler,
                "wasi-sdk",
                "--target",
                "wasm32-wasip1",
                "--target",
                "wasm32-wasip2",
                str(layout),
            ]
        )
        version = (layout / "VERSION").read_text(encoding="utf-8")
        if not version.startswith("34.0\n"):
            raise RuntimeError(f"Unexpected WASI SDK VERSION:\n{version}")
        self.expect(version, f"wazig: {self.version}")

        exe_suffix = ".exe" if os.name == "nt" else ""
        clang = layout / "bin" / f"clang{exe_suffix}"
        clangxx = layout / "bin" / f"clang++{exe_suffix}"
        llvm_ar = layout / "bin" / f"llvm-ar{exe_suffix}"
        llvm_ranlib = layout / "bin" / f"llvm-ranlib{exe_suffix}"
        for path in (clang, clangxx, llvm_ar, llvm_ranlib):
            if not path.is_file():
                raise FileNotFoundError(path)
        for target in ("wasm32-wasip1", "wasm32-wasip2", "wasm32-wasip3"):
            for suffix in ("clang", "clang++"):
                path = layout / "bin" / f"{target}-{suffix}{exe_suffix}"
                if not path.is_file():
                    raise FileNotFoundError(path)
            self.expect(
                self.run([str(layout / "bin" / f"{target}-clang{exe_suffix}"), "--version"]),
                f"Target: wasm32-unknown-{target.removeprefix('wasm32-')}-unknown",
            )
        if os.name == "nt":
            uppercase = self.work / "WASM32-WASIP2-CLANG.EXE"
            shutil.copy2(layout / "bin" / "wasm32-wasip2-clang.exe", uppercase)
            self.expect(self.run([str(uppercase), "--version"]), "Target: wasm32-unknown-wasip2-unknown")
            unknown = self.work / "unknown.exe"
            shutil.copy2(clang, unknown)
            self.expect(self.run_failing([str(unknown), "--version"]), "unknown wasi-sdk launcher name")
            # Some versions of CMake call it by its short name, CLANG_~1.EXE, because the path contains a space.
            short = ctypes.create_unicode_buffer(32768)
            if ctypes.windll.kernel32.GetShortPathNameW(str(clangxx), short, len(short)) == 0:
                raise ctypes.WinError()
            if "~" in Path(short.value).name:
                (self.work / "sdk-short.cpp").write_text("#include <vector>\n", encoding="utf-8")
                self.run([short.value, "-fno-exceptions", "-c", "sdk-short.cpp"])
            else:
                log.warning("Skipped the short names of the launchers: the volume has none")
        for library in ("libc++.a", "libc++abi.a", "libunwind.a"):
            path = layout / "share" / "wasi-sysroot" / "lib" / "wasm32-wasip2" / "eh" / library
            if not path.is_file():
                raise FileNotFoundError(path)
        for library in ("libc++.a", "libc++abi.a"):
            path = layout / "share" / "wasi-sysroot" / "lib" / "wasm32-wasip2" / library
            if not path.is_file():
                raise FileNotFoundError(path)
        p2_toolchain = (layout / "share" / "cmake" / "wasi-sdk-p2.cmake").read_text(encoding="utf-8")
        self.expect(p2_toolchain, "set(triple wasm32-wasip2)")
        self.expect(p2_toolchain, "if(NOT WASI_SDK_PREFIX)")
        self.wasi_sdk_cmake(layout)

        old_target = layout / "share" / "wasi-sysroot" / "lib" / "wasm32-wasip1"
        user_file = old_target / "user-file.txt"
        user_file.write_text("keep\n", encoding="utf-8")
        self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(layout)])
        if (old_target / "eh" / "libc++.a").exists():
            raise RuntimeError("Updating a target subset kept a generated library from an unselected target")
        if user_file.read_text(encoding="utf-8") != "keep\n":
            raise RuntimeError("Updating a target subset removed a user file")
        leftovers = [path.name for path in layout.iterdir() if path.name.startswith(".wazig-")]
        if leftovers:
            raise RuntimeError(f"Generated layout kept temporary files: {leftovers}")

        interrupted_layout = self.work / "interrupted layout"
        interrupted_layout.mkdir()
        (interrupted_layout / ".wazig-layout.incomplete").write_text("", encoding="utf-8")
        (interrupted_layout / "user-file.txt").write_text("keep\n", encoding="utf-8")
        self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(interrupted_layout)])
        if (interrupted_layout / ".wazig-layout.incomplete").exists():
            raise RuntimeError("Completed layout kept its incomplete marker")
        if (interrupted_layout / "user-file.txt").read_text(encoding="utf-8") != "keep\n":
            raise RuntimeError("Recovering an interrupted layout removed a user file")

        if os.name != "nt":
            no_parent_write = self.work / "no parent write"
            empty_layout = no_parent_write / "empty"
            existing_layout = no_parent_write / "existing"
            empty_layout.mkdir(parents=True)
            self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(existing_layout)])
            no_parent_write.chmod(0o555)
            try:
                self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(empty_layout)])
                self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(existing_layout)])
            finally:
                no_parent_write.chmod(0o755)

            symlink_target = self.work / "symlink target"
            symlink_target.mkdir()
            symlink_layout = self.work / "symlink layout"
            symlink_layout.symlink_to(symlink_target, target_is_directory=True)
            self.run([*self.compiler, "wasi-sdk", "--target", "wasm32-wasip2", str(symlink_layout)])

        (self.work / "sdk-value.c").write_text("int sdk_value(void) { return 42; }\n", encoding="utf-8")
        (self.work / "sdk-undefined.c").write_text(
            "#include <limits.h>\nint value(int n) { return n + INT_MAX; }\n",
            encoding="utf-8",
        )
        for flags, sanitized in (([], False), (["-fsanitize=undefined"], True)):
            self.run([str(clang), "-Werror", *flags, "-c", "sdk-undefined.c", "-o", "sdk-undefined.o"])
            found = b"__ubsan_handle_add_overflow" in (self.work / "sdk-undefined.o").read_bytes()
            if found != sanitized:
                raise RuntimeError(f"Undefined behavior checks with {flags}: {found}, expected {sanitized}")
        (self.work / "sdk-empty.s").write_text(".text\n", encoding="utf-8")
        self.run([str(clang), "-Werror", "-c", "sdk-empty.s", "-o", "sdk-empty.o"])
        (self.work / "sdk-main.c").write_text(
            '#include <stdio.h>\nint sdk_value(void);\nint main(void) { printf("sdk c=%d\\n", sdk_value()); }\n',
            encoding="utf-8",
        )
        (self.work / "sdk-c.rsp").write_text(
            "--target=wasm32-unknown-wasip2 -c sdk-value.c -o sdk-value.o\n",
            encoding="utf-8",
        )
        self.run([str(clang), "@sdk-c.rsp"])
        self.run([str(llvm_ar), "rcs", "libsdk-value.a", "sdk-value.o"])
        self.run([str(llvm_ranlib), "libsdk-value.a"])
        self.run(
            [
                str(clang),
                "-Werror",
                "--target=wasm32-unknown-wasip2",
                "-c",
                "sdk-main.c",
                "-o",
                "sdk-main.o",
            ]
        )
        self.run(
            [
                str(clang),
                "-Werror",
                "--target=wasm32-unknown-wasip2",
                "sdk-main.o",
                "libsdk-value.a",
                "-o",
                "sdk-c.wasm",
            ]
        )
        self.run_wasm(wasmtime, "wasm32-wasip2", "sdk-c.wasm", "sdk c=42")

        (self.work / "sdk-exception.cpp").write_text(
            '#include <cstdio>\nint main() { try { throw 42; } catch (int n) { std::printf("sdk c++=%d\\n", n); } }\n',
            encoding="utf-8",
        )
        (self.work / "sdk-cxx-inner.rsp").write_text(
            "--target=wasm32-unknown-wasip2 -mcpu=generic+exception_handling -fwasm-exceptions "
            "-lsetjmp -Wl,-lwasi-emulated-process-clocks,-lwasi-emulated-signal,-lwasi-emulated-mman,"
            "-lwasi-emulated-getpid,-lwasi-emulated-pthread sdk-exception.cpp -o sdk-cxx.wasm\n",
            encoding="utf-8",
        )
        (self.work / "sdk-cxx.rsp").write_text("@sdk-cxx-inner.rsp\n", encoding="utf-8")
        self.run([str(clangxx), "@sdk-cxx.rsp"])
        self.run_wasm(wasmtime, "wasm32-wasip2", "sdk-cxx.wasm", "sdk c++=42")

        (self.work / "sdk-unused-throw.cpp").write_text(
            "int unused_throw() { throw 42; }\n",
            encoding="utf-8",
        )
        (self.work / "sdk-no-throw.cpp").write_text(
            '#include <cstdio>\nint main() { std::printf("sdk unused throw=ok\\n"); }\n',
            encoding="utf-8",
        )
        self.run(
            [
                str(clangxx),
                "-Werror",
                "--target=wasm32-unknown-wasip2",
                "-c",
                "sdk-unused-throw.cpp",
                "-o",
                "sdk-unused-throw.o",
            ]
        )
        self.run([str(llvm_ar), "rcs", "libsdk-unused-throw.a", "sdk-unused-throw.o"])
        self.run(
            [
                str(clangxx),
                "-Werror",
                "--target=wasm32-unknown-wasip2",
                "sdk-no-throw.cpp",
                "libsdk-unused-throw.a",
                "-o",
                "sdk-unused-throw.wasm",
            ]
        )
        self.run_wasm(wasmtime, "wasm32-wasip2", "sdk-unused-throw.wasm", "sdk unused throw=ok")
        self.expect(
            self.run_failing(
                [
                    str(clangxx),
                    "--target=wasm32-unknown-wasip2",
                    "-fno-exceptions",
                    "-c",
                    "sdk-unused-throw.cpp",
                    "-o",
                    "sdk-unused-throw-disabled.o",
                ]
            ),
            "cannot use 'throw' with exceptions disabled",
        )

    def wasm_linker_output(self) -> None:
        """A failed build keeps the old output, and the output can replace an input."""
        folder = self.work / "wasm-output"
        folder.mkdir()
        for name, text in (
            ("main.c", "int one(void);\nint two(void);\nint main(void) { return one() + two() - 3; }\n"),
            ("one.c", "int one(void) { return 1; }\n"),
            ("two.c", "int two(void) { return 2; }\n"),
            ("broken.c", "#error broken\n"),
        ):
            (folder / name).write_text(text, encoding="utf-8")
        command = [*self.compiler, "cc", "--target=wasm32-wasip1"]
        self.run([*command, "-c", "one.c", "two.c"], cwd=folder)
        self.run([*command, "-r", "one.o", "two.o", "-o", "one.o"], cwd=folder)
        program = folder / "main.wasm"
        self.run([*command, "main.c", "one.o", "-o", program.name], cwd=folder)
        old = program.read_bytes()
        for source, error in (("broken.c", "broken"), ("main.c", "undefined function: one")):
            self.expect(self.run_failing([*command, source, "-o", program.name], cwd=folder), error)
            if program.read_bytes() != old:
                raise RuntimeError(f"A failed build of {source} changed the program")
            missing = folder / "missing.wasm"
            self.run_failing([*command, source, "-o", missing.name], cwd=folder)
            if missing.exists():
                raise RuntimeError(f"A failed build of {source} wrote a program")
        component = [*self.compiler, "build-exe", "-target", "wasm32-wasip2", "-lc", "main.c", "one.o", "-femit-bin=component.wasm"]
        self.expect(self.run_failing([*component, "-fwasi-adapter=missing.wasm"], cwd=folder), "missing.wasm")
        if (folder / "component.wasm").exists():
            raise RuntimeError("A component that failed was written")
        if os.name == "posix":
            (folder / "component.wasm").touch(mode=0o644)
            self.run(component, cwd=folder)
            if not os.access(folder / "component.wasm", os.X_OK):
                raise RuntimeError("The program is not executable")

        # An object with a runtime library has two inputs, and LLD is only for those who ask for it.
        for options, uses_lld in (([], False), (["-flld"], True)):
            output = self.run(
                [*self.compiler, "build-obj", "-target", "wasm32-freestanding", "-fcompiler-rt", "--verbose-link", *options]
                + ["one.c", "-femit-bin=runtime.o"],
                cwd=folder,
            )
            if ("wasm-ld " in output) != uses_lld or b"__udivti3" not in (folder / "runtime.o").read_bytes():
                raise RuntimeError(f"Unexpected linker or object with {options}:\n{output}")

    def linker_library_state(self, wasmtime: str | None) -> None:
        (self.work / "whole.c").write_text(
            "extern int marker;\n__attribute__((constructor)) static void init(void) { marker = 42; }\n",
            encoding="utf-8",
        )
        (self.work / "whole-main.c").write_text(
            '#include <stdio.h>\nint marker;\nint main(void) { printf("whole=%d\\n", marker); }\n',
            encoding="utf-8",
        )
        (self.work / "foo.c").write_text("int foo(void) { return 42; }\n", encoding="utf-8")
        (self.work / "foo-main.c").write_text(
            '#include <stdio.h>\nint foo(void);\nint main(void) { printf("static=%d\\n", foo()); }\n',
            encoding="utf-8",
        )
        target = "--target=wasm32-wasip2"
        self.run([*self.compiler, "cc", target, "-c", "whole.c", "-o", "whole.o"])
        self.run([*self.compiler, "ar", "rcs", "libwhole.a", "whole.o"])
        self.run([*self.compiler, "cc", target, "-c", "foo.c", "-o", "foo.o"])
        self.run([*self.compiler, "ar", "rcs", "libfoo.a", "foo.o"])
        self.run(
            [
                *self.compiler,
                "cc",
                target,
                "whole-main.c",
                "-L.",
                "-Wl,--whole-archive,-l:libwhole.a,--no-whole-archive",
                "-o",
                "whole-wl.wasm",
            ]
        )
        self.run_wasm(wasmtime, "wasm32-wasip2", "whole-wl.wasm", "whole=42")
        self.run(
            [
                *self.compiler,
                "cc",
                target,
                "foo-main.c",
                "-L.",
                "-Wl,-Bstatic,-lfoo,-Bdynamic",
                "-o",
                "static-wl.wasm",
            ]
        )
        self.run_wasm(wasmtime, "wasm32-wasip2", "static-wl.wasm", "static=42")
        for output, args in (
            ("split-wl.wasm", ["-Wl,-l", "-Wl,foo"]),
            ("xlinker-wl.wasm", ["-Xlinker", "-l", "-Wl,foo"]),
            ("wl-xlinker.wasm", ["-Wl,-l", "-Xlinker", "foo"]),
        ):
            self.run(
                [
                    *self.compiler,
                    "cc",
                    target,
                    "foo-main.c",
                    "-L.",
                    *args,
                    "-o",
                    output,
                ]
            )
            self.run_wasm(wasmtime, "wasm32-wasip2", output, "static=42")
        self.run(
            [
                *self.compiler,
                "cc",
                target,
                "whole-main.c",
                "-L.",
                "-Xlinker",
                "--whole-archive",
                "-Xlinker",
                "-l",
                "-Xlinker",
                ":libwhole.a",
                "-Xlinker",
                "--no-whole-archive",
                "-o",
                "whole-xlinker.wasm",
            ]
        )
        self.run_wasm(wasmtime, "wasm32-wasip2", "whole-xlinker.wasm", "whole=42")

        if sys.platform == "linux":
            self.run([*self.compiler, "cc", "-c", "whole.c", "-o", "whole-native.o"])
            self.run([*self.compiler, "ar", "rcs", "libwhole-native.a", "whole-native.o"])
            self.run(
                [
                    *self.compiler,
                    "cc",
                    "whole-main.c",
                    "-L.",
                    "-Wl,--whole-archive,-l:libwhole-native.a,--no-whole-archive",
                    "-o",
                    "native-whole",
                ]
            )
            self.expect(self.run([str(self.work / "native-whole")]), "whole=42")
            self.run([*self.compiler, "cc", "-c", "foo.c", "-o", "foo-native.o"])
            self.run([*self.compiler, "ar", "rcs", "libfoo-native.a", "foo-native.o"])
            self.run(
                [
                    *self.compiler,
                    "cc",
                    "foo-main.c",
                    "-L.",
                    "-Wl,-Bstatic,-lfoo-native,-Bdynamic",
                    "-o",
                    "native-linker-state",
                ]
            )
            self.expect(self.run([str(self.work / "native-linker-state")]), "static=42")

    def wasip3_tls(self, wasmtime: str | None) -> None:
        (self.work / "tls_defs.c").write_text(P3_TLS_DEFS_C, encoding="utf-8")
        (self.work / "tls_use.c").write_text(P3_TLS_USE_C, encoding="utf-8")
        for target in ("wasm32-wasip3", "wasm64-wasip3"):
            run_features = "component-model-async=y,component-model-more-async-builtins=y,component-model-threading=y"
            if target == "wasm64-wasip3":
                run_features = f"component-model-memory64=y,{run_features}"
            for mode in ("Debug", "ReleaseFast"):
                common = [
                    "-target",
                    target,
                    "-fno-single-threaded",
                    "-fno-llvm",
                    f"-O{mode}",
                ]
                direct = f"{target}-{mode}-tls-direct.wasm"
                self.run(
                    [
                        *self.compiler,
                        "build-exe",
                        *common,
                        "-lc",
                        "-cflags",
                        "-std=c11",
                        "--",
                        "tls_use.c",
                        "tls_defs.c",
                        f"-femit-bin={direct}",
                    ]
                )
                archive = f"{target}-{mode}-tls.a"
                self.run(
                    [
                        *self.compiler,
                        "build-lib",
                        *common,
                        "-cflags",
                        "-std=c11",
                        "--",
                        "tls_defs.c",
                        f"-femit-bin={archive}",
                    ]
                )
                archived = f"{target}-{mode}-tls-archive.wasm"
                self.run(
                    [
                        *self.compiler,
                        "build-exe",
                        *common,
                        "-lc",
                        "-cflags",
                        "-std=c11",
                        "--",
                        "tls_use.c",
                        archive,
                        f"-femit-bin={archived}",
                    ]
                )
                if wasmtime is not None:
                    flags = ["-W", run_features, "-S", "p3=y"]
                    self.expect(self.run([wasmtime, "run", *flags, direct]), "tls ok")
                    self.expect(self.run([wasmtime, "run", *flags, archived]), "tls ok")
            if target == "wasm32-wasip3":
                for feature in ("atomics", "bulk_memory"):
                    error_output = self.run_failing(
                        [
                            *self.compiler,
                            "build-exe",
                            "-target",
                            target,
                            f"-mcpu=baseline-{feature}",
                            "-fno-single-threaded",
                            "-fno-llvm",
                            "-lc",
                            "-cflags",
                            "-std=c11",
                            "--",
                            "tls_use.c",
                            "tls_defs.c",
                        ]
                    )
                    self.expect(error_output, "requires the atomics and bulk_memory CPU features")
                lld_output = self.run_failing(
                    [
                        *self.compiler,
                        "build-exe",
                        "-target",
                        target,
                        "-fno-single-threaded",
                        "-fno-llvm",
                        "-flld",
                        "-lc",
                        "-cflags",
                        "-std=c11",
                        "--",
                        "tls_use.c",
                        "tls_defs.c",
                    ]
                )
                self.expect(lld_output, "LLD does not support cooperative TLS")

    def run_wasm(self, wasmtime: str | None, target: str, module: str, expected: str) -> None:
        if wasmtime is not None:
            flags = P3_RUN_FLAGS if target == "wasm32-wasip3" else []
            self.expect(self.run([wasmtime, "run", *flags, module]), expected)

    def wasi(self, wasmtime: str | None) -> None:
        for target in WASI_TARGETS:
            for mode in ("Debug", "ReleaseSmall"):
                output = f"{target}-{mode}.wasm"
                self.run(
                    [*self.compiler, "build-exe", "hello.zig", "-target", target, "-fno-llvm", f"-O{mode}"]
                    + [f"-femit-bin={output}"]
                )
                self.run_wasm(wasmtime, target, output, "hello from zig")

    def component(self, wasmtime: str | None) -> None:
        """Build a component from a custom WIT world, with every linker that this compiler has."""
        (self.work / "calculator.wit").write_text(COMPONENT_WIT, encoding="utf-8")
        (self.work / "calculator.zig").write_text(COMPONENT_ZIG, encoding="utf-8")
        (self.work / "incomplete.zig").write_text(INCOMPLETE_COMPONENT_ZIG, encoding="utf-8")
        (self.work / "with_c.zig").write_text(COMPONENT_WITH_C_ZIG, encoding="utf-8")
        (self.work / "constructor.c").write_text(COMPONENT_C, encoding="utf-8")
        backends = [["-fno-llvm"]]
        if self.flavor == "wazig":
            backends += [[], ["-lc"], ["-lc", "-fno-llvm"]]
        for target in ("wasm32-wasip2", "wasm32-wasip3"):
            for backend in backends:
                build = [*self.compiler, "build-exe", "-target", target, *backend, "-mexec-model=reactor"]
                build += ["-fwit-path=calculator.wit", "-fwit-world=calculator"]
                sources = [["calculator.zig"]]
                if "-lc" in backend:
                    sources.append(["with_c.zig", "constructor.c"])
                for files in sources:
                    self.run([*build, *files, "-femit-bin=calculator.wasm"])
                    if wasmtime is not None:
                        flags = P3_RUN_FLAGS if target == "wasm32-wasip3" else []
                        for call in ("add(40, 2)", "mul(6, 7)"):
                            self.expect(self.run([wasmtime, "run", *flags, "--invoke", call, "calculator.wasm"]), "42")
                self.expect(
                    self.run_failing([*build, "incomplete.zig", "-femit-bin=incomplete.wasm"]),
                    "the WIT world exports 'example:math/ops@0.1.0#mul', but the program does not",
                )


def unpack(archive: Path, dest: Path, flavor: str) -> list[str]:
    """Extract archive, and return the command that runs its compiler."""
    extract(archive, dest)
    if flavor == "wazigi":
        bundle = dest
        compiler = sidecar_command(Path(f"{archive}.ghr"), bundle)
    else:
        (bundle,) = dest.iterdir()
        compiler = [str(bundle / (f"{flavor}.exe" if os.name == "nt" else flavor))]
    for name in ("LICENSE", "NOTICE"):
        if not (bundle / name).is_file():
            raise FileNotFoundError(f"{archive.name} does not contain {name}")
    return compiler


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--flavor", required=True, choices=FLAVORS)
    parser.add_argument("--version", required=True)
    args = parser.parse_args(argv)
    archive = args.archive.resolve()
    wasmtime = shutil.which("wasmtime")

    # A space in the path is deliberate: it is common in Windows and macOS home directories.
    with tempfile.TemporaryDirectory(prefix="smoke release ", ignore_cleanup_errors=True) as tmp:
        root = Path(tmp).resolve()
        work = root / "work"
        work.mkdir()
        if archive.is_dir():
            compiler = [str(archive / "bin" / "zig")]
        else:
            compiler = unpack(archive, root / "bundle", args.flavor)

        smoke = Smoke(args.flavor, compiler, work, args.version)
        smoke.identity()
        if args.flavor != "wazigi":
            smoke.native()
        else:
            smoke.concurrent_processes()
            if sys.platform == "linux":
                smoke.linux_executable()
        if args.flavor == "wazig":
            smoke.mixed_languages(wasmtime)
            smoke.cc_cache()
            smoke.cc_wasi_target_names()
            smoke.cc_headers(wasmtime)
            smoke.cc_preprocess_several_files()
            smoke.cc_compile_several_files()
            smoke.wasm_linker_output()
            smoke.linker_library_state(wasmtime)
            smoke.wasi_sdk_layout(wasmtime)
            smoke.wasip3_tls(wasmtime)
            if sys.platform == "linux":
                smoke.static_libc()
        smoke.wasi(wasmtime)
        smoke.translate_c(wasmtime)
        smoke.component(wasmtime)
    log.info("%s passed (Wasm execution: %s)", archive.name, wasmtime or "skipped, no wasmtime")


if __name__ == "__main__":
    sys.exit(main())
