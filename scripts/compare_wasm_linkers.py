#!/usr/bin/env python3
"""Compare wazig's own WebAssembly linker with `wasm-ld`.

Links the same objects with both, and checks most conditions for making our linker the default:

  cases  About 50 small programs, one for each option or feature: the result is the same, or the
         difference is in ACCEPTED.
  size   Stripped SQLite, Bullet, and a small program that needs much of libc++, in all modes: at most
         0.5% larger, not slower to link (5% are allowed for noise), and at most 1.3 times the memory.
         With --wazigb the same for a compiler without LLVM, which has only our linker.
  run    They print the same, and ours is at most 3% slower.
  dwarf  The same for programs with debug information, but at most 2% larger. And at least 99.5% of the
         places in the code have the same file, line, and column.
  lto    SQLite and Bullet with -flto and -flto=thin: the limits of `size` and `run`.

Exits with 1 if a condition is not met. Run it by hand on a quiet machine: it downloads SQLite and
Bullet, compiles them, and measures times. It needs a compiler with LLVM, Wasmtime, and for `dwarf`
also `llvm-symbolizer`. It leaves out what needs other tools: .NET, the WASI SDK, lldb, the lines in
stack traces of Wasmtime, and the tests in test/standalone with both linkers.

  python3 scripts/compare_wasm_linkers.py stage3 --work ../compare
"""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import time
import urllib.request
import zipfile

LINKERS = {"wasm-ld": "-flld", "own": "-fno-lld"}
MODES = ("ReleaseFast", "ReleaseSmall", "ReleaseSafe", "Debug")
CHECKS = ("cases", "size", "run", "dwarf", "lto")
LTO_MODES = ("ReleaseFast -flto", "ReleaseFast -flto=thin")

SIZE_LIMIT = 1.005
DEBUG_SIZE_LIMIT = 1.02  # `wasm-ld` also joins a string with the end of a longer one.
MEMORY_LIMIT = 1.3
LINK_TIME_LIMIT = 1.05
# SQLite in Debug has a function with more locals than engines accept, and only ours merges them.
SQLITE_DEBUG_LINK_TIME_LIMIT = 1.2
RUN_TIME_LIMIT = 1.03
DWARF_LIMIT = 0.995

# The flags that `build-exe` passes to Clang in each mode.
C_FLAGS = {
    "ReleaseFast": ["-O2", "-DNDEBUG"],
    "ReleaseSmall": ["-Os", "-DNDEBUG"],
    "ReleaseSafe": ["-O2", "-fsanitize=undefined", "-fsanitize-trap=undefined"],
    "Debug": ["-O0", "-fsanitize=undefined", "-fsanitize-trap=undefined"],
}

DOWNLOADS = {
    "sqlite-amalgamation-3510100.zip": (
        "https://www.sqlite.org/2025/sqlite-amalgamation-3510100.zip",
        "84a85d6a1b920234349f01720912c12391a4f0cb5cb998087e641dee3ef8ef2e",
    ),
    "speedtest1.c": (
        "https://raw.githubusercontent.com/sqlite/sqlite/version-3.51.1/test/speedtest1.c",
        "b5eaf4bbcbb320fd8eb3f3e6c4cd5f51a64dd0cd70efe969634d1785e3419675",
    ),
    "bullet3-3.25.tar.gz": (
        "https://github.com/bulletphysics/bullet3/archive/refs/tags/3.25.tar.gz",
        "c45afb6399e3f68036ddb641c6bf6f552bf332d5ab6be62f7e6c54eda05ceb77",
    ),
}

WASI_EMULATED = ("mman", "getpid", "signal", "process-clocks")

# Drops boxes, spheres, capsules, and a soft body, and prints hashes of all positions.
BULLET_MAIN = r"""
#include "BulletSoftBody/btSoftBodyHelpers.h"
#include "BulletSoftBody/btSoftBodyRigidBodyCollisionConfiguration.h"
#include "BulletSoftBody/btSoftRigidDynamicsWorld.h"
#include "btBulletDynamicsCommon.h"
#include <cstdint>
#include <cstring>
#include <iostream>
#include <map>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

static uint64_t hash = 1469598103934665603ull;
static void mix(float value) {
    uint32_t bits;
    memcpy(&bits, &value, 4);
    for (int i = 0; i < 4; i++) hash = (hash ^ (bits >> (8 * i) & 255)) * 1099511628211ull;
}

int main(int argc, char **argv) {
    int steps = argc > 1 ? std::stoi(argv[1]) : 200;
    btSoftBodyRigidBodyCollisionConfiguration config;
    btCollisionDispatcher dispatcher(&config);
    btDbvtBroadphase broadphase;
    btSequentialImpulseConstraintSolver solver;
    btSoftRigidDynamicsWorld world(&dispatcher, &broadphase, &solver, &config);
    world.setGravity(btVector3(0, -10, 0));

    btBoxShape ground(btVector3(50, 50, 50));
    btBoxShape box(btVector3(.5f, .5f, .5f));
    btSphereShape sphere(.5f);
    btCapsuleShape capsule(.4f, .5f);
    btCollisionShape *shapes[] = {&box, &sphere, &capsule};
    std::map<std::string, int> counts;
    auto add = [&](btCollisionShape *shape, float mass, btVector3 position, const char *name) {
        btVector3 inertia(0, 0, 0);
        if (mass != 0) shape->calculateLocalInertia(mass, inertia);
        btTransform transform;
        transform.setIdentity();
        transform.setOrigin(position);
        world.addRigidBody(new btRigidBody(mass, new btDefaultMotionState(transform), shape, inertia));
        counts[name]++;
    };
    add(&ground, 0, btVector3(0, -50, 0), "ground");
    const char *names[] = {"box", "sphere", "capsule"};
    for (int y = 0; y < 8; y++)
        for (int x = 0; x < 15; x++)
            for (int z = 0; z < 15; z++) {
                int kind = (x + y + z) % 3;
                add(shapes[kind], 1, btVector3(x * 1.1f - 8 + y * .05f, 1 + y * 1.3f, z * 1.1f - 8), names[kind]);
            }
    btSoftBodyWorldInfo &info = world.getWorldInfo();
    info.m_gravity = btVector3(0, -10, 0);
    info.m_sparsesdf.Initialize();
    btSoftBody *soft = btSoftBodyHelpers::CreateEllipsoid(info, btVector3(0, 15, 0), btVector3(2, 2, 2), 256);
    soft->m_materials[0]->m_kLST = 0.3f;
    soft->setTotalMass(20, true);
    world.addSoftBody(soft);

    for (int i = 1; i <= steps; i++) {
        world.stepSimulation(1 / 60.f, 0);
        if (i % 50 != 0) continue;
        for (int j = 0; j < world.getNumCollisionObjects(); j++) {
            const btVector3 &p = world.getCollisionObjectArray()[j]->getWorldTransform().getOrigin();
            mix(p.x()), mix(p.y()), mix(p.z());
        }
        for (int j = 0; j < soft->m_nodes.size(); j++) mix(soft->m_nodes[j].m_x.y());
        std::ostringstream line;
        line << "step " << i << " hash " << std::hex << hash << " manifolds " << std::dec << dispatcher.getNumManifolds();
        std::cout << line.str() << "\n";
    }
    for (auto &[name, count] : counts) std::cout << name << " " << count << "\n";
}
"""

