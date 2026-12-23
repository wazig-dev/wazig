#!/usr/bin/env python3
"""Run a packaged wazig, wazigb, or wazigi release archive on this host, exactly as shipped."""

from __future__ import annotations

import argparse
import logging
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
log = logging.getLogger(__name__)

ZIG_VERSION = "0.17.1"
FLAVORS = ("wazig", "wazigb", "wazigi")
WASI_TARGETS = ("wasm32-wasi", "wasm32-wasip2", "wasm32-wasip3")
P3_RUN_FLAGS = [
    "-W",
    "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y",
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

WASM_C_ZIG = """\
const std = @import("std");
extern fn c_twice(x: c_int) c_int;
pub fn main() void {
    std.debug.print("wasm c={d}\\n", .{c_twice(21)});
}
"""
MIXED_C = """\
#include <stdlib.h>
int c_twice(int x) { return abs(-x) * 2; }
"""
MIXED_CXX = """\
#include <numeric>
#include <stdexcept>
#include <string>
#include <vector>
extern "C" int cxx_sum(int x) {
    std::vector<int> values(x);
    std::iota(values.begin(), values.end(), 1);
    try {
        throw std::runtime_error(std::to_string(std::accumulate(values.begin(), values.end(), 0)));
    } catch (const std::exception &err) {
        return std::stoi(err.what());
    }
}
"""


def extract(archive: Path, dest: Path) -> None:
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(dest)
        return
    with subprocess.Popen(["zstd", "-dc", str(archive)], stdout=subprocess.PIPE) as proc:
        with tarfile.open(fileobj=proc.stdout, mode="r|") as tf:
            tf.extractall(dest, filter="data")
    if proc.returncode != 0:
        raise RuntimeError(f"zstd exited with status {proc.returncode}")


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

    def native(self) -> None:
        exe = "hello.exe" if os.name == "nt" else "hello"
        self.run([*self.compiler, "build-exe", "hello.zig", f"-femit-bin={exe}"])
        self.expect(self.run([str(self.work / exe)]), "hello from zig")
        self.run([*self.compiler, "test", "hello.zig"])

        project = self.work / "project"
        project.mkdir()
        self.run([*self.compiler, "init"], cwd=project)
        manifest = (project / "build.zig.zon").read_text(encoding="utf-8")
        self.expect(manifest, f'.minimum_zig_version = "{ZIG_VERSION}"')
        self.expect(self.run([*self.compiler, "build", "run"], cwd=project), "codebase")
        # The self-hosted arm64 backend uses a test runner that `build` cannot talk to.
        if not (self.flavor == "wazigb" and platform.machine() == "aarch64"):
            self.run([*self.compiler, "build", "test"], cwd=project)

    def static_libc(self) -> None:
        (self.work / "static.zig").write_text(STATIC_LIBC_ZIG, encoding="utf-8")
        for mode in ("Debug", "ReleaseSafe"):
            self.run(
                [*self.compiler, "build-exe", "static.zig", "-lc", "-target", f"{platform.machine()}-linux-musl"]
                + [f"-O{mode}", "-femit-bin=static"]
            )
            self.expect(self.run([str(self.work / "static")]), "thread=7 jumps=3 child=5")

    def mixed_languages(self, wasmtime: str | None) -> None:
        (self.work / "mixed.zig").write_text(MIXED_ZIG, encoding="utf-8")
        (self.work / "mixed.c").write_text(MIXED_C, encoding="utf-8")
        (self.work / "mixed.cpp").write_text(MIXED_CXX, encoding="utf-8")
        exe = "mixed.exe" if os.name == "nt" else "mixed"
        for mode in ("Debug", "ReleaseFast"):
            self.run(
                [*self.compiler, "build-exe", "mixed.zig", "mixed.c", "mixed.cpp", "-lc", "-lc++", f"-O{mode}"]
                + [f"-femit-bin={exe}"]
            )
            self.expect(self.run([str(self.work / exe)]), "c=42 c++=10")

        # `wasi` below covers the self-hosted backend. These use the defaults: LLVM and libc.
        (self.work / "wasm.zig").write_text(WASM_C_ZIG, encoding="utf-8")
        for target in WASI_TARGETS:
            for sources, expected in ((["hello.zig"], "hello from zig"), (["wasm.zig", "mixed.c", "-lc"], "wasm c=42")):
                self.run(
                    [*self.compiler, "build-exe", *sources, "-target", target, "-OReleaseSafe", "-femit-bin=default.wasm"]
                )
                self.run_wasm(wasmtime, target, "default.wasm", expected)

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
        extract(archive, root / "bundle")
        if args.flavor == "wazigi":
            bundle = root / "bundle"
            compiler = sidecar_command(Path(f"{archive}.ghr"), bundle)
        else:
            (bundle,) = (root / "bundle").iterdir()
            compiler = [str(bundle / (f"{args.flavor}.exe" if os.name == "nt" else args.flavor))]
        for name in ("LICENSE", "NOTICE"):
            if not (bundle / name).is_file():
                raise FileNotFoundError(f"{archive.name} does not contain {name}")

        smoke = Smoke(args.flavor, compiler, work, args.version)
        smoke.identity()
        if args.flavor != "wazigi":
            smoke.native()
        elif sys.platform == "linux":
            smoke.linux_executable()
        if args.flavor == "wazig":
            smoke.mixed_languages(wasmtime)
            if sys.platform == "linux":
                smoke.static_libc()
        smoke.wasi(wasmtime)
    log.info("%s passed (Wasm execution: %s)", archive.name, wasmtime or "skipped, no wasmtime")


if __name__ == "__main__":
    sys.exit(main())
