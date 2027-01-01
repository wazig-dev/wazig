# Known limitations

This page is for `v1.0.0-beta.6`. It is updated for each release, and the page at the tag of a release belongs to that release, such as [the one for `v1.0.0-beta.6`](https://github.com/wazig-dev/wazig/blob/v1.0.0-beta.6/doc/known-limitations.md).

It lists what you can run into, with a way around it if there is one. The [issues](https://github.com/wazig-dev/wazig/issues) have all known bugs, also the rare ones. "Also in Zig" means that the official Zig 0.17.1 has the same problem.

## Compilers and hosts

- `wazigb` and `wazigi` cannot compile C or C++. Use `wazig`.
- `wazigb` cannot link musl libc, and cannot build projects that ask for LLVM. Programs that it builds for x86_64 macOS do not work, and for Windows, it only supports x86_64. It compiles more slowly than `wazig`.
- `wazigi` can only target WebAssembly and Linux. It cannot run `build`, `init`, `fetch`, or `run`, because WASI cannot start processes.
- `wazigi` uses features of Wasmtime that are still experimental, so other versions than 52 may not work.
- Several `wazigi` processes that start at the same time with one cache can print `unexpected EOF reading cached ZIR`. The result was right in all tests. [#671](https://github.com/wazig-dev/wazig/issues/671)
- On Macs with Intel processors, macOS does not load programs that are compiled with `-fno-llvm`.
- The macOS and Windows executables are not code signed. The [security policy](../SECURITY.md#verifying-a-release) says how to check a download.

## WASI and components

- WASI 0.3 (`wasm32-wasip3` and `wasm64-wasip3`) is experimental: its interfaces and flags can change in any release.
- **Bindings for different versions of WASI 0.2** in one program, such as 0.2.0 and 0.2.8, cannot share handles. Use the same version for all of them. [#692](https://github.com/wazig-dev/wazig/issues/692)
- **WIT files with getters and setters,** such as `counter: get() -> u32;`, are an error. The object file that `wit-bindgen c` writes for them works. [#666](https://github.com/wazig-dev/wazig/issues/666)
- **Programs with `main` for WASI 0.3** do not start if the world from `-fwit-path` does not export `wasi:cli/run`. Write `export wasi:cli/run@0.3.0;` in the world. [#711](https://github.com/wazig-dev/wazig/issues/711)
- `-fwasi-adapter` does not accept the adapters of Wasmtime 48 and 52. The one that wazig brings is not affected. [#667](https://github.com/wazig-dev/wazig/issues/667)
- On WASI 0.2, a WIT file from `-fwit-path` that defines `wasi:io` without a version conflicts with the version that libc needs.
- Objects and libraries of WASI SDK 34 for WASI 0.3 cannot be linked. Those for Preview 1 and 2 can. [#197](https://github.com/wazig-dev/wazig/issues/197)

### Threads on WASI 0.3

- Zig code that starts threads needs `-fno-llvm`, and C programs with threads cannot be linked with LLD.
- If the host calls an export while another call has not returned yet, the new call has a stack of at most 1 MiB. If it needs more, the program traps. The [installation guide](installation.md#targeting-wasi) says more about such calls. [#718](https://github.com/wazig-dev/wazig/issues/718)
- In a C program that has not started a thread yet, a call traps if it waits for a mutex of another call. [#718](https://github.com/wazig-dev/wazig/issues/718)
- A task that writes to a full pipe cannot be canceled. [#643](https://github.com/wazig-dev/wazig/issues/643)
- Wasmtime 52.0.0 can drop the instance of an HTTP server with threads when its last request has ended. Then a single client gets a new instance for each request. The requests still work. Wasmtime 51 does not have this problem. [bytecodealliance/wasmtime#15792](https://github.com/bytecodealliance/wasmtime/issues/15792)

### libc

- `dup`, `dup2`, `dup3`, `pipe`, and `pipe2` always fail with `ENOTSUP`. [#76](https://github.com/wazig-dev/wazig/issues/76)
- On Preview 1, `close(1)` followed by `open` only redirects the output if the program closed no other file before. Use `freopen`. [#595](https://github.com/wazig-dev/wazig/issues/595)
- On Preview 1, a program with several folders finds none of them if it closes descriptor 3 before it uses a path. [#698](https://github.com/wazig-dev/wazig/issues/698)
- On Preview 1, `faccessat` with `W_OK` says that a file in a folder that the program opened cannot be written. Open the file instead. Also in Zig. [#672](https://github.com/wazig-dev/wazig/issues/672)
- On WASI 0.2, `fcntl` with `F_GETFL` does not show `O_NONBLOCK` for a file, also after `F_SETFL` has set it. [#696](https://github.com/wazig-dev/wazig/issues/696)
- `linkat` fails if both paths are absolute or relative to the current directory. Use `link`. Also in Zig. [#699](https://github.com/wazig-dev/wazig/issues/699)
- After `chdir("..")`, relative paths fail if the folder that the program came from is removed. [#713](https://github.com/wazig-dev/wazig/issues/713)

## .NET and Python

- Python and .NET on WASI 0.3 are experimental. They need the changes in [cataggar/cpython#9](https://github.com/cataggar/cpython/issues/9) and [cataggar/dotnet-runtime#2](https://github.com/cataggar/dotnet-runtime/issues/2), and for threads in .NET, [cataggar/dotnet-runtime#12](https://github.com/cataggar/dotnet-runtime/issues/12).
- On WASI 0.2, `System.Net.Sockets` of .NET does not work. Use WASI 0.3 for sockets.
- On WASI 0.2, the event loop of .NET uses version 0.2.8, so it cannot wait for handles from bindings for another version. [#692](https://github.com/wazig-dev/wazig/issues/692)
- .NET with threads does not work with ReadyToRun. [cataggar/dotnet-runtime#11](https://github.com/cataggar/dotnet-runtime/issues/11)
- On WASI 0.3, `new TcpClient("127.0.0.1", port)` of .NET fails. A name such as `localhost` works. [cataggar/dotnet-runtime#12](https://github.com/cataggar/dotnet-runtime/issues/12)
- On WASI 0.2, the test `test_blocking` of Python fails. [#696](https://github.com/wazig-dev/wazig/issues/696)

## Incremental builds and `--watch`

- With `-fincremental` and LLVM, the compiler can crash if one update changes two types that are used together, such as in one tuple. It works without LLVM. [#706](https://github.com/wazig-dev/wazig/issues/706)
- On aarch64 Linux without LLVM, stack traces after an incremental build have wrong line numbers for inlined functions. [#660](https://github.com/wazig-dev/wazig/issues/660)
- gdb still knows functions that an update removed, so a breakpoint on a line can also be in old code. A new build does not have this problem. [#646](https://github.com/wazig-dev/wazig/issues/646)
- `--watch` does not notice a change in a source file that is a symbolic link, only a change of the link. Also in Zig. [#673](https://github.com/wazig-dev/wazig/issues/673)
- `--watch` does not install or copy a program from `findProgramLazy` again if it changes. Start it again. [#694](https://github.com/wazig-dev/wazig/issues/694)
- On macOS, `--watch` can miss a file that is saved while a build runs. Save it again. [#725](https://github.com/wazig-dev/wazig/issues/725)
- `--watch` ends if `build.zig` has an error, or if it is read while an editor saves it. Start it again. [#729](https://github.com/wazig-dev/wazig/issues/729)
- `--watch` can miss a file that is saved within about 20 ms after a generator ran. Save it again. [#728](https://github.com/wazig-dev/wazig/issues/728)
- `--watch` builds again and again if a step takes longer than 5 seconds and writes other contents to its own input each time, if it only opens its input for writing, or if two steps write each other's input. [#725](https://github.com/wazig-dev/wazig/issues/725), [#730](https://github.com/wazig-dev/wazig/issues/730)
- On Windows, `--watch` can run a step twice at the start, if files were created shortly before. [#725](https://github.com/wazig-dev/wazig/issues/725)
- If the sources are on a file server whose clock differs from that of the cache, a change during a build can be missed. [#716](https://github.com/wazig-dev/wazig/issues/716)
- If an input file of a run step changes before the program reads it, and is changed back before the next build, the cache has a wrong result. Change the file, or delete the cache. [#717](https://github.com/wazig-dev/wazig/issues/717)
- With `--watch -fqemu`, pipes of programs that could not be started stay open, 24 for each build in one project. Start it again after many builds. Also in Zig. [#712](https://github.com/wazig-dev/wazig/issues/712)
- On Windows, a run step that depends on the installation of a program, but not of its DLL, can use the old DLL. Let it depend on `b.getInstallStep()`. [#680](https://github.com/wazig-dev/wazig/issues/680)

## Linkers and debug information

- If GNU ld links an object file that was compiled without LLVM, which is the default for Debug on x86_64 Linux, it makes the stack of the program executable, with a warning. `-fllvm` avoids this. Also in Zig. [#653](https://github.com/wazig-dev/wazig/issues/653)
- GNU ld and gold refuse static libraries from incremental builds on x86_64 Linux. Run `ranlib` on them. Also in Zig. [#654](https://github.com/wazig-dev/wazig/issues/654)
- A program with glibc from an incremental build on x86_64 Linux does not start after GNU `strip`. Use `llvm-strip`. Also in Zig. [#702](https://github.com/wazig-dev/wazig/issues/702)
- On aarch64 Linux without LLVM, programs with `-fPIE` do not compile. [#662](https://github.com/wazig-dev/wazig/issues/662)
- On x86_64 Linux without LLVM, gdb cannot show optionals, error unions, and tagged unions. Use `-fllvm`. [#649](https://github.com/wazig-dev/wazig/issues/649)
- On Windows, stack traces only have addresses for C code next to Zig code that is compiled without LLVM, and for `-fllvm -fno-lld`. [#515](https://github.com/wazig-dev/wazig/issues/515)
- With `-O3`, static programs for musl that use `printf` are 4 to 8 KB larger than with Zig 0.17.1. [#490](https://github.com/wazig-dev/wazig/issues/490)
- Small Zig programs with libc for `x86_64-windows-gnu` are 16 KB larger than with Zig 0.17.1. `-ffunction-sections -fdata-sections` avoids most of this. [#489](https://github.com/wazig-dev/wazig/issues/489)

## Wrong results and crashes

- On aarch64 without LLVM, the compiler crashes for some arrays as arguments, such as two elements of 5 to 7 bytes. `-fllvm` avoids this. [#734](https://github.com/wazig-dev/wazig/issues/734)
- On x86_64 without LLVM, which is the default for Debug on Linux, a union does not compile as a parameter or a result of a C function if two of its members have an `f32` at byte 8. Use `-fllvm`. Also in Zig. [#735](https://github.com/wazig-dev/wazig/issues/735)
- If a Zig program links glibc, `std.Thread.spawn` panics with a small `stack_size`, such as 256 KB. Also in Zig. [#610](https://github.com/wazig-dev/wazig/issues/610)

These are bugs in LLVM 22, which only happen with optimization. Debug builds are right. Also in Zig:

- A vector that is used as another type, such as with `@bitCast` from `@Vector(2, u160)` to `@Vector(5, u64)`, can have wrong elements if the size of neither element is a multiple of the other one. [#580](https://github.com/wazig-dev/wazig/issues/580), [#687](https://github.com/wazig-dev/wazig/issues/687)
- An integer that is put together from two values in memory can be wrong if it has fewer bits than both together, such as a `u12` from two bytes. Use a `u16`, and `@truncate` the result. [#685](https://github.com/wazig-dev/wazig/issues/685)
- On aarch64, a constant vector of 17 or more `bool` loses bits if the program sets one of its elements. [#686](https://github.com/wazig-dev/wazig/issues/686)
- In C, a vector of `bool` that is set element by element can be all zero. With `-flto`, it does not link. [#623](https://github.com/wazig-dev/wazig/issues/623), [#624](https://github.com/wazig-dev/wazig/issues/624)