# Little code of its own, but the linker has to read all of libc++.
LIBCXX_MAIN = r"""
#include <iostream>
#include <map>
#include <regex>
#include <sstream>
#include <string>

int main(int argc, char **argv) {
    int count = argc > 1 ? std::stoi(argv[1]) : 1;
    std::regex pattern("([a-z]+)([0-9]+)");
    std::map<std::string, long> sums;
    for (int i = 0; i < count; i++) {
        std::ostringstream text;
        text << "key" << i % 7 << " word" << i;
        std::string string = text.str();
        for (std::sregex_iterator match(string.begin(), string.end(), pattern), end; match != end; ++match)
            sums[(*match)[1]] += std::stol((*match)[2]);
    }
    for (auto &[key, sum] : sums) std::cout << key << " " << sum << "\n";
}
"""


class Failure(Exception):
    pass


# ---- Processes ----------------------------------------------------------------------------------


def run_process(args, env=None, cwd=None):
    """Runs a command. Returns exit code, output, wall and CPU time, and the peak memory in MiB.

    On Windows, the memory is the sum of all processes, and elsewhere that of the largest one.
    """
    args = [str(arg) for arg in args]
    start = time.perf_counter()
    if os.name == "nt":
        code, output, cpu, peak = run_in_job(args, env, cwd)
    else:
        process = subprocess.Popen(
            args, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
        )
        output = process.stdout.read()
        process.stdout.close()
        _, status, usage = os.wait4(process.pid, 0)
        process.returncode = code = os.waitstatus_to_exitcode(status)
        cpu = usage.ru_utime + usage.ru_stime
        peak = usage.ru_maxrss / (1 << 20 if sys.platform == "darwin" else 1 << 10)
    wall = time.perf_counter() - start
    return {"code": code, "output": output.decode(errors="replace"), "wall": wall, "cpu": cpu, "peak": peak}


def run_in_job(args, env, cwd):
    """Windows only: measures the whole process tree with a job object."""
    import ctypes
    from ctypes import wintypes

    class ExtendedLimits(ctypes.Structure):
        _fields_ = [
            ("times", ctypes.c_int64 * 2),
            ("flags", wintypes.DWORD),
            ("working_set", ctypes.c_size_t * 2),
            ("active", wintypes.DWORD),
            ("affinity", ctypes.c_size_t),
            ("classes", wintypes.DWORD * 2),
            ("io", ctypes.c_uint64 * 6),
            ("limits", ctypes.c_size_t * 2),
            ("peak_process", ctypes.c_size_t),
            ("peak_job", ctypes.c_size_t),
        ]

    class Accounting(ctypes.Structure):
        _fields_ = [("times", ctypes.c_int64 * 4), ("counts", wintypes.DWORD * 4)]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateJobObjectW.restype = wintypes.HANDLE
    kernel32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
    kernel32.QueryInformationJobObject.argtypes = [
        wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD, ctypes.c_void_p,
    ]  # fmt: skip
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    ntdll = ctypes.WinDLL("ntdll")
    ntdll.NtResumeProcess.argtypes = [wintypes.HANDLE]

    job = kernel32.CreateJobObjectW(None, None)
    create_suspended = 4
    process = subprocess.Popen(
        args, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        creationflags=create_suspended,
    )  # fmt: skip
    if not kernel32.AssignProcessToJobObject(job, int(process._handle)):
        raise ctypes.WinError(ctypes.get_last_error())
    ntdll.NtResumeProcess(int(process._handle))
    output = process.communicate()[0]
    limits, accounting = ExtendedLimits(), Accounting()
    kernel32.QueryInformationJobObject(job, 9, ctypes.byref(limits), ctypes.sizeof(limits), None)
    kernel32.QueryInformationJobObject(job, 1, ctypes.byref(accounting), ctypes.sizeof(accounting), None)
    kernel32.CloseHandle(job)
    cpu = (accounting.times[0] + accounting.times[1]) / 1e7
    return process.returncode, output, cpu, limits.peak_job / (1 << 20)


# ---- WebAssembly files --------------------------------------------------------------------------


class Reader:
    def __init__(self, data, pos=0, end=None):
        self.data, self.pos, self.end = data, pos, len(data) if end is None else end

    def byte(self):
        self.pos += 1
        return self.data[self.pos - 1]

    def number(self):
        result = shift = 0
        while True:
            byte = self.byte()
            result |= (byte & 127) << shift
            shift += 7
            if byte < 128:
                return result

    def take(self, length):
        self.pos += length
        return self.data[self.pos - length : self.pos]

    def name(self):
        return self.take(self.number()).decode(errors="replace")


KINDS = ("func", "table", "memory", "global", "tag")


def sections(data):
    reader = Reader(data, 8)
    while reader.pos < reader.end:
        section, size = reader.byte(), reader.number()
        yield section, Reader(data, reader.pos, reader.pos + size)
        reader.pos += size


def is_component(data):
    return data[4] != 1


