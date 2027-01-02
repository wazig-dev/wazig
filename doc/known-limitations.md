# Known limitations

This page is for `v1.0.0-beta.7`. It is updated for each release, and the page at the tag of a release belongs to that release, such as [the one for `v1.0.0-beta.7`](https://github.com/wazig-dev/wazig/blob/v1.0.0-beta.7/doc/known-limitations.md).

It lists what you can run into, with a way around it if there is one. The [issues](https://github.com/wazig-dev/wazig/issues) have all known bugs, also the rare ones. "Also in Zig" means that the official Zig 0.17.1 has the same problem.

## Compilers and hosts

- `wazigb` and `wazigi` cannot compile C or C++. Use `wazig`.
- `wazigb` cannot link musl libc, and cannot build projects that ask for LLVM. Programs that it builds for x86_64 macOS do not work, and for Windows, it only supports x86_64. It compiles more slowly than `wazig`.
- `wazigi` is only the compiler, on purpose, so that it stays small. It has no `build`, `init`, `fetch`, or `run`: use `wazig` or `wazigb` for them. It can only target WebAssembly and Linux.
- `wazigi` uses features of Wasmtime that are still experimental, so other versions than 52 may not work.
- Several `wazigi` processes that start at the same time with one cache can print `unexpected EOF reading cached ZIR`. The result was right in all tests. [#671](https://github.com/wazig-dev/wazig/issues/671)
- On Macs with Intel processors, macOS does not load programs that are compiled with `-fno-llvm`.
- The macOS and Windows executables are not code signed. The [security policy](../SECURITY.md#verifying-a-release) says how to check a download.

## WASI and components

- WASI 0.3 (`wasm32-wasip3` and `wasm64-wasip3`) is experimental: its interfaces and flags can change in any release.
- On WASI 0.2, a WIT file from `-fwit-path` that defines `wasi:io` without a version conflicts with the version that libc needs.
- **Getters and setters** in WIT files need the flag `-W component-model-accessors=y` in Wasmtime 52.
- On wasm64, programs with bindings from wit-bindgen that define a resource cannot be linked. [#760](https://github.com/wazig-dev/wazig/issues/760)
- Objects and libraries of WASI SDK 34 for WASI 0.3 cannot be linked. Those for Preview 1 and 2 can. [#197](https://github.com/wazig-dev/wazig/issues/197)

### Threads on WASI 0.3

- Zig code that starts threads needs `-fno-llvm`, and C programs with threads cannot be linked with LLD.
- If the host calls an export while another call has not returned yet, the new call has a stack of at most 1 MiB. If it needs more, the program traps. The [installation guide](installation.md#targeting-wasi) says more about such calls. [#718](https://github.com/wazig-dev/wazig/issues/718)
- In a C program that has not started a thread yet, a call traps if it waits for a mutex of another call. [#718](https://github.com/wazig-dev/wazig/issues/718)
- A task that writes to a full pipe cannot be canceled with the command line tool of Wasmtime 52, because it stops the whole program until somebody reads from the pipe.
- A task that writes to a file, prints, or locks a mutex in a loop keeps all other tasks from using it. [#767](https://github.com/wazig-dev/wazig/issues/767), [#851](https://github.com/wazig-dev/wazig/issues/851)
- Wasmtime 52.0.0 can drop the instance of an HTTP server with threads when its last request has ended. Then a single client gets a new instance for each request. The requests still work. Wasmtime 51 does not have this problem. [bytecodealliance/wasmtime#15792](https://github.com/bytecodealliance/wasmtime/issues/15792)

### libc

- `dup`, `dup2`, `dup3`, `pipe`, and `pipe2` always fail with `ENOTSUP`. [#76](https://github.com/wazig-dev/wazig/issues/76)
- On Preview 1, `close(1)` followed by `open` only redirects the output if the program closed no other file before. Use `freopen`. [#595](https://github.com/wazig-dev/wazig/issues/595)
- On Preview 1, programs without libc cannot read or write files in a folder that they opened with `openDir` in Node.js and WasmEdge. Link libc, or use Wasmtime. Also in Zig. [#790](https://github.com/wazig-dev/wazig/issues/790)
- If the current directory is removed, `chdir("..")` fails. Also in Zig. [#739](https://github.com/wazig-dev/wazig/issues/739)

## .NET and Python

- Python and .NET on WASI 0.3 are experimental. They need the changes in [cataggar/cpython#9](https://github.com/cataggar/cpython/issues/9) and [cataggar/dotnet-runtime#2](https://github.com/cataggar/dotnet-runtime/issues/2), and for threads in .NET, [cataggar/dotnet-runtime#12](https://github.com/cataggar/dotnet-runtime/issues/12).
- On WASI 0.2, `System.Net.Sockets` of .NET does not work. Use WASI 0.3 for sockets.
- .NET with threads does not work with ReadyToRun. [cataggar/dotnet-runtime#11](https://github.com/cataggar/dotnet-runtime/issues/11)
- On WASI 0.3, `new TcpClient("127.0.0.1", port)` of .NET fails. A name such as `localhost` works. [cataggar/dotnet-runtime#12](https://github.com/cataggar/dotnet-runtime/issues/12)

## Incremental builds and `--watch`

- On aarch64 Linux without LLVM, stack traces after an incremental build have wrong line numbers for inlined functions. [#660](https://github.com/wazig-dev/wazig/issues/660)
- gdb still knows functions that an update removed, so a breakpoint on a line can also be in old code. A new build does not have this problem. [#646](https://github.com/wazig-dev/wazig/issues/646)
- On macOS, `--watch` can miss a file that is saved while a build runs. Save it again. [#725](https://github.com/wazig-dev/wazig/issues/725)
- On macOS and the BSDs, `--watch` does not notice a change of a file behind a symbolic link, only a change of the link. Also in Zig. [#822](https://github.com/wazig-dev/wazig/pull/822)
- `--watch` builds again and again if a step takes longer than 5 seconds and writes other contents to its own input each time. [#725](https://github.com/wazig-dev/wazig/pull/725)
- The build server (`--webui`) ends after an error in `build.zig`. Start it again. [#822](https://github.com/wazig-dev/wazig/pull/822)
- On Windows, `--watch` can run a step twice at the start, if files were created shortly before. [#725](https://github.com/wazig-dev/wazig/issues/725)
- If the sources are on a file server whose clock differs from that of the cache, a change during a build can be missed. [#716](https://github.com/wazig-dev/wazig/issues/716)
- On Windows, a run step that depends on a command, such as from `addSystemCommand`, and only on the installation of its program, can still use an old DLL. Let it depend on `b.getInstallStep()`. [#823](https://github.com/wazig-dev/wazig/pull/823)
- If two builds use the same cache at the same time, and one of them has to run a step again, the other one can fail with "No such file or directory". Start it again. [#824](https://github.com/wazig-dev/wazig/pull/824)
- On Windows, the second build compiles a C file once more if the first one used new headers, such as after a checkout. The result is right. [#782](https://github.com/wazig-dev/wazig/issues/782)

## Linkers and debug information

- GNU ld and gold refuse static libraries from incremental builds on x86_64 Linux. Run `ranlib` on them. Also in Zig. [#654](https://github.com/wazig-dev/wazig/issues/654)
- If you link a program with a shared library from an incremental build on x86_64 Linux, strip the library only afterwards. Otherwise, the program can crash. Also in Zig. [#803](https://github.com/wazig-dev/wazig/issues/803)
- On x86_64 Linux, `llvm-strip` and `llvm-objcopy` of LLVM 18 break Debug programs with glibc. Use GNU `strip`, or those of LLVM 22. Also in Zig. [#836](https://github.com/wazig-dev/wazig/issues/836)
- `patchelf` breaks programs from wazig's own linkers for Linux, which Debug builds use, if they are not position-independent. Use `-fPIE` or `-flld`. [#759](https://github.com/wazig-dev/wazig/issues/759)
- On Windows, objects from MSVC with `/DEFAULTLIB:"LIBCMT"` need LLD (`-flld`), and so do static libraries with Zig code for other tools than wazig (`-fllvm -flld`). Also in Zig. [#789](https://github.com/wazig-dev/wazig/issues/789), [#831](https://github.com/wazig-dev/wazig/issues/831)
- Two builds of the same program can still be different files. On x86_64 without LLVM, a few functions with loops can have other code, unless you use `-j1`. For Windows, and in incremental builds, the debug information has the times of the source files, also of those from `addOptions`. For macOS with LLVM, it has a random path. [#846](https://github.com/wazig-dev/wazig/issues/846), [#855](https://github.com/wazig-dev/wazig/issues/855), [#797](https://github.com/wazig-dev/wazig/issues/797)
- On Windows, stack traces only have addresses for code from MSVC, and for C code from `wazig build-lib` and `build-obj` without `-gdwarf32`, if wazig's own linker makes the program.
- On aarch64 Linux without LLVM, programs with `-fPIE` do not compile. [#662](https://github.com/wazig-dev/wazig/issues/662)
- On x86_64 Linux without LLVM, gdb cannot show optionals, error unions, and tagged unions. Use `-fllvm`. [#649](https://github.com/wazig-dev/wazig/issues/649)
- With `-O3`, static programs for musl that use `printf` are 4 to 8 KB larger than with Zig 0.17.1. [#490](https://github.com/wazig-dev/wazig/issues/490)
- Small Zig programs with libc for `x86_64-windows-gnu` are 16 KB larger than with Zig 0.17.1. `-ffunction-sections -fdata-sections` avoids most of this. [#489](https://github.com/wazig-dev/wazig/issues/489)

## Wrong results and crashes

- On x86_64 Linux, a C struct with `_Float16` members is passed to and returned from C functions in the wrong place. Also in Zig. [#758](https://github.com/wazig-dev/wazig/issues/758)
- On x86_64 Linux, C code loses a `float` of some unions as parameters or results of a function, if another member of the union has padding, such as `struct { float a; double b; }`. This is a bug of Clang. [#843](https://github.com/wazig-dev/wazig/issues/843)
- With LLVM, a tail call (`@call(.always_tail, ...)`) of a C function with `...` is a compile error if LLVM cannot do it: on x86_64, x86, and aarch64 macOS, if it has more arguments than the fixed ones, and on other CPUs, if these may not fit into registers. [#830](https://github.com/wazig-dev/wazig/pull/830)
- On 32-bit x86 with `-OReleaseSmall`, `@divTrunc`, `@divCeil`, and `@rem` of a signed integer with 65 to 128 bits by a constant power of two are wrong. Use `-OReleaseFast`. Also in Zig. [#853](https://github.com/wazig-dev/wazig/issues/853)
- On 32-bit x86 without SSE2, such as `-mcpu=i686`, `@ceil`, `@floor`, and `@round` of an `f64` are wrong. Also in Zig. [#854](https://github.com/wazig-dev/wazig/issues/854)
- On big-endian CPUs, such as s390x, some vectors of small integers have wrong elements after `@bitCast` with optimization. On aarch64_be, some vectors of `u1` and `u2` are zero if they are loaded from memory, also in Debug. [#690](https://github.com/wazig-dev/wazig/issues/690), [#691](https://github.com/wazig-dev/wazig/issues/691)
- The self-hosted backend for riscv64 (`-fno-llvm`) crashes for every program. Use LLVM, which is the default. [#791](https://github.com/wazig-dev/wazig/issues/791)
