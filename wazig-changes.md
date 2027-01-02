# Summary of Code Changes Since Zig 0.17.0 (Updated for Zig 0.17.1)

This document catalogs the compiler, linker, standard library, and C library (`lib/c`) changes on the `wazig` branch, originally branched from the Zig 0.17.0 release ([`7647adab80`](https://github.com/cataggar/zig/commit/7647adab80dd088f4de3610fd245915a912eb6ad)) and updated to the Zig 0.17.1 release ([`be248cc1fd`](https://codeberg.org/ziglang/zig/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe)). Changes are grouped into self-contained functional areas with their commits, pull requests, and affected files.

## v1.0.0-beta.7

Changes since `v1.0.0-beta.6`. Numbers such as (#778) are pull requests of [wazig-dev/wazig](https://github.com/wazig-dev/wazig/pulls?q=is%3Apr).

### Changes that can break existing builds

- If parts of a program use compatible versions of an interface, such as WASI 0.2.0 and 0.2.8, the component only imports the newest one of them, so the host must have this version. This counts all versions that any WIT of the program names. If two compatible versions define something differently, this is an error. The official versions of WASI have no such differences. (#778)
- It is an error if an object file needs an executable stack, such as those from GCC with pointers to nested functions, with all ELF linkers. Before, wazig's own linkers ignored it, and the program crashed later. Use `-z execstack`. (#745, #802)
- With the LLVM backend, a tail call (`@call(.always_tail, ...)`) of a C function with `...` is a compile error if LLVM cannot do it right. On x86_64, this is each such call with an additional argument. Before, the callee got wrong values, or the compiler crashed. (#830)
- `max_rss` of a run step in `build.zig` is checked now. A command that needs more memory prints an error message, but the build goes on. (#823)
- On Windows, a run step fails if it has to replace a DLL next to the installed program that another program still uses. Before, the program ran with the old DLL. (#823)
- If a program writes one of its own input files again with the same contents, its run step runs in the next three builds before it is cached. Before, it was cached at once. (#824)

### WebAssembly and WASI

- **Different versions of WASI in one program** work together. If parts of a program had bindings for different versions of an interface, such as 0.2.0 and 0.2.8, they could not share handles: "handle index 1 used with the wrong type". Now they can, as with `wasm-tools component new`. This includes the versions that libc, the standard library, and the event loop of .NET use. In a test with a library and a program with bindings for 0.2.0 to 0.2.12, all 640 combinations work, and 64 did before. Programs with interfaces of their own that have versions also link if the WIT comes from `wasm-tools component embed --emit-canonical-names`. (#778)
- **`-fwasi-adapter`** accepts the adapters of Wasmtime 48 and 52. (#778)
- **Getters and setters in WIT files,** such as `counter: get() -> u32;`, work with `-fwit-path` and `--component-type`. They were an error before. Wasmtime 52 needs `-W component-model-accessors=y` for such components. (#779)
- **Programs with `main` and a WIT world of their own** start, also if the world does not export `wasi:cli/run`. Before, there was no message, but programs for WASI Preview 3, and Zig programs without libc on Preview 2, did not start. (#748)
- **Smaller worlds:** with the new option `-fwit-prune`, or `-Wl,--wit-prune` for `wazig cc`, the component leaves out functions, types, and interfaces of its world that the program does not use, as with `wasm-tools`. So a host does not need to have them. A library that exports an interface with a resource, and another interface that uses it, works with metadata from `wasm-tools component embed` and old versions of wit-bindgen, too. On Preview 3, this needs `-fwit-prune` if the metadata is in an object file. (#813)
- **Canceling tasks on Preview 3 with threads:** `cancel` also ends a write to standard output or standard error at once, if the host writes in the background. Nothing is written twice or in a wrong order, and the program waits at its end until the host has written everything that it accepted. Only a trap loses it. The command line tool of Wasmtime 52 stops the whole program while a pipe is full, so there, such a task still waits. (#746)
- **Nonblocking sockets without libc:** reading from and writing to them with `std.Io.File` returns `error.WouldBlock`, as with libc. It was `error.Unexpected`, and in Debug, writing stopped the program. WASI programs without libc get 120 to 200 bytes larger. (#746)
- **Paths in libc:**
  - On Preview 1, a program with several folders still finds them after it has closed descriptor 3. In Node.js, `openat(3, ...)` before the first path no longer ends the program. (#738)
  - `linkat` works with two relative or two absolute paths. Zig 0.17.1 has this bug, too. (#738)
  - After `chdir("..")`, relative paths still work if the folder that the program came from is removed. (#738)
  - On Preview 3 with threads, two threads can use paths at the same time. Before, in a test with a timeout for the program in Wasmtime, `remove` deleted another empty folder in 74 of 300 attempts. (#738)
  - If there is not enough memory for a path, the error is `ENOMEM`. It was `ENOENT`. (#749)
- **Access for writing on Preview 1:** `faccessat` with `W_OK`, and `std.Io.Dir.access` with `.write = true`, are right for folders that the program opened. They always said "permission denied" there, and so does Zig 0.17.1. (#749)
- **`fcntl` on Preview 2 with libc:** `F_GETFL` shows `O_NONBLOCK` of files. Python's test `test_blocking` checks this. (#772)
- **Self-hosted WebAssembly backend:** the compiler no longer crashes for pointers to array elements of 4 GiB or more on wasm64. (#800)

### Incremental builds and `--watch`

- **Files:** if a program cannot be started, `std.process.spawn` leaves no pipes and no zombie behind on Linux and the BSDs. `wazig build --watch -fqemu` tries this for every program of another CPU, so they added up. Zig 0.17.1 has the same bug. (#750)
- **Errors in `build.zig` no longer end `wazig build --watch`,** also not at the start. It shows the error, and tries again when `build.zig`, one of its imports, or `build.zig.zon` changes. So it also goes on if an editor empties `build.zig` before it writes it. In a test with changes of `build.zig`, 57 of 225 rounds ended it before, and now none. (#822)
- **No missed changes after a generator:** a file that is saved up to 20 ms after another step has written files is built. In random sessions on Linux, 24 of 800 rounds missed a change, and now none. On macOS, a change that is saved while `build.zig` runs can still be missed. (#822)
- **Steps that change their own input:** steps that only open their input for writing, and steps that write each other's input, no longer start builds without end. A step that writes other contents each time runs about 100 times, and then there is a warning. It was about 25 times before, but then a file that a script saved during such builds could get lost. A run step whose input is missing for a moment runs again when the file is back. (#822, #864)
- **Symbolic links and programs in `PATH`:** on Linux and Windows, `--watch` notices changes of a file that a symbolic link leads to. If a program from `findProgramLazy` changes, steps that install or copy it run again. Zig 0.17.1 notices neither. (#822)
- **Names of types after an update:** `@typeName`, compile errors, and debug information show the right names if a variable or an enum field gets another name, or if the arguments of a generic function change. Before, a compile error could speak of `Parser(.{ .depth = 4 }).State` after a change to `.depth = 8`. (#829)
- **LLVM:** the compiler no longer crashes if one update changes two types that are used together, for example in one tuple. In rare cases, this also happened without LLVM. (#821)
- **Input files that change for a moment:** if an input file of a run step, an object file, a static library, or a linker script changes before the program reads it, and is changed back before the next build, the cache no longer keeps the result of the other contents. Zig 0.17.1 has the same code. (#824)

### Linkers

- **Executable stacks:** object files and static libraries from wazig's own ELF linkers say that they need no executable stack. Before, GNU ld made the stack of the whole program executable if one object file was compiled without LLVM, which is the default for Debug on x86_64 Linux. Zig 0.17.1 has the same bug. (#745)
- **`-z execstack`** and `-z noexecstack` work with all ELF linkers, for `build-exe`, `build-lib`, and `cc`. Build scripts have `link_z_execstack`. (#802)
- **New ELF linker,** which incremental builds use:
  - Programs and libraries still work after GNU `strip`, `strip -g`, and `objcopy`. Before, programs with glibc did not start, programs with thread-local variables could use wrong values, and the dynamic linker did not find the symbols of libraries with more than a few exports. Zig 0.17.1 has the same bugs. (#802)
- **The same file each time:** programs from the self-hosted backends, and from wazig's own linkers, no longer differ between two runs of the same command. In a test, 12 builds of the build runner for Linux gave 12 different files, and now one. This is for Linux, macOS, Windows, and WebAssembly. The debug information also has the real type of some error sets in place of `anyerror`. If two C files have a weak definition of the same function, the order on the command line decides which one the program uses, and not which file compiled faster. Some things can still differ: for Windows and with the new ELF linker, the debug information has the times of source files, also of those that `addOptions` generates ([#855](https://github.com/wazig-dev/wazig/issues/855)). On x86_64, a few functions with loops can have other code ([#846](https://github.com/wazig-dev/wazig/issues/846)). For macOS with LLVM, the debug information has a random path ([#797](https://github.com/wazig-dev/wazig/issues/797)). (#838)
- **Older ELF linker** (`-fno-new-linker`): shared libraries from LLVM export their functions again in release modes, and programs keep what their plugins need. Before, such a library linked without a message, but exported nothing, as in Zig 0.17.1. This only happened with `-fno-lld`. For CPUs for which this linker cannot call functions in shared libraries, such as riscv64, it reports an error now. (#847)

### Windows

- **Stack traces** have names and lines for C and C++ code, for static libraries, and for `-fllvm -fno-lld`, if wazig's own linker links the program (`-fno-lld`, `-fno-llvm`, and `wazigb`). They only had addresses before. In a C++ program, 1,198 of 2,945 functions had no name or no line, and now it is one. gdb finds them, too. A hello world in Debug without LLVM has 6.4 instead of 5.1 MB, mostly because of the debug information of the C library of MinGW. With `-fstrip`, the size is the same. Code from MSVC still only has addresses. (#816)
- **Objects and static libraries** for Windows from the self-hosted backend have debug information, so stack traces have names and lines if wazig's linker, LLD, or GNU ld links them. In Debug, they had none before. `linksection` names with more than 8 characters are right in objects. (#845)
- **Large programs for Windows:** if a program or DLL needs more than 2 GiB, which Windows does not load, wazig's own linker reports an error. It crashed before, or made a program that does not start. C code with a large array without a value, such as `static char buffer[3000000];`, links. (#845)
- If `std.process.spawn` fails, files that were given as standard input, output, or error are no longer left open. (#750)
- **New DLLs:** if a run step depends on the installation of its program, but not of its DLL, the program no longer runs with the DLL of an earlier build from `zig-out/bin`. The run step replaces it first. A DLL from another step, such as one for a test, and a signed DLL that is up to date stay. If the run step depends on a command, nothing changes. (#823)

### Compiler, build system, and standard library

- **`std.Thread.spawn`** works with small stacks in programs that link glibc, and the thread can use all of the size that the program asked for. It panicked before, for example with 256 KB, and so does Zig 0.17.1. The stacks need more address space: on 32-bit x86, 3,162 threads with 1 MiB each fit into a program, instead of 4,000. (#740)
- **Memory of commands:** `wazig build --summary all` shows how much memory a command of a run step needed, and `max_rss` counts for it. It was always unknown before, as in Zig 0.17.1. (#823)
- **Run steps with side effects** that only differ in an input no longer have the same output folder, where one could get the output of the other one. If a run step without side effects runs again, for example after an error, its old outputs are deleted first. (#822, #824)
- **Assembly and LLVM IR of C files:** `wazig build-obj x.c -fno-emit-bin -femit-asm=x.s`, `-femit-llvm-ir`, and `-femit-llvm-bc` write their files, also in `build-exe` and `build-lib`, and with `getEmittedAsm` in `build.zig`. Before, this ended with `FileNotFound`, or nothing was written without a message. With several C files, there is a warning now. (#823)
- **`wazig objdump`** reads DLLs and programs for Windows from wazig's own linker, and others with debug sections. Before, it failed for 667 of the 680 DLLs and programs of Wine. (#808)
- **Compile errors:** if an index into a slice of types is only known at runtime, the error names the index again, as in Zig 0.17.1. (#808)
- **Tests:** CI now runs the tests for compile errors, linkers, and formatting, and those of the standard library for 32-bit x86. (#808)

### LLVM backend

- **Large types and switches:** a `switch` with labels over all of `u64` and types of 2^61 bytes or more no longer crash the compiler. Release builds did not crash, but the debug information had a wrong size. (#751)
- **LLVM 22.1.8-wazig.1:** LLVM, Clang, and LLD come from [wazig-dev/llvm](https://github.com/wazig-dev/llvm) now. It is the same LLVM 22.1.8 with fixes for wrong results, most of them only with optimization. Zig 0.17.1 has all of these bugs:
  - `@bitCast` between vectors, if the size of neither element is a multiple of the other one, such as `@Vector(4, u24)` and `@Vector(3, u32)`. In Debug for aarch64, the compiler never finished for some of them.
  - An integer with fewer bits than the two values in memory that it is put together from, such as a `u12` from two bytes.
  - On aarch64, a constant vector of 17 or more `bool` of which one element is set, and a vector of 3 elements that is truncated to `u8` and stored.
  - On x86_64, also in Debug, an integer that is used as a vector of `bool` to select bytes or other small values, if it has 12, 20, or 33 bits, for example.
  - `@shuffle` of some elements of an integer that is used as a vector of `bool` or `u4`.
  - In C, setting one element of a vector of `bool`. All elements were zero with optimization, or the compiler crashed. With `-flto`, the program did not link. (#842)
- **Debug information of huge types,** such as a pointer to `?[1 << 61]u8` or `[1 << 63]u8`, no longer crashes the compiler. (#830)

### Self-hosted backends

- **C unions on x86_64:** functions with `callconv(.c)` can have a union like `extern union { a: [3]f32, b: extern struct { x: f32, y: f32, z: f32 } }` as a parameter or a result. That is usual for vectors in C libraries. There was the error `TODO implement splitType`, as in Zig 0.17.1. (#788)
- **Arrays on aarch64:** the compiler no longer crashes for small arrays as arguments whose elements have 5 to 7 bytes, for example. (#788)
- **`@bitReverse(x % y)` and `@splat(x % y)`** on x86_64 use the remainder for integers of up to 8 bits. They used the quotient, without a message, and so does Zig 0.17.1. (#752)

## v1.0.0-beta.6

Changes since `v1.0.0-beta.5`. Numbers such as (#639) are pull requests of [wazig-dev/wazig](https://github.com/wazig-dev/wazig/pulls?q=is%3Apr).

### Changes that can break existing builds

- If a program lacks an export of its WIT world, this is an error, also if an object file has metadata for a world of its own. In that case, there was no message before. (#639)
- `-fwit-path` and `--component-type` also count if an object file has metadata for a world of its own. They were ignored then. If two worlds of a program define the same function or type differently, there is an error that names both worlds. It is also an error if an interface `i` of one world uses a type of `j`, and `j` of another world uses a type of `i`. (#639)
- A program that imports something that the component cannot have, such as a function of `env`, is an error. So is a built-in function of the component model, or a function of WASI Preview 1, that the program declares with a wrong type, and `[async-lower]f` for a function that is not async. With LLD, so is a program that exports two functions with the same name. Before, most of these gave an invalid component or module without a message. (#639, #640, #678)
- `-fwit-string-encoding` and `-Wl,--string-encoding` also count for functions that Zig code imports from `wasi:` interfaces, such as those of `wasi:http`. They were always UTF-8 before. Only `wasi:cli`, `wasi:filesystem`, `wasi:io`, and `wasi:sockets` in the versions 0.2.6 and 0.3.0 stay UTF-8 for Zig code. (#640)
- On WASI Preview 2, Zig programs without libc that use `std.Io` also import `wasi:cli/terminal-*@0.2.6`. These interfaces belong to the world `wasi:cli/command`. (#638)
- On Preview 2, a program with libc and an object file from `wit-bindgen` only imports the functions and interfaces of its world that it uses. For example, an HTTP proxy that sends no requests no longer imports `wasi:http/outgoing-handler`. (#678)
- On all versions of WASI, `fcntl` of libc fails with `EBADF` for a descriptor that is not open. With `F_GETFD` and `F_SETFD`, it succeeded for every number before. (#638)
- In `wazig build`, a run step only uses the installed program if the step depends on its installation. Otherwise, it uses the program in the cache. Before, it was random which of them ran. The same is true for `addArtifactArg`. If your program needs other installed files next to it, add `run.step.dependOn(b.getInstallStep())`, as in the `build.zig` of `wazig init`. (#679)
- With the new ELF linker, `--image-base` is the address of the ELF header, as with other linkers. Before, that address was a bit higher. (#651)
- A C program with `-pthread` for WASI Preview 3 that defines `__wasm_task_hook` itself no longer links, because libc has this function now. (#718)

### WebAssembly and WASI

- **WIT worlds with libc on Preview 2:** most programs with libc need an adapter for Preview 1 there, and could only use some worlds. Now they can use the same ones as on Preview 3: the world can also have functions, types, and resources of its own, and interfaces with resources, and it can export nothing. For all 113 WIT files in the tests `codegen` of wit-bindgen, a C program that prints something gives a valid component. It was 42 with `v1.0.0-beta.5`. With `-fwit-path` instead of the object file from wit-bindgen, it is 112: `issue569` defines `wasi:io` without a version, which conflicts with the version that libc needs. C# apps that import and export interfaces of their own work on Preview 2, too. (#678)
- **Several worlds in one program:** the component gets the worlds of all object files, and the one from `-fwit-path` or `--component-type`. A C# app needs this if it links a C library with bindings of its own. Each world can have another part of an interface, and the order of the files does not matter. (#639, #678)
- **Synchronous calls of async functions:** a program can import an `async func` as `f` for synchronous calls, and as `[async-lower]f` for asynchronous ones, as with `wasm-tools`. So bindings from `wit-bindgen c --sync all` link and run, also next to libc. Programs that use `f` for asynchronous calls still work. The standard library imports them as `[async-lower]f` now. Before, a synchronous `wait-for` in a Zig program that LLVM compiled did not wait, because both imports had the same name. Programs with libc on Preview 2 can import async functions, too. (#639, #678)
- **Smaller components on Preview 2 with libc:** they no longer contain the WIT of the adapter. With `-OReleaseSmall`, a hello world in C has 17.0 instead of 20.7 KB, a C program that uses files has 44.7 instead of 49.3 KB, and a Zig program has 68.1 instead of 74.6 KB. Linking a small program takes 5 to 10 ms longer. (#678)
- **Older versions of WASI:** on Preview 2, a program with libc can link object files with metadata for an older version of WASI, such as 0.2.0. Wasmtime rejected the component before. The component can import both versions then. (#678)
- **Libraries for Preview 1** link in programs for `wasm32-wasip3`. (#678)
- **Built-in functions of the component model:** programs with libc on Preview 2 can use them, and `[task-cancel]` also works from the module of an exported interface, such as `[export]a:b/i`. (#640, #678)
- **LLD:** if a C function only has the export name `cabi_realloc`, or that of a function in the WIT world, LLD no longer exports two functions with this name. The module was invalid before. (#640)
- **Calls from the host on Preview 3 with threads:** each call of an export, its callback, a resource destructor, and `cabi_realloc` has a stack that no other thread uses, and the right thread-local variables. Before, it used those of the thread that ran last, so programs with threads that export more than `wasi:cli/run`, such as HTTP servers, could crash or mix up data. This works for C, for Zig with and without libc, and for .NET with threads ([cataggar/dotnet-runtime#12](https://github.com/cataggar/dotnet-runtime/pull/12)). In a test with an HTTP server in C, 161 of 300 requests failed with `v1.0.0-beta.5` if the export had a callback, and 287 of 300 without one. Now all work, 300 of 300 and 3,000 of 3,000. If a call starts while another one has not returned yet, it has its own thread-local variables and a stack of at most 1 MiB. The [installation guide](doc/installation.md#targeting-wasi) says more about such calls. A hello world with `-fno-single-threaded` and `-OReleaseSmall` is 4.3 KB larger in Zig, and 5.0 KB with libc. Programs without threads stay the same. (#718)
- **Imports that wait on Preview 3 with threads:** if a program calls such an import itself or with bindings from `wit-bindgen c`, for example `wait-for` or `waitable-set.wait`, it goes on with its own stack and thread-local variables. Before, it got those of the thread that ran last. An HTTP server in C that calls `wait-for` in this way answered 0 of 300 requests, and now 3,000 of 3,000. Such a call takes about 30 ns longer. (#724)
- **Static buffers in C programs with threads:** wazig's linker leaves their zeros out of the file, so programs with large ones are smaller. (#718)
- **Canceling tasks on Preview 3 with threads** (`-fno-single-threaded`): if a task of `std.Io.Threaded` waits, `cancel` ends it with `error.Canceled`. The program hung before. This works for sockets, DNS lookups, `io.sleep`, standard input, `Io.Mutex`, `Io.Condition`, `Io.Event`, `Io.Queue`, and waiting for other tasks, with and without libc. A task that writes to a full pipe still waits until somebody reads from it ([#643](https://github.com/wazig-dev/wazig/issues/643)). In a task of `io.concurrent`, a read from standard input returns at most 1,024 bytes at a time. (#638)
- **Terminals on Preview 2 without libc:** `std.Io.File.isTty` is only true for standard streams that are terminals. It was always true before. A hello world with `-OReleaseSmall` has 73.1 instead of 71.6 KB. (#638)
- **`chdir` in libc** fails with `ENOTDIR` if the path is a file, on all versions of WASI. Before, it succeeded, and then all later relative paths failed. Now 36 more tests in `test_posix` of CPython pass. Zig 0.17.1 does not have this bug. (#697)
- **Files and streams in libc:** on Preview 2, `lseek(fd, 0, SEEK_CUR)` of an open standard stream fails with `ESPIPE`, not with `EBADF`. On Preview 1, `openat` with `O_RDWR` or `O_WRONLY` in a folder that the program opened itself gives a descriptor that can write. Before, `write` and `ftruncate` failed later. `fcntl` with `F_SETFL` ignores flags that do not exist. On Preview 1, the program trapped. (#638, #670, #674)
- **`wazigi` with a shared cache:** several processes can use the same cache at the same time. Builds failed before, with messages such as `failed to parse archive: BadMagic`, and with `AccessDenied` on Windows. Processes that start at the same time can still print `unexpected EOF reading cached ZIR`. The result is right then ([#671](https://github.com/wazig-dev/wazig/issues/671)). (#670)
- **`wazigi` on Windows** can build programs for Linux. This always failed with `AccessDenied` before. (#670)
- All tests of the standard library also pass on Preview 3 with `-fno-single-threaded`. One of them hung before. (#638)

### Incremental builds and `--watch`

- **Errors that you have fixed go away.** In an incremental build without LLVM, an error of the code generator, such as an invalid instruction in inline assembly, stayed until you started the build again. Another error in the same function crashed the compiler. The few errors of this kind with LLVM had the same problem, and so had `undefined symbol` for Windows with wazig's own linker. (#675)
- **Smaller types in constants:** the compiler no longer crashes after a normal edit, in which a field of a constant struct gets a smaller type, such as `u16` instead of `u32`, and the program prints this struct with `std.debug.print("{any}", .{config})`. Zig 0.17.1 has the same bug. Changes of constants in packed structs and unions, of enums, and of structs in `comptime` arguments no longer crash it either. (#707)
- **Files that are saved during a build** no longer leave a wrong result in the cache. If a file changed while a build used it, the result of the old contents could be stored for the new ones, and every later build used it until the file changed again or the cache was deleted. In a test with `wazig build --watch` and two files saved 0.05 to 0.2 seconds apart, this happened in 20 of 240 cases, and now in none. It is also right for C headers, `translate-c`, resource files, `build.zig`, and run steps with a dep file. If a run step writes a file that its dep file lists, it can run up to four times now. This does not work if the sources are on a file server whose clock differs from that of the cache. Zig 0.17.1 has the same bug. (#716)
- **Files that are saved while `wazig build --watch` or the build server builds:** the change is built, also if the running build used the file for the first time. Before, it could be missed until something else changed: in the first build, in `build.zig`, in new files and folders, and in files of a step that could not run before. A normal edit still starts one build. In a test with 760 bursts of quick saves on Linux and 40 on Windows, no result was wrong. On macOS, such changes can still be missed. Zig 0.17.1 has the same bug. (#725)
- **Steps that change their own input** no longer make `wazig build --watch` build again and again. If the contents are the same as before, the step only runs two more times. If they are different each time, there is a warning after at most 15 more builds, which names the folder and the step. Zig 0.17.1 does not stop. Some steps still run again and again ([#730](https://github.com/wazig-dev/wazig/issues/730)). (#725)
- **Files that nothing imports any more:** the compiler no longer crashes if such a file has errors and is deleted or cannot be read, or if it is a ZON file that gets shorter. `wazig build test --watch -fincremental` no longer runs the tests in such a file. Zig 0.17.1 also runs them. (#676)
- **Tested with random updates:** in more than 12,000 updates for x86_64 Linux, in which up to eight files changed, moved, or disappeared, the errors or the output of the program were always the same as those of a new build. (#675, #676)
- **The new program runs.** If a build installs a program and also runs it, `wazig build --watch` could run the old one after a change, and `wazig build test --watch` could show the result of old tests. This also happened without `-fincremental`, in the build server, and with `--webui`. Zig 0.17.1 has the same bug. (#679)
- **One build for each change:** most changes started two or three builds, because the build noticed files that it had written itself. (#679)
- **Replaced folders:** on Linux and Windows, `wazig build --watch` and the build server notice at once if a source folder is created again after it was missing, or if it, a link to it, or on Linux one of its parents is replaced, also during a build. Before, nothing happened until another file changed: in a test on Linux, 120 of 132 changes had no effect, and now each one starts a build. Steps with `addCopyDirectory` run again after the folder was missing. A source folder that cannot be opened gives a warning, and `--watch` goes on. Two `wazig build --watch` in the same folder no longer build again and again. (#669)
- **Programs start on Linux before 5.18,** such as Ubuntu 22.04 (5.15) and RHEL 9 (5.14), and in QEMU 8.2. The new ELF linker, which is the default for incremental builds on x86_64 Linux, could place the program headers where these systems do not find them. In a test with Linux 5.15, 11 of 24 programs crashed at the start before, and now all work. RHEL 9 was not tested. Zig 0.17.1 has the same bug. (#651)
- **aarch64 Linux without LLVM:** incremental builds work, also with `wazigb`. The compiler crashed before, unless you passed `-fno-new-linker`, and so does Zig 0.17.1. They use the older ELF linker now, and so do those for riscv64 with `-fllvm -fno-lld`. If a linker does not support the CPU, there is an error with the option to use instead. This was a crash too, also in other builds. For aarch64, 123 incremental tests pass with QEMU, and CI runs 32 of them on real hardware. In a test, an update took about 0.2 seconds. (#693)
- **Older ELF linker** (`-fno-new-linker`, and now the default for incremental builds on aarch64 without LLVM): updates after the first build could crash the compiler, or make programs that crash or hang. Now programs with shared libraries, position-independent programs, and C files with common symbols work after updates, and programs no longer hang when they print a stack trace. Line numbers of inlined functions are still wrong there ([#660](https://github.com/wazig-dev/wazig/issues/660)). An export that an update removes is an error if something uses it. The program no longer grows with each update. Some updates are a full build now: those of static libraries, of objects with C files, and those that add or remove the definition of a symbol that Zig code uses. (#657)
- **Object files and static libraries** from the new ELF linker are correct after an update. Before, GNU ld refused an object after an update that removed a call, and some code with thread-local variables and `-fPIC`. gold crashed, and gdb stopped with an internal error or did not know the lines of a changed function. (#652)
- **gdb** shows the right type if a struct, union, or enum changed while nothing used it, and the right arguments if a function changed from `noinline` to `inline`. This is for x86_64 without LLVM, with the new ELF linker and for Windows, where no debugger was tested. (#645)
- **Types:** if a declaration changes from a struct to a value that contains the struct, such as a tuple, `@typeName` of the struct is right. If an update has an error, and a function or type that it changed is gone later, the compiler no longer crashes. (#645)

### Linkers

- **New ELF linker:**
  - Programs with up to 1.6 GB in `.data` or `.bss` link. The limit was about 0.4 GB before. But a position-independent program of almost 2 GiB can crash the compiler now ([#705](https://github.com/wazig-dev/wazig/issues/705)). (#651)
  - `dladdr` finds the ELF header of a shared library at `dli_fbase`. (#651)
  - The relocations of `.eh_frame` in object files are sorted. Before, GNU ld printed an error and left out `.eh_frame_hdr`, and the older ELF linker crashed with such an object. (#652)
  - In builds with debug information, an empty function or block no longer crashes the compiler. This only happened in some programs. (#652)
  - On ZFS, programs no longer have old bytes in the middle of a section. This was seen with another fork, zorg, where 5 of 280 programs had `???` in stack traces. `v1.0.0-beta.5` and Zig 0.17.1 have the same code. In a test with wazig on ZFS 2.4.1, it did not occur. (#727)

### Compiler, build system, and standard library

- **Stack traces on Linux** in Debug programs for x86_64 need 34 instead of 90 KB of stack. So they also work in a crash handler with a signal stack of 64 KB. Before, they wrote over the memory below it. Zig 0.17.1 needs as much as before. (#723)

### Self-hosted backends

- **C calling convention on x86_64:** Zig functions with `callconv(.c)` that return a struct of 11, 13, or 14 bytes return all of it. The first 8 bytes were lost. `v1.0.0-beta.3` to `v1.0.0-beta.5` have this bug without LLVM, which is the default for Debug on Linux. Zig 0.17.1 does not. Build such programs again. (#721)
- **C structs of 9 to 15 bytes on x86_64** that are a parameter or a result of a C function no longer overwrite what is behind them, such as another variable or field. There was no message. This happened if the struct begins with two `f32`, such as the `Vector3` of raylib, and was written into a field, an error union, or a tagged union. It also happened to other structs that were written into a field. For parameters of 11, 13, 14, and 15 bytes, the compiler could crash. Zig 0.17.1 does not crash there, but overwrites up to 5 bytes, and it has the other bug, too. (#732)
- **Wrong variables on x86_64:** storing a value in the middle of a stack slot could write up to its end and behind it, into another variable. This happened for example with `f(if (c) try a() else b())`, if `b` is a C function that returns 14 bytes. Zig 0.17.1 has the same bug. (#722)
- **Compare-exchange on x86_64:** the compiler no longer crashes if the result of `@cmpxchgStrong` or `@cmpxchgWeak` with 65 to 128 bits is stored through a pointer, in a field, or in a global variable. It also crashed for some stores to a constant address from `@ptrFromInt`. (#683)

## v1.0.0-beta.5

Changes since `v1.0.0-beta.4`. Numbers such as (#593) are pull requests of [wazig-dev/wazig](https://github.com/wazig-dev/wazig/pulls?q=is%3Apr).

### Security

- **Rights of threads in static programs for musl:** `setgroups`, `initgroups`, `setreuid`, and `setregid` change the groups and users of all threads again. Before, they only changed those of the thread that calls them. If a program started threads as root and then gave up its rights with these functions, the other threads could keep the groups or the user of root. All earlier releases of wazig have this bug, also those in `cataggar/zig` from `0.17.0-libc.1` on. The official Zig 0.17.1 does not. Build such programs again. (#622)
- **`setfsuid` and `setfsgid` on 32-bit x86 and arm** use all 32 bits of a user or group. Before, `setfsuid(65536)` in a static program for musl set the user 0, which is root. The same releases have this bug. (#622)

### Changes that can break existing builds

- Some mistakes in WIT files are an error now: a function, parameter, field, or type that is there twice, a `record` without fields, more than 32 `flags`, a missing comma between two items, and `with { a }` without `as`. wazig accepted them before, and most of them gave an invalid component. (#608)
- If the path of your WIT files is a folder, the packages in its folder `deps` are read. They were ignored before. So a mistake in one of them is an error, and so is a package that is there twice with the same version. A package in `deps` is preferred to the one that wazig brings for the same version of WASI. (#600)
- Some components have other types than before, those of the WIT file: if a resource has a constructor that returns a `result`, and if there are packages with and without a version, such as `a:c` and `a:c@1.0.0`. If a stream or future contains another one, their functions have other numbers in their names: those that wit-bindgen uses. (#608)
- On WASI Preview 2 and 3, `close` of the descriptors 0, 1, and 2 closes them, and the next file or socket gets the lowest one that is free. (#593, #595)
- On WASI Preview 3, `stdout` is no longer flushed after each line if it is a pipe or a file. On Preview 2, this is the same for `/dev/null`, and for `/dev/tty` if a program opens it by its path. (#593, #595)
- On WASI Preview 3, components that use `stdio.h`, `isatty`, `fstat`, or `fcntl` also import `wasi:cli/terminal-*@0.3.0`. These interfaces belong to the world `wasi:cli/command`. (#593)
- With LTO, an `always_tail` call of a C function that returns its result in memory is a compile error. On RISC-V, it already was one, also without LTO. (#621)
- For x86_64 Windows, an `always_tail` call with a `@Vector(3, f128)` is a compile error with LLVM, and so is `@cVaArg` of a `@Vector(2, f128)` on a CPU with AVX, with and without LLVM. (#591)
- If you mix objects from different versions of wazig, compile all of them again. Small vectors are passed in another way for x86_64 Windows with `-fno-llvm`, and so are vectors of integers of more than 128 bits on aarch64 with LLVM, and results in memory with LTO. (#585, #591, #621)
- In programs for musl, `vfork` is a real one again on x86, x86_64, aarch64, arm, riscv64, and s390x: the new process uses the memory of its parent, as with Zig 0.17.1. It was a `fork` before. (#622)

### WebAssembly and WASI

- **More WIT files work** with `-fwit-path` and `--component-type`: worlds with inline interfaces, types, and resources, an interface with another name, such as `import a: t;`, `list<T, N>`, `map<K, V>`, and `use` at the top level of a package. For all 113 WIT files in the tests `codegen` of wit-bindgen, a program with all imports and exports of the world gives a valid component with the right imports and exports. It was 68 with `v1.0.0-beta.4`. For programs that print something with libc on Preview 2, it is 40, because they need an adapter for Preview 1. With its default options, Wasmtime 52 rejects `list<T, N>` and interfaces with another name. The [installation guide](doc/installation.md#targeting-wasi) has the flags. (#600, #608)
- **Functions of the world itself:** a program can import functions that the world imports directly, from the module `$root`. Functions that the world exports directly can use all types, not only numbers, `bool`, and `char`. Neither works for programs that need the adapter for Preview 1. (#608)
- **Mistakes in WIT files** have a message with the file, the line, and the column, such as `` app.wit:4:19: expected the name of a parameter or `)`, found `->` ``. It was only `InvalidWit` before. (#608)
- **Packages in `deps`:** wazig reads `deps/<name>.wit` and `deps/<name>/*.wit`, where `wasm-tools`, `wit-bindgen`, and `wkg` put them. Packages in the binary format are ignored. (#600)
- **`wazig build` notices changes in WIT files.** It gave the old component before. `--watch` starts a new build if a WIT file changes, or if one is added or removed. A WIT file or an adapter that a step of `build.zig` writes no longer crashes `wazig build`. If a component cannot be made, LLD no longer leaves a core module at its path. (#600)
- **Streams and futures of wit-bindgen:** a program can use its bindings for the same streams and futures as libc, such as those of `wasi:filesystem/types@0.3.0`. The component was invalid before, without an error. If a program declares a function for streams or futures with a wrong type, there is an error that shows both types. This also gave an invalid component. (#586, #627)
- **`error-context`:** programs with C or Rust bindings from wit-bindgen for a WIT file with `error-context` link, except for those that need the adapter for Preview 1. wit-bindgen 0.64.1 cannot generate C# for `error-context` yet. Streams and futures without a type, which the bindings for Rust use, work too. Wasmtime needs `-W component-model-error-context=y`, and version 52 cannot read the message on `wasm64-wasip3`. (#627)
- **UTF-16 strings:** C bindings from `wit-bindgen c --string-encoding utf16` work, without an option for wazig. wazig always told the runtime that strings are UTF-8, so programs got wrong strings or stopped. If the WIT file comes from an option, `-Wl,--string-encoding,utf16` belongs to `-Wl,--component-type,<file>`, and `-fwit-string-encoding=utf16` to `-fwit-path`. Bindings for C# always use UTF-8, so do not use these options for them. libc and the standard library keep UTF-8. If they and the bindings call the same function of WASI with different encodings, there is an error that names it. (#628)
- **Closing and redirecting standard streams:** on Preview 2 and 3, `close(1); open("out", O_WRONLY | O_CREAT, 0644);` writes what the program prints to the file, as POSIX says. On Preview 1, Wasmtime chooses the descriptors, so this only works if the program closed no other file before. `freopen` works for a closed standard stream and with `NULL` as the path, on all versions of WASI. After `fclose` or a failed `freopen`, a standard stream no longer writes to another file that got its descriptor. (#593, #595)
- **Files on Preview 3 with libc:** a program can open more than 128 files and sockets, up to about a million. `isatty` returns 0 for standard streams that are pipes or files. `fcntl` with `F_GETFL` returns the right access mode, and `F_SETFL` with `O_APPEND` works for the standard streams. `O_NONBLOCK` fails with `ENOTSUP` there. (#593)
- **Files on Preview 2 with libc:** `write` to a full disk fails with `ENOSPC` instead of `EIO`, `fcntl` with `F_GETFL` returns the right access mode, and `isatty` is 0 for `/dev/null`. (#595)
- **Zig code without libc on Preview 2:** a write of more than 4096 bytes to a full disk no longer reports success. Closing the standard descriptors works as with libc, and socket functions return `NOTSOCK` for a file. (#595)
- **`realloc`** of a large block to a small size no longer loses 64 KB each time. Allocations that just fit into 2^n pages of 64 KB no longer take twice as much. If there is no memory for a new block, `realloc` to a smaller size returns the old one instead of `NULL`, also in static programs for musl. (#594)
- **Size:** a small C program for Preview 3 with `-OReleaseSmall` has 19 instead of 26 KB for `wasm32`, and 21 instead of 30 KB for `wasm64`. For Preview 2, it has 0.5 KB more. (#593, #595)
- All tests of the standard library pass on Preview 2 and 3. On Preview 3, this is without `-fno-single-threaded`, with which one test hangs. (#594)

### Linux and musl

- **Memory that processes share:** `munmap`, and `mmap` with `MAP_FIXED`, wait for `pthread_barrier_wait` and `pthread_mutex_unlock` in other threads again. These could change the memory when something else was already at its address. (#622)
- **`fork`, `vfork`, and `forkpty`:** `setlocale` and `bindtextdomain` no longer hang in a new process if another thread was in one of them during the `fork`. After a `vfork`, `setuid` and `setgroups` no longer wait forever if another thread was just starting or ending a thread. A signal no longer makes `forkpty` report success without a terminal. `posix_spawn` with `POSIX_SPAWN_RESETIDS` keeps users and groups above 65535 on 32-bit x86 and arm. (#602, #622)
- **Threads:** several threads can use `random`, and read the same directory with `readdir_r`. They got wrong numbers and entries, and `random` could change memory that does not belong to it. `fclose` of a stream that is locked with `flockfile` leaves no pointer to freed memory, and a new thread no longer gets the lock of a stream from a thread that ended. (#602)
- **Signals** interrupt `sem_timedwait` and similar functions, also if the program uses `pthread_cond_timedwait`. (#602)
- Static programs for 32-bit x86 start without a vDSO, for example in some emulators and debuggers. They crashed before. (#602)
- **`atexit`** and `__cxa_atexit` return an error if `exit` has already called the last function. They returned 0 before, and nothing called the function. This is new for musl and WASI. (#602)
- **LTO for RISC-V:** static programs for `riscv64-linux-musl` link with `-flto` again, and so do those for `riscv32-linux-musl`. On riscv32, `strtod` and `sscanf` returned 0 with LTO. There is no warning about the ABI any more, which `wazig build` treated as an error. (#621)

Most of these bugs, and those under [Security](#security), are not in Zig 0.17.1.

### Linkers

- **New ELF linker** (`-fnew-linker`, and the default for `-fincremental` on x86_64 Linux without LLVM):
  - Thread-local variables that start with a pointer, a slice, or a function pointer work in programs with `-fPIE` and in shared libraries. Such programs crashed at the start, and shared libraries had null pointers or crashed the program. Thread-local variables with a `linksection` have the right values, and so do all of them on LoongArch. (#626)
  - It uses the address from `--image-base`. As with the older one, the option has no effect for PIE programs and shared libraries. Zig 0.17.1 has the same bug. (#551, #571)
  - After an incremental update that adds or removes the last import of a module, stack traces have lines, and gdb finds the source files and no longer stops with `cannot follow reference to DIE`. (#554)
- **Incremental updates** no longer crash the compiler if a module was new in an update with an error and the next one removes it, or if something that a function uses changes in the update that removes its module. (#554, #613)

### Windows

- The compiler no longer stops with `reached unreachable code` for objects with many weak symbols, or with long names such as those of C++ templates. With `wazigb`, this happened for a program that writes to stdout, with `-fstrip`. (#592)

### Compiler, build system, and standard library

- **Incremental updates:** if a file changes in the update that removes its last import, the compiler no longer crashes, and functions no longer get the code of other ones. This could happen without an error, also when the import came back. Zig 0.17.1 has the same bug. (#609)
- **`wazig build`** no longer prints `failed command:` for a command that succeeds and writes to stderr. Zig 0.17.1 has the same bug. (#552, #571)
- `std.math.rotr` and `rotl` compile with a negative literal, such as `std.math.rotr(u8, 1, -1)`. (#594)

### LLVM backend

- **Vectors of large integers on aarch64:** in Debug mode, functions got or returned wrong elements for many vectors of integers with more than 128 bits, such as `@Vector(2, u192)`. (#585)
- **Atomic operations on 96 bits on aarch64:** with `lse` and in release modes, `.Max` and `.Min` of a `packed struct(u96)`, and loops with `@cmpxchgWeak` or `@cmpxchgStrong` on a `u96`, were wrong if the padding in memory was not zero. (#585)
- **C functions with LTO:** if one returns its result in memory, Zig code passes the right arguments. They were wrong for example with `__float128` on x86, with vectors of 128 bytes on x86_64, and with `long double` on riscv32. (#621)

### Self-hosted backends

- **Atomic operations ignore the padding** of small integers, enums, and `bool` on x86_64. Before, `@cmpxchgStrong` could fail for the expected value, and `.Max`, `.Min`, and results could be wrong. On aarch64, and for WebAssembly without `atomics`, only `bool` had this problem. (#588)
- **More atomic operations on x86_64:** `.Min` of integers of 65 to 128 bits could keep the larger value. An `.Xchg` whose result is not used is a full `xchg` for `.seq_cst`, `.acq_rel`, and `.acquire`. It was a `mov`, which later loads could pass. (#588)
- **Many values in use on aarch64:** `@errorName` could return a wrong pointer, and operations such as `+%` of `@Vector(3, u100)` could give wrong elements. (#584)
- **Large structs:** on aarch64, the address of a field 16 MiB or more after the start of a struct could be wrong. On x86_64, the compiler crashed for one 2 GiB or more after it. In Zig 0.17.1, that address is wrong on x86_64. (#553, #596)
- **C ABI on x86_64 Windows:** small vectors are passed like clang does it. A parameter after a `@Vector(1, f64)` on the stack could be wrong, and a function that returns a `@Vector(5, u8)` wrote more bytes than a C caller has room for. (#591)

## v1.0.0-beta.4

Changes since `v1.0.0-beta.3`. Numbers such as (#360) are pull requests of [wazig-dev/wazig](https://github.com/wazig-dev/wazig/pulls?q=is%3Apr).

### Changes that can break existing builds

- `@mod` of floats with a negative divisor gives other values with LLVM and at comptime. (#374)
- Code that needs to know at comptime whether a weak extern is null is an error, for example `const f = @extern(..., .{ .linkage = .weak }).?;` outside of functions. Leave out `.linkage = .weak` if the symbol always exists, or use `.?` in a function. (#384)
- On big-endian targets, an `f80` has its bytes in another order in memory: those of a `u80`. (#391)
- With `-fno-llvm` for WebAssembly, all modules of a program are compiled for the CPU features of all modules together. (#377)
- 128-bit atomic operations are a compile error on big-endian aarch64 without `lse`. Their values were silently wrong. The check for such operations uses the CPU of the module with the code, so on x86_64, a module without `cx16` gets an error even if the root module has it. (#418)
- On hexagon, an `always_tail` call with a vector of more than 64 `bool` as a parameter is a compile error. (#430)
- At comptime, floats in optionals are compared as at run time: NaN is not equal to itself, and `-0.0` is equal to `0.0`. (#406)
- With the ELF linker for Debug, a weak use of a symbol does not add a member of a static library, as with LLD. (#379)
- On RISC-V, an `always_tail` call with a result that does not fit in registers is a compile error, and so is one with arguments on the stack on sparc64. The compiler crashed on RISC-V, and sparc64 did a normal call. (#538)
- C functions that Zig code defines or calls get and return some values in another way, as clang does it: on x86_64, also for Windows, on aarch64 with `-fno-llvm`, on sparc64 and riscv32, and on x86 with `soft_float`. If you mix objects from different versions of wazig, compile all of them again. (#344, #356, #404, #417, #424, #431, #506, #538, #544)

### WebAssembly and WASI

- **Binaryen can read the debug information:** `wasm-merge` and `wasm-opt` stopped with `Fatal: TODO: DW_LNE_define_file` or `Fatal: unknown debug line opcode`, so .NET could only publish ReadyToRun apps with `-Wl,--strip-debug`. This is no longer needed. Line numbers in optimized code have no discriminators any more, which makes them 7 to 13 % smaller. Objects from an older version have to be compiled again. (#359)
- **Threads on Preview 3:** if an object from another compiler or from assembly takes the address of a thread-local variable from the GOT, each thread gets its own variable. A thread could get the variable of another one before. With more than 8 KiB of thread-local data before the variable, linking fails with an error. (#368)
- **Sockets in async exports on Preview 3:** `__wasip3_poll_start` and `__wasip3_poll_finish` in `<wasi/poll-waitables.h>` wait for sockets and standard input without blocking the instance, so an export with a callback can return to the host while it waits. They are experimental. (#436)
- **Files on Preview 2 with libc:** writes of more than 4096 bytes no longer crash, and files that are opened for appending are no longer overwritten from the start. `freopen` and `fcntl` with `F_SETFL` work, `nftw` finds the files in subfolders, and `mkdir`, `unlink`, and `rename` set the right `errno`. Paths that are not valid UTF-8 and long arguments no longer end the program. Programs see all folders from `--dir`, not only the first 31, and can open 4224 files at once instead of 128. `poll_oneoff` works with several subscriptions. (#452, #479)
- **Standard streams:** `freopen` works for `stdin`, `stdout`, and `stderr` on Preview 3. On all versions of WASI, `fclose` of one of them freed a static variable, so a later `malloc` or `freopen` could crash. It no longer does. (#456, #498)
- **`atexit`:** functions that a program registers while it already exits run now, and so do the destructors of C++ variables that are created then. If such a function calls `exit`, it does not run again without end, and if several threads call `exit`, each function runs once. This is also right in static programs for musl. (#547)
- **WIT files that define a part of a WASI package,** such as only `run` of `wasi:cli@0.3.0`, no longer hide the rest of it. `wazig` adds what is missing in the package. If an interface itself lacks something that the program needs, the link fails and names it. (#514)
- **Modules with different CPU features** work with `-fno-llvm`. Before, the program was invalid or had wrong values without a message. If one module has `simd128`, a call that passes a vector to C code without it traps, as with LLVM. The linker warns about it. (#377)
- **Exports:** with `-fno-llvm`, a strong export wins over weak ones with the same name. (#386)
- **Math functions on WASI:** the functions for `float` and `double` give the same bits as with Zig 0.17.1 again, except for `acosh` below 1, and `log2` and `log10` of subnormal numbers, which was a bug there. `pow` was off by up to 1,900 units in the last place and 3 times slower, `jn` and `yn` never returned for a negative order and a large argument, and `asinh`, `acosh`, and `tgamma` were 140 to 240 times slower. Functions for `long double`, such as `expl` and `logl`, have the full precision now, and are 2 to 5 times faster than in `v1.0.0-beta.3`, but slower than in Zig 0.17.1. `powl`, `erfl`, `lgammal`, and `tgammal` also have the full precision, but take 1 to 14 µs. (#426, #480)
- **`strftime` on WASI:** `%Z` writes the name in `tm_zone` again, also one that the program sets, as Python does. `strerror(0)` is `Success` again. With musl and WASI, `asctime` and `ctime` write years before 1000 without zeros again. (#445)
- **`@round`** with `-fno-llvm` for WebAssembly rounds 2.5 to 3, not to 2. Zig 0.17.1 has the same bug. (#426)

### Linux and musl

- **Math functions in static programs:** 128 math functions and all complex functions are those of musl again, as in Zig 0.17.1. Those of wazig were partly wrong: `pow` by up to 12,630 units in the last place, and `powl`, `coshf`, `sinhl`, and `exp10l` could be completely wrong. `jn` never returned for some arguments, and `sinh`, `tgamma`, `acosh`, and `asinh` were 50 to 180 times slower. Where `long double` has 128 bits, such as on aarch64, functions such as `expl`, `logl`, `powl`, and `tgammal` are more precise than in musl, and slower. On x86 and x86_64, `log10l` is still exact for powers of 10, and `expm1l` and `sinhl` no longer return NaN near the largest result. (#410, #442, #480)
- **Size:** small static programs are about as small as with Zig 0.17.1 again. With `-Os` on x86_64, a C program that calls `printf` has 19 instead of 32 KB. With `-O3`, it is still 4 to 8 KB larger than with 0.17.1. A small Zig program that is compiled with LLVM and links musl has 4 instead of 490 KB. (#510)
- **Speed:** `clock_gettime`, `time`, and `gettimeofday` use the vDSO again: 27 ns instead of 669 ns on x86_64. `printf` with long strings and `mbstowcs` are as fast as in Zig 0.17.1 again. (#369, #410)
- **Old kernels, and sandboxes that answer `ENOSYS`:** static programs work there again. `shmget`, `semget`, `msgget`, `stat`, `faccessat`, `rename`, `getrlimit`, `pipe2`, `popen`, `posix_spawn`, `epoll_create1`, `open`, `select`, and others only used the newest syscall. (#369)
- `getaddrinfo` works without `/etc/hosts`, for example in an empty container. `mknod` creates the right devices on mips, powerpc, and arm. `membarrier` works without a registration. `printf("%p")` has no leading zeros. `sigqueue` sends the right value on 32-bit PowerPC. (#369)
- Programs without libc for mips and mipsel no longer crash soon after their start in QEMU before 10.1. (#475)

### Linkers

- **Weak externs with ELF:** without LLVM, one that nothing defines is null. It was an error before. In dynamic programs, a shared library that the program links can still define it. (#379)
- **New ELF linker** (`-fnew-linker`, and the default for `-fincremental` on x86_64 Linux without LLVM):
  - It only adds the members of static libraries that something needs, in the order of LLD, and supports common symbols. Programs with the thread sanitizer link with it. A small C++ program in Debug has 18 instead of 30 MB. (#351)
  - Calls of C objects to weak functions, and those in plugins to functions of the program, no longer jump to address 0. (#379)
  - Stack traces of static programs with C or C++ code have source locations. (#396)
  - `__start_name` and `__stop_name` work for sections that a program uses as arrays. Constructors run in the order of LLD, and those of Zig code, which are variables with `linksection(".init_array")`, run at all. (#405, #421)
  - Object files work with LLD and GNU ld, also with constructors and common symbols. (#413)
  - `environ` of glibc is no longer null in Zig programs, and glibc can load a shared library that does not use libc. (#414)
  - Sections with the same name but different flags are merged, for example constants of C objects with and without `-fPIC`. Contents that cannot be together, such as code and variables, are an error. (#519)
  - Dynamic C programs for LoongArch link, and `-z lazy` works for them. C++ and Zig programs still do not. (#519)
  - Incremental updates no longer crash the compiler if a module is imported for the first time or no longer used, or if a file moves to another module. (#541)
- **Sections as arrays with the ELF linker for Debug builds:** entries of Zig code follow each other without unused space. Before, programs read zeros between them, and two entries in `.init_array` crashed the program before `main`. Zig 0.17.1 has the same bug. (#415)
- **Incremental updates with the older ELF linker** (`-fincremental -fno-new-linker`): a symbol that an update defines is no longer reported as undefined. (#519)
- **Mach-O:** with `wazig build --watch -fincremental`, the compiler no longer crashes when it builds a static library, an object, or a dynamic library for x86_64 again, and programs get the new code of their libraries. (#395)
- **Mach-O:** more than 64 MiB of C code and data no longer overlap the Zig code of a program. (#416)
- **Mach-O:** objects and static libraries from the self-hosted backends have debug information. It was all zeros before. This was not tested on a Mac. (#470)

### Windows

- **Stack traces with `-fno-llvm` on x86_64:** a panic has one now, with the names of functions, files, and lines in Debug, and gdb shows variables. The debug information is part of the program: a hello world has 6.1 instead of 3.8 MB in Debug, and the same size as before in release modes and with `-fstrip`. C++ exceptions can pass through Zig functions. (#381, #541)
- **`wazig build --watch`** goes on if many files change during an update, for example during a `git checkout`, or if a watched directory is deleted. On Linux too, it now notices changes in a directory that was deleted and created again. (#363, #428)
- **`@cVaArg` of `f128`** is right again on 32-bit Windows. (#350)

### Compiler, build system, and standard library

- **`@mod` of floats** gives the same result everywhere: `@mod(5.0, -3.0)` is `-1`, as for integers and in the language reference. It was `2` with LLVM and at comptime. A zero has the same sign with all backends. (#374)
- **Weak externs in constants:** the compiler assumed that they are never null, and removed the checks. It no longer does, with all backends. (#384)
- **Parallel compilers** no longer wait for each other forever if one of them is killed while it builds a library such as libc, or if they use different library folders with one global cache. (#409)
- **`wazig build`** always shows the message of a compiler that ends right after its start, instead of `BrokenPipe`. (#357)
- **Build server:** a message that arrives while `build.zig` runs again is no longer lost. (#363)
- **`log2` and `log10`** are right for subnormal numbers, such as `log2(1e-308)`. Zig 0.17.1 has the same bug. (#439)
- **`@min` and `@max`** of a float and an integer that the float cannot represent, such as `@min(x, 16777217)` with an `f32`, are a compile error. They crashed the compiler, as in Zig 0.17.1. (#522)
- **`std.math.rotr`** of a vector by 0 no longer panics, and `rotr` and `rotl` are right for vectors of integers such as `u5`. The tests of the standard library compile for Linux and Windows again. (#546)
- **`wazig build --watch` on the BSDs** notices changes in a directory that was deleted and created again, and no longer panics on FreeBSD in the directory of `build.zig`. (#497)
- wazig can be compiled for hosts with 32 bits again. (#454, #469)

### LLVM backend

- `@extern` of a thread-local variable that the program exports has the right address. (#387)
- **`soft_float` on x86 and x86_64** works. The compiler did not finish for some code, and copied only every second byte of structs for x86_64. C code is compiled for it too now, and `-lc` works with musl, with a `long double` of 64 bits. `va_arg` in C cannot read some small structs and vectors, `_Complex`, and `__float128`, and on 32-bit x86, C functions read an `f128` argument from the wrong place. (#366, #544)
- Atomic operations on integers with padding, such as `u24`, ignore the padding. Before, some never ended if it was not zero. (#496)
- Atomic operations of `f80` work with an alignment of 16, and so do those of `f16` on mips and powerpc. `.Max` and `.Min` of `f128` are right on x86_64 with musl. (#391)
- On big-endian targets, a packed struct with only an `f80` keeps all bits. (#391)
- Comparing two vectors of optional pointers, or two optionals of vectors, no longer crashes the compiler. (#384, #406)
- Tail calls of functions whose result does not fit in registers work on x86, x86_64, arm, and aarch64. The compiler crashed before. (#403, #538)
- C ABI: structs are passed like clang does it on sparc64, and so are, on x86_64 Linux and macOS, `@Vector(2, f80)`, structs and small vectors after such rare vectors and many floats, and a 128-bit integer after four integers if the function returns a large vector. They were silently wrong. (#417, #431, #506)
- Constants with vectors such as `@Vector(3, f16)` are right on mips and powerpc. (#544)
- On hexagon, vectors of `bool` and `u1` have the right values, and so do rotates of `u32` by 32 or more, also in C. (#430, #530)
- On s390x, comparing vectors of 6 or 12 `f16` and using vectors of 5 to 7 `f16` no longer crash the compiler. (#431, #530)

### Self-hosted backends

- **C ABI on x86_64:** more structs and vectors are passed like clang does it, also on Windows, and `@cVaStart` on Windows is right after large arguments. (#344, #404, #424, #431, #506)
- **Atomic operations** work with `f16`, and with 128 bits, on x86_64 only if the CPU has `cmpxchg16b`. (#435)
- **C ABI on aarch64:** unions of floats, structs with aligned floats, and vectors of `bool` are passed like clang does it. (#356)
- **Wrong code on aarch64:** a tail call with arguments on the stack could overwrite a variable of the caller's caller. Large vectors could lose elements if all registers were in use. (#356)
- **Wrong code after `try`:** on aarch64, a second use of an error union could read a wrong error. On x86_64, `try` could return a wrong value for arrays such as `[2]u13`, or for small payloads when many other values were in use. (#520, #521)
- **Comparing optionals:** optionals with more than one level, such as `??u32`, compile. On aarch64, a comparison could change other variables or crash the program, and comparing a `?f64` that is a parameter or a result crashed the compiler. (#455, #529)
- **`@shlWithOverflow`** on x86_64 could overwrite another variable. Zig 0.17.1 has the same bug. (#507)
- A `u80` that is read from the address of an `f80` ignores the unused bytes, with all backends. (#374)

### C backend

- On mips, `@reduce(.Max)`, `@reduce(.Min)`, and `std.math.nan` are right for values that are known at compile time. (#376)
- Comparing optionals with more than one level compiles, and an optional NaN is not equal to itself. (#432)
- Programs for Windows on Arm link again. (#464)
- It works for x86_64 with `soft_float`. (#544)

## v1.0.0-beta.3

Changes since `v1.0.0-beta.2`. Numbers such as (#190) are pull requests of [wazig-dev/wazig](https://github.com/wazig-dev/wazig/pulls?q=is%3Apr).

### Changes that can break existing builds

For most of these, a bullet with the same number has the details below.

**Linking WebAssembly**

- wazig links with its own linker by default, and no longer with LLD. `-fuse-ld=lld` or `-flld` brings LLD back. (#190)
- Constructors run in another order than with LLD in a few cases. (#143, #175, #189)
- `--no-gc-sections` only keeps everything from your own files. (#238)
- A shared library as an input needs `-fPIE`. (#206)
- With shared memory, or with threads on Preview 3, it is an error if the files of a program do not agree whether a variable is thread-local. (#144)

**wazig's own WebAssembly linker, if you already used it** (`-fno-lld`, `-fno-llvm`, `wazigb`, or `wazigi`)

- Two strong definitions of a symbol, one in Zig code and one in C code, are an error. (#150)
- A name that is a function in one file and a variable in another is an error. (#185)
- A C function that nothing defines is an error. (#67)
- The size of the stack has to be a multiple of 16, and with `--stack-first`, `--global-base` has to leave enough space for it. (#271)
- Importing or exporting a mutable global is an error for a CPU without `mutable_globals`. (#271)
- `--import-undefined` only allows undefined functions, not variables. (#237)
- A shared library together with `-r` is an error. (#184)
- Members of a static library that nothing needs are not linked, and memory limits in object files do not count. (#143)
- `-shared`, `-dynamic`, and `-fPIE` make modules that need a dynamic linker. (#206)
- Objects are linked, and constructors with the same priority run, in the order of the command line. (#126)
- C and C++ code is not optimized again after the link. (#114, #188)
- Without `-fstrip`, programs have the debug information of C and C++ code. (#184)

**WASI**

- C++ files are compiled without exceptions by default, so `throw` and `try` are errors unless you pass `-fwasm-exceptions` or `-fexceptions`. (#71)
- C++ objects that an earlier wazig compiled have to be compiled again. (#66)
- C++ objects with a `catch` that are compiled with the CPU feature `exception_handling` have to be linked with it too, and with libc++. (#100)
- About 80 C headers and some constants are gone, and C code for Preview 2 that uses `MSG_PEEK` or `MSG_WAITALL` has to be compiled again. (#78)
- `errno` is a macro on Preview 1 and 2, so code that includes `<errno.h>` cannot use the name for its own variables and fields. (#98)
- An async function of a WIT world that is exported under the plain name and calls `task.return` does not build. (#56)
- C and C++ code for Preview 3 that is compiled with `-fno-single-threaded`, or with `-pthread` in `wazig cc` and `wazig c++`, needs a runtime with WebAssembly atomics. (#7, #340)
- For Preview 3, a C or C++ program that creates threads and has thread-local variables or atomics does not link without `-pthread` or `-fno-single-threaded`. (#340)
- A Zig program that links libc has to release memory from `cabi_realloc` with `free`. (#17)
- `getsockopt` fails if the buffer is too small. (#50)
- On Preview 2, programs with libc that sleep or use `stdio` import more interfaces of WASI. (#115, #159)
- On Preview 2, `poll` does not use an adapter from `-fwasi-adapter`. (#154)

**`wazig cc` and `wazig c++`**

- `-nostdinc` and `-nostdlibinc` hide the headers of libc and libc++ for all targets, and `-nostdlib` for glibc changes some types of `<stdint.h>`. (#128)
- `-fuse-ld=` and `--ld-path=` choose the linker now, and unknown names are an error for WebAssembly. (#101)
- For an assembly file, `-S` without `-o` prints the result, and `-c -emit-llvm` writes an object file. (#168)
- `-rtlib=compiler-rt` has no effect with `-c`, as with Clang. It added the 2 MB runtime library to each object file. (#137)

**Zig code**

- Exporting a value without a size, such as a `[0]u8`, is a compile error. (#183)
- With LLVM, `@call(.always_tail, ...)` is a compile error if it passes a new large value, or a vector in memory to a C function on x86_64 Windows. (#235, #332)
- A `switch` on `std.wasm.ExternalKind` or `std.wasm.NameSubsection` has to handle the new value `.tag`. (#60)
- `std.Io.Threaded.UseFcopyfile` and `std.Io.Threaded.use_fcopyfile` are gone. (#82)

**All targets**

- C functions that Zig code defines or calls get and return some structs and vectors in another way, as clang does it. If you mix objects from different versions of wazig, compile all of them again. (#231, #272, #294, #315, #322, #331, #332)
- In static programs for musl on most 32-bit targets, the plain names of functions with times, such as `stat`, use 32-bit times. C code uses names such as `__stat_time64`. (#329)
- For Windows, an `align` of more than 4096 bytes is an error in a program that LLD links. With wazig's own linker, the limit is 64 KiB. (#262)
- For Windows, two resources with the same type, name, and language are an error with wazig's own linker too. (#259)
- `ar t` shows only the file names of the members of a static library, not their paths. (#172)
- The release files have other names, and there are no files with checksums. (#72)

### WebAssembly linker

These bullets are about wazig's own linker, unless they name LLD or both linkers. It is the default now. In `v1.0.0-beta.2`, it was only used with `-fno-lld` or `-fno-llvm`, and in `wazigb` and `wazigi`.

- **Default linker for WebAssembly:** wazig links WebAssembly with its own linker now, for C, C++, and Zig code from LLVM, also with `-flto`, `-shared`, and `-fPIE`. It uses LLD only if you ask for it: with `-fuse-ld=lld` for `wazig cc` and `wazig c++`, and with `-flld` for the other commands. (#190) These differences can be noticed:
  - With LTO, constructors of bitcode run at the place of the last bitcode file. LLD runs them after those of all native objects. (#175, #189)
  - If several `--export` options link members of a library with constructors, the order of these constructors can differ. (#143)
  - A shared library as an input needs `-fPIE`, also with `-Bdynamic`. (#206)
- **Faster links:** on x86_64 Linux, SQLite, Bullet, and a small C++ program link in 17 to 63 ms if they are stripped, compared with 31 to 131 ms with `wasm-ld`. Before these changes, `wazigb` was up to 9 times slower than `wasm-ld`. (#139, #188, #286)
  - Components are built faster with both linkers, because wazig scans the code only once. A generated program with 60,000 functions for Preview 3 went from 5.9 s to 1.2 s. With wazig's own linker, linking a component takes another 16 to 52% less time. (#102, #140)
  - An incremental update of a Zig program that is compiled without LLVM went from 257 to 83 ms in Debug, and with a later change from 85 to 75 ms. (#188, #228)
- **Smaller programs:** stripped programs are about 5% smaller with both linkers, because numbers that the linker fills in take only the bytes that they need. wazig's own linker also keeps equal string literals only once, as `wasm-ld` does. (#114, #188, #232)
- **Optimizer after the link:** it only works on Zig code that was compiled without LLVM. (#114, #188)
  - It ran on everything before. This made optimized C and C++ code larger, ignored `noinline`, and broke C code with shared memory: a thread that waited for a `volatile` flag never saw it.
  - Debug builds of C and C++ are larger and slower without it, as with `wasm-ld`.
  - With shared memory, it leaves all loads and stores alone.
- **LTO with wazig's own linker:** it links LLVM bitcode, so `-flto` and `-flto=thin` work without LLD, also with `-r`, bitcode in static libraries, C++ exceptions, and components. C and C++ programs with threads on Preview 3 can use LTO, which LLD does not support there. (#175, #189, #226)
- **Debug information of C and C++:** without `-fstrip`, programs have it, and stack traces in Wasmtime have line numbers. Programs with libc are about 2 MB larger because of it, as with `wasm-ld`. There is none if the program also has Zig code from the self-hosted backend, because the optimizer moves that code. (#184, #188)
- **Custom sections:** wazig's own linker keeps the custom sections of objects, such as the metadata of wit-bindgen, and joins those with the same name. `producers` and `target_features` list what all objects use, and `--build-id` works. (#184)
- **C++ and Rust names** are readable in the messages of the linker and in the `name` section, which tools use for stack traces. The `name` section also has the name of the module, which Wasmtime showed as `<unknown>`. `wazigb` and `wazigi` still show the mangled names. (#197)
- **Joining objects with `-r`:** `wazig cc -r a.o b.o` joins all inputs. It wrote only the first one before, without a message. It also works with static libraries, with `-flto`, for `wazig cc -c a.c b.c -o c.o`, and for `wazig build-obj` with several C files. The result is a valid module and keeps debug information and COMDAT groups. A shared library is an error. It was ignored before. (#184, #229)
- **Shared libraries and position-independent programs:** `-shared`, `-dynamic`, and `-fPIE` make modules that follow the [convention for dynamic linking](https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md), as `wasm-ld` and Emscripten do. wazig's own linker made ordinary programs before, without a message. (#206, #271, #282, #286)
  - It works for C, C++, and Zig code, with LTO, with threads, and on wasm64. A shared library can also be an input. `-Bsymbolic` and `-rpath` have an effect.
  - All objects have to be compiled with `-fPIC`. If one is not, the error names the symbol.
  - Zig code that is compiled without LLVM also needs a dynamic linker with `wazig build-lib -dynamic`. For a module that a host loads directly, use `wazig build-exe -fno-entry`.
  - It was not tested with a real dynamic linker, such as that of Emscripten.
- **Position-independent objects in ordinary programs:** wazig's own linker links them, such as those in .NET's zstd library. It accepts global-index relocations against data and function symbols. It defines `__memory_base`, `__table_base`, stack, and GOT globals as required by the WebAssembly PIC ABI, including archives whose objects disagree about the input globals' mutability. (#67)
- **Static libraries:** a member is linked only if something needs one of its symbols, with the rules of `wasm-ld`. (#143)
  - A member that nothing needs does not run constructors, and does not add exports, also with `-rdynamic`. The memory limits of objects do not count at all, only the options.
  - More kinds of archives work: those of GNU, BSD, and Darwin, thin archives, empty ones, and those without a symbol table. If a member of a thin archive changes, wazig links again.
- **Order of objects and constructors:** the output is the same in every build. Objects are linked in the order of the command line, and constructors with the same priority run in that order. Constructors also run if nothing else in their object is used, if another file defines them, and in libraries without `_start`. (#126, #152, #226)
- **Weak and strong symbols:** C, C++, and Zig code follow the same rules, also if Zig code is compiled without LLVM. (#67, #126, #150, #185)
  - A strong definition wins over a weak one, and of two weak ones, the first one wins. Two strong ones are an error. If one was in Zig code and one in C code, one of them silently won before.
  - A strong undefined reference is no longer hidden by an earlier weak reference, and weak C references use later Zig definitions instead of a null stub.
  - Relocations and GOT entries in all objects use the definition that wins, also in the C object that has a weak definition of a Zig export.
- **Undefined weak symbols:** data and function pointers resolve to zero, while a direct call to an undefined weak function traps, matching `wasm-ld`. A weak `@extern` in Zig code is null, also without LLVM. It was an error or an import before. (#67, #150)
- **C++ weak symbols and COMDAT groups:** inline variables, vtables, type information, and other COMDAT definitions have one selected address across object files. If several files have a group, only the copy of the first file is linked, also for strong symbols and with LTO. (#67, #226)
- **WebAssembly function aliases:** multiple weak aliases of one function keep independent symbol names, bindings, exports, function pointers, constructors, and relocations, including through `build-obj`. (#67)
- **WebAssembly export names:** `export_name` stays separate from linker symbol resolution, survives relocatable links, and does not add the C symbol name through entry, explicit-export, or dynamic-export options. Exports from discarded weak and COMDAT definitions are removed. A function with two export names is exported under both. (#67, #99)
- **C functions that are called with a wrong type:** this is a warning now, and the call traps, as with `wasm-ld`. It was an error before, so checks of CMake and Autoconf reported existing functions as missing. With `-Wl,--fatal-warnings`, it is an error. (#152)
- **More C and assembly objects link:** objects with CPU features that the target does not have, `__start_x` and `__stop_x` for the data in a section `x`, mutable globals of another object, `externref` tables, more than one table, globals with reference types, and globals, tags, and tables with an import name. The C library of WASI SDK 34 can be used for Preview 1 and 2. (#105, #152, #197, #233, #255)
- **WebAssembly exception tags:** wazig's own linker links C and C++ exception handling, including tags from objects and static libraries, on wasm32 and wasm64. Code that exhaustively switches on `std.wasm.ExternalKind` or `std.wasm.NameSubsection` must handle their new `.tag` value. (#60)
- **Exporting variables:** `--export=<name>` works for variables of C, C++, and object files. It exports a global with their address. An exported Zig variable no longer gets a wrong address. (#105, #141, #185)
- **Symbols that the linker defines:** `__data_end`, `__dso_handle`, `__stack_low`, `__stack_high`, `__memory_base`, and `__table_base` are defined if something uses them. Zig code that is compiled without LLVM can use them with `extern`. (#105, #206)
- **More options of `wasm-ld`:** `wazig cc` accepts them for WebAssembly with both linkers. `--emit-relocs` is still an error. (#143, #206, #237, #240)
  - Exports and memory: `--export-all`, `--export-if-defined`, `--import-memory=<module>,<name>`, `--export-memory=<name>`, `--initial-heap`, `--no-growable-memory`, `--stack-first`, `--page-size`
  - Undefined symbols: `--allow-undefined`, `--allow-undefined-file`, `--import-undefined`, `--unresolved-symbols`, `--warn-unresolved-symbols`, `--undefined`, `--force_undefined`. `--import-undefined` is only for functions, and `--allow-undefined` also for variables.
  - Definitions and libraries: `--allow-multiple-definition`, `-z muldefs`, `--no-check-features`, `--library`, `--library-path`, `--start-lib`, `--end-lib`, `--keep-section`
  - Information: `-Map`, `--print-map`, `--trace`, `--trace-symbol`, `--why-extract`
- **Functions that the host has:** a library that starts with `#STUB`, or a file `libx.imports` next to `libx.a`, can list them. The module may import the functions that such a list names. (#282)
- **`--no-gc-sections` for Preview 2 and 3:** C programs with this option work now. For Preview 2, they did not link before, and for Preview 3, they were not valid. wazig's own linker uses the option only for your files, not for the libraries that wazig adds. With `-fuse-ld=lld`, such programs still fail. If a program needs a function of Preview 1 that Preview 2 does not have, the error names it. (#238)
- **New errors:** wazig's own linker reports these mistakes. Several of them made a broken module before.
  - A C function that is not defined and has no import name, as with `wasm-ld`, unless an option such as `--import-symbols` or `--allow-undefined` allows it. It used to become an import from `env`. (#67)
  - An export name that is used twice, for example `export_name("memory")`. (#99)
  - A thread-local access to a variable that another file defines without `_Thread_local`, with shared memory or with threads on Preview 3. Without threads, such a program works. (#144)
  - An undefined thread-local variable, also with `--import-symbols`. (#144)
  - A name that is a function in one file and a variable in another. (#185)
  - An object for wasm64 in a wasm32 program, or the other way around. (#233)
  - A stack size that is not a multiple of 16, and `--stack-first` with a `--global-base` that leaves less space than the stack needs. (#271)
  - An import or export of a mutable global, if the CPU does not have `mutable_globals`, such as `-mcpu=mvp`. `--no-check-features` turns this off. (#271)
- **Duplicate imports:** equal imports of functions, globals, and tables are joined. Wasmtime rejected components that had the same import twice. (#185, #286)
- **Imported memory and old CPUs:** with `--import-memory`, C globals that start as zero are zero, also if the memory was in use before. Programs for CPUs without bulk memory (`-mcpu=mvp`) no longer need it. (#190, #255)
- **WebAssembly memory limits:** with wazig's own linker, initial and maximum memories can use the full 4 GiB wasm32 address space, and wasm64 memory limits are encoded without narrowing their page counts. (#67)
- **WebAssembly table base:** `--table-base` also works with wazig's own linker. It sets function pointer indexes, the element offset, `__table_base`, and the table size, including imported, exported, and growable tables. (#67)
- **Large unoptimized WebAssembly functions:** engines reject functions with more than 50,000 local variables, which code without optimization can have, such as SQLite with `-O0`. wazig's own linker merges the local variables of such functions. (#67, #114, #228)
- **Output file:** a failed build keeps the old output file instead of leaving an empty one. (#190)

### WASI libc and components

- **Sockets and DNS on Preview 2:** C programs for `wasm32-wasip2` can use TCP, UDP, `getaddrinfo`, and `getnameinfo`, for IPv4 and IPv6. Sockets also work with `read`, `write`, `fcntl`, `FILE` streams, `poll`, and `select`. For Wasmtime, pass `-S inherit-network=y,allow-ip-name-lookup=y`. Programs that do not use sockets do not import `wasi:sockets`. `System.Net.Sockets` of .NET does not work on Preview 2 yet. (#85)
- **Standard input on Preview 2:** `read`, `scanf`, `getchar`, `std::cin`, and `std.Io.File.stdin()` work in programs that link libc. They failed with `EBADF`. Programs that contain code to read files, which includes every C program that uses `stdio`, import `wasi:cli/stdin` for this. `fstat` works for standard input, output, and error. (#149, #159)
- **`poll` and `select`:** they work with standard input, files, and a timeout. (#148, #154)
  - On Preview 2, they failed with `ENOSYS` in programs without a socket. An adapter from `-fwasi-adapter` is not used for `poll` anymore. Its `poll_oneoff` is only used for timers.
  - On Preview 3, they returned at once with an error for standard input.
- **Timers on Preview 2:** `sleep`, `usleep`, `nanosleep`, `std::this_thread::sleep_for`, `pthread_cond_timedwait`, and `std.Io.sleep` in programs that link libc wait now, through `wasi:clocks/monotonic-clock` and `wasi:io/poll`. They failed before and did not wait. In Zig programs without libc, `std.os.wasi.poll_oneoff` waits for the right time of the real-time clock. (#115, #155)
- **`errno` on Preview 1 and 2:** it is a function call, as on Preview 3, so full LTO works with C and C++ code that uses it. After `#include <errno.h>`, code can no longer declare its own variable or field that is called `errno`. Objects compiled by wazig need `__errno_location` in the libc that they are linked with. WASI SDK 34 has it. (#98)
- **C headers for WASI:** they are now those of WASI SDK 34, in a folder of their own, instead of being layered over the headers of Linux's musl. This changes what programs for WASI see: (#78)
  - Programs that include one of about 80 headers that WASI does not have, such as `sys/ptrace.h`, `sys/wait.h`, `termios.h`, `pwd.h`, `libintl.h`, or `netdb.h` on Preview 1, no longer compile, as with the WASI SDK. Configuration scripts no longer find them.
  - Headers such as `time.h`, `errno.h`, and `fcntl.h` no longer include `stdint.h` and `wasi/api.h`.
  - Socket functions and `POLLPRI` are declared for `wasm32-wasip2`.
  - `SO_REUSEPORT`, `SO_BROADCAST`, `SO_LINGER`, `MSG_OOB`, `MSG_DONTROUTE`, `MSG_CTRUNC`, and `MSG_EOR` are not defined anymore on Preview 3, because wazig does not support them.
  - `MSG_PEEK` and `MSG_WAITALL` have the values of wasi-libc on Preview 2, where they were those of Preview 1. C code for Preview 2 that uses them has to be compiled again.
  - `int_fast16_t` and `uint_fast16_t` have 32 bits, as in wasi-libc.
- **`<wasi/version.h>`:** it defines `__wasi_sdk_major__` and `__wasi_sdk_version__` as in WASI SDK 34, which CPython needs. (#268)
- **`<wasi/wasip2.h>`:** this header of wasi-libc, which the experimental .NET support for WASI 0.3 uses, declares `environment_get_arguments` and its types for `wasm32-wasip2`, in C and in `wazig translate-c`. The other declarations of wasi-libc's version are missing. (#76)
- **More functions of wasi-libc:** C programs for WASI can call `gethostname`, `posix_close`, `inet_addr`, `inet_network`, `inet_ntoa`, `inet_makeaddr`, `inet_lnaof`, and `inet_netof`, and also `flockfile`, `ftrylockfile`, and `funlockfile` on Preview 1 and 2. `dup`, `dup2`, `dup3`, `pipe`, and `pipe2` now exist too, but are not supported: they fail with `ENOTSUP`. In wasi-libc, the `dup` functions work on Preview 2 and 3, and the `pipe` functions on Preview 3. (#76)
- **`wctrans` and `towctrans` on wasm64:** programs that call them no longer crash. (#87)
- **Files on Preview 2:** C programs could not use a file or directory after reading a directory or getting a file's status: the second call failed or the program trapped. Reading a large directory stopped early, `lseek` with `SEEK_END` failed, and each file operation left a directory handle open in the host. (#17)
- **WASI Preview 3 files:** all files have the same device number, and `O_NONBLOCK` is kept. (#7)
- **WASI socket options:** `getsockopt` rejects buffers that are too small with `EINVAL`, instead of returning a truncated integer or timeout value. (#50)
- **`TCP_NODELAY` on Preview 3:** `setsockopt` accepts it for TCP sockets, as in wasi-libc. WASI has no way to turn off the delay, so it has no effect. (#17)
- **Waiting for descriptors and waitables together on Preview 3:** `__wasip3_poll_waitables` from `<wasi/poll-waitables.h>` is like `poll`, but also waits for component model waitables, such as an async call in progress. (#18, #51)
- **Thread-local variables in C and C++ on Preview 3:** threads no longer share them. This needs an option for compiling and for linking: `-pthread` for `wazig cc` and `wazig c++`, `-fno-single-threaded` for the other commands, or `.single_threaded = false` in a `build.zig`. (#7, #340)
  - The option turns on the `atomics` and `bulk_memory` CPU features and uses wazig's own linker. It fails if you turn one of them off. If you ask for LLD, `-fno-single-threaded` is an error, and `-pthread` gives a warning. The program needs a runtime with WebAssembly atomics, which Wasmtime has on by default.
  - Without the option, a program that creates threads and has thread-local variables does not link. The linker cannot tell these variables from C or C++ atomics, except with LTO, so programs that create threads and use atomics get the error too. `-pthread` helps, or `-Wl,--no-check-features`, which turns the check off. With `-fuse-ld=lld` and without `-pthread`, there is no check.
  - Variables that are defined in another file or in a static library link. Programs that also have optimized Zig code work, and so do C++ variables with destructors.
- **Preview 2 objects in Preview 3 programs:** object files that were compiled for `wasm32-wasip2`, by wazig or by wasi-sdk, can be linked into a `wasm32-wasip3` program. Before, `errno` was always 0 in them. C programs can also call `environment_get_arguments` from wasi-libc. (#17)
- **Strings and lists from WIT functions:** bindings generated by wit-bindgen for C and C# release them with `free`, but the memory did not come from `malloc`, so this corrupted the heap. Now it does. A Zig program that links libc and releases memory from `cabi_realloc` itself has to use `free` too, not `wasm_allocator`. A `wasm32-wasip2` program also exports `cabi_realloc`, so a custom WIT world can import functions that return strings or lists. (#17)
- **Metadata of wit-bindgen:** programs that link objects from wit-bindgen can also use the WASI interfaces that libc and the standard library need. They failed to build before, or the component was invalid. If a program has metadata of several worlds without a name, the worlds are joined. (#123, #197)
- **Streams and futures of wit-bindgen:** components can import them under the names that wit-bindgen uses, such as `[async-lower][stream-read-0][static]request.new`. (#18)
- **WIT files with nested packages:** a WIT file can declare more packages inside `package x { ... }` blocks, and worlds can use them. (#17)
- **Custom WIT components:** these programs built a component that did not load, could not be linked to another one, or could not be turned back into WIT. Now they work: (#11, #56, #85)
  - Core export names choose how a function is lifted, as with `wit-component`: the plain name is synchronous, `[async-lift]` plus `[callback][async-lift]` is asynchronous with a callback, and `[async-lift-stackful]` is stackful asynchronous. Preview 3 commands now export a synchronous `wasi:cli/run@0.3.0#run`, so they no longer need Wasmtime's `component-model-async-stackful` feature. This breaks async functions that used the plain name and called `task.return`; the build now tells you to use `[async-lift-stackful]`.
  - Interfaces that get types from other interfaces with `use`, or that name a type again with `type a = b;`. They now export these types too.
  - Imported interfaces that use a type of another interface, if the program does not use that type itself.
  - Worlds that import and export the same interface, such as middleware.
  - Interfaces that have both async functions and resources, on Preview 3.
  - Imported functions with parameters such as `option<tuple<u8, char>>`, which need no memory. The import was left out.

### C and C++ with `wazig cc`

- **Choosing the linker:** `wazig cc` and `wazig c++` understand `-fuse-ld=` and `--ld-path=`. `wazig` means wazig's own linker, and `lld` means LLD. Unknown names, such as `mold`, are an error for WebAssembly and a warning for other targets. (#101)
- **C++ without exceptions on WASI:** direct wazig commands compile C++ with exceptions disabled when libc++ has no exception handling, so standard library programs link at every optimization level. Code containing `throw` or `try` now needs `-fexceptions` for the earlier compile-only behavior or `-fwasm-exceptions` for working exceptions. The generated WASI SDK layout keeps the WASI SDK default. (#71)
- **C++ exceptions on WASI:** with `-fwasm-exceptions` or the CPU feature `exception_handling` (for example `-mcpu=generic+exception_handling`), C++ programs for `wasm32-wasip2` and `wasm32-wasip3` can throw and catch exceptions. (#17, #55, #62, #98, #100)
  - The CPU feature alone is enough. Before, clang crashed, or every `catch` was left out without a message. `-fwasm-exceptions` alone is enough for `wazig cc` and `wazig c++`. In a `build.zig`, it also needs the feature on the module's target.
  - Objects with a `catch` have to be linked with the feature or the option too, and with libc++. `-fignore-exceptions` leaves out every `catch`. That is still the default for other WebAssembly targets with this feature.
  - libc++ and libc++abi are built with exceptions, libunwind provides the Wasm landing pad and the `__cpp_exception` tag, and C and C++ code uses the standard (exnref) encoding by default; pass `-mllvm -wasm-use-legacy-eh=true` for the legacy one.
  - Exceptions also work with `-flto` and `-flto=thin`, including when a bitcode object is linked without enabling LTO on the final link.
  - On Preview 3, exceptions also work in threads, in programs built with `-fno-single-threaded` or `-pthread`. An exception that leaves the function of a `std::thread` calls `std::terminate`.
- **`setjmp` and `longjmp` on WASI:** C programs built with `exception_handling` and `-mllvm -wasm-enable-sjlj` now link and run on wasm32 and wasm64. On Preview 3, they also work in threads, in programs built with `-fno-single-threaded` or `-pthread`. (#57, #60, #62)
- **WebAssembly exception flags:** C files compile normally when their module enables `exception_handling` but the file does not use exceptions. In `wazig cc` and `wazig c++`, `-fwasm-exceptions`, `-mllvm -wasm-enable-eh`, and `-mllvm -wasm-enable-sjlj` enable that target feature automatically. (#58)
- **WASI SDK 34 C++ ABI compatibility:** C++ code for WASI uses the libc++ namespace and container layouts from WASI SDK 34, so Preview 1 and Preview 2 objects built with its LLVM 23.1.0 toolchain can be linked safely. C++ `thread_local` objects with destructors also work. Preview 3 SDK objects still use `__wasm_get_stack_pointer` and cannot be linked. C++ objects for WASI built with an earlier wazig have to be rebuilt. (#66)
- **WASI SDK layout:** `wazig wasi-sdk <directory>` writes launchers, CMake toolchain files, and C++ libraries that projects such as .NET can use through `WASI_SDK_PATH`. The toolchain files answer the two checks for `/proc` that made .NET's CMake configuration stop. (#68, #77)
- **WASI target names:** `wazig cc` and `wazig c++` accept `wasm32-wasip1`, the WASI SDK's name for `wasm32-wasi`, and names with a vendor, such as `wasm32-unknown-wasip2`. (#52)
- **Linker flags from other WASI toolchains:** `wazig cc` accepts `--table-base`, `--error-limit`, `--component-type <wit>` (as with `wasm-component-ld`), memory sizes of 4 GiB, and `-ldl`, so link commands written for wasi-sdk need fewer changes. `--component-type` can be repeated, and each world is added to the default one. (#17)
- **Libraries and response files:** response files can contain other response files. `-Wl,-l<name>` and `-Xlinker -l<name>` work. `-lm`, `-lpthread`, `-lrt`, and the other libraries that are part of the libc are accepted for Preview 2 and 3. (#68)
- **`-nostdlib`, `-nostdlib++`, `-nostdinc`, and `-nostdlibinc`:** they work as in Clang for all targets. (#77, #84, #128)
  - `-nostdlib` and `-nostdlib++` only leave out libraries, also if one command compiles and links. Before, `#include <stdlib.h>` and `#include <vector>` failed.
  - `-nostdinc` and `-nostdlibinc` only hide headers. A program that uses them and includes headers of libc needs its own folder for them.
  - With `-nostdlib` for glibc, `<stdint.h>` has the types of glibc. For example, `int_fast16_t` has 8 bytes instead of 2.
  - Different from Clang, wazig's headers stay hidden with `-nostdlib` or `-nostdlib++` if a folder on the command line has those of another libc or C++ library, so that such programs still build.
- **Several input files:** `wazig cc -c a.c b.c` writes `a.o` and `b.o`, and the same is true for `-S`, `-emit-llvm`, and `-MD`. Only the first file was written before, without a message. `-S` and `-emit-llvm` with `-o` and several input files are an error, as in Clang. `-E` and `-M` with several files use wazig's headers. (#136, #168)
- **Output of the compiler:** these options work as in Clang: (#168)
  - `-S -o -` prints the result, `-S -MD` works on Linux and macOS, and `-o /dev/null` writes no file.
  - `-fsyntax-only` works, and `--output=x.o` is not ignored.
  - `-S a.S` prints the result if there is no `-o`, and `-c -emit-llvm a.S` writes `a.o` instead of `a.bc`.
- **LTO options and messages:** `-flto=auto` and `-flto=jobserver` work. If LTO needs LLD, the error says why. If LLD crashes on Windows, `wazig build-exe` reports it. It printed nothing and exited with 0 before. (#113, #190)
- **LTO in Debug builds:** `-flto` uses the LLVM backend for Zig code, so `-flto -fno-llvm` is an error. `wazig build-exe -flto` for x86_64 Linux in Debug crashed before. (#121)
- **`-flto -r` for Linux and other ELF targets:** it joins all inputs into one native object. All but the first were dropped before, without a message. For CPUs that LLD cannot merge objects for, such as BPF, m68k, and Xtensa, several inputs are an error. (#137)
- **Cache:** wazig compiles a C file again if its language, a response file, a configuration file, or a file that these name has changed. It reused the old object before. Changing only a header has an effect also if the C file came from the cache. A file with a new timestamp and the same contents no longer counts as changed, so steps of `wazig build` do not run again without need. (#100, #168, #194, #205)
- **Reproducible builds:** programs are the same in every build, also if wazig has to build its runtime libraries first. `wazig build-lib` writes the same static library each time, if the paths in the debug information are the same. The members of a static library that LLVM writes have only their file name, without the path. (#172)

### Incremental builds and `--watch`

- **Changed objects, libraries, and C files:** `wazig build --watch -fincremental` links them again. The program kept the old code before, without a message. This includes static libraries and objects of the same `build.zig`, headers of C files, and members of thin archives for WebAssembly. With wazig's own linkers for ELF, COFF, and Mach-O, such a change starts a full build. (#239, #309)
- **Incremental builds on macOS:** `wazig build --watch -fincremental` works. It uses the self-hosted backend and wazig's Mach-O linker, and reports combinations that it does not support, such as LLVM, instead of crashing. The compiler still crashes if an update links a static library or an object again ([#295](https://github.com/wazig-dev/wazig/issues/295)). (#53)
- **Changed types and declarations:** constants without a name are updated if the layout of a type or the address of a declaration changes. Programs crashed or printed wrong values before. (#147, #181, #183, #252)
- **Removed exports:** with the LLVM backend and on WebAssembly, a program no longer keeps an export that an update removed. Errors of the linker go away when the next update corrects them. (#99, #218)
- **LLVM with wazig's own WebAssembly linker:** updates work, and the linker forgets the objects of earlier updates. Before, the second update crashed. (#175, #189)
- **After a crash of the compiler:** `wazig build --watch` keeps watching the source files, so the next change starts a new build. You had to start it again before. If the compiler ends in its first update, the step fails and shows the output, instead of a panic of `wazig build`. (#257, #279)
- **Wrong imports:** `wazig build --watch` no longer ends if a file imports something from a directory that does not exist. (#309)
- **Build server** (`wazig build --listen=-`): it watches files that an update uses for the first time. On Windows, it noticed no changes at all before. It no longer panics at random at its first build. (#309, #318, #336)
- **`wazig build --watch` without permission:** if the kernel refuses `fanotify_init`, as in many containers, it shows an error that says so. It panicked before. (#336)
- **Windows:** `wazig build --watch -fincremental` no longer hangs after the compiler ended in a later update. (#318)
- **Windows programs without LLVM:** incremental builds work with wazig's own linker. The compiler crashed before in many updates, and a program crashed if a `const` changed to a `var`. (#171, #198, #234)
- **Fixes from [canassa/zorg](https://github.com/canassa/zorg),** another fork of Zig: for the Mach-O linker, the new linker, debug information, and incremental builds ([§8](#8-port-of-canassazorg)). (#23)

### Linux and musl

- **Functions of static programs with musl:** many functions of the part of musl that wazig has in Zig were missing, or gave other results than in Zig 0.17.1. They are there and right now. (#313, #329)
  - On all targets: `regexec` and `regcomp` (also on WASI), `clone`, `fnmatch`, `MB_CUR_MAX`, `getcwd(NULL, 0)`, `glob` with `GLOB_TILDE_CHECK`, `shmctl`, `semctl`, `msgctl`, and `mq_notify`.
  - On some targets, such as aarch64, arm, mips, and powerpc: `opendir`, `scandir`, `glob`, `nftw`, `ftw`, `posix_spawn`, `fcntl`, `lockf`, and `open` for files of 2 GiB and more.
  - `sysconf(_SC_PAGESIZE)`, `getpagesize`, and `std.heap.pageSize()` return the page size of the kernel.
  - Programs link again if they use `execvpe`, `dup3`, `mkostemps`, `ptsname_r`, `thrd_equal`, `tss_get`, `cfsetspeed`, `adjtime`, `futimesat`, `bsd_signal`, and others, and on 32-bit targets also `select`, `ppoll`, `setitimer`, `getrusage`, `timerfd_settime`, `cnd_timedwait`, and 14 more.
  - On 32-bit targets, functions with times or offsets of 64 bits are right, such as `gettimeofday`, `sync_file_range`, `fanotify_mark`, `readahead`, `statvfs`, and `utimes`, and so are the times from `shmctl`, `semctl`, and `msgctl`. In Zig programs, `std.c.clock_gettime` and `std.c.clock_getres` no longer write behind the end of the struct. On most of these targets, the plain names of functions with times are for 32-bit times again, as in musl.
  - `utimensat`, `futimens`, and `utimes` work for times after January 2038. `ppoll` and `pselect` no longer change the timeout. `cnd_timedwait`, `mtx_timedlock`, and `mtx_trylock` return the right constants, such as `thrd_timedout`. `select` with a huge timeout no longer crashes in Debug. (#329, #338)
- **`fma`, `fmaf`, and `fmal`:** they no longer call themselves forever on targets without an instruction for them, such as WebAssembly, or with musl on MIPS and for soft-float targets. `@mulAdd` with `f32` and `f64` crashed there for the same reason. (#7, #208)
- **`log2l` and `log10l` with musl and WASI:** they are exact for all powers of 2 and 10, and so are `@log2` and `@log10` of `f80` and `f128` in programs that link libc. Where `long double` has 128 bits, such as on aarch64, riscv64, and WebAssembly, they were not exact for almost half of all powers of two and some powers of ten. For example, `(int)log2l(8)` was 2 on aarch64. On x86 and x86_64, all powers of two from 2 to 2^63 were right before, but larger and smaller ones could be wrong. (#342)
- **Debug programs with musl** start on x86, powerpc, powerpc64, powerpc64le, and s390x. They crashed before `main`. (#212)
- **`pthread_create` with musl** works with attributes from `pthread_attr_init` on 64-bit targets. It failed with `EAGAIN` before. (#212)
- **`pthread_cancel` with musl:** in static programs, it ends threads that wait in `read`, `write`, `open`, `fcntl` with `F_SETLKW`, `poll`, `select`, `epoll_wait`, `msgrcv`, `mq_receive`, and related functions, or that call one of them later, as in Zig 0.17.1. Before, a program that then called `pthread_join` never ended. `close` can end a canceled thread too, as in musl. In Zig 0.17.1, it did not. `syslog` and similar functions are not interrupted while they hold a lock. (#338)
- **`printf` on hexagon** with musl no longer prints garbage. (#212)
- **Many exports with ELF:** the linker for ELF without LLVM could lose an export or crash the compiler if a program has many symbols. (#263)
- **Programs in QEMU:** programs for riscv64 and loongarch64 no longer crash in QEMU after they set a signal handler. Nothing changes on real hardware. (#242)

### Windows

- **`wazigb` can build programs for x86_64 Windows.** It could not link them before. This also works with `wazigb` for aarch64. (#171, #178)
- **wazig's own linker for Windows** (`-fno-lld`, `-fno-llvm`, and `wazigb`) can do more. LLD is still the default if LLVM compiles the code. wazig's own linker still cannot link programs for 32-bit x86 or aarch64. (#254, #259, #292, #327)
  - Zig code from LLVM, C programs with libc, also with `pthread_create`, C++ programs with `-lc++`, and `__declspec(dllexport)` work.
  - Weak externs that nothing defines are null, also with `-fno-llvm`. If they have a library name, they are null only if the DLL does not have the function.
  - As with LLD, a library is not searched for a symbol that only weak references need, or that already has a weak definition, unless the object asks for it.
  - A program can declare the same function with and without `is_dll_import`.
  - Resources (`.rc`, `.res`, and `.manifest` files) work. They were ignored before, without a message. Two resources with the same type, name, and language are an error, as with LLD.
  - `wazig build-exe main.zig foo.dll` works without an import library.
  - DLLs can be loaded at any address, so a program can use two of them.
  - `-fentry=`, `-fno-entry`, and `-municode` have an effect.
  - Panics in code from LLVM or C have a stack trace, but only with addresses.
  - What cannot work is a clear error: a program without an entry point, a variable of a DLL without `is_dll_import` or `__declspec(dllimport)`, `-fllvm -fno-lld` together with `-fincremental`, and programs and DLLs for x86 and UEFI.
- **Thread-local variables of a DLL that imports nothing:** they work now, with LLD and with wazig's own linker. The first access crashed before. Release builds without libc and without safety checks can be such DLLs. (#327)
- **Alignment on Windows:** `threadlocal` variables, constants of 16 bytes and more, and data in sections with `$` in their names are aligned with wazig's own linker. Before, SSE instructions could crash. Globals can have an alignment of up to 64 KiB, and a larger one is an error. With LLVM and LLD, the limit is 4096 bytes in a program and 8192 in an object. Larger values were ignored before. (#213, #234, #262)
- **LTO on Windows:** programs for `x86_64-windows-gnu` link with `-flto`, with and without libc. C++ exceptions also work with it on 32-bit x86. A weak definition in the program itself still does not link with LTO. (#153, #175)
- **x86_64 programs on Windows on Arm:** programs with threads could hang forever, because a wake-up was lost. `wazigb build` with empty caches did this in 3 of 12 runs. (#192)
- **`aarch64-windows-msvc`:** programs with debug information compile. (#254)
- **Large objects and globals:** with wazig's own linker, objects with more than 65,535 relocations in a section work, and Windows starts programs with large globals. (#234)

### LLVM backend

- **Vectors:** these gave wrong results, without a message. They are right now.
  - Vectors with one element of an unusual size, such as `@Vector(1, u24)` or `@Vector(1, i5)`, and on WebAssembly also `@Vector(1, u8)`. (#199)
  - Vectors whose elements do not fill whole bytes, such as `@Vector(6, u12)` or `@Vector(24, u7)`, after a load, a store, or a return. (#221)
  - On WebAssembly with `simd128`: masks of comparisons with 32 or 64 elements, and shifts of 8-bit and 16-bit elements by different amounts, such as `(v << a) >> a`. This also applies to C code. (#246)
  - On powerpc, powerpc64, mips, mips64, and s390x, which are big-endian, in optimized builds: vectors of `bool` and `u1`, if the number of elements is not a multiple of 8, and vectors with elements of 2 and 4 bits that do not fill whole bytes. The values got lost in a struct, or in the result of `@addWithOverflow` and similar. For example, `@addWithOverflow` of vectors with 3 elements never found an overflow. On mips and mips64, C functions could also get wrong values for `@Vector(2, bool)`. (#342)
- **Programs with `f16` on WebAssembly with `simd128`:** the compiler never finished if a program compared vectors of `f16`, and in release builds also for other programs. (#235, #246)
- **Global error unions:** assigning a struct or array literal of `u8` to a global error union could overwrite its error code, so the value was still an error. This happened on native targets and WebAssembly, in Debug and release builds. (#176)
- **C ABI:** C functions get and return structs and vectors in the same way as with clang on more targets. They got wrong values before, without a message, or the compiler crashed. (#199, #231, #294, #331, #332)
  - Structs on mips64, 32-bit powerpc, and hexagon, unions on mips, and some structs on aarch64, arm, powerpc64, riscv32, riscv64, and loongarch64.
  - Vectors on mips, mips64, arm, and powerpc64, small vectors on aarch64, and `@Vector(1, i128)` on x86_64.
  - Vectors of `bool` on aarch64, arm, mips, and powerpc64.
  - Structs of more than 16 bytes as arguments of variadic functions on x86_64, x86, and 32-bit MIPS.
  - Small structs on x86_64 after the registers are used up, `@Vector(1, u64)` on x86_64 macOS, vectors of integers with 8 bytes on x86, and vectors of `f16` on arm.
  - Structs with one `f32` on big-endian powerpc64, structs with one field and padding on s390x, and vectors on s390x CPUs without vector registers.
  - Structs of 16 bytes as arguments of variadic functions on aarch64 Windows, if one register is left.
  - Small vectors on x86_64 Windows, which crashed in Debug mode, and vectors on arm with Android.
  - Structs of floats with an alignment of 16 on aarch64 after the registers are used up, and on s390x structs with one field that has a larger alignment than its type.
- **Small results of C functions on aarch64 and arm:** in release builds, a C function in Zig code that returns a small struct, such as three bytes, could return zeros. It returns the right values now. Zig 0.17.1 has the same bug. (#332)
- **`@cVaArg`:** it works with structs, unions, and vectors, and reads what C functions pass. The compiler crashed before for structs on nearly all targets, and for vectors it crashed or read wrong values. (#331)
  - These numbers are right too: `f80` and 128-bit integers on x86_64, 128-bit integers on x86 and powerpc64, `f128` on riscv32, `i64` and `f64` on 32-bit Windows, and everything on 32-bit powerpc after the registers are used up.
  - An empty struct no longer crashes the compiler, with all backends.
  - For some vectors and a few structs, it is a normal compile error, mostly because clang cannot read them either. [#330](https://github.com/wazig-dev/wazig/issues/330) lists them.
- **Variadic calls with vectors on WebAssembly:** the values after a vector of at most 16 bytes are right. (#246)
- **Vectors of `f16` in C functions on WebAssembly:** with `simd128`, they are passed as clang does it. Such calls trapped before. (#322)
- **Atomic operations on small types:** `@atomicRmw` with `.Add`, `.Sub`, and `.Nand` on integers such as `u5` wraps the result, and `.Max` and `.Min` on packed structs compare only their fields. `@atomicStore` and `.Xchg` are right for packed structs and enums with a signed integer. (#217)
- **`@cmpxchg` on packed structs:** it compares only the bits of the fields. It could fail for equal values before, and a loop could run forever. This also applies to the self-hosted x86_64 backend. (#204)
- **Release builds for WebAssembly** no longer stop with `unreachable` if two functions differ only in vectors of pointers and vectors of integers. (#216)
- **Integers with more than 128 bits:** conversions from and to floats work on all CPUs. LLVM crashed on all but x86. On x86, a value that is too large for the float is infinity. It was a small number before. (#216)
- **`f80` and `f128`** on targets where C or LLVM does not have them: vectors, packed structs, `@mod`, `@reduce`, and `@bitCast` no longer crash the compiler. (#231, #312)
- **Tail calls:** `@call(.always_tail, ...)` gives right results for functions that return a large struct. If it passes a new or changed value in memory, such as a large struct or a `?u32`, it is a compile error, even if it happened to work before, because LLVM has no correct way to do this. On RISC-V and LoongArch, a result in memory is an error too. In C functions on x86_64 Windows, so is every vector that is passed in memory, even an unchanged one. These calls on Windows gave wrong code before. (#221, #235, #332)
- **Inline assembly:** code that changes `x30` on aarch64 or `r14` on arm keeps the return address of its function. `.ymm1 = true` protects `xmm1` on CPUs without AVX. On WebAssembly, functions and constants can be operands. (#199, #216, #243)
- **Exports with special names and sections:** an export that has the name of a private declaration, such as `main.x`, no longer replaces it. `@export` of a function with a `section` puts it there. (#218)
- **aarch64 in big-endian mode:** conversions between `f128` and large integers are right. (#235)
- **Known bugs of LLVM:** a few rare programs still give wrong results or do not compile on mips, powerpc, riscv64, s390x, and hexagon. [#342](https://github.com/wazig-dev/wazig/pull/342) lists them.

### Self-hosted backends

- **Self-hosted aarch64 backend:** it now comes from [canassa/zorg](https://github.com/canassa/zorg) ([§8](#8-port-of-canassazorg)), which passes the behavior tests on Linux and macOS. wazig's own backend could not compile them on macOS: (#20, #21, #25)
  - `wazigb` is also released for macOS on Apple silicon, built by that backend.
  - `wazigb build test` works on aarch64. The test runner talks to `build` in the same way as on x86_64.
  - Programs that `wazigb` builds for arm64 macOS work.
- **Self-hosted x86_64 backend:** zorg's code generation improvements and fixes. (#22)
- **Inlining:** the self-hosted x86_64 and aarch64 backends inline small functions in release builds, and on x86_64 also in Debug builds. Pass `-fno-auto-inline`, or set `auto_inline = false` on a `Compile` step, to turn it off. It does not change WebAssembly output. (#22)
- **`wazigb` with large programs:** it no longer crashes when it reaches the limit of memory mappings on Linux, and it is faster. (#40)
- **Float comparisons on x86_64:** the self-hosted backend, which is the default for Debug builds on Linux, compiled some `==` and `!=` comparisons of floats incorrectly. `a == c or b == c` could be true when neither was equal, and `a != c or b != c` could be false when one was different. This also happened in `switch`, and it could make `@floor`, `@ceil`, and `std.math.pow` return wrong results. The compiler could also crash on a float comparison in a function that uses many registers. (#9)
- **Optional error sets on x86_64:** the self-hosted backend compared the wrong bytes for `==` and `!=` on types such as `?anyerror`, so the result could be anything, even for `null == null`. (#12)
- **`switch` on x86_64:** the self-hosted backend compiled some `switch` expressions incorrectly: (#12, #22)
  - On integers wider than 64 bits, the wrong prong could run, other variables could change, or the compiler could crash.
  - In a function that uses many registers, other variables could change after a `switch` on 33 to 63 bits.
  - A labeled `switch` on a signed integer with more than 128 values could crash the program.
  - A labeled `switch` on the remainder of an 8-bit division could run the wrong prong or crash the program.
  - On a packed struct or union, the `else` prong could run when bits outside of its fields were not zero. The compiler crashed when it was wider than 128 bits and the CPU has AVX2.
  - The compiler crashed when the items were addresses of global variables.
  - With `-fstrip`, a `switch` on a float `==` or `!=` could run the wrong prong when the result was used again later.
  - A `switch` case left the `f80` values that die in it in x87 registers, because its branches jumped past the instructions that free them. A later `long double` calculation in the same thread, even in C or in code that LLVM compiled, could then give NaN instead of its result. It showed as `@sin` of an `f80` failing with `-mcpu=x86_64_v3`. Upstream Zig has the same bug ([#31](https://github.com/wazig-dev/wazig/issues/31)).
- **Packed structs and optionals:** `==` and `!=` are right in more cases. (#42, #48, #178, #204)
  - On x86_64, packed structs wider than 128 bits crashed the compiler on CPUs with AVX2, and equal optional packed structs could be different.
  - On WebAssembly, this affected packed structs wider than 64 bits, optionals of values wider than 64 bits, and `?f16`.
  - Bits outside of the fields no longer change the result of a comparison or a `switch` on aarch64, or of a `@bitCast` with any of these backends.
- **`<<|`:** on x86_64, a shift of signed integers of 33 to 64 bits by a constant gave wrong results or crashed the compiler. On WebAssembly, amounts wider than 32 bits, or as large as the number of bits or larger, are right. (#48)
- **WebAssembly:** these compiled incorrectly or crashed the compiler with the self-hosted backend: (#20, #21)
  - `@memset` of a 1-byte struct passed by value.
  - Integer arithmetic in a scope with `@setFloatMode(.optimized)`.
  - A pointer to a zero-length value, such as `&.{}` as a slice's default, in a constant: it could differ from the same pointer elsewhere.
- **Atomic operations:** (#207)
  - On x86_64, a comparison could take the wrong branch if an atomic operation came between the comparison and its use. `@atomicStore` of integers with more than 64 bits stored nothing.
  - On WebAssembly with `atomics`, results for negative `i8` and `i16` values are right, and `@atomicRmw` works with floats.
  - On x86_64 and WebAssembly, `.Add`, `.Sub`, and `.Nand` on types such as `u5` wrap the result.
  - On aarch64, `@atomicLoad` and `@atomicStore` work for integers with more than 64 bits.
- **C functions on aarch64:** small integers and `bool` from C code are right, also if C leaves other values in the upper bits of the register. (#178)
- **C functions on x86_64 Windows:** they keep `xmm6` to `xmm15`, as C code expects. C code that called such a function got wrong values before, without a message. Windows programs from this backend get 0.3% larger. (#325)
- **`@cVaArg` and vectors in C functions:** on x86_64 and aarch64, structs and vectors are passed and read as clang does it. The compiler crashed or read wrong values before. On x86_64 Windows, `@cVaArg` of vectors with more than 16 bytes is still an error. (#315)
- **C functions on WebAssembly:** vectors are passed as clang does it with `simd128`. This is also true for vectors of `bool`, with and without `simd128`, and for vectors as results with `callconv(.{ .wasm_multivalue = .{} })`. Structs and vectors as arguments of variadic functions are right. (#231, #272, #322)
- **Pointers far past a global:** a pointer 4 GiB or more past the start of a global, or 2 GiB on WebAssembly, no longer crashes the compiler for x86_64 and WebAssembly. (#118)
- **WebAssembly objects that LLD links:** `@tagName` and `@errorName` no longer return wrong strings. (#142)
- **WebAssembly data with the index of a function:** the optimizer no longer makes such an index wrong. (#271)
- **Targets without a backend:** with `-fno-llvm`, or in `wazigb`, arm, powerpc, and 32-bit x86 give a clear error instead of a crash. (#254)

### All backends

- **`--error-limit` of the compiler:** every value works or gives a normal compile error. Many values crashed the compiler or gave wrong results before. (#47)
- **`switch` on the addresses of globals:** it also compiles with the LLVM, C, and self-hosted WebAssembly backends. The self-hosted aarch64 backend still rejects it. (#41)
- **Division of floats without hardware support:** some results were wrong by one unit: 12% of the normal results of `f80`, and 40% of the subnormal results of `f32`, `f64`, and `f128`, some of `f128` by more. All subnormal results of `f80` were zero. This affects `f80` on all targets without x87, `f128` almost everywhere, and `f32` and `f64` on targets without an FPU. (#301)
- **Structs with an unaligned field on x86_64:** a struct such as `extern struct { a: u8, b: u64 align(1) }` is passed to C functions as in C. With LLVM, it lost bytes before, also between two Zig functions. The self-hosted backend crashed the compiler. Structs of arrays of arrays of floats, and structs with an alignment of 16 or more, are also passed as in C. The self-hosted backend still crashes for some of them, such as `extern struct { a: u64 align(16) }` ([#289](https://github.com/wazig-dev/wazig/issues/289)). (#332)
- **Exported constants** that are not declarations keep their `align`. (#262)
- **Exporting a value without a size,** such as a `[0]u8`, or a function that only exists at compile time, is a compile error. It crashed the compiler with LLVM, with the old ELF linker, and for WebAssembly. wazig's own linkers for ELF and Mach-O accepted it. (#183)

### C backend

- **Integers:** these gave wrong results: casts of negative integers to `i128`, `@truncate` to unusual signed widths, `@clz` and `@popCount` of negative integers with unusual widths, and `@divFloor` and `@divCeil` of integers with more than 128 bits. All operations with integers of 65 to 128 bits are right on powerpc, mips, and arm. (#252, #284)
- **Floats:** `@mod` is right if the quotient is not exact, and for `-0.0`. `f128` is right on 32-bit powerpc. With GCC for 32-bit arm and hard-float, all operations with `f16` were wrong without `-mfp16-format=ieee`. Now such code does not compile, and the error names the option. (#252, #284, #301)
- **Packed structs and atomic operations:** comparisons, `switch`, `@cmpxchg`, `.Max`, and `.Min` ignore the bits outside of the fields, and small integers wrap. (#204, #207, #217)
- **Exports with the same name:** the C code has only one definition, so it compiles. (#252)
- **More code compiles:** `@setFloatMode(.optimized)`, `@tagName` of enums with 128 bits and more, `@bitCast` from `[4]bool` to a vector (also with the self-hosted aarch64 backend), and exported constants that nothing else uses. `noinline` has an effect. (#204, #252)

### Thread sanitizer

- **musl:** programs with `-fsanitize-thread` or `-fsanitize=thread` work with musl, static and shared. Static ones did not link before. On powerpc64, mips64, and s390x, the thread sanitizer needs glibc. That is an error now instead of a crash, and so are static programs with a libc installation or with `-fno-compiler-rt`. (#307)
- **NetBSD:** the thread sanitizer compiles for x86_64 NetBSD. It was not run there. (#307)

### Standard library, `translate-c`, and releases

- **Release files:** every archive is a `.tzst` file, including for Windows, and the names no longer have the version, such as `wazig-x86_64-windows.tzst` and `wazigi.tzst`. Releases no longer include `SHA256SUMS` or `SOURCE.txt`: `ghr` checks the SHA-256 that GitHub keeps for each file and its attestation. (#72)
- **`translate-c`:** updated to version 2.0.2 with fixes from [wazig-dev/translate-c](https://github.com/wazig-dev/translate-c) and [wazig-dev/arocc](https://github.com/wazig-dev/arocc): (#79)
  - `wchar.h`, `wctype.h`, and the socket headers translate for WASI, and so does CPython's `Python.h`.
  - Structs with alignment from a typedef, or with both `packed` and `aligned`, had the wrong size without a warning. Now they have the same layout as in C.
  - Code that reads an array member through a pointer to `const` compiles.
  - Functions that use `__builtin_rotateleft32`, `__builtin_clzll`, `__builtin_memmove`, `__builtin_prefetch`, or similar builtins are translated.
  - Valid code that reads `_Atomic` pointers is no longer rejected.
  - Aro's headers come before all other system headers.
- **Copying files on macOS:** these bugs in `std.Io` are fixed. It no longer uses `fcopyfile`, so `std.Io.Threaded.UseFcopyfile` and `std.Io.Threaded.use_fcopyfile` are gone. (#82)
  - Sending a whole file to a pipe with `sendFileAll` never finished, or panicked in Debug builds. This affected `wazig translate-c file.h | cat`.
  - Sending a file to a socket could do the same, or send wrong data.
  - A copy could leave out data and still report the full size, for example when the same open file was copied twice.
  - `Dir.copyFile` could report success and leave an empty file when the copy failed partway.
- **Copying a growing file on Linux:** `Dir.copyFile` no longer panics when something appends to the file during the copy. (#82)
- **`std.heap.page_allocator`:** programs that use it no longer crash when they reach the limit of memory mappings on Linux. (#40)
- **`std.mem`:** `eql` and `findDiff` also compare arrays and structs, and `eql` and the linear searches are faster. (#24)
- **Upstream Zig:** fixes that zorg picked from Zig's `master`, to Sema, `std.math.big.int`, `std.Io`, `std.math`, `std.Random`, and the self-hosted x86_64 backend ([§8](#8-port-of-canassazorg)). (#19)

## v1.0.0-beta.2

- **Names:** the three compilers have new names. `wazig` is now the native compiler with LLVM, so it can take the place of `zig`.

  | What it is | v1.0.0-beta.1 | v1.0.0-beta.2 |
  | --- | --- | --- |
  | Native, with LLVM, Clang, and LLD | `wazigl` | `wazig` |
  | Native, with only Zig's self-hosted backends | `wazigc` | `wazigb` |
  | WebAssembly, runs in Wasmtime | `wazig` | `wazigi` |

- **Windows on Arm:** `wazig` is available for `aarch64-windows`.
- **Versions:** `wazig version` prints the Zig version, 0.17.1, because other tools read it to decide what the compiler supports. In `wazig env`, `version` is the Zig version and `wazig_version` is the wazig version.
- **Custom WIT components:** a `wasm32-wasip2` or `wasm32-wasip3` reactor built with `-fwit-path` links with the default linker, without extra flags. These mistakes and bugs no longer produce a component that is wrong or does not load:
  - If the program does not define a function that the WIT world exports, the build fails and names it.
  - With libc, functions that the world exports directly are no longer left out.
  - With libc, C and C++ constructors run.
  - On Preview 2 with libc, calls such as `getenv`, `time`, and `printf` work. They trapped.

The rest of this document uses the names from the release it describes.

## v1.0.0-beta.1

Changes since `v0.17.1-wazig.1`:

- **Versions:** wazig now has its own version. `builtin.zig_version` stays at the Zig release it is based on, and `builtin.wazig_version` and `builtin.wazig_version_string` are new. See [Versions](doc/installation.md#versions).
- **Packages:** `wazig` is built with `ReleaseFast`, `wazigc` replaces the name `zigc`, and `wazigl` is now a native compiler instead of a WebAssembly one. Every archive includes its license files.
- **WASI Preview 3 (experimental):** `std.Thread` and `pthread_*` work through cooperative threads, and TCP, UDP, and DNS work through `wasi:sockets@0.3.0`. With `wazigl`, threads need `-fno-llvm`.
- **WASI Preview 2:** `wazigl` can link programs that use libc with its default linker.
- **musl libc:** `fork` no longer crashes in programs with more than one thread, which it did most often on aarch64. Debug builds for x86_64 can use threads and `setjmp` again.
- **Wasm linker:** malformed object files and archives are reported as errors. They could previously crash the linker or, in `wazig`, corrupt its memory.
- **Wasm optimizer:** more inlining, fewer stack copies, and simpler control flow in generated code. Several slow paths in the optimizer are gone, and more of its passes run for `wasm64`.

---

## 1. WASI Preview 2 (`wasip2`) and Preview 3 (`wasip3`) Target & CLI Plumbing

Adds first-class target definitions and CLI/build-system options for WASI 0.2.x (`wasip2`) and WASI 0.3.0 (`wasip3`) while preserving `wasi` for WASI Preview 1 (`0.1.0`).

### Commits
- [`972540096d`](https://github.com/cataggar/zig/commit/972540096d9f73403ef65ebde07b7155a326529c) — `std.Target, compiler, std: add wasip2 target plumbing` ([#65](https://github.com/cataggar/zig/pull/65))
- [`318425a3ff`](https://github.com/cataggar/zig/commit/318425a3fff84f9cfba65f821a1fc30151a434ec) — `wasm: wire post-link Component Model pass for wasm32-wasip2` ([#73](https://github.com/cataggar/zig/pull/73))
- [`a61bf2a543`](https://github.com/cataggar/zig/commit/a61bf2a543939f545d3e283205dd3ac0c9a9b2c4) — `wasip2: add wasmtime E2E test suite, CI hardening, and custom WIT reactor fixes` ([#75](https://github.com/cataggar/zig/pull/75))
- [`6385910cfa`](https://github.com/cataggar/zig/commit/6385910cfad4ddc1f4c2de117b49bebbb6ef7fca) — `wasip2: fix path_open mutate-directory flag, fd_renumber preopens, and WIT/cache handling` ([#76](https://github.com/cataggar/zig/pull/76))
- [`2673277472`](https://github.com/cataggar/zig/commit/2673277472fe03b7a55edfa731b74faaa7d439f4) — `Adding wasm32-wasip3 component model` ([#91](https://github.com/cataggar/zig/pull/91))
- [`866cfb988d`](https://github.com/cataggar/zig/commit/866cfb988d70fea6c1192fecc49e72eee54ae379) — `wasm32-wasip3: self-host full Zig compiler as WASI 0.3 component` ([#98](https://github.com/cataggar/zig/pull/98))

### Key Changes
- **OS Tags & Version Ranges**:
  - Adds `.wasip2` (default version range `0.2.0...0.3.0`) and `.wasip3` (default `0.3.0...0.3.0`) to `std.Target.Os.Tag`, along with `Os.Tag.isWasi()` helper.
  - Updates target switch arms across `std.Target`, `src/target.zig`, `src/Compilation.zig`, Aro (`lib/compiler/aro/aro/{Compilation,Target}.zig`), and `lib/std/`.
- **Component Model CLI & Build Options**:
  - Adds `-fwit-path=<path>`, `-fwit-world=<name>`, and `-fwasi-adapter=<path>` to the CLI (`src/main.zig`), `Compilation` (`src/Compilation.zig`, `src/Compilation/Config.zig`), `std.Build.Step.Compile`, and `Maker.Step.Compile`.
  - Tracks WIT inputs and `wasi_adapter_path` in the incremental cache manifest (`Compilation.addNonIncrementalStuffToCacheManifest`).
  - Supports `--test-cmd=<arg>` `=`-delimited flag syntax in `src/main.zig`.
  - Enables `.version_command` and `.env_command` in `src/dev.zig` for `-Ddev=wasm`.

### Affected Files
- `lib/std/Target.zig`, `lib/std/Target/Query.zig`, `lib/std/zig/target.zig`
- `src/target.zig`, `src/Compilation.zig`, `src/Compilation/Config.zig`, `src/main.zig`, `src/dev.zig`
- `lib/std/Build/Step/Compile.zig`, `lib/compiler/Maker/Step/Compile.zig`
- `lib/compiler/aro/aro/Compilation.zig`, `lib/compiler/aro/aro/Target.zig`

---

## 2. WASI Preview 2 (`0.2.6`) and Preview 3 (`0.3.0`) Standard Library & Runtime

Implements the Canonical ABI guest layers for WASI 0.2.6 and WASI 0.3.0, Component Model entrypoints, WASI host compatibility for the Zig compiler/build runner, and WASI thread/allocator hardening.

### Commits
- [`07211345ba`](https://github.com/cataggar/zig/commit/07211345ba2271583ef12eed51d8b9b95fa273b0) — `wasip2: export cabi_realloc and wasi:cli/run@0.2.6#run entrypoint` ([#68](https://github.com/cataggar/zig/pull/68))
- [`7abd11848b`](https://github.com/cataggar/zig/commit/7abd11848bae3c2e90e6b67ae6fa2d6eb3449370) — `std.os.wasi: add WASI 0.2.6 canonical ABI layer for wasip2` ([#71](https://github.com/cataggar/zig/pull/71))
- [`318425a3ff`](https://github.com/cataggar/zig/commit/318425a3fff84f9cfba65f821a1fc30151a434ec) — `wasm: wire post-link Component Model pass for wasm32-wasip2` ([#73](https://github.com/cataggar/zig/pull/73))
- [`6385910cfa`](https://github.com/cataggar/zig/commit/6385910cfad4ddc1f4c2de117b49bebbb6ef7fca) — `wasip2: fix path_open mutate-directory flag, fd_renumber preopens, and WIT/cache handling` ([#76](https://github.com/cataggar/zig/pull/76))
- [`2673277472`](https://github.com/cataggar/zig/commit/2673277472fe03b7a55edfa731b74faaa7d439f4) — `Adding wasm32-wasip3 component model` ([#91](https://github.com/cataggar/zig/pull/91))
- [`29fa659ca2`](https://github.com/cataggar/zig/commit/29fa659ca221a3e9127fe7ab4e8470f420a8b543) — `aarch64, wasip3: fix self-hosted backend for compiler_rt/Maker and wasip3 exit codes` ([#92](https://github.com/cataggar/zig/issues/92), [#93](https://github.com/cataggar/zig/pull/93))
- [`866cfb988d`](https://github.com/cataggar/zig/commit/866cfb988d70fea6c1192fecc49e72eee54ae379) — `wasm32-wasip3: self-host full Zig compiler as WASI 0.3 component` ([#98](https://github.com/cataggar/zig/pull/98))
- [`50f27c1ed7`](https://github.com/cataggar/zig/commit/50f27c1ed772ebe565b67b7090b5f47d95f149e2) — `std.posix, Io.Threaded: stub freestanding system declarations` ([#101](https://github.com/cataggar/zig/pull/101))
- [`3ea8d8af26`](https://github.com/cataggar/zig/commit/3ea8d8af26faf23a02d052ce8ad9219c222d39de) — `std.heap: support multi-threaded WebAssembly in BrkAllocator` ([#102](https://github.com/cataggar/zig/pull/102))
- [`28de97fbd8`](https://github.com/cataggar/zig/commit/28de97fbd890857261e9c5557d5202f6eed98fb3) — `wasm: support wasm64-wasip3 (64-bit Component Model cm64 and WASI 0.3.0)` ([#116](https://github.com/cataggar/zig/pull/116))
- [`20f22e1f0a`](https://github.com/cataggar/zig/commit/20f22e1f0a57f05ac226d60e562ead9ad46ba3ee) — `wasi: support wasm64-wasip3 C/C++, static LLVM, and wazig/wazigl releases` ([#117](https://github.com/cataggar/zig/pull/117))
- [`113621a0c9`](https://github.com/cataggar/zig/commit/113621a0c92a981741a3bc5ac1a28eb95a210354) — `Enable wasm64-wasip3 static LLVM linking for wazigl release` ([#118](https://github.com/cataggar/zig/pull/118))
- [`20b87ed345`](https://github.com/cataggar/zig/commit/20b87ed3452c441da0d4fc90a16be6f2c333d0c3) — `wasi: guard void Child.Term signal/stopped in Build.Serialize and Maker` ([#122](https://github.com/cataggar/zig/pull/122))
- [`866b84dfbf`](https://github.com/cataggar/zig/commit/866b84dfbf162f5254a5752035974069b6eb81e8) — `Fix WASI P2/P3 filestat metadata-hash ino/dev mapping and relativeAppendPosix` ([#123](https://github.com/cataggar/zig/pull/123))
- [`11114d306c`](https://github.com/cataggar/zig/commit/11114d306c87aa9fb7463d85410218d00d4a07f2) — `wasi: harden WasiThreadImpl and support wasm_main_thread_no_wait` ([#126](https://github.com/cataggar/zig/issues/126), [#127](https://github.com/cataggar/zig/issues/127), [#128](https://github.com/cataggar/zig/pull/128))
- [`978c362e39`](https://github.com/cataggar/zig/commit/978c362e39501a0569002452c12ed1aedf50ac9c) — `wasi: run zig translate-c in-process when !std.process.can_spawn` ([#143](https://github.com/cataggar/zig/issues/143), [#146](https://github.com/cataggar/zig/pull/146))
- [`63bc0870ec`](https://github.com/cataggar/zig/commit/63bc0870ec555a7369a659b992160399a780af9b) — `wasi, libc: share wasip3 descriptor table and BrkAllocator state across ZCUs` ([#130](https://github.com/cataggar/zig/issues/130), [#152](https://github.com/cataggar/zig/pull/152))
- [`0937dcb70c`](https://github.com/cataggar/zig/commit/0937dcb70ce2e1f22b91a6d135170e45904e07ce) — `wasm (wasip3 / std.Io): dual-stack __stack_pointer context switching & WasmFX continuations` ([#162](https://github.com/cataggar/zig/issues/162), [#165](https://github.com/cataggar/zig/pull/165))
- [`b23f3693b9`](https://github.com/cataggar/zig/commit/b23f3693b95726384c1ef32b84e0e8e220f8655b) — `wasi / wasm: atomic cache manifest & archive writes and bounds-checked Archive/Object parsing` ([#171](https://github.com/cataggar/zig/issues/171), [#175](https://github.com/cataggar/zig/pull/175))
- [`5339986deb`](https://github.com/cataggar/zig/commit/5339986debd38e563e449d4a6a7cd952dfb3561d) — `std.os.wasi: pool P3 waitable-sets, cache sequential streams, and uncap P2 writes` ([#200](https://github.com/cataggar/zig/issues/200), [#208](https://github.com/cataggar/zig/pull/208))

### Key Changes
- **WASI P2 & P3 I/O and Async Hostcall Fast Paths (`lib/std/os/wasi/p2.zig`, `lib/std/os/wasi/p3.zig`)**:
  - Pools `waitable-set` handles per root task (`State.root_waitable_set`) and per fiber (`TaskContext.waitable_set`) in `p3.zig`, eliminating `waitable-set.new` and `waitable-set.drop` hostcalls on every async `waitReady` and `awaitAsyncCall` while filtering events by waitable handle and unjoining subtasks before drop.
  - Caches sequential `read_stream` and `write_stream` handles and stream byte offsets on `FdEntry` across `p2.zig` and `p3.zig` (and stdio streams on `State` in `p3.zig`), invalidating cached streams only on position-changing `fd_seek`, `fd_close`, `fd_renumber`, `fd_sync`, `fd_datasync`, `fd_filestat_set_size`, `fd_fdstat_set_flags`, or same-handle writes so sequential read/write and file-to-file copy loops reuse stream handles without per-call `[method]descriptor.read-via-stream` / `write-via-stream` / `[resource-drop]` overhead.
  - Uncaps 4 KiB write flush chunks in `p2.zig` `writeOutputStreamIovs`: keeps the single-hostcall `blocking-write-and-flush` fast path for single-iov writes `<= 4096` bytes and uses `check-write` + `write` up to the full permit with a single trailing `blocking-flush` for larger or multi-iov writes.
- **Component Entrypoints & `cabi_realloc` (`lib/std/start.zig`)**:
  - Exports `wasi:cli/run@0.2.6#run` on `wasip2` and the synchronous core export `wasi:cli/run@0.3.0#run` on `wasip3`; both return the command result, while non-zero Preview 3 exit codes still use `proc_exit`.
  - Exports `cabi_realloc` backed by `std.heap.wasm_allocator` only when `builtin.output_mode == .Exe` or `(.Lib and .dynamic)` so static archives (`libcompiler_rt.a`) and `.o` objects do not emit duplicate symbols.
- **WASI 0.2.6 Canonical ABI Layer (`lib/std/os/wasi/p2.zig`, `lib/std/os/wasi.zig`)**:
  - Implements WASI 0.2.6 Canonical ABI externs and Preview 1-compatible wrappers for stdio streams, preopens, filesystem descriptors, CLI args/environ, clocks, random, exit, and `poll_oneoff` so non-libc `wasip2` binaries emit zero `wasi_snapshot_preview1` imports.
  - Returns `SPIPE` from `fd_pread`/`fd_pwrite` on stdio descriptors so `std.Io.File.Writer` switches to streaming mode.
  - Sets `descriptor-flags.mutate-directory` (`0x20`) when opening directories or requesting mutating `PATH_*` rights, with a read-only retry fallback; rejects `fd_renumber` on preopen descriptors (`.NOTSUP`).
- **WASI 0.3.0 Canonical ABI Layer (`lib/std/os/wasi/p3.zig`)**:
  - Implements WASI 0.3.0 Canonical ABI bindings for async tasks, `waitable-set`, `stream<u8>`, `future<result>`, clocks, random, CLI, and filesystem across `wasm32-wasip3` and `wasm64-wasip3` (`cm64`).
  - Adds dual-stack `__stack_pointer` context switching (`getStackPointer`/`setStackPointer`, 16-byte-aligned `ShadowStack` with `0xDEAD_BEEF_CAFE_BABE` canary and bounds checks, `ShadowStackPool`, and `TaskContext` with a `noinline` entry trampoline and nested `active_task` binding) for green-thread / fiber suspension across WASI 0.3 async tasks.
- **Filesystem `ino`/`dev` Mapping & Path Resolution (`lib/std/os/wasi/p2.zig`, `lib/std/os/wasi/p3.zig`, `lib/std/fs/path.zig`)**:
  - Maps `metadata-hash-value.upper` to `buf.dev` and `metadata-hash-value.lower` to `buf.ino` (and `d_ino` in `fd_readdir`) instead of `lower ^ upper`, avoiding `(dev, ino)` collisions under Wasmtime's `upper = lower ^ hash(st_dev)`.
  - Fixes `std.fs.path.relativeAppendPosix` when resolving `"."` or empty `cwd` (`""` on WASI) to resize/memmove before writing `"../"` prefixes without slicing out of bounds or clobbering `to_rest`.
  - Resolves leading-`/` paths against longest-prefix named WASI preopens (`resolvePathEntry`, `stripPreopenPrefix`) across all `path_*` functions in `lib/std/os/wasi/p2.zig` and `lib/std/os/wasi/p3.zig` so non-libc WASI binaries (`wazig`) can access `/lib/...` and `/cache/...` paths via `Io.Dir.cwd()`.
- **WASI Host Compiler & Build Runner Support**:
  - Resolves `"."` via `preopens.get(".")` in `src/main.zig` `wasi_cwd()`, allows `"/"` alongside `"."` in `std.zig.getResolvedCwd` on WASI when linked with libc, and falls back to the guest `/lib` preopen when `--zig-lib-dir` / `ZIG_LIB_DIR` are not explicitly set (`lib/std/zig/LibCDirs.zig`, `lib/std/Build/Configuration.zig`).
  - Guards `void` `Child.Term.signal` and `.stopped` payloads (`std.posix.SIG == void` on WASI) in `lib/std/Build/Serialize.zig`, `lib/compiler/Maker/Step/Run.zig`, and `lib/compiler/Maker.zig`.
  - Runs `zig translate-c` in-process via `@import("translate_c").translateInProcess` (`lib/compiler/translate-c/main.zig`, `src/main.zig`, `build.zig`) when `!std.process.can_spawn`, capturing serialized `ErrorBundle` diagnostics under `--zig-integration` without spawning a child process or calling `std.process.exit`.
  - Writes cache manifests atomically via temp file + rename in `Cache.Manifest.finalize` on WASI targets (`lib/std/Build/Cache.zig`) and flushes/closes whole-cache Wasm/WASI outputs in `tmp/<rand>/` before atomically publishing into `o/<digest>/` (`src/Compilation.zig`).
- **Freestanding & Multi-Threaded WebAssembly (`lib/std/posix.zig`, `lib/std/Io/Threaded.zig`, `lib/std/Thread.zig`, `lib/std/heap/BrkAllocator.zig`)**:
  - Stubs missing `posix.system` declarations (`IOV_MAX`, `Sigaction`, `STDIN_FILENO`, `cmsghdr`, `flock`, `getrandom`) and guards `Threaded.NullFile` when `posix.fd_t == void` so `std.Io.Threaded` compiles on `wasm32-freestanding`.
  - Guards `BrkAllocator` (`std.heap.wasm_allocator`) global state with `std.atomic.Mutex` when `!builtin.single_threaded`.
  - Hardens `WasiThreadImpl` (`callconv(.naked)` `wasi_thread_start`, downward-growing stack offset calculation, direct `allocator.vtable.free` on self-stack exit, `cancel`, `__tls_set_base`, default `wasm_allocator`).
  - Adds `std.Options.wasm_main_thread_no_wait` and a race-free main-thread futex spin loop in `std.Io.Threaded` for runtimes that trap `memory.atomic.wait32` on the main thread.

### Affected Files
- `build.zig`, `src/main.zig`, `src/Compilation.zig`, `lib/compiler/translate-c/main.zig`
- `lib/std/start.zig`, `lib/std/os/wasi.zig`, `lib/std/os/wasi/p2.zig`, `lib/std/os/wasi/p3.zig`, `lib/std/posix/wasi.zig`
- `lib/std/fs/path.zig`, `lib/std/zig.zig`, `lib/std/zig/LibCDirs.zig`, `lib/std/Build/Cache.zig`, `lib/std/Build/Configuration.zig`, `lib/std/Build/Serialize.zig`
- `lib/compiler/Maker.zig`, `lib/compiler/Maker/Step.zig`, `lib/compiler/Maker/Step/Run.zig`
- `lib/std/posix.zig`, `lib/std/Io/Threaded.zig`, `lib/std/Thread.zig`, `lib/std/heap.zig`, `lib/std/heap/BrkAllocator.zig`
- `test/wasip2_e2e.zig`, `test/wasip3_e2e.zig`, `lib/std/fs/test.zig`, `lib/std/posix/test.zig`

---

## 3. WebAssembly Codegen, 64-Bit (`wasm64`), Optimizer, and Component Linker

Extends the self-hosted WebAssembly code generator and linker with static archive creation, 64-bit (`memory64` / `cm64`) support, intrafunction MIR and post-link core optimizers, and a built-in Component Model encoder/adapter pipeline.

### Commits
- [`d677b562f3`](https://github.com/cataggar/zig/commit/d677b562f33cdb6c5a6dbd330db157142e262a47) — `wasm: undefined allowed limit only to == .strong`
- [`c36f7cb296`](https://github.com/cataggar/zig/commit/c36f7cb296c6921164989ef56311cbe88d16be38) — `wasm: fix switch on wide integers and ?error repr`
- [`431f39f6ed`](https://github.com/cataggar/zig/commit/431f39f6ed662b5c54157bdc0b02db1548b0eddc) — `wasm: implement static archive`
- [`cee35acdbb`](https://github.com/cataggar/zig/commit/cee35acdbb9ef627085325cb94e1b21817f01b08) — `wasm: fix bool confusion in memset`
- [`96edf41e88`](https://github.com/cataggar/zig/commit/96edf41e88e42216a4669f02a981e2b4f4a2566b) — `wasm: vendor wabt component library for wasm32-wasip2` ([#18](https://github.com/cataggar/zig/issues/18), [#67](https://github.com/cataggar/zig/pull/67))
- [`318425a3ff`](https://github.com/cataggar/zig/commit/318425a3fff84f9cfba65f821a1fc30151a434ec) — `wasm: wire post-link Component Model pass for wasm32-wasip2` ([#73](https://github.com/cataggar/zig/pull/73))
- [`a61bf2a543`](https://github.com/cataggar/zig/commit/a61bf2a543939f545d3e283205dd3ac0c9a9b2c4) — `wasip2: add wasmtime E2E test suite, CI hardening, and custom WIT reactor fixes` ([#75](https://github.com/cataggar/zig/pull/75))
- [`2673277472`](https://github.com/cataggar/zig/commit/2673277472fe03b7a55edfa731b74faaa7d439f4) — `Adding wasm32-wasip3 component model` ([#91](https://github.com/cataggar/zig/pull/91))
- [`866cfb988d`](https://github.com/cataggar/zig/commit/866cfb988d70fea6c1192fecc49e72eee54ae379) — `wasm32-wasip3: self-host full Zig compiler as WASI 0.3 component` ([#98](https://github.com/cataggar/zig/pull/98))
- [`a5633fae06`](https://github.com/cataggar/zig/commit/a5633fae066b597595268b4975b68a74d9a0f330) — `wasm: add MIR peephole optimizer and wabt post-link core optimizer` ([#108](https://github.com/cataggar/zig/pull/108))
- [`28de97fbd8`](https://github.com/cataggar/zig/commit/28de97fbd890857261e9c5557d5202f6eed98fb3) — `wasm: support wasm64-wasip3 (64-bit Component Model cm64 and WASI 0.3.0)` ([#116](https://github.com/cataggar/zig/pull/116))
- [`20f22e1f0a`](https://github.com/cataggar/zig/commit/20f22e1f0a57f05ac226d60e562ead9ad46ba3ee) — `wasi: support wasm64-wasip3 C/C++, static LLVM, and wazig/wazigl releases` ([#117](https://github.com/cataggar/zig/pull/117))
- [`113621a0c9`](https://github.com/cataggar/zig/commit/113621a0c92a981741a3bc5ac1a28eb95a210354) — `Enable wasm64-wasip3 static LLVM linking for wazigl release` ([#118](https://github.com/cataggar/zig/pull/118))
- [`cf63fe3cd2`](https://github.com/cataggar/zig/commit/cf63fe3cd251f56ed0583f1b3e0d9002aecc0a0c) — `stage2_wasm: support multithreaded WASI (TLS, naked callconv, inline asm)` ([#129](https://github.com/cataggar/zig/issues/129), [#135](https://github.com/cataggar/zig/pull/135))
- [`6098d8fb45`](https://github.com/cataggar/zig/commit/6098d8fb458b47c9d348f1012194aae12e90e436) — `wasm: omit unreferenced ZCU functions in Flush and rewrite name section in Optimizer` ([#114](https://github.com/cataggar/zig/issues/114), [#137](https://github.com/cataggar/zig/pull/137))
- [`5cd7a492ff`](https://github.com/cataggar/zig/commit/5cd7a492ff6afebdd66830a8d8b26f710688babf) — `wasm: fold constant address offsets into load/store MemArg.offset` ([#109](https://github.com/cataggar/zig/issues/109), [#138](https://github.com/cataggar/zig/pull/138))
- [`3409952fa8`](https://github.com/cataggar/zig/commit/3409952fa85ecec38d563ef5ee2e6fbd649017eb) — `wasm: elide stack pointer global.set in leaf functions with stack frames` ([#112](https://github.com/cataggar/zig/issues/112), [#139](https://github.com/cataggar/zig/pull/139))
- [`60a4c99d9e`](https://github.com/cataggar/zig/commit/60a4c99d9efe37fc1411bc70a0219ebe5769f76e) — `wasm: recompute mir_uavs after Mir.Optimize to prune dead constants` ([#110](https://github.com/cataggar/zig/issues/110), [#140](https://github.com/cataggar/zig/pull/140))
- [`a99c449c97`](https://github.com/cataggar/zig/commit/a99c449c97272b13d1a719353028334035e4b5f8) — `wasm: compact sparse mir_locals and RLE-encode local declarations` ([#111](https://github.com/cataggar/zig/issues/111), [#141](https://github.com/cataggar/zig/pull/141))
- [`5d003935f2`](https://github.com/cataggar/zig/commit/5d003935f218f6cc12a88e565d6e73cb4c4b4737) — `wasm: add algebraic identity and strength-reduction peepholes to MIR and core optimizers` ([#113](https://github.com/cataggar/zig/issues/113), [#142](https://github.com/cataggar/zig/pull/142))
- [`e00abf8d94`](https://github.com/cataggar/zig/commit/e00abf8d94a2f592de40eab0abbdaadd1ad6a3b5) — `wasm: support --import-table and inline trivial callees for Zigar` ([#145](https://github.com/cataggar/zig/pull/145))
- [`b485eb0d2e`](https://github.com/cataggar/zig/commit/b485eb0d2ed91364fe86bacc16cadd65c16bec03) — `wasm: support global_assembly .globaltype, synthetic --export, and zcu_funcs growth` ([#148](https://github.com/cataggar/zig/pull/148))
- [`26ad4fa011`](https://github.com/cataggar/zig/commit/26ad4fa0116f1e85a9aae68e517f50884c87a9d6) — `wasm: do not fold untyped post-link add into MemArg.offset in Optimizer` ([#151](https://github.com/cataggar/zig/pull/151))
- [`9e85da1fe3`](https://github.com/cataggar/zig/commit/9e85da1fe375075faf7eeb46d9e5f2bc9c3c922a) — `wasm: lower f32/f64 @min/@max and 128-bit integer shifts/muls inline` ([#153](https://github.com/cataggar/zig/issues/153), [#158](https://github.com/cataggar/zig/pull/158))
- [`c2ae621859`](https://github.com/cataggar/zig/commit/c2ae621859d2347a7dff27a5334de10ab6c0b469) — `wasm: implement Scalar Replacement of Aggregates (SROA) to Wasm locals` ([#154](https://github.com/cataggar/zig/issues/154), [#159](https://github.com/cataggar/zig/pull/159))
- [`19af0fb110`](https://github.com/cataggar/zig/commit/19af0fb11039a22ab02d23bd7e4623f611dcce87) — `wasm: extend Optimizer.zig leaf inlining and local peephole passes` ([#155](https://github.com/cataggar/zig/issues/155), [#163](https://github.com/cataggar/zig/pull/163))
- [`cd54e67ea6`](https://github.com/cataggar/zig/commit/cd54e67ea6f0de207e9510b05967e635aae1853b) — `wasm: fix @Vector constant layout and implement v128 SIMD arithmetic` ([#156](https://github.com/cataggar/zig/issues/156), [#164](https://github.com/cataggar/zig/pull/164))
- [`0937dcb70c`](https://github.com/cataggar/zig/commit/0937dcb70ce2e1f22b91a6d135170e45904e07ce) — `wasm (wasip3 / std.Io): dual-stack __stack_pointer context switching & WasmFX continuations` ([#162](https://github.com/cataggar/zig/issues/162), [#165](https://github.com/cataggar/zig/pull/165))
- [`326ae69b00`](https://github.com/cataggar/zig/commit/326ae69b003ea6560ced0ec0806547d475eb2cba) — `wasm: fix --export=__stack_pointer dropped when objects import __stack_pointer` ([#161](https://github.com/cataggar/zig/issues/161), [#166](https://github.com/cataggar/zig/pull/166))
- [`25bcd82e14`](https://github.com/cataggar/zig/commit/25bcd82e14b51af5f9fe0f533530174b77f1fd0a) — `wasm: export __stack_pointer by default for -rdynamic, reactor, and WASI P3 builds` ([#160](https://github.com/cataggar/zig/issues/160), [#167](https://github.com/cataggar/zig/pull/167))
- [`d4559da5b4`](https://github.com/cataggar/zig/commit/d4559da5b412b597bfa4e921abdddbb2f095d9a9) — `wasm: Optimizer.zig .small single-caller/1-local and .fast 1-cold-call inlining` ([#169](https://github.com/cataggar/zig/issues/169), [#172](https://github.com/cataggar/zig/pull/172))
- [`b8f1719f90`](https://github.com/cataggar/zig/commit/b8f1719f906c27070da6d86c05be38adfeb05574) — `wasm: SIMD @reduce and fused cmp_vector + @reduce(.And/.Or) lowering` ([#168](https://github.com/cataggar/zig/issues/168), [#173](https://github.com/cataggar/zig/pull/173))
- [`35faca1170`](https://github.com/cataggar/zig/commit/35faca1170abd7bcc23d6a6ed152de1b9e43beb7) — `wasm: return small 1-scalar and 2-scalar aggregates by value in .auto CC` ([#170](https://github.com/cataggar/zig/issues/170), [#174](https://github.com/cataggar/zig/pull/174))
- [`b23f3693b9`](https://github.com/cataggar/zig/commit/b23f3693b95726384c1ef32b84e0e8e220f8655b) — `wasi / wasm: atomic cache manifest & archive writes and bounds-checked Archive/Object parsing` ([#171](https://github.com/cataggar/zig/issues/171), [#175](https://github.com/cataggar/zig/pull/175))
- [`5dffe14ecd`](https://github.com/cataggar/zig/commit/5dffe14ecd5e9fb7ea9c6d7acd9501884ba0ed1e) — `std.mem.swap: avoid runtime byte-by-byte loop for small types` ([#179](https://github.com/cataggar/zig/issues/179), [#185](https://github.com/cataggar/zig/pull/185))
- [`f91b522017`](https://github.com/cataggar/zig/commit/f91b522017c6e184e82a96a9e99d953e6583f501) — `wasm: Optimizer.zig leaf/caller stack-copy DCE, 0xfc deltas, 2-result & post-early-return inlining, .small 12-op cap` ([#180](https://github.com/cataggar/zig/issues/180), [#183](https://github.com/cataggar/zig/issues/183), [#186](https://github.com/cataggar/zig/pull/186))
- [`a8663a7fbb`](https://github.com/cataggar/zig/commit/a8663a7fbb6afc9fdf19789a38de8c7d26146de8) — `wasm: elide unread SROA field loads, bitcast byte-array copies, and readonly alloc copies` ([#181](https://github.com/cataggar/zig/issues/181), [#187](https://github.com/cataggar/zig/pull/187))
- [`1820f5885e`](https://github.com/cataggar/zig/commit/1820f5885eb2c180207593c218249a5775f74417) — `wasm: extend .auto scalar returns to error_union/optional/slice and pass <=4-scalar params by value` ([#182](https://github.com/cataggar/zig/issues/182), [#188](https://github.com/cataggar/zig/pull/188))
- [`ea369c6b20`](https://github.com/cataggar/zig/commit/ea369c6b20d425766022b0f10a68d5653ea69339) — `wasm: Optimizer.zig track depth-0 stack deltas for 0xfd SIMD instructions` ([#189](https://github.com/cataggar/zig/issues/189), [#193](https://github.com/cataggar/zig/pull/193))
- [`4224f03f55`](https://github.com/cataggar/zig/commit/4224f03f55076ab78d65e224a8024c4b377c8eed) — `wasm: support vector_index lane accesses in SROA and readonly alloc alias` ([#190](https://github.com/cataggar/zig/issues/190), [#194](https://github.com/cataggar/zig/pull/194))
- [`a85ac40bc3`](https://github.com/cataggar/zig/commit/a85ac40bc30f7f323b3431d1d4d15e6e4bbecc98) — `wasm: Optimizer.zig post-inlining shadow-stack slot scalarization (SROA)` ([#191](https://github.com/cataggar/zig/issues/191), [#195](https://github.com/cataggar/zig/pull/195))
- [`b727795437`](https://github.com/cataggar/zig/commit/b7277954372cfaf0a85892b05589c6b85a6593c3) — `wasm: avoid SROA over-promotion of large copy-modify-pass aggregates` ([#192](https://github.com/cataggar/zig/issues/192), [#196](https://github.com/cataggar/zig/pull/196))
- [`3a7906cecc`](https://github.com/cataggar/zig/commit/3a7906cecca674a8c172b61338a07fac39ef9098) — `wasm(Optimize): loop/block local preservation & LICM, intra-block memory forwarding/DSE, and strength reductions` ([#197](https://github.com/cataggar/zig/issues/197), [#198](https://github.com/cataggar/zig/issues/198), [#199](https://github.com/cataggar/zig/issues/199), [#209](https://github.com/cataggar/zig/pull/209))
- [`ab9f3a705d`](https://github.com/cataggar/zig/commit/ab9f3a705d9a284d87e46e8b6ea7bdc95efdfede) — `wasm(Optimizer): add LICM, store/load forwarding & DSE, strength reduction, and 2-pass inlining` ([#197](https://github.com/cataggar/zig/issues/197), [#198](https://github.com/cataggar/zig/issues/198), [#199](https://github.com/cataggar/zig/issues/199), [#206](https://github.com/cataggar/zig/issues/206), [#214](https://github.com/cataggar/zig/pull/214))
- [`e40a592d8b`](https://github.com/cataggar/zig/commit/e40a592d8bcf57e5cb8fc3fc7ca038fb4810ca11) — `wasm: unroll small fixed-size memcpy, lower SIMD @min/@max via pmin/pmax, u128 SROA, Wyhash fast path, and subblock load elision` ([#204](https://github.com/cataggar/zig/issues/204), [#205](https://github.com/cataggar/zig/issues/205), [#206](https://github.com/cataggar/zig/issues/206), [#207](https://github.com/cataggar/zig/issues/207), [#212](https://github.com/cataggar/zig/pull/212))
- [`80a3942e81`](https://github.com/cataggar/zig/commit/80a3942e81a86bfb4586fbe9339244d19a43ec4e) — `wasm: elide unchecked undef stores/memset, unreachable branches, and single-exit blocks; inline activeTag` ([#213](https://github.com/cataggar/zig/issues/213), [#215](https://github.com/cataggar/zig/issues/215), [#216](https://github.com/cataggar/zig/issues/216), [#217](https://github.com/cataggar/zig/issues/217), [#220](https://github.com/cataggar/zig/pull/220))
- [`8487cbe09c`](https://github.com/cataggar/zig/commit/8487cbe09c648a2546a08f294d7d85c4fd2eba54) — `wasm: inline all-zero >16B constant stores and forward slice coercions in SROA` ([#218](https://github.com/cataggar/zig/issues/218), [#222](https://github.com/cataggar/zig/pull/222))
- [`21aeb5fcc5`](https://github.com/cataggar/zig/commit/21aeb5fcc5fa296263a2cb438f68a77612ef632a) — `wasm: close ReleaseFast (+simd128) runtime gap via multivalue ABI, copy elision, and Optimizer passes` ([#223](https://github.com/cataggar/zig/issues/223), [#224](https://github.com/cataggar/zig/pull/224))
- [`f3387fa83f`](https://github.com/cataggar/zig/commit/f3387fa83f772084309431dfbb3ba11d7456bcf1) — `wasm(Optimizer): cache moduleUsesSimd per module in coalesceConstantStores` ([#226](https://github.com/cataggar/zig/issues/226), [#227](https://github.com/cataggar/zig/pull/227))
- [`47d3fec2c1`](https://github.com/cataggar/zig/commit/47d3fec2c1e7f313364c5643a460ac3833166f7b) — `wasm: implement multivalue ABI, tail calls, f16 promotion, wide arithmetic, SIMD, and shift/rotate opts (#229-#235)` ([#229](https://github.com/cataggar/zig/issues/229), [#230](https://github.com/cataggar/zig/issues/230), [#231](https://github.com/cataggar/zig/issues/231), [#232](https://github.com/cataggar/zig/issues/232), [#233](https://github.com/cataggar/zig/issues/233), [#234](https://github.com/cataggar/zig/issues/234), [#235](https://github.com/cataggar/zig/issues/235), [#237](https://github.com/cataggar/zig/pull/237))
- [`bf33c961d0`](https://github.com/cataggar/zig/commit/bf33c961d0ec73e94b7e3ece343e75a6a70e80ee) — `wasm: inline @byteSwap, SIMD cmp->select bitselect, reused-local DSE, and multivalue inlining` ([#238](https://github.com/cataggar/zig/pull/238))

### Key Changes
- **Core Wasm Codegen & Linker Fixes (`src/codegen/wasm/`, `src/link/Wasm.zig`, `src/link/Wasm/`)**:
  - Implements static archive (`.a`) creation and extraction in `src/link/Wasm/Archive.zig` and `src/link/Wasm/Flush.zig`, and bounds-checks `Archive.parse`, `Archive.parseObject`, `Archive.Builder.collectSymbols`, and `Object.parse` with 32-bit overflow-safe arithmetic so empty or truncated archives/objects return `error.BadArchiveMagic` / `error.BadObjectMagic` instead of panicking.
  - Fixes `switch` lowering on wide integers, optional error (`?error`) representation, and `bool` operand lowering in `memset` (`src/codegen/wasm/CodeGen.zig`).
  - Restricts undefined-symbol allowance to `.strong` symbols, maps `extern "c"` symbols to the `.none` import module so weak ZCU definitions do not clobber strong C symbols, fixes weak indirect function table entries, and preserves the `target_features` custom section on stripped relocatable objects.
  - Guards `SymbolFlags.isIncluded` with `!flags.undefined` for `-rdynamic`, skips `module_name` mismatch errors on already-resolved symbols in `Object.zig`, preserves shared unresolved WASI imports across ZCU and archive objects in `Flush.zig`, and gives strong ZCU exports precedence over weak archive symbols.
  - Supports multithreaded WebAssembly (`+atomics+bulk_memory`) in the self-hosted Wasm backend and linker: `threadlocal` variables (`__tls_base`, `__tls_size`, `__tls_align`, `R_WASM_MEMORY_ADDR_TLS_SLEB`), `.naked` calling convention, inline Wasm assembly (`local.get`/`global.set`), passive data segments (`datacount` section, atomic `__wasm_init_memory`, and `__wasm_init_tls` via `memory.init`), and shared imported memory export handling.
  - Folds constant address offsets from `ptr_add`, `struct_field_ptr*`, and integer `add` chains directly into Wasm load/store `MemArg.offset` (`src/codegen/wasm/CodeGen.zig`), and run-length encodes local declarations in `src/codegen/wasm/Emit.zig`.
  - Performs a pre-emission reachability walk in `src/link/Wasm/Flush.zig` (`markZcuNavReachable`, `markZcuUavReachable`) to omit unreferenced ZCU functions before emitting code sections, implements `--import-table` (`options.import_table`) to emit `env.__indirect_function_table` in the `Import` section with `limits.min = entries + 1` and active `Element` initialization while omitting a local `Table` definition, and emits exported function symbol names in the `name` custom section.
  - Parses top-level `.globaltype <name>, <valtype>[, immutable]` directives from `Zcu.global_assembly` into `Wasm.asm_globals` so module-local WebAssembly globals accessed via inline `global.get`/`global.set` are emitted in the `Global` section, resolves explicit `--export=<name>` flags for synthetic linker globals (`__stack_pointer`, `__heap_base`, `__heap_end`, `__tls_base`, `__tls_size`, `__tls_align`, and `asm_globals`, including when input relocatable objects or archives also import `env.<global>`) and synthetic functions (`__wasm_call_ctors`, `__wasm_init_memory`, `__wasm_init_tls`), exports `__stack_pointer` by default (`shouldExportStackPointerForConfig`) for `-rdynamic`, `-mexec-model=reactor`, dynamic WASI libraries, and `wasip3` builds, and indexes `wasm.zcu_funcs` by integer during the intrinsic/tag-name scan in `Flush.finish` so `.call_tag_index` map growth cannot invalidate `keys()`/`values()` slices.
  - Adds the `stack_switching` WebAssembly CPU feature (depending on `exception_handling` and `reference_types`) along with `cont_type` (`0x5d`), `contref` (`0x68`), `nullcontref` (`0x75`), and WasmFX continuation opcodes (`cont.new`, `cont.bind`, `suspend`, `resume`, `resume_throw`, `resume_throw_ref`, `switch` in `0xe0..0xe6`) across `std.wasm`, self-hosted Wasm codegen/inline assembly, and the Wasm component binary reader/writer.
  - Lowers `f32`/`f64` `@min`/`@max` (`floatMin`/`floatMax` with NaN propagation, known-non-NaN `select` fast paths, and `f32x4.pmin`/`f32x4.pmax` / `f64x2.pmin`/`f64x2.pmax` 1-instruction SIMD lowering when an operand is known non-NaN or in `.optimized` float mode) and `65..128`-bit integer shifts (`intShl`/`intShr`) and multiplies (`intMul128` with `isInt128HighZero` specialization and `lllocal` 2x`i64` result storage) inline instead of emitting `compiler_rt` calls.
  - Unrolls fixed-size `memcpy`/`store`/`load` copies (`<= 128` bytes with `+simd128` using `v128.load`/`v128.store` + `i64`/`i32`/`i16`/`i8` tail ops, and `<= 32` bytes without SIMD using `i64.load`/`i64.store` tail ops) with overlap-safe all-loads-before-stores semantics outside `ReleaseSmall`, avoiding out-of-line `memory.copy` libcalls in Wasmtime/Cranelift.
  - Implements Scalar Replacement of Aggregates (SROA) (`SroaAnalysis` in `src/codegen/wasm/CodeGen.zig`, including `65..128`-bit integers as `2 x i64` leaves, `@Vector` lane accesses, and constant `store`/`aggregate_init` preservation), promoting non-escaping aggregate stack slots, aggregate parameters, and by-ref temporaries of up to 16 scalar leaf fields directly to Wasm locals, reusing or extending owned rvalue stack slots in place in `airUnionInit` and `airWrapOptional` (`isOwnedRvalueStackSlot`), eliding unread field loads, optional/union payload copies, rvalue method-call allocs, and read-only `const` aggregate copies (including across `if`/`switch`/`try`/`.block` continuations via `ReadOnlyAllocAliasAnalysis` and `scanBlockForLoadElisions`), and avoiding over-promotion of large copy-modify-pass aggregates ([#223](https://github.com/cataggar/zig/issues/223), [#224](https://github.com/cataggar/zig/pull/224)).
  - Returns small 1- to 4-scalar aggregates (`AutoReturn`, `max_auto_return_scalars = 4`, including `error_union`, `optional`, slices, and 3/4-field structs) by value and passes `<= 4`-scalar aggregates by value in `.auto` calling convention instead of linear-memory `sret`/byref while keeping the `.wasm_mvp` C ABI unchanged ([#182](https://github.com/cataggar/zig/issues/182), [#188](https://github.com/cataggar/zig/pull/188), [#223](https://github.com/cataggar/zig/issues/223), [#224](https://github.com/cataggar/zig/pull/224)).
  - Splits `std.hash.Wyhash.update` into an inlineable `<= 48`-byte fast path and `noinline fn updateCold` (`lib/std/hash/wyhash.zig`), marks `std.meta.activeTag` `inline` (`lib/std/meta.zig`) so callers avoid shadow-stack aggregate copies and read the active union tag directly ([#215](https://github.com/cataggar/zig/issues/215)), and avoids runtime byte-by-byte loops in `std.mem.swap` for small types (`lib/std/mem.zig`).
  - Elides `0xaa` undefined payload memset in `airWrapErrUnionErr` when `!wantSafety()` (`ReleaseFast`/`ReleaseSmall`) and in `airStore`/`airMemset` when the per-instruction AIR `safety` flag is false (`store`/`memset` vs `store_safe`/`memset_safe`), while avoiding materializing `.rodata` `0xaa` anonymous constants before `memset(.u8, ..., 0xaa)` when `safety` is enabled ([#213](https://github.com/cataggar/zig/issues/213)), elides trivially-`unreachable` branches in `airCondBr`, `lowerTry` (`catch unreachable`), and `airSwitchBr` when `!wantSafety()` ([#216](https://github.com/cataggar/zig/issues/216)), elides Wasm `block`/`br 0`/`end` wrappers for single-exit AIR `block`s (`canElideBlockWrapper`) so straight-line codegen remains uninterrupted for `Optimize.zig` and `Optimizer.zig` ([#217](https://github.com/cataggar/zig/issues/217)), and lowers all-zero `>16B` constant aggregate stores and constant null-optional / scalar-union UAV stores via immediate `v128.const 0` / `i64.const 0` / scalar stores (or `memory.fill` with `0` when `+bulk_memory_opt` is enabled) without `.rodata` UAV loads while forwarding slice coercions (`.ptr_cast` on `[]T` -> `[]const T`) and non-wrapping byref `.bit_cast`s across `SroaAnalysis`, `ExtractChecker`, and `ReadOnlyAllocAliasAnalysis` ([#218](https://github.com/cataggar/zig/issues/218), [#220](https://github.com/cataggar/zig/pull/220), [#222](https://github.com/cataggar/zig/pull/222), [#223](https://github.com/cataggar/zig/issues/223), [#224](https://github.com/cataggar/zig/pull/224)).
  - Fixes `@Vector` constant layout (`determineSimdStoreStrategy` / `abi.classifyType` alignment for 128-bit 8/16/32/64-bit lane vectors, lane-by-lane `.vector_type` constant serialization, and non-byref `.vector` extraction in `extractComptimeLeafWValue`), encodes all `std.wasm.SimdOpcode` instructions in `Emit.zig`/`Optimize.zig`, and lowers 128-bit vector arithmetic, bitwise (`v128.andnot`), comparison, direct `cmp_vector` -> `@select` `v128.bitselect`, `@mulAdd` / `@popCount` (including `+relaxed_simd` fused multiply-add), `@reduce` (pairwise `i8x16_shuffle`), and fused `cmp_vector` + `@reduce(.And/.Or)` (`v128.any_true` / `iNxM.all_true`) operations to native `v128` SIMD instructions ([#233](https://github.com/cataggar/zig/issues/233), [#237](https://github.com/cataggar/zig/pull/237), [#238](https://github.com/cataggar/zig/pull/238)).
  - Adds the `.wasm_multivalue` calling convention aligned with Clang ABI classification (`src/codegen/wasm/abi.zig`, `lib/std/lang.zig`, `lib/std/Target.zig`, `src/codegen/llvm.zig`), implements `return_call` and `return_call_indirect` tail-call lowering when `+tail_call` is enabled, soft-promotes `f16` arithmetic, comparisons, and `@mulAdd` to native `f32`, lowers `128`-bit `add`/`sub`/`mul` and `<= 64`-bit `mulWithOverflow` via `+wide_arithmetic` (`i64.add128`/`sub128`/`mul_wide_*`) and inline carryless sequences, supports `.optimized` float mode simplifications, and lowers `<= 128`-bit `@byteSwap` inline via `i32.rotl` and byte-mask shifts instead of `__bswapsi2`/`__bswapdi2` calls ([#229](https://github.com/cataggar/zig/issues/229), [#230](https://github.com/cataggar/zig/issues/230), [#231](https://github.com/cataggar/zig/issues/231), [#232](https://github.com/cataggar/zig/issues/232), [#233](https://github.com/cataggar/zig/issues/233), [#235](https://github.com/cataggar/zig/issues/235), [#237](https://github.com/cataggar/zig/pull/237), [#238](https://github.com/cataggar/zig/pull/238)).
- **64-Bit WebAssembly (`wasm64` / `memory64`) (`src/codegen/wasm/`, `src/link/Wasm/`)**:
  - Adds `is_64: bool` (`0x04`) to `std.wasm.Limits.Flags` and `Wasm.MemoryImport`; emits 64-bit memory limits, `i64.const` active data segment offsets, and 64-bit `memory.fill`/`memory.init` operands in `__wasm_init_memory`.
  - Fixes 64-bit fixed-width LEB128 relocations (`reloc_sleb64_table_index`, `reloc_leb64_addr`, `reloc_sleb64_addr`) in `src/link/Wasm/Flush.zig` to write 10-byte `var_i64` sequences instead of 11-byte sequences.
  - Emits `i64` stack pointer arithmetic in `src/codegen/wasm/Emit.zig` and updates pointer, slice, memory intrinsic, `call_indirect`, `@errorName`, and `@tagName` lowering in `src/codegen/wasm/CodeGen.zig` for 64-bit pointers.
- **Wasm MIR Peephole Optimizer (`src/codegen/wasm/Optimize.zig`) & Post-Link Optimizer (`src/link/Wasm/component/Optimizer.zig`)**:
  - Intrafunction multi-round pass over Wasm `Mir` before `Wasm.updateFunc`: coalesces `local.set` + `local.get` into `local.tee`, removes dead `local.tee` stores, preserves unmodified `known_locals` across structured `.block`/`.loop`/`.br_if`/`.end` scopes (`ScopeFrame`) and hoists loop-invariant `local.set` trees (`hoistLoopInvariantLocalSets`), performs intra-block store-to-load/load-to-load forwarding, narrow bit-slice extraction, `(base_local, offset, size)` non-overlap disambiguation, and overwrite dead-store elimination (`optimizeMemoryAccesses`), folds `i32`/`i64` and `f16`-promoted `f32` constants/comparisons/conversions/`select` with `f16` promotion CSE, folds non-negative constant pointer offsets into `MemArg.offset`, applies algebraic identity and strength-reduction peepholes ($2^k \pm 1$ multiply, exact 64-bit magic-multiplier `i32` division/remainder, `possibleOnesI32`/`possibleOnesI64` redundant mask stripping, redundant shift/rotate bitmask elision and `i32`/`i64.rotl`/`rotr` synthesis, `wrap(extend)` and `extend*_s(load*_u)` fusion, `eqz(xor)`/`br_if(xor)`/`select` inversion, associative constant reassociation, and duplicate pure expression `local.tee` reuse), optimizes `return_call`/`return_call_indirect` tail transfers, simplifies constant branches and trivial blocks, removes unreachable instructions after unconditional transfers, rebuilds `mir_indirect_function_set` and `mir_uavs` (pruning dead anonymous constants), elides stack-pointer prologues/epilogues in frameless functions and leaf functions with stack frames (addressing frame slots directly via `$sp + offset`), and compacts sparse `mir_locals` ([#230](https://github.com/cataggar/zig/issues/230), [#231](https://github.com/cataggar/zig/issues/231), [#234](https://github.com/cataggar/zig/issues/234), [#237](https://github.com/cataggar/zig/pull/237)).
  - Post-link core-module optimizer in `Flush.finish` on non-relocatable builds: parses `local.get`/`local.set`/`local.tee` as structured AST instructions, runs a 2-pass bottom-up `inlineTrivialFunctions` -> `foldDerivedPtrOffsets` -> `scalarizeShadowStackSlots` (including partial-frame per-slot SROA for non-escaping frames) -> `simplifyLocals` (including conservative intra-block backward dead-overwrite elimination for reused locals and pure-expression popping) pipeline, `hoistLoopInvariantCode` (structured Wasm LICM for invariant multi-op expressions, proven non-aliasing loads, and single-assignment `local.set`s), `forwardAndEliminateMemoryOps` (cross-block store-to-load/load-to-load forwarding, narrow load extraction, in-place self-offset pointer folding via `foldSelfOffsetStores`, contiguous constant store coalescing up to `v128.store` via `coalesceConstantStores` with per-module `moduleUsesSimd` caching, overwrite DSE, and dead shadow-stack epilogue DSE), `compactLocals` (pruning `name` section local subsections), `simplifyControlFlow` (`std.debug.assert` normalization), and `eliminateLeafStackCopy` (eliding read-only shadow-stack, caller `memory.copy`, and dead unrolled `v128`/`i64`/`i32` stack-frame copies via `matchStackFrameCopyAt` and `tryForwardDeadStackCopyInSlice`), performs mode-aware (`ReleaseSmall` vs `ReleaseFast`) multi-round inlining of trivial and parameterized leaf functions (including `return_call` / `return_call_indirect` tail-call handling, `0xfc`/`0xfd` stack-delta tracking, up to 8 results, 16 parameters, and 32 locals in `.fast` mode, post-early-return callees, `.small` single-caller leaf functions `<= 45` ops, 1-local accessors `<= 12` ops, and 1-call capacity wrappers, and `.fast` 1- and 2-call wrapper functions and 96-op single-caller callees), prunes unreferenced `(func unreachable)` stubs and dead functions with full index remapping (including rewriting `name` custom section function and local subsections), applies core bytecode algebraic/strength-reduction peepholes ($2^k \pm 1$ `mul`, 64-bit magic `div`/`rem`, `possibleOnes` mask stripping, shift/rotate mask elision and `i32`/`i64.rotl`/`rotr` synthesis, conversion/comparison/select fusions) while preserving post-link `i32.add`/`i64.add` wrapping semantics, and preserves custom sections and SIMD (`0xfd`) / atomic (`0xfe`) / WasmFX continuation instructions ([#223](https://github.com/cataggar/zig/issues/223), [#224](https://github.com/cataggar/zig/pull/224), [#226](https://github.com/cataggar/zig/issues/226), [#227](https://github.com/cataggar/zig/pull/227), [#230](https://github.com/cataggar/zig/issues/230), [#234](https://github.com/cataggar/zig/issues/234), [#237](https://github.com/cataggar/zig/pull/237), [#238](https://github.com/cataggar/zig/pull/238)).
- **WASI Component Model Pipeline (`src/link/Wasm/component/`, `src/link/Wasm/Flush.zig`, `src/link/Lld.zig`)**:
  - In-memory WIT lexer/parser/resolver and metadata encoder with embedded canonical WASI 0.2.6, 0.2.12, and 0.3.0 WIT definitions (`src/link/Wasm/component/wit/`).
  - Synthesizes zero-adapter WASI 0.2.6 and 0.3.0 components with `world_gc` import pruning, supports custom WIT worlds (`-fwit-path`, `-fwit-world`), and automatically splices `wasi_snapshot_preview1` command/reactor adapters when Preview 1 imports are present or `-fwasi-adapter` is specified.
  - Supports 64-bit Component Model (`cm64`) ABI lowering (`lowerCoreSigForArch` with `is_memory64`, flattening `(ptr, len)`, spilled parameter pointers, `retptr`, and WASI 0.3 async/stream/future/waitable/error-context canonical builtins to `i64`).
  - Wraps both self-hosted Wasm linker output (`src/link/Wasm/Flush.zig`) and `wasm-ld` output (`src/link/Lld.zig`) into valid WASI components.

### Affected Files
- `lib/std/Target.zig`, `lib/std/Target/wasm.zig`, `lib/std/lang.zig`, `lib/std/wasm.zig`
- `src/codegen/wasm/CodeGen.zig`, `src/codegen/wasm/Emit.zig`, `src/codegen/wasm/Mir.zig`, `src/codegen/wasm/Optimize.zig`, `src/codegen/wasm/abi.zig`, `src/codegen/wasm/assembly.zig`, `src/target.zig`
- `src/link/Wasm.zig`, `src/link/Wasm/Archive.zig`, `src/link/Wasm/Flush.zig`, `src/link/Wasm/Object.zig`
- `src/link/Wasm/component/**`
- `src/link/Lld.zig`
- `test/behavior/bit_shifting.zig`, `test/behavior/call.zig`, `test/behavior/math.zig`, `test/behavior/maximum_minimum.zig`, `test/behavior/optional.zig`, `test/behavior/switch.zig`, `test/behavior/vector.zig`, `test/behavior/wasm.zig`

---

## 4. C Standard Library in Zig (`lib/c` / `libzigc`)

Migrates C standard library translation units from bundled musl C and `wasi-libc` C into native Zig under `lib/c/`, enabling `-lc` on WASI targets to build 100% from Zig without Clang or LLVM.

### Commits
- [`e72abbbe67`](https://github.com/cataggar/zig/commit/e72abbbe67cec22b859b235a62ea4f8dbea29cda) — `lib/c: port libc17-704 libzigc onto 0.17.0` ([#69](https://github.com/cataggar/zig/pull/69))
- [`c3528f430c`](https://github.com/cataggar/zig/commit/c3528f430ca0b3f77e5ae8a9e61adfc78096a679) — `lib/c: wire unistd, ldso, mman, conf, issetugid, time32, and complex parity` ([#72](https://github.com/cataggar/zig/pull/72))
- [`e238f784d6`](https://github.com/cataggar/zig/commit/e238f784d604ab8fcef849a41c0a99edb8292ff3) — `libc: migrate variadic stdio and syscall wrappers to Zig` ([#74](https://github.com/cataggar/zig/pull/74))
- [`667417996e`](https://github.com/cataggar/zig/commit/667417996e9a297e0ae363457656671cbf10e7a5) — `libzigc: migrate remaining math, regex, and locale units from musl` ([#77](https://github.com/cataggar/zig/pull/77))
- [`8b547cb570`](https://github.com/cataggar/zig/commit/8b547cb57089d472e7f49a3bd1480da95234059a) — `libzigc: migrate iconv.c and strfmon.c to lib/c/locale.zig` ([#78](https://github.com/cataggar/zig/pull/78))
- [`333accf5cd`](https://github.com/cataggar/zig/commit/333accf5cdce313efddcdad14d512125e5c8b063) — `lib/c: fix 0.17.0-libc validation issues across musl and wasi` ([#79](https://github.com/cataggar/zig/pull/79))
- [`caed8ffeb2`](https://github.com/cataggar/zig/commit/caed8ffeb263ca1226ef9448fc189651b0c34df6) — `wasi-libc: migrate all remaining 337 C sources and CRT to libzigc` ([#88](https://github.com/cataggar/zig/issues/88), [#89](https://github.com/cataggar/zig/pull/89))
- [`7a50004235`](https://github.com/cataggar/zig/commit/7a50004235221b49caee9c96cc61fc75e668bfd8) — `lib/c: fix WASI currentLocaleSlot in iconv and avoid TLS in wasi_sources` ([#89](https://github.com/cataggar/zig/pull/89))
- [`ca181af18a`](https://github.com/cataggar/zig/commit/ca181af18aa7a2ebb74061890480f19343b83452) — `wasi, libc: cache lib/c as libzigc.a and fix reactor exports` ([#130](https://github.com/cataggar/zig/issues/130), [#136](https://github.com/cataggar/zig/pull/136))
- [`63bc0870ec`](https://github.com/cataggar/zig/commit/63bc0870ec555a7369a659b992160399a780af9b) — `wasi, libc: share wasip3 descriptor table and BrkAllocator state across ZCUs` ([#130](https://github.com/cataggar/zig/issues/130), [#152](https://github.com/cataggar/zig/pull/152))
- [`3cd0f32d0d`](https://github.com/cataggar/zig/commit/3cd0f32d0d14b7c65a8e7a904e0c8ec483c9e6c0) — `Merge upstream Zig 0.17.1 (be248cc1fd) into wazig` ([#236](https://github.com/cataggar/zig/pull/236))

### Key Changes
- **Linux/musl C-to-Zig Migration (`lib/c/*.zig`, `src/libs/musl.zig`)**:
  - Ports 681 musl `.c` units (1,646+ exported symbols) to `lib/c/`: `stdio` (including variadic `vfprintf`/`vfscanf`/`vsnprintf`/`vswprintf` family), `math` (all `f32`/`f64`/`f80`/`f128` routines with IEEE-754 exception parity), `locale` (including full `iconv` character tables and `strfmon`), `regex` (`fnmatch`, `glob`, `regcomp`, `regexec`), `thread`, `time`, `process`, `signal` (including `KernelSigaction` padding for RISC-V), `unistd`, `ldso`, `sys/mman`, `conf`, `env`, `fenv`, `setjmp`, `search`, `crypt`, `ctype`, `multibyte`, `network`, `passwd`, `spawn`, `stat`, `stdlib`, `string`, `aio`, `complex`, `dirent`, `errno`, `exit`, `fcntl`, `fts`, `ipc`, `legacy`, `linux`, `misc`, `mq`, `sched`, `sys/select`, `temp`, and `termios`.
  - Ports Rich Felker's CVE-2026-107891 regex integer-overflow patch ([`af6c78e344`](https://codeberg.org/ziglang/zig/commit/af6c78e34498d63ad35a95d97d9e2c735638cbe8)) from Zig 0.17.1 to `lib/c/regex.zig`.
- **Pure-Zig WASI `libc` (`lib/c/wasi_*.zig`, `src/libs/wasi_libc.zig`, `src/Compilation.zig`, `src/link/Lld.zig`)**:
  - Migrates all 337 `wasi-libc` C source files and CRT startup files (`wasi_crt1_command.zig`, `wasi_crt1_reactor.zig`, `wasi_cloudlibc.zig`, `wasi_sources.zig`, `wasi_thread_stub.zig`) to `buildOutputFromZig`, eliminating C compilation when building `-lc` for `wasm32-wasi`, `wasm32-wasip2`, `wasm32-wasip3`, and `wasm64-wasip3`.
  - Caches `lib/c` as `libzigc.a` (`zigc_strat = .lib`) on WASI instead of compiling 2,157 `@export`s into every user ZCU, shares `std.os.wasi.p3.State` (`__zig_wasip3_state`) and `std.heap.BrkAllocator.State` (`__zig_wasm_brk_allocator`) across `libzigc.a`, `crt1-*.o`, and the user ZCU when linking libc, places `libzigc.a` after user and C++ objects in `Lld.wasmLink`, declares `__main_argc_argv` with weak linkage in `mainVoidImpl`, and hides internal globals (`__progname*`, `optarg`) on WebAssembly so `-rdynamic` reactor builds do not fail or leak libc globals.
- **Win32 `lib/c` Modules (`lib/c/win32/*.zig`, `src/libs/mingw.zig`)**:
  - Implements Win32 `time`, `signal`, `process`, `misc`, and POSIX compatibility stubs under `lib/c/win32/`.

### Affected Files
- `lib/c.zig`, `lib/c/**`
- `src/Compilation.zig`, `src/link/Lld.zig`
- `src/libs/musl.zig`, `src/libs/wasi_libc.zig`, `src/libs/mingw.zig`
- `test/c.zig`, `test/libc.zig`, `test/src/Libc.zig`

---

## 5. LLVM Backend, `zig cc` Linker Flags, and Static LLVM on WASI (`wazigl`)

Fixes multi-architecture `VaList`/`@cVaArg` ABI lowering, cross-module inline debug info stripping, `zig cc` linker script and common-symbol flags, and static LLVM/Clang/LLD compilation targeting `wasm64-wasip3`.

### Commits
- [`6af9ad0cc0`](https://github.com/cataggar/zig/commit/6af9ad0cc0df66200ae5e8f5590f1c111da6aa42) — `compiler: port VaList and @cVaArg fixes for x86_64, aarch64, and s390x` ([#70](https://github.com/cataggar/zig/pull/70))
- [`6c3c018259`](https://github.com/cataggar/zig/commit/6c3c0182592100ae04ed0d9af37e3359f2ea078e) — `Sema: propagate strip across inline call chain` ([#62](https://github.com/cataggar/zig/issues/62), [#94](https://github.com/cataggar/zig/pull/94))
- [`c5a7f27af6`](https://github.com/cataggar/zig/commit/c5a7f27af69cadab6ab474953640cd02af4326a7) — `zig cc: support define-common, default scripts, and ordered linker scripts` ([#60](https://github.com/cataggar/zig/issues/60), [#105](https://github.com/cataggar/zig/pull/105))
- [`20f22e1f0a`](https://github.com/cataggar/zig/commit/20f22e1f0a57f05ac226d60e562ead9ad46ba3ee) — `wasi: support wasm64-wasip3 C/C++, static LLVM, and wazig/wazigl releases` ([#117](https://github.com/cataggar/zig/pull/117))
- [`113621a0c9`](https://github.com/cataggar/zig/commit/113621a0c92a981741a3bc5ac1a28eb95a210354) — `Enable wasm64-wasip3 static LLVM linking for wazigl release` ([#118](https://github.com/cataggar/zig/pull/118))
- [`37ab69369b`](https://github.com/cataggar/zig/commit/37ab69369b6e166aa2ff536418b84a2127939c1b) — `wasi: guard empty metadataString in LLVM debug info and undraft re-tagged releases` ([#124](https://github.com/cataggar/zig/pull/124))
- [`25bcd82e14`](https://github.com/cataggar/zig/commit/25bcd82e14b51af5f9fe0f533530174b77f1fd0a) — `wasm: export __stack_pointer by default for -rdynamic, reactor, and WASI P3 builds` ([#160](https://github.com/cataggar/zig/issues/160), [#167](https://github.com/cataggar/zig/pull/167))

### Key Changes
- **`VaList` & `@cVaArg` Lowering (`src/codegen/llvm/FuncGen.zig`, `src/Sema.zig`)**:
  - `x86_64` SysV: classifies `std.builtin.VaList` parameters as `.byref_mut` (invisible reference) instead of `.memory` + `byval`.
  - `x86_64` Windows/UEFI: enables `VaList` (`*u8`) and lowers `@cVaArg` with 8-byte slot advances and indirect `>8B` loads.
  - `aarch64`/`aarch64_be` AAPCS64: enables `VaList` and lowers `@cVaArg` manually for scalars, composites, HFAs, and `>16B` indirect arguments.
  - `s390x` ELF: lowers `@cVaArg` manually to avoid LLVM SystemZ `ISD::VAARG` selection aborts.
  - Fallback `@cVaArg`: handles `.in_memory` `TypeRepr` values via `alloca` store.
- **Cross-Module Inlining & LLVM Debug Info (`src/Sema.zig`, `src/codegen/llvm.zig`, `src/codegen/llvm/FuncGen.zig`)**:
  - Adds `Block.strip()` in `src/Sema.zig` to walk the inline call chain so inlining across stripped and unstripped modules does not emit orphan debug instructions or dangling DWARF references.
  - Guards empty path or variable name slices in `llvm.getDebugFile` and `FuncGen.airDbgVarPtr` by passing `null` instead of calling `Builder.metadataString("")` (which asserts `bytes.len > 0` when `dirs.cwd` is `""` on WASI).
- **`zig cc` Linker Flags (`src/main.zig`, `src/link.zig`, `src/link/Elf.zig`, `src/link/Elf/relocatable.zig`, `src/link/Lld.zig`)**:
  - Supports `-d`, `-dc`, `-dp`, `--define-common`, and `--no-define-common` (converting `SHN_COMMON` symbols into `.bss` allocations during `-r` relocatable links in both LLD post-link fixup and the self-hosted ELF linker).
  - Supports `-dT` / `--default-script` and preserves multiple `-T` / `--script` flags in command-line order across top-level CLI and `-Wl,` arguments.
- **Static LLVM/Clang/LLD on `wasm64-wasip3` (`build.zig`, `src/zig_llvm.cpp`, `src/libs/libcxx.zig`, `lib/libc/include/wazig-wasi/`)**:
  - Fixes `wasm64` `INT64_C`/`UINT64_C` vs `INTPTR_MAX`/`SIZE_MAX` definitions in `lib/libc/include/wazig-wasi/stdint.h`.
  - Enables `libcxx` threads and filesystem support on WASI (`src/libs/libcxx.zig`, `lib/libcxx/src/filesystem/operations.cpp`), disables `-fPIC` default on Wasm targets, and provides WASI stubs for `getauxval` and `__cxa_thread_atexit` in `src/zig_llvm.cpp`.
  - Passes `--export-if-defined=__stack_pointer` to `wasm-ld` in `Lld.wasmLink` when `shouldExportStackPointerForConfig` is enabled (`-rdynamic`, `-mexec-model=reactor`, dynamic WASI library, or `wasip3`) and `--export=__stack_pointer` is not already specified.

### Affected Files
- `src/Sema.zig`, `src/codegen/llvm.zig`, `src/codegen/llvm/FuncGen.zig`, `lib/std/zig/llvm/Builder.zig`
- `src/main.zig`, `src/link.zig`, `src/link/Elf.zig`, `src/link/Elf/Object.zig`, `src/link/Elf/Symbol.zig`, `src/link/Elf/relocatable.zig`, `src/link/Lld.zig`
- `build.zig`, `src/zig_llvm.cpp`, `src/libs/libcxx.zig`
- `lib/libc/include/wazig-wasi/stdint.h`, `lib/libc/include/wazig-wasi/wasi/wasip1.h`, `lib/libcxx/src/filesystem/operations.cpp`

---

## 6. Self-Hosted `x86_64` and `aarch64` Backends

Fixes register allocation and instruction selection bugs in the self-hosted `x86_64` and `aarch64` backends, enabling `stage2_aarch64` to self-host the full Zig compiler without LLVM.

### Commits
- [`29fa659ca2`](https://github.com/cataggar/zig/commit/29fa659ca221a3e9127fe7ab4e8470f420a8b543) — `aarch64, wasip3: fix self-hosted backend for compiler_rt/Maker and wasip3 exit codes` ([#92](https://github.com/cataggar/zig/issues/92), [#93](https://github.com/cataggar/zig/pull/93))
- [`6999ac3e6f`](https://github.com/cataggar/zig/commit/6999ac3e6ff8658ab84dbce5c934301c6bca7b4a) — `stage2_aarch64: fix Select.zig cases to self-host full compiler` ([#96](https://github.com/cataggar/zig/issues/96), [#103](https://github.com/cataggar/zig/pull/103))
- [`ee9797f5e0`](https://github.com/cataggar/zig/commit/ee9797f5e0988184a578a3beb05255c2b6362c29) — `x86_64: fix register-spill restore clobbering branch results` ([#61](https://github.com/cataggar/zig/issues/61), [#104](https://github.com/cataggar/zig/pull/104))
- [`490dd6253e`](https://github.com/cataggar/zig/commit/490dd6253e825ce8b313dca21102957eacff0349) — `aarch64: fuse MADD/MSUB/CBZ/CMN/UBFX, zero stores, and leaf prologues` ([#201](https://github.com/cataggar/zig/issues/201), [#210](https://github.com/cataggar/zig/pull/210))
- [`cee6fef2e3`](https://github.com/cataggar/zig/commit/cee6fef2e306f29795a2b3f9bfd3234e4a0265ae) — `x86_64: zero-extend tracking, 3-component LEA/SIB folding, and EFLAGS-preserving zero moves` ([#202](https://github.com/cataggar/zig/issues/202), [#211](https://github.com/cataggar/zig/pull/211))
- [`04c4fa26fc`](https://github.com/cataggar/zig/commit/04c4fa26fceea01dc00945976418205c00d41ead) — `aarch64: mark .lr saved in helper calls, panics, and explicit asm bindings` ([#219](https://github.com/cataggar/zig/issues/219), [#221](https://github.com/cataggar/zig/pull/221))
- [`25c08aafd5`](https://github.com/cataggar/zig/commit/25c08aafd5b9d6cc94e072bd1eda30f5a0953b51) — `release, aarch64: add native Linux zigc (v*-zigc.*) release workflow and stage2_aarch64 fixes` ([#239](https://github.com/cataggar/zig/pull/239))

### Key Changes
- **Self-Hosted `x86_64` (`src/codegen/x86_64/CodeGen.zig`)**:
  - Acquires destination registers with `getValue` *after* `genCopy` (or after `materializeUnsafe` and `freeValue` in `reuseOperandAdvanced`) in `airBr` and `airSwitchDispatch`, preventing a register-spill restore during `genCopy` from overwriting a newly written two-register branch result.
  - Uses `freeValue` in `airSwitchDispatch` so `register_pair` operands are completely freed.
  - Elides redundant `mov r32, r32` in `.int_cast` when widening unsigned 32-bit GPR values guaranteed to be zero-extended by 32-bit x86_64 instructions (`isGuaranteedZeroExtended32`), folds 3-component `base + (index << scale) + disp` into a single `lea` / SIB `.register_offset` addressing mode across `.ptr_add` and `.add`/`.add_wrap`, and preserves `EFLAGS` across zero register moves (`mov r32, 0` when `eflags_inst != null`) and non-flag-clobbering `Select.select` conversions ([#202](https://github.com/cataggar/zig/issues/202)).
- **Self-Hosted `aarch64` (`src/codegen/aarch64/Select.zig`, `src/codegen/aarch64.zig`, `src/codegen/aarch64/instructions.zon`, `src/codegen.zig`, `lib/compiler_rt/`)**:
  - Implements missing and incomplete AIR instruction selection cases required to self-host the Zig compiler, `compiler_rt`, `Maker`, and `configurer` on `aarch64-linux` with `-Duse-llvm=false`.
  - Fixes branch merge and `liveIn` register liveness when a parent aggregate and its sub-part are simultaneously live across basic block boundaries (`splitAncestorRegs`, `spillReg`, `defLiveIn`, `merge`).
  - Skips storing union tags in `.set_union_tag` when `union_layout.tag_size == 0`, and types `parts_len` as `Value.PartsLen` for 32-bit host/target compatibility.
  - Fuses single-use in-block `.mul`/`.mul_wrap` into `MADD`/`MSUB`/`MNEG`, `.not` into `BIC`/`ORN`/`EON`, `(x >> lsb) & mask` into `UBFX` (`ubfm`), shifted-register ALU operands and `#imm12, lsl #12` immediates into `.add`/`.sub`/bitwise ops, compare-with-zero `.cond_br` into `CBZ`/`CBNZ`, negative 12-bit immediate comparisons into `CMN`, constant zero stores into `STR WZR/XZR`, stripped leaf function prologues/epilogues without `fp`/`lr` frame records (recording `.lr` in `saved_registers` across runtime helper calls, panics, and explicit inline-asm bindings so non-leaf functions preserve `lr`), and rotating spill eviction candidates across `r0..r15` ([#201](https://github.com/cataggar/zig/issues/201), [#219](https://github.com/cataggar/zig/issues/219)).
  - Lowers unpacked `@Vector` bitwise `.not`, `.bit_and`/`.bit_or`/`.xor`, and `.splat` element-wise so non-power-of-two vectors do not read past vector elements or emit invalid `imms=63` `EOR` immediates, copies live `f16` source registers before in-place `BIC` in `.abs` and passes `src_mat.ra` in `.neg` when `!fullfp16`, emits tag stores in `.errunion_payload_ptr_set` and `.optional_payload_ptr_set` even when the returned payload pointer is unused, avoids 340-byte by-value `EnumArray.get` copies on `LiveRegisters`, and enables `usize` `memcpyFast`/`memmoveFast` in `compiler_rt` on `stage2_aarch64` ([#239](https://github.com/cataggar/zig/pull/239)).

### Affected Files
- `src/codegen/x86_64/CodeGen.zig`
- `src/codegen/aarch64.zig`, `src/codegen/aarch64/Select.zig`, `src/codegen/aarch64/instructions.zon`, `src/codegen.zig`
- `lib/compiler_rt.zig`, `lib/compiler_rt/memcpy.zig`, `lib/compiler_rt/memmove.zig`
- `test/behavior/error.zig`, `test/behavior/floatop.zig`, `test/behavior/if.zig`, `test/behavior/switch_loop.zig`, `test/behavior/vector.zig`, `test/behavior/enum.zig`, `test/behavior/optional.zig`, `test/behavior/saturating_arithmetic.zig`, `test/behavior/union.zig`

---

## 7. Standard Library Networking & HTTP Fixes (`std.http.Client`, `ResolvConf`)

Fixes HTTPS over HTTP `CONNECT` proxy tunnels and `/etc/resolv.conf` parsing for large corporate/WSL `search` lists.

### Commits
- [`d6b022846c`](https://github.com/cataggar/zig/commit/d6b022846c83ddb75987e1e2b1379ac3bb997297) — `std.http.Client: upgrade CONNECT proxy tunnels to TLS for https targets` ([#56](https://github.com/cataggar/zig/issues/56), [#106](https://github.com/cataggar/zig/pull/106))
- [`348f24280a`](https://github.com/cataggar/zig/commit/348f24280aadb6e02d870176c629aad357ee96cb) — `std.Io.net.HostName.ResolvConf: expand search/line buffers to 4 KiB and harden parsing` ([#59](https://github.com/cataggar/zig/issues/59), [#107](https://github.com/cataggar/zig/pull/107))

### Key Changes
- **HTTPS Proxy `CONNECT` TLS Upgrade (`lib/std/http/Client.zig`)**:
  - Passes the target `protocol` into `connectProxied` so connection-pool lookups match on `.protocol = protocol` instead of `proxy.protocol`, and `connectTcpOptions` only queries the pool when `options.proxied_host == null`.
  - Upgrades established `200 OK` `CONNECT` tunnel streams to TLS via `Connection.Tls.create` when `protocol == .tls`, replacing the `Connection.Plain` pool entry and returning `error.TlsInitializationFailed` directly on handshake failure rather than falling back to cleartext proxy forwarding.
- **DNS `ResolvConf` Parsing (`lib/std/Io/net/HostName.zig`, `lib/std/Io/Threaded.zig`)**:
  - Expands `ResolvConf.search_buffer` (`max_search_len = 4096`) and `line_buf` from 254/512 bytes to 4096 bytes.
  - Copies validated whole domain suffixes up to `max_search_len` (truncating on domain boundaries) and drains overlong lines (`error.StreamTooLong`) to `\n` instead of failing DNS resolution with `error.ResolvConfParseFailed`.
  - Accepts final lines without a trailing newline, strips both `#` and `;` comments, handles `\r`, ignores malformed `nameserver` entries, clamps `attempts` (`1..10`) and `timeout_seconds` (`1..60`), and bounds `canon_name + "." + token` in `Threaded.lookupDnsSearch`.

### Affected Files
- `lib/std/http/Client.zig`, `lib/std/http/test.zig`
- `lib/std/Io/net/HostName.zig`, `lib/std/Io/Threaded.zig`

---

## 8. Port of canassa/zorg

[canassa/zorg](https://github.com/canassa/zorg) is another fork of Zig 0.17.1. Its commits up to [`02c3f8a8fd`](https://github.com/canassa/zorg/commit/02c3f8a8fd), plus the changes on `fix/macho-sections` through [`301f33752e`](https://github.com/canassa/zorg/commit/301f33752e), are ported with `git cherry-pick -x`, keeping their authors, except for its name, release, Nix and Homebrew changes. The branch's [`2e0a312b61`](https://github.com/canassa/zorg/commit/2e0a312b61) was already present as wazig's equivalent [`1755e9f632`](https://github.com/wazig-dev/wazig/commit/1755e9f632), so it was not duplicated.

zorg's `stable/17` also starts at [`02c3f8a8fd`](https://github.com/canassa/zorg/commit/02c3f8a8fd), and its [`3b08bbcb1b`](https://github.com/canassa/zorg/commit/3b08bbcb1b) is the same fix as `fix/macho-sections`'s `2e0a312b61` and wazig's `1755e9f632`. The next sync of `stable/17` therefore still starts at `02c3f8a8fd` and skips that equivalent commit.

### Key Changes
- **Upstream fixes:** fixes from upstream Zig `master` that zorg picked, to Sema, `std.math.big.int`, `std.Io`, and the self-hosted x86_64 backend. Where wazig had fixed the same bug, the upstream fix is used and wazig's tests are kept.
- **Self-hosted `aarch64` (`src/codegen/aarch64/`):** zorg's backend replaces wazig's ([§6](#6-self-hosted-x86_64-and-aarch64-backends)). Enum tag names are laid out as in upstream, which it expects. It self-hosts the compiler on aarch64-linux and aarch64-macos.
- **Inliner (`src/Air/Inline.zig`):** inlines calls at the AIR level for the self-hosted x86_64 and aarch64 backends, with `-f[no-]auto-inline` and `Compile.auto_inline`. It is not used for WebAssembly, which keeps its own MIR inliner.
- **Self-hosted `x86_64`:** zorg's optimizations and fixes, on top of wazig's.
- **Linker and incremental compilation:** Mach-O, DWARF, and incremental fixes, including reliable repeated Mach-O links and incremental tests on aarch64-macos.
- **Standard library:** faster `std.mem.eql` and linear searches.
- **Test runner:** the aarch64 backend uses the full test runner, so `zig build test` works with it (`lib/compiler/test_runner.zig`, `lib/std/Build.zig`).
- **CI:** `ci-aarch64.yml` runs the behavior tests with the aarch64 backend on arm64 Linux, and builds the behavior tests and `wazigb` for aarch64-macos there too. Pull requests need no macOS runner, which GitHub often cannot provide. The tests run natively on macOS after a push to `main`, or when the workflow is started by hand.

### Affected Files
- `src/codegen/aarch64.zig`, `src/codegen/aarch64/`, `src/codegen/x86_64/`, `src/codegen.zig`, `src/codegen/wasm/CodeGen.zig`
- `src/Air/Inline.zig`, `src/Air/Legalize.zig`, `src/Sema.zig`, `src/Compilation.zig`, `src/main.zig`
- `src/link/`, `lib/std/`, `lib/compiler/test_runner.zig`
- `test/behavior/`, `.github/workflows/ci-aarch64.yml`, `.github/workflows/build-wazigb-release.yml`, `.github/workflows/stage-wazig-release.yml`