def interface(data, with_minimum=False):
    """What a host sees: imports, exports, their types, and custom sections. The order does not matter.

    How much memory a program needs at the start depends on its size, so it is only listed on demand.
    """
    types, result = [], []
    defined = {kind: [] for kind in KINDS}  # The type of each one, with the imported ones first.

    def limits(r):
        flags, minimum = r.number(), r.number()
        text = "shared, " * (flags >> 1 & 1) + "64-bit, " * (flags >> 2 & 1)
        if with_minimum:
            text += f"at least {minimum}, "
        return text + (f"at most {r.number()}" if flags & 1 else "can grow")

    def table_type(r):
        return f"type {r.byte():#x}, {limits(r)}"

    def global_type(r):
        return f"type {r.byte():#x}{' mutable' * r.byte()}"

    def skip_expression(r):
        while (opcode := r.byte()) != 0x0B:
            if opcode in (0x23, 0x41, 0x42, 0xD0, 0xD2):
                r.number()
            elif opcode in (0x43, 0x44):
                r.take(4 if opcode == 0x43 else 8)
            elif opcode == 0xFD:
                r.number()
                r.take(16)

    for section, r in sections(data):
        if section == 1:
            count = r.number()
            for _ in range(count):
                form = r.byte()
                if form != 0x60:
                    raise Failure(f"unknown type {form:#x}")
                types.append(" -> ".join(r.take(r.number()).hex(" ") for _ in range(2)))
        elif section == 2:
            for _ in range(r.number()):
                module, field, kind = r.name(), r.name(), r.byte()
                if kind == 0:
                    details = types[r.number()]
                elif kind == 1:
                    details = table_type(r)
                elif kind == 2:
                    details = limits(r)
                elif kind == 3:
                    details = global_type(r)
                else:
                    r.byte()
                    details = types[r.number()]
                defined[KINDS[kind]].append(details)
                result.append(f"import {KINDS[kind]} {module}.{field}: {details}")
        elif section == 3:
            defined["func"] += [types[r.number()] for _ in range(r.number())]
        elif section == 4:
            defined["table"] += [table_type(r) for _ in range(r.number())]
        elif section == 5:
            defined["memory"] += [limits(r) for _ in range(r.number())]
        elif section == 6:
            for _ in range(r.number()):
                defined["global"].append(global_type(r))
                skip_expression(r)
        elif section == 7:
            for _ in range(r.number()):
                name, kind, index = r.name(), KINDS[r.byte()], r.number()
                details = defined[kind][index] if index < len(defined[kind]) else ""
                result.append(f"export {kind} {name}: {details}")
        elif section == 0:
            name = r.name()
            # The others describe the program or the tools, and are different in any case.
            if name in ("name", "producers", "target_features", "build_id") or name.startswith("."):
                result.append(f"section {name}")
            else:
                result.append(f"section {name}: {r.data[r.pos : r.end]!r}")
    return sorted(line for line in result if not line.startswith("section .debug_"))


def function_bodies(data):
    for section, r in sections(data):
        if section == 10:
            for _ in range(r.number()):
                size = r.number()
                yield r.pos, size
                r.pos += size


# ---- Programs -----------------------------------------------------------------------------------


class Compiler:
    def __init__(self, zig, work, wasmtime, cache="cache"):
        self.zig, self.work, self.wasmtime = zig, work, wasmtime
        self.env = {**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(work / cache)}

    def __call__(self, *args, **extra_env):
        return run_process([self.zig, *args], env={**self.env, **extra_env}, cwd=self.work)

    def compile(self, language, target, flags, source, output):
        if output.exists():
            return
        output.parent.mkdir(parents=True, exist_ok=True)
        result = self(language, "-target", target, *flags, "-c", source, "-o", output)
        if result["code"]:
            raise Failure(f"cannot compile {source}:\n{result['output'][:2000]}")

    def run(self, *args):
        return run_process([self.wasmtime, "run", *args], cwd=self.work)


def download(work):
    # Nothing here keeps a whole file in memory: on Linux, the peak memory of a process starts with
    # that of the one that started it.
    source = work / "src"
    source.mkdir(parents=True, exist_ok=True)
    for name, (url, sha256) in DOWNLOADS.items():
        path = source / name
        if not path.exists():
            print(f"downloading {url}", flush=True)
            part = path.with_suffix(".part")
            with urllib.request.urlopen(url) as response, part.open("wb") as file:
                shutil.copyfileobj(response, file)
            part.replace(path)
        with path.open("rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != sha256:
                raise Failure(f"{path} has another SHA-256 than expected")
        folder = source / name.split(".tar")[0].split(".zip")[0]
        if not folder.exists():
            if name.endswith(".zip"):
                with zipfile.ZipFile(path) as archive:
                    archive.extractall(source)
            elif name.endswith(".tar.gz"):
                # In a process of its own, because the list of files takes memory too.
                extract = "import sys, tarfile; tarfile.open(sys.argv[1]).extractall(sys.argv[2], filter='data')"
                subprocess.run([sys.executable, "-c", extract, path, source], check=True)
    (source / "bullet_main.cpp").write_text(BULLET_MAIN)
    (source / "libcxx_main.cpp").write_text(LIBCXX_MAIN)


def program_objects(compiler, programs, modes):
    """Compiles programs with debug information. Returns {program: {mode: objects}}.

    More options for the compiler can follow after the name of the mode.
    """
    source = compiler.work / "src"
    sqlite, bullet = source / "sqlite-amalgamation-3510100", source / "bullet3-3.25" / "src"
    sqlite_flags = [f"-D_WASI_EMULATED_{name.upper().replace('-', '_')}" for name in WASI_EMULATED]
    sqlite_flags += ["-DSQLITE_THREADSAFE=0", "-DSQLITE_OMIT_LOAD_EXTENSION", f"-I{sqlite}"]
    sqlite_flags.append("-DSQLITE_ENABLE_RTREE")  # `speedtest1` fails without it.
    bullet_flags = ["-w", "-fno-exceptions", "-std=c++17", f"-I{bullet}"]
    # Compiles again if something changed.
    version = compiler("version")["output"]
    key = hashlib.sha256(f"{version}{DOWNLOADS}{C_FLAGS}{sqlite_flags}{bullet_flags}{BULLET_MAIN}{LIBCXX_MAIN}".encode()).hexdigest()[:16]
    jobs, objects = [], {program: {} for program in programs}
    for mode in modes:
        name, *options = mode.split()
        for program, language, flags, files in (
            ("sqlite", "cc", sqlite_flags, [sqlite / "sqlite3.c", source / "speedtest1.c"]),
            ("bullet", "c++", bullet_flags, [
                *sorted(itertools.chain.from_iterable(
                    (bullet / part).rglob("*.cpp")
                    for part in ("LinearMath", "BulletCollision", "BulletDynamics", "BulletSoftBody")
                )),
                source / "bullet_main.cpp",
            ]),
            ("libcxx", "c++", ["-fno-exceptions", "-std=c++17"], [source / "libcxx_main.cpp"]),
        ):  # fmt: skip
            if program not in programs:
                continue
            folder = compiler.work / "obj" / key / mode.replace(" ", "") / program
            objects[program][mode] = [folder / f"{file.stem}.o" for file in files]
            for file, output in zip(files, objects[program][mode]):
                jobs.append((language, "wasm32-wasi", ["-g", *C_FLAGS[name], *options, *flags], file, output))
    print(f"compiling {len(jobs)} files", flush=True)
    with ThreadPoolExecutor(max(1, (os.cpu_count() or 2) - 1)) as pool:
        list(pool.map(lambda job: compiler.compile(*job), jobs))
    return objects


def link_inputs(compiler, program, mode, objects, strip):
    """All files of a link, with libc and compiler-rt, so that both linkers get the same ones."""
    libraries = ["-lc", *(f"-lwasi-emulated-{n}" for n in WASI_EMULATED)] if program == "sqlite" else ["-lc", "-lc++"]
    result = compiler(
        "build-exe", "-target", "wasm32-wasi", f"-O{mode}".split()[0], *mode.split()[1:], strip, *objects, *libraries,
        "-flld", "--verbose-link", "-femit-bin=inputs.wasm",
    )  # fmt: skip
    command = next((line for line in result["output"].splitlines() if line.startswith("wasm-ld ")), None)
    if result["code"] or command is None:
        raise Failure(f"cannot link {program}:\n{result['output'][:2000]}")
    return [arg for arg in command.split(" ") if arg.endswith((".o", ".a")) and not arg.startswith("-")]


def link_program(compiler, program, mode, objects, strip, reps, wazigb=None):
    """Links with all linkers, one after the other, and returns {linker: measurements}."""
    inputs = link_inputs(compiler, program, mode, objects, strip)
    linkers = {linker: (compiler, flag) for linker, flag in LINKERS.items()}
    if wazigb:
        linkers["wazigb"] = (wazigb, "-fno-lld")
    runs = {linker: [] for linker in linkers}
    outputs = {
        linker: compiler.work / "out" / f"{program}-{mode.replace(' ', '')}{strip}-{linker}.wasm"
        for linker in linkers
    }
    for _ in range(reps + 1):  # The first one warms up the file cache.
        for linker, (zig, flag) in linkers.items():
            shutil.rmtree(compiler.work / "link-cache", ignore_errors=True)
            result = zig(
                "build-exe", "-target", "wasm32-wasi", f"-O{mode}".split()[0], *mode.split()[1:], strip, flag, *inputs,
                "-fno-compiler-rt", "-fno-ubsan-rt", "--stack", "16777216", f"-femit-bin={outputs[linker]}",
                ZIG_LOCAL_CACHE_DIR="link-cache",
            )  # fmt: skip
            if result["code"]:
                raise Failure(f"{linker} cannot link {program}:\n{result['output'][:2000]}")
            runs[linker].append(result)
    return {
        linker: {
            "file": outputs[linker],
            "size": outputs[linker].stat().st_size,
            "wall": statistics.median(r["wall"] for r in results[1:]),
            "cpu": statistics.median(r["cpu"] for r in results[1:]),
            "peak": max(r["peak"] for r in results[1:]),
        }
        for linker, results in runs.items()
    }


class Report:
    """Prints Markdown tables, and remembers which conditions are not met."""

    def __init__(self):
        self.failures = []

    def table(self, title, header, rows):
        print(f"\n### {title}\n\n| {' | '.join(header)} |\n|{' --- |' * len(header)}")
        for row in rows:
            print(f"| {' | '.join(row)} |", flush=True)

    def check(self, condition, text):
        if not condition:
            self.failures.append(text)
        return "" if condition else " ❌"


def percent(new, old):
    return f"{(new / old - 1) * 100:+.1f}%"


def check_links(title, compiler, wazigb, objects, strip, reps, report):
    """Links all programs, compares size, time, and memory, and returns {(program, mode): measurements}."""
    links = {
        (program, mode): link_program(compiler, program, mode, files, strip, reps, wazigb)
        for program, by_mode in objects.items()
        for mode, files in by_mode.items()
    }
    size_limit = SIZE_LIMIT if strip == "-fstrip" else DEBUG_SIZE_LIMIT
    for linker, linker_title in (("own", "Own"), ("wazigb", "`wazigb`")):
        rows = []
        for (program, mode), link in links.items():
            if linker not in link:
                continue
            lld, own, name = link["wasm-ld"], link[linker], f"{program} {mode}"
            failure = f"{title}, {name}" if linker == "own" else f"{title}, {name} with {linker}"
            time_limit = SQLITE_DEBUG_LINK_TIME_LIMIT if name == "sqlite Debug" else LINK_TIME_LIMIT
            rows.append([
                name, f"{lld['size']:,}",
                f"{own['size']:,} ({percent(own['size'], lld['size'])})"
                + report.check(own["size"] <= lld["size"] * size_limit, f"{failure}: size"),
                f"{lld['wall']:.3f} s",
                f"{own['wall']:.3f} s"
                + report.check(own["wall"] <= lld["wall"] * time_limit, f"{failure}: link time"),
                f"{lld['peak']:.0f} MiB",
                f"{own['peak']:.0f} MiB"
                + report.check(own["peak"] <= lld["peak"] * MEMORY_LIMIT, f"{failure}: memory"),
            ])  # fmt: skip
        if rows:
            report.table(
                f"{title}, {linker_title.lower()}",
                [
                    "Program", "Size, `wasm-ld`", f"Size, {linker_title}", "Link, `wasm-ld`", f"Link, {linker_title}",
                    "Memory, `wasm-ld`", f"Memory, {linker_title}",
                ],
                rows,
            )
    return links


RUN_ARGS = {"sqlite": ["--memdb", "--size", "50"], "bullet": ["200"], "libcxx": ["20000"]}


def check_run(compiler, links, reps, report):
    rows = []
    for (program, mode), both in links.items():
        name = f"{program} {mode}"
        times, outputs = {linker: [] for linker in both}, {linker: set() for linker in both}
        for linker, link in both.items():
            link["compiled"] = link["file"].with_suffix(".cwasm")
            link["compiled"].unlink(missing_ok=True)
            result = run_process([compiler.wasmtime, "compile", link["file"], "-o", link["compiled"]])
            link["error"] = result["output"] if result["code"] else ""
            if link["error"]:
                print(f"{name}, {linker}: Wasmtime cannot compile it:\n{link['error'][:1000]}", flush=True)
        for _, linker in itertools.product(range(reps), both):
            if both[linker]["compiled"].exists():
                result = compiler.run("--allow-precompiled", both[linker]["compiled"], *RUN_ARGS[program])
                times[linker].append(result["cpu"])
                # `speedtest1` prints times.
                outputs[linker].add((result["code"], re.sub(r"\d+\.\d+s", "", result["output"])))

        def good(linker):
            return len(outputs[linker]) == 1 and next(iter(outputs[linker]))[0] == 0

        lld, own = (min(times[linker]) if good(linker) else None for linker in LINKERS)
        if lld is None:
            # LLVM makes functions with more than 50,000 locals in SQLite in Debug. Ours merges them.
            result = ("only ours runs" if own else "does not run") + report.check(
                own is not None and name == "sqlite Debug" and "too many locals" in both["wasm-ld"]["error"],
                f"{name}: does not run",
            )
        elif own is None:
            result = "ours does not run" + report.check(False, f"{name}: does not run")
        else:
            same = outputs["wasm-ld"] == outputs["own"]
            result = ("same" if same else "different") + report.check(same, f"{name}: output")
            result += report.check(own <= lld * RUN_TIME_LIMIT, f"{name}: run time")
        if "wazigb" in both and not (good("wazigb") and outputs["wazigb"] == outputs["own"]):
            result += ", with `wazigb` different" + report.check(False, f"{name} with wazigb: output")
        rows.append([
            name,
            f"{lld:.3f} s" if lld else "–",
            f"{own:.3f} s" + (f" ({percent(own, lld)})" if lld else "") if own else "–",
            result,
        ])  # fmt: skip
    report.table("Run time in Wasmtime", ["Program", "`wasm-ld`", "Own", "Output"], rows)


def check_dwarf(links, symbolizer, report):
    def symbols(file, addresses):
        process = subprocess.run(
            # With `short`, functions come from the debug information and not from the `name` section.
            [symbolizer, f"--obj={file}", "--output-style=JSON", "--functions=short"],
            input="".join(f"{address:#x}\n" for address in addresses), capture_output=True, text=True, check=False,
        )  # fmt: skip
        results = [json.loads(line) for line in process.stdout.splitlines() if line.startswith("{")]
        if process.returncode or len(results) != len(addresses):
            raise Failure(f"{symbolizer} failed for {file}:\n{process.stderr[:2000]}")
        return [result.get("Symbol", []) for result in results]

    def places(file, offsets):
        # Some versions of `llvm-symbolizer` count from the start of the file, and others from the start
        # of the code. With the right ones, it finds functions that start where some of the places are.
        code = next(r.pos for section, r in sections(file.read_bytes()) if section == 10)

        def known_starts(results):
            starts = (int(s[-1].get("StartAddress") or "0", 16) if s else 0 for s in results)
            return sum(start in (offset, offset - code) for start, offset in zip(starts, offsets))

        answers = (symbols(file, [offset - base for offset in offsets]) for base in (0, code))
        return [
            [(s["FileName"], s["Line"], s["Column"]) for s in result] for result in max(answers, key=known_starts)
        ]

    rows = []
    for (program, mode), both in links.items():
        bodies = {}
        for linker, link in both.items():
            functions = list(function_bodies(link["file"].read_bytes()))
            counts = Counter(size for _, size in functions)
            # The linkers order functions in different ways, so a size that is unique identifies one.
            bodies[linker] = {size: start for start, size in functions if counts[size] == 1 and size > 20}
        for linker in list(both)[1:]:
            sizes = sorted(bodies["wasm-ld"].keys() & bodies[linker].keys())
            offsets = [(size, offset) for size in sizes for offset in (0, size // 4, size // 2, 3 * size // 4, size - 2)]
            lld, own = (places(both[k]["file"], [bodies[k][s] + o for s, o in offsets]) for k in ("wasm-ld", linker))
            known = [(a, b) for a, b in zip(lld, own) if a and a[0][1]]
            same = sum(a == b for a, b in known)
            name = f"{program} {mode}" + ("" if linker == "own" else f" with {linker}")
            # If few functions have the same size with both, or few have line numbers, this says nothing.
            good = len(sizes) >= 0.9 * len(bodies["wasm-ld"]) and len(known) > 100 and same >= DWARF_LIMIT * len(known)
            rows.append([
                name,
                f"{len(sizes):,} of {len(bodies['wasm-ld']):,}",
                f"{same:,} of {len(known):,}" + report.check(good, f"{name}: DWARF"),
            ])  # fmt: skip
    report.table("Places in the code", ["Program", "Functions compared", "Same line"], rows)


# ---- Cases --------------------------------------------------------------------------------------

WASI, WASIP2, WASIP3 = "wasm32-wasi", "wasm32-wasip2", "wasm32-wasip3"
FREE, FREE64 = "wasm32-freestanding", "wasm64-freestanding"
THREADS = "-mcpu=generic+atomics+bulk_memory+extended_const"
EXCEPTIONS = "-mcpu=generic+exception_handling+multivalue+reference_types"

SOURCES = {
    "main.c": '#include <stdio.h>\nint f(int); int main(int c, char **v) { printf("f=%d\\n", f(c)); }',
    "f.c": "int f(int x) { return x + 41; }",
    "lib.c": """
        extern int host(int); static int tab[1000]; int data = 7;
        __attribute__((visibility("default"))) int vis(int x) { return host(x) + data + tab[x]; }
        __attribute__((visibility("hidden"))) int hid(int x) { return x; }
        int (*fp)(int) = vis; int call(int x) { return fp(x) + hid(x); }""",
    "pic.c": """
        extern int ext_data; extern int ext_fn(int); int my_data = 5; static int loc = 3;
        int my_fn(int x) { return ext_fn(x) + ext_data + my_data + loc++; }
        int (*get(void))(int) { return my_fn; }""",
    "constructor.cpp": """
        extern "C" int seed(void); struct S { int v; S() : v(seed() + 42) {} }; static S s;
        extern "C" __attribute__((export_name("get"))) int get() { return s.v; }
        extern "C" __attribute__((noinline)) int seed(void) { static volatile int z = 0; return z; }""",
    "start_stop.c": """
        #include <stdio.h>
        __attribute__((section("mysec"), used)) static const int a = 1, b = 2;
        extern const int __start_mysec[], __stop_mysec[];
        int main(void) { int n = 0; for (const int *p = __start_mysec; p < __stop_mysec; p++) n += *p; printf("sum=%d\\n", n); }""",
    "sig_main.c": '#include <stdio.h>\nint g(int, int); int main(void) { puts("before"); fflush(stdout); return g(1, 2); }',
    "sig.c": "int g(int a) { return a; }",
    "sig_address.c": """
        #include <stdio.h>
        void g(void); int main(void) { int (*volatile f)(int) = (int (*)(int))g; printf("%d\\n", f(5)); }""",
    "check_function.c": "char read(void); int main(int argc, char **v) { if (argc > 1000) return read(); }",
    "simd.c": """
        #include <wasm_simd128.h>
        int f(int x) { return wasm_i32x4_extract_lane(wasm_i32x4_add(wasm_i32x4_splat(x), wasm_i32x4_splat(41)), 2); }""",
    "symbols.c": """
        #include <stdio.h>
        extern unsigned char __heap_base, __heap_end, __data_end, __global_base, __dso_handle;
        int main(void) { printf("%d %d %d\\n", &__heap_base >= &__data_end, &__heap_end >= &__heap_base, &__data_end > &__global_base); }""",
    "stack_symbols.c": """
        #include <stdio.h>
        extern unsigned char __stack_low, __stack_high;
        int main(void) { char c; printf("%d\\n", &c >= &__stack_low && &c < &__stack_high); }""",
    "base_symbols.c": """
        #include <stdio.h>
        extern unsigned char __memory_base, __table_base;
        int main(void) { printf("%d %d\\n", (int)&__memory_base, (int)&__table_base); }""",
    "priority.c": """
        #include <stdio.h>
        __attribute__((constructor(200))) static void b(void) { puts("200"); }
        __attribute__((constructor(101))) static void a(void) { puts("101"); }
        __attribute__((destructor)) static void d(void) { puts("dtor"); }
        int main(void) { puts("main"); }""",
    "alias.c": """
        #include <stdio.h>
        int real(void) { return 9; } int al(void) __attribute__((alias("real")));
        int wk(void) __attribute__((weak, alias("real"))); extern int undefd(void) __attribute__((weak));
        int main(void) { printf("%d %d %d\\n", al(), wk(), undefd ? 1 : 0); }""",
    "thread_local.c": """
        #include <stdatomic.h>
        _Thread_local int t = 5; atomic_int g;
        __attribute__((export_name("inc"))) int inc(void) { return atomic_fetch_add(&g, 1) + t++; }""",
    "undefined.c": "int nothere(int); int main(void) { return nothere(3); }",
    "large.c": """
        #include <stdio.h>
        #include <stdlib.h>
        static char big[100 << 20];
        int main(void) { big[99 << 20] = 1; char *p = malloc(50 << 20); p[1] = 2; printf("%d\\n", big[99 << 20] + p[1]); }""",
    "reactor.c": """
        static int v; __attribute__((constructor)) static void c(void) { v = 40; }
        __attribute__((export_name("two"))) int two(void) { return v + 2; }""",
    "strings.c": """
        #include <stdio.h>
        const char *a(void); const char *b(void); int main(void) { printf("%s %s %d\\n", a(), b(), a() == b()); }""",
    "strings_a.c": 'const char *a(void) { return "a long shared string literal"; }',
    "strings_b.c": 'const char *b(void) { return "a long shared string literal"; }',
    "global_import.s": """
.globaltype hostg, i32, immutable
.import_module hostg, env
.import_name hostg, hostg
.functype getg () -> (i32)
.globl getg
.export_name getg, getg
.type getg,@function
getg:
 .functype getg () -> (i32)
 global.get hostg
 end_function
""",
    "global_define.c": """
        asm(".globaltype counter, i32\\n.globl counter\\ncounter:\\n");
        void touch(void) { __asm__("i32.const 7\\nglobal.set counter"); }""",
    "global_use.c": """
        asm(".globaltype counter, i32\\n"); void touch(void);
        __attribute__((export_name("get"))) int get(void) {
            int r; touch(); __asm__("global.get counter\\nlocal.set %0" : "=r"(r)); return r;
        }""",
    "exceptions.cpp": """
        #include <cstdio>
        #include <stdexcept>
        int main() { try { throw std::runtime_error("boom"); } catch (const std::exception &e) { printf("caught %s\\n", e.what()); } }""",
    "aligned.c": """
        #include <stdio.h>
        struct __attribute__((aligned(64))) A { int x; } a = {1};
        int main(void) { printf("%d %d\\n", (int)((unsigned long)&a % 64), a.x); }""",
    "custom_a.s": '.section .custom_section.mysection,"",@\n.ascii "hello custom"\n',
    "custom_b.s": '.section .custom_section.mysection,"",@\n.ascii " and more"\n',
    "externref.c": """
        static __externref_t table[0];
        __attribute__((export_name("put"))) void put(__externref_t r) { __builtin_wasm_table_set(table, 0, r); }
        __attribute__((export_name("size"))) int size(void) { return __builtin_wasm_table_size(table); }""",
    "virtual.cpp": """
        #include <cstdio>
        struct A { virtual int f() { return 1; } }; struct B : A { int f() override { return 2; } };
        __attribute__((noinline)) int call(A &a) { return a.f(); } int main() { B b; printf("%d\\n", call(b)); }""",
    "thread_local.cpp": """
        #include <cstdio>
        struct T { int v; T() : v(3) {} ~T() { puts("~T"); } }; thread_local T t; int main() { printf("%d\\n", t.v); }""",
    "unused.c": """
        __attribute__((import_module("m"), import_name("imp"))) int imp(int); int unused(int x) { return imp(x); }""",
    "names.c": """
        __attribute__((export_name("weird name!"))) int w(void) { return 1; }
        __attribute__((import_module("m"), import_name("imp"))) int imp(int); int main(void) { return 0; }""",
    "zeros.c": """
        volatile int seven = 7, zeros[1000];
        int sum(void) { int n = seven; for (int i = 0; i < 1000; i++) n |= zeros[i]; return n; }""",
    # A memory that is not empty when the program starts.
    "used_memory.wat": """
(module
  (memory (export "memory") 32)
  (func $fill (local $address i32)
    (loop $next
      (i32.store (local.get $address) (i32.const -1))
      (local.set $address (i32.add (local.get $address) (i32.const 4)))
      (br_if $next (i32.lt_u (local.get $address) (i32.const 2097152)))))
  (start $fill))
""",
}

# name: (target, link options, [(source, compile options...), ...], how to run it)
# To run: None compares only the imports, exports, and custom sections, "" runs the program, and
# another string calls that export.
COMMAND = ["-lc"]
LIBRARY = ["-fno-entry", "--import-symbols"]
MAIN = [("main.c",), ("f.c",)]
CASES = {
    "two objects": (WASI, COMMAND, MAIN, ""),
    "--import-memory": (WASI, [*COMMAND, "--import-memory"], MAIN, None),
    "--import-memory, memory in use": (FREE, ["-fno-entry", "--export=sum", "--import-memory"], [("zeros.c",)], "sum"),
    "--import-memory -mcpu=mvp": (FREE, ["-fno-entry", "--export=sum", "--import-memory", "-mcpu=mvp"], [("zeros.c", "-mcpu=mvp")], "sum"),
    "--import-memory --export-memory": (WASI, [*COMMAND, "--import-memory", "--export-memory"], MAIN, None),
    "--global-base after the stack": (WASI, [*COMMAND, "--global-base=65536", "--stack", "65536"], MAIN, ""),
    "--global-base in the stack": (WASI, [*COMMAND, "--global-base=65536", "--stack", "131072"], MAIN, ""),
    "--initial-memory --max-memory": (WASI, [*COMMAND, "--initial-memory=33554432", "--max-memory=67108864"], MAIN, None),
    "--export-table": (WASI, [*COMMAND, "--export-table"], MAIN, None),
    "--import-table": (FREE, [*LIBRARY, "--import-table", "--export=call"], [("lib.c",)], None),
    "--growable-table": (FREE, [*LIBRARY, "--growable-table", "--export-table", "--export=call"], [("lib.c",)], None),
    "--export": (FREE, [*LIBRARY, "--export=vis"], [("lib.c",)], None),
    "--export of data": (FREE, [*LIBRARY, "--export=data"], [("lib.c",)], None),
    "-rdynamic": (FREE, [*LIBRARY, "-rdynamic"], [("lib.c",)], None),
    "undefined symbol in a library": (FREE, ["-fno-entry", "--export=vis"], [("lib.c",)], None),
    "undefined symbol": (WASI, COMMAND, [("undefined.c",)], ""),
    "wasm64": (FREE64, [*LIBRARY, "--export=vis"], [("lib.c",)], None),
    "constructor in a library": (FREE, ["-fno-entry"], [("constructor.cpp",)], "get"),
    "-dynamic": (FREE, ["-dynamic", "--import-symbols"], [("pic.c", "-fPIC")], None),
    "-fPIE": (FREE, [*LIBRARY, "-fPIE", "-rdynamic"], [("pic.c", "-fPIC")], None),
    "-fPIC in a static link": (WASI, COMMAND, [("main.c", "-fPIC"), ("f.c", "-fPIC")], ""),
    "--shared-memory": (FREE, ["-fno-entry", THREADS, "--shared-memory", "--max-memory=33554432", "--import-memory", "--export-memory", "--export=__wasm_init_tls"], [("thread_local.c", "-matomics", "-mbulk-memory")], None),
    "--shared-memory, more features in the object": (FREE, ["-fno-entry", "-mcpu=generic+atomics+bulk_memory", "--shared-memory", "--max-memory=33554432", "--export=__wasm_init_tls"], [("thread_local.c", "-matomics", "-mbulk-memory")], None),
    "__start_ and __stop_": (WASI, COMMAND, [("start_stop.c",)], ""),
    "another signature, called": (WASI, COMMAND, [("sig_main.c",), ("sig.c",)], ""),
    "another signature, only the address": (WASI, COMMAND, [("sig_address.c",), ("sig.c",)], ""),
    "check_function_exists of CMake": (WASI, COMMAND, [("check_function.c", "-fno-builtin", "-O0", "-fno-sanitize=undefined")], ""),
    "features of the objects": (WASI, COMMAND, [("main.c",), ("simd.c", "-msimd128")], ""),
    "-mcpu=mvp objects": (WASI, COMMAND, [("main.c", "-mcpu=mvp"), ("f.c", "-mcpu=mvp")], ""),
    "__heap_base, __data_end, and others": (WASI, COMMAND, [("symbols.c",)], ""),
    "__stack_low, __stack_high": (WASI, COMMAND, [("stack_symbols.c",)], ""),
    "__memory_base, __table_base": (WASI, COMMAND, [("base_symbols.c",)], ""),
    "constructor priorities": (WASI, COMMAND, [("priority.c",)], ""),
    "aliases and weak symbols": (WASI, COMMAND, [("alias.c",)], ""),
    "100 MiB of zeros": (WASI, COMMAND, [("large.c",)], ""),
    "reactor": (WASI, [*COMMAND, "-mexec-model=reactor"], [("reactor.c",)], "two"),
    "Preview 2": (WASIP2, COMMAND, MAIN, ""),
    "Preview 3": (WASIP3, COMMAND, MAIN, ""),
    "equal strings": (WASI, COMMAND, [("strings.c",), ("strings_a.c",), ("strings_b.c",)], ""),
    "imported global": (FREE, LIBRARY, [("global_import.s",)], None),
    "global of another object": (FREE, ["-fno-entry"], [("global_define.c",), ("global_use.c",)], "get"),
    "externref table": (FREE, ["-fno-entry"], [("externref.c", "-mreference-types")], "size"),
    "--no-gc-sections": (WASI, [*COMMAND, "--no-gc-sections"], [*MAIN, ("unused.c",)], None),
    "--gc-sections": (WASI, [*COMMAND, "--gc-sections"], [*MAIN, ("unused.c",)], None),
    "--build-id": (WASI, [*COMMAND, "--build-id=fast", "-fno-strip"], MAIN, None),
    "--build-id -fstrip": (WASI, [*COMMAND, "--build-id=fast", "-fstrip"], MAIN, None),
    "--build-id=sha1": (WASI, [*COMMAND, "--build-id=sha1", "-fno-strip"], MAIN, None),
    "C++ exceptions": (WASI, [*COMMAND, "-lc++", EXCEPTIONS], [("exceptions.cpp", "-fwasm-exceptions", EXCEPTIONS)], ""),
    "aligned data": (WASI, COMMAND, [("aligned.c",)], ""),
    "custom sections": (FREE, ["-fno-entry", "-fno-strip"], [("custom_a.s",), ("custom_b.s",), ("f.c",)], None),
    "custom sections -fstrip": (FREE, ["-fno-entry", "-fstrip"], [("custom_a.s",), ("custom_b.s",), ("f.c",)], None),
    "virtual functions with -fPIC": (WASI, [*COMMAND, "-lc++"], [("virtual.cpp", "-fPIC")], ""),
    "thread_local with a constructor": (WASI, [*COMMAND, "-lc++"], [("thread_local.cpp",)], ""),
    "names of imports and exports": (WASI, COMMAND, [("names.c",)], None),
    "-flto": (WASI, COMMAND, [("main.c", "-flto"), ("f.c", "-flto")], ""),
    "-flto=thin": (WASI, COMMAND, [("main.c", "-flto=thin"), ("f.c", "-flto=thin")], ""),
    "-flto of one object": (WASI, COMMAND, [("main.c",), ("f.c", "-flto")], ""),
    "-flto, constructor priorities": (WASI, COMMAND, [("priority.c", "-flto")], ""),
    "-flto, undefined symbol": (WASI, COMMAND, [("undefined.c", "-flto")], ""),
    "-flto, custom sections": (FREE, ["-fno-entry", "-fstrip"], [("custom_a.s",), ("f.c", "-flto")], None),
}  # fmt: skip

# Cases that should not link or run, with a pattern for the result of `wasm-ld`.
FAILING = {
    "undefined symbol": "error: undefined symbol",
    "undefined symbol in a library": "error: undefined symbol",
    "-flto, undefined symbol": "error: undefined symbol",
    "another signature, called": r"exit code [1-9]\d*: before",
}

# Differences that do not matter: patterns for both results, and the reason.
ACCEPTED = {
    "--global-base in the stack": ("error", "exit code 0: f=42", "ours puts the stack after the data"),
    "equal strings": (
        "exit code 0: a long shared string literal a long shared string literal 1",
        "exit code 0: a long shared string literal a long shared string literal 0",
        "ours does not merge them, which `size` covers",
    ),
}


def check_cases(compiler, wanted, report):
    folder = compiler.work / "cases"
    # A cache would hide changes of a compiler with the same version.
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    for name, text in SOURCES.items():
        (folder / name).write_text(text + "\n")

    def try_case(name):
        target, options, sources, call = CASES[name]
        slug = re.sub(r"\W+", "-", name).strip("-")
        try:
            objects = []
            for i, (source, *flags) in enumerate(sources):
                objects.append(folder / f"{slug}-{i}.o")
                language = "c++" if source.endswith(".cpp") else "cc"
                compiler.compile(language, target, ["-O2", *flags], folder / source, objects[-1])
        except Failure as failure:
            return dict.fromkeys(LINKERS, f"does not compile: {failure}")
        results = {}
        for linker, flag in LINKERS.items():
            output = folder / f"{slug}-{linker}.wasm"
            command = "build-lib" if "-dynamic" in options else "build-exe"
            link = compiler(
                command, "-target", target, "-OReleaseSmall", flag, *objects, *options, f"-femit-bin={output}",
                ZIG_LOCAL_CACHE_DIR=str(folder / f"{slug}-{linker}-cache"),
            )  # fmt: skip
            if link["code"]:
                results[linker] = "error" + ("" if link["code"] == 1 else f" {link['code']}")
                if re.search(r"undefined .*(host|nothere)", link["output"]):
                    results[linker] += ": undefined symbol"
                continue
            if call is None:
                valid = run_process([
                    compiler.wasmtime, "compile", "-W", "all-proposals=y", output, "-o", f"{output}.cwasm",
                ])  # fmt: skip
                if valid["code"]:
                    results[linker] = "invalid module"
                else:
                    results[linker] = "links\n" + "\n".join(interface(output.read_bytes(), "--initial-memory" in name))
                continue
            flags = ["-W", "exceptions=y"] if EXCEPTIONS in options else []
            if target == WASIP3:
                flags = ["-W", "component-model-async=y,component-model-more-async-builtins=y", "-S", "p3=y"]
            if "--import-memory" in options:
                flags += ["--preload", f"env={folder / 'used_memory.wat'}"]
            if "-mcpu=mvp" in options:
                flags += ["-W", "bulk-memory=n"]
            invoke = ["--invoke", call] if call else []
            run = compiler.run(*flags, *invoke, output)
            # Leave out what differs in any case: addresses after a trap, and a warning about `--invoke`.
            text = re.sub(r"(?s)Error:.*", "", re.sub(r"(?m)^warning: using `--invoke`.*\n?", "", run["output"]))
            results[linker] = f"exit code {run['code']}: {text.strip()}"
        return results

    names = [name for name in CASES if not wanted or name in wanted]
    with ThreadPoolExecutor(max(1, (os.cpu_count() or 2) // 2)) as pool:
        results = list(pool.map(try_case, names))

    def short(result, other):
        if "\n" in result and "\n" in other:  # Two interfaces: only what is not in both.
            lines = [line for line in result.split("\n") if line not in other.split("\n")]
        else:
            lines = result.split("\n")
        return "; ".join(lines).replace("|", "\\|")[:200] or "–"

    rows, same = [], 0
    for name, result in zip(names, results):
        lld, own = result["wasm-ld"], result["own"]
        # Two errors are not a success, except where a program should not link or run.
        works = re.fullmatch(FAILING.get(name, r"links\n.*|exit code 0: .*"), lld, re.DOTALL)
        if lld == own and works:
            same += 1
            continue
        *patterns, reason = ACCEPTED.get(name, ("(?!)", "(?!)", ""))  # The default matches nothing.
        accepted = all(re.fullmatch(p, r, re.DOTALL) for p, r in zip(patterns, (lld, own)))
        mark = report.check(accepted, f"case: {name}") or f" (accepted: {reason})"
        rows.append([name, short(lld, own), short(own, lld) + mark])
    report.table(f"{same} of {len(names)} cases are the same. The others:", ["Case", "`wasm-ld`", "Own"], rows)


def find_tool(path, name):
    # `Path` drops the `./` that keeps `which` from looking in PATH.
    found = path if path and Path(path).is_file() else shutil.which(path or name)
    if not found:
        raise Failure(f"cannot find {path or name}")
    return Path(found).resolve()


def prepare_work(folder):
    """Makes the folder, and refuses one that has other files, because this script deletes some."""
    marker = folder / "compare_wasm_linkers"
    folder.mkdir(parents=True, exist_ok=True)
    if not marker.exists():
        if any(folder.iterdir()):
            raise Failure(f"{folder} is not empty, and not from an earlier run")
        marker.touch()
    if " " in str(folder.resolve()):
        raise Failure("the path of the folder must not have a space")  # See `link_inputs`.
    return folder.resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("compiler", help="`wazig` with LLVM: the program, or the folder that `zig build` made")
    parser.add_argument("--work", type=Path, default=Path("compare-wasm-linkers"), help="folder for all files. Its objects are used again the next time.")
    parser.add_argument("--wazigb", help="also check a compiler without LLVM: the program, or the folder that `zig build` made")
    parser.add_argument("--check", nargs="+", choices=CHECKS, default=CHECKS, help="only these conditions")
    parser.add_argument("--mode", nargs="+", choices=MODES, default=MODES)
    parser.add_argument("--case", nargs="+", choices=CASES, metavar="NAME", help="only these cases")
    parser.add_argument("--reps", type=int, default=7, help="how often to repeat each measurement")
    parser.add_argument("--wasmtime")
    parser.add_argument("--symbolizer", help="path of `llvm-symbolizer`")
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8")

    def find_compiler(path):
        return find_tool(str(Path(path) / "bin" / "zig") if Path(path).is_dir() else path, None)

    if args.reps < 1:
        parser.error("--reps must be at least 1")
    compiler = Compiler(find_compiler(args.compiler), prepare_work(args.work), find_tool(args.wasmtime, "wasmtime"))
    # With a cache of its own, because the version of both can be the same.
    wazigb = Compiler(find_compiler(args.wazigb), compiler.work, None, "cache-wazigb") if args.wazigb else None
    (compiler.work / "out").mkdir(exist_ok=True)
    symbolizer = find_tool(args.symbolizer, "llvm-symbolizer") if "dwarf" in args.check else None

    report = Report()
    if "cases" in args.check:
        check_cases(compiler, args.case, report)
    if {"size", "run", "dwarf", "lto"} & set(args.check):
        download(compiler.work)
    if {"size", "run", "dwarf"} & set(args.check):
        objects = program_objects(compiler, RUN_ARGS, args.mode)
        if "size" in args.check or "run" in args.check:
            size_report = report if "size" in args.check else Report()
            links = check_links("Stripped programs", compiler, wazigb, objects, "-fstrip", args.reps, size_report)
            if "run" in args.check:
                check_run(compiler, links, args.reps, report)
        if "dwarf" in args.check:
            links = check_links("Debug information", compiler, wazigb, objects, "-fno-strip", args.reps, report)
            check_dwarf(links, symbolizer, report)
    if "lto" in args.check:
        objects = program_objects(compiler, ("sqlite", "bullet"), LTO_MODES)
        links = check_links("LTO", compiler, None, objects, "-fstrip", 1, report)
        check_run(compiler, links, args.reps, report)

    if report.failures:
        print(f"\nNot met: {', '.join(report.failures)}")
        return 1
    print("\nAll of these conditions are met. The help says what is left to check by hand.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as failure:
        sys.exit(f"error: {failure}")
