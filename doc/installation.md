# Installing `wazig`, `wazigb`, and `wazigi`

| Compiler | Runs on | LLVM | Best for |
| --- | --- | --- | --- |
| [`wazig`](#wazig) | Linux, macOS, and Windows, on x86_64 and aarch64 | Yes | Everything. Start with this one |
| [`wazigb`](#wazigb) | Linux x86_64 and aarch64, and macOS aarch64 | No | Projects without C or C++, in a smaller download |
| [`wazigi`](#wazigi) | [Wasmtime](https://wasmtime.dev/) 52 | No | Compiling Zig to WebAssembly in a sandbox |

The page with the [known limitations](known-limitations.md) says what does not work yet, and how to avoid it.

Download a [release](https://github.com/wazig-dev/wazig/releases), or install one with [`ghr`](https://cataggar.github.io/ghr/) v0.11.1 or later. All three compilers can be installed next to each other and next to `zig`. The commands below install the latest release. For another one, add its tag, such as `wazig-dev/wazig@v1.0.0-beta.3`.

Each archive is a tar file compressed with zstd, named after the compiler and the computer it runs on, such as `wazig-x86_64-windows.tzst`. To extract one without `ghr`, run `zstd -dc wazig-x86_64-windows.tzst | tar -xf -`. Releases up to `v1.0.0-beta.2` have the version in each name, and use `.tar.zst`, or `.zip` for Windows.

## Upgrading

The compilers were renamed in `v1.0.0-beta.2`:

| Before | Now |
| --- | --- |
| `wazigl` | `wazig` |
| `wazigc` | `wazigb` |
| `wazig` | `wazigi` |

`ghr` does not replace a command that a differently named package installed, so uninstall the old ones first. `ghr list` shows which you have:

```sh
# From v1.0.0-beta.1
ghr uninstall wazig-dev/wazig/wazig
ghr uninstall wazig-dev/wazig/wazigl
ghr uninstall wazig-dev/wazig/wazigc

# From cataggar/zig
ghr uninstall cataggar/zig/wazig
ghr uninstall cataggar/zig/wazigl
```

## Versions

wazig has its own version, separate from the Zig version it is based on:

- `wazig version`, `builtin.zig_version`, and `builtin.zig_version_string` give the Zig version, 0.17.1. Packages, editors, and build tools use it to decide what the compiler supports. `minimum_zig_version` in `build.zig.zon` uses it too.
- `builtin.wazig_version` and `builtin.wazig_version_string` give the wazig version. Code that also has to build with Zig can check for them with `@hasDecl(builtin, "wazig_version")`.
- `wazig env` shows both: `version` is the Zig version, and `wazig_version` is the wazig version.

In `v1.0.0-beta.1`, `wazig version` and `version` in `wazig env` give the wazig version.

## `wazig`

```sh
ghr install wazig-dev/wazig
wazig env
```

`wazig` is a native executable with LLVM, Clang, and LLD built in. It takes the same commands and options as `zig`.

On Macs with Intel processors, do not pass `-fno-llvm` for native programs: macOS refuses to load the result.

C++ exceptions work on WASI when the target enables the `exception_handling` CPU feature. Pass `-mcpu=generic+exception_handling` to any command, or `-fwasm-exceptions` to `wazig cc` or `wazig c++`; each of them turns on the other for C++ files. `-fno-exceptions` and `-fignore-exceptions` still win. libc++, libc++abi, and libunwind are then built with exceptions, using the standard (exnref) encoding that Wasmtime runs. Pass the same option when linking objects, and link libc++: code with a `catch` needs these libraries.

Without that feature, direct wazig commands compile C++ files for WASI with `-fno-exceptions`, matching libc++. Standard library operations that would throw abort, and any `throw` or `try`, even in unused code, is a compile error. Pass `-fexceptions` for the earlier behavior, which links while no throwing code is reachable, or `-fwasm-exceptions` for working exceptions. RTTI and the C++ ABI are unchanged.

### Using it as `zig`

To try wazig with a project without changing the project, give it the name `zig`.

A shell alias is enough for commands that you type in the current terminal:

```sh
alias zig=wazig      # bash and zsh
Set-Alias zig wazig  # PowerShell
```

Scripts and other programs that run `zig` don't see it. For those, let `ghr` install the command under that name:

```sh
ghr install wazig-dev/wazig "?alias=wazig:zig"
zig env
```

If `zig env` shows a `wazig_version`, `zig` is wazig. If `ghr` already installed another `zig`, uninstall that one first: `ghr list` shows which you have.

There is no `wazig` command then. `ghr install wazig-dev/wazig` brings it back and removes `zig`. To have both commands, install wazig a second time with its own ID, and uninstall it by that ID later:

```sh
ghr install wazig-dev/wazig "?id=wazig-as-zig&alias=wazig:zig"
ghr uninstall wazig-as-zig
```

### Using wazig as a WASI SDK

Projects that require `WASI_SDK_PATH`, including .NET's WASI workload, can use a generated layout:

```sh
wazig wasi-sdk /path/to/wazig-wasi-sdk
export WASI_SDK_PATH=/path/to/wazig-wasi-sdk/
```

Keep the trailing slash on `WASI_SDK_PATH`: .NET joins paths such as `bin/clang` directly to it.

The default `VERSION` is 34.0, whose C++ ABI wazig matches. Use `--sdk-version <version>` when a consumer pins another exact version; the command warns that the C++ ABI may not match but writes the requested version. `__wasi_sdk_version__` in `<wasi/version.h>` stays 34.0, because it describes wazig's headers. Use `--target wasm32-wasip2` to build only one target when the other Preview versions are not needed, and repeat the option for more. Writing to an existing layout removes the libraries of targets that are not selected.

Run the command again after updating wazig. The launchers use the absolute path of the wazig executable that created them, and `ghr` installs each wazig version in a different directory.

The layout supports C and C++ compilation, static archives, CMake, response files, and the Preview 1, Preview 2, and experimental Preview 3 targets. It does not provide the WASI SDK's standalone `wasm-component-ld` or LLVM utilities other than `llvm-ar` and `llvm-ranlib`. For the experimental .NET WASI 0.3 work, set `WasiLinkerPath` to `bin/wazig-linker` from the generated layout.

Its compiler launchers keep the WASI SDK default of compiling C++ with `-fexceptions`; explicit options such as `-fno-exceptions` and `-fwasm-exceptions` still win.

Programs find the same headers as with WASI SDK 34, except for `wasi/wasip3.h` and the generated bindings of the WASI interfaces. wazig does not define all of the functions that the headers declare: for example, `dup` always fails.

It includes target-prefixed compiler names such as `wasm32-wasip2-clang` and `wasm32-wasip2-clang++`, which tools including Rust's `cc` crate look for.

Programs for Preview 2 and 3 can use sockets and DNS, if the runtime allows it. For Wasmtime, pass `-S inherit-network=y,allow-ip-name-lookup=y`.

.NET console apps, `HttpClient`, and apps with a WIT world of their own work for WASI 0.2 with this layout. `System.Net.Sockets` does not: on WASI 0.2, .NET waits for sockets with internal functions of wasi-libc that wazig does not have. Use WASI 0.3 for sockets, with the experimental support in [cataggar/dotnet-runtime#2](https://github.com/cataggar/dotnet-runtime/pull/2).

### Choosing the linker

wazig links WebAssembly with its own linker, unless you ask for LLD. For LLD, pass `-fuse-ld=lld` to `wazig cc` and `wazig c++`, for example with `LDFLAGS=-fuse-ld=lld`. For the other commands, such as `wazig build-exe`, the option is `-flld`. If a program only works with LLD, please [report it](https://github.com/wazig-dev/wazig/issues).

`-fuse-ld=wazig` asks for wazig's own linker. As in Clang, the last `-fuse-ld=` wins, `--ld-path=` wins over it, and neither has an effect with `-c`. Of a path, only the file name counts, because wazig never runs another linker. Unknown names are an error for WebAssembly, and a warning for other targets.

Both linkers support LTO for WebAssembly, with `-flto` and `-flto=thin`. wazig's own linker also links C and C++ programs with threads for Preview 3 that way, which LLD cannot.

## `wazigb`

`wazigb` uses only Zig's self-hosted backends. On Linux it is a static executable. It used to be called `wazigc`.

```sh
ghr install wazig-dev/wazig/wazigb
wazigb env
```

It cannot compile C or C++ source or build projects that ask for LLVM, for example with `.use_llvm = true`. It cannot link musl libc. It can build programs for x86_64 Windows, but not for Windows on other CPUs, and the programs it builds for x86_64 macOS do not work. It is built without LLVM, so it compiles more slowly than `wazig`: the first `wazigb build` of a new project takes about 25 seconds on a 16-core machine.

## `wazigi`

```sh
ghr install wazig-dev/wazig/wazigi
wazigi env
```

`wazigi` runs as a `wasm64-wasip3` component in [Wasmtime](https://wasmtime.dev/) 52, which has to be installed. It is only the compiler, on purpose, so that it stays small. It cannot start other programs:

| Works | Does not work |
| --- | --- |
| `build-exe`, `build-lib`, `build-obj` | `build`, `init`, `fetch` |
| `test --test-no-exec` | `run`, and `test` without `--test-no-exec` |
| `translate-c`, `fmt` | Compiling C or C++ source |

It can only see files in the current directory, so unset `ZIG_GLOBAL_CACHE_DIR` and `ZIG_LOCAL_CACHE_DIR` if they point somewhere else.

It can target WebAssembly and Linux. WASI cannot mark a file as executable, so run `chmod +x` on Linux programs it builds. Its archive leaves out the files needed to target macOS and Windows.

### Running it directly with Wasmtime

Each release has a `wazigi.tzst` archive, which holds `wazigi.wasm` and `lib/`, and a `wazigi.tzst.ghr` file, which tells `ghr` how to run it. To run it yourself, extract the archive and mount its `lib/` directory at `/lib`:

```sh
mkdir wazigi
zstd -dc wazigi.tzst | tar -C wazigi -xf -
wasmtime run \
  -W component-model-memory64=y \
  -W component-model-async=y \
  -W component-model-more-async-builtins=y \
  -W component-model-error-context=y \
  -W max-wasm-stack=67108864 \
  -W async-stack-size=67108864 \
  -S p3=y \
  -S cli-exit-with-code=y \
  -S inherit-env=y \
  --dir=wazigi/lib::/lib \
  --dir=. \
  wazigi/wazigi.wasm build-exe hello.zig -target wasm32-wasi
```

Releases are tested with Wasmtime 52.0.0. These flags turn on Wasmtime features that are still experimental, so other versions may not work. Avoid 50.0.0 through 50.0.4, which have [published security advisories](https://github.com/bytecodealliance/wasmtime/security/advisories).

## Targeting WASI

| Target | Status | Flags for `wasmtime run` |
| --- | --- | --- |
| `wasm32-wasi` (Preview 1) | Tested | None |
| `wasm32-wasip2` | Tested | None |
| `wasm32-wasip3` | Experimental | `-S p3=y -W component-model-async=y,component-model-more-async-builtins=y` |
| `wasm64-wasip3` | Experimental | The same, plus `-W component-model-memory64=y` |

Threads on Preview 3 need an option for compiling and linking: `-pthread` for `wazig cc` and `wazig c++`, `-fno-single-threaded` for `wazig build-exe`, or `.single_threaded = false` in `build.zig`. Without it, threads would share `_Thread_local` variables, so linking a program that has both fails. Programs that can create threads also need `-W component-model-threading=y` when running. Threads that Zig code creates with `std.Thread` need `-fno-llvm` too, because LLVM does not support thread-local variables of Zig code there. In programs with threads, each call of an export has a stack that no other thread uses, and normally the thread-local variables of the main thread. If another call has not returned yet, the new one gets its own variables and a stack of at most 1 MiB. That can happen while an async export without a callback waits, or if the program drops a resource that it defines itself. So if an async export without a callback is waiting, a callback can have other variables than the start of its function. In C programs that have not started a thread yet, a call can't wait for a mutex of another call: it traps. Sockets also need `-S inherit-network=y`, and DNS lookups need `-S allow-ip-name-lookup=y`.

WASI's libc has `dup`, `dup2`, `dup3`, `pipe`, and `pipe2`, but does not support them: they fail with `ENOTSUP`.

To build a component from your own WIT, pass `-mexec-model=reactor`, `-fwit-path=<file or directory>`, and `-fwit-world=<name>`. In a directory, the packages that yours needs can be in `deps/<name>.wit` or `deps/<name>/*.wit`. Packages in the binary format (`.wasm` and `.wat`) are ignored there. Name the program's exports like this:

| In the WIT world | Export |
| --- | --- |
| `export add: func(...)` | `add` |
| `export ops`, where the interface `ops` of `example:math@0.1.0` has `mul` | `example:math/ops@0.1.0#mul` |
| `export extra: interface { ... }` that has `mul`, or `export extra: ops` | `extra#mul` |
| `level: get() -> u32;` and `level: set(value: u32);` | `[get]level` and `[set]level` instead of `mul` or `add` |
| The same in the resource `meter` | `[method][get]meter.level` and `[method][set]meter.level`, or `[static][get]meter.level` and `[static][set]meter.level` |
| A synchronous lift of `async func` | The same plain name |
| An asynchronous lift with a callback | `[async-lift]` before the plain name, plus `[callback][async-lift]` before the callback's plain name |
| A stackful asynchronous lift | `[async-lift-stackful]` before the plain name |

For a program with `main`, leave out `-mexec-model=reactor`. The component then also exports `wasi:cli/run`, which is what `wasmtime run` starts. Your world does not have to export it.

Your WIT does not have to define the interfaces of WASI that the program or libc needs, because `wazig` brings WASI 0.2.6, 0.2.12, and 0.3.0. If your WIT defines a part of one of these packages, such as only `run` of `wasi:cli@0.3.0`, that part is used, and the interfaces and worlds that it lacks come from `wazig`. Each interface has to be complete, though: if yours lacks a function or a type that is needed, the build fails and names it.

What is before the `#` is also the module of functions that the program imports, such as `example:math/ops@0.1.0` for `mul`. Functions that the world imports directly are in the module `$root`, and so are the functions of a resource that the world itself has.

As in `wit-bindgen`, an `async func` that the program imports has two names: `[async-lower]mul` for asynchronous calls, and `mul` for synchronous ones, which wait for the result. The type of `mul` can also be that of the asynchronous call, because the two types always differ.

Object files can have metadata for a world of their own, for example those of `wit-bindgen c`. The component gets these worlds and the one that `-fwit-path` and `-fwit-world` select, or that of `-Wl,--component-type,<file>`. Without `-fwit-world`, this is the world `reactor` for `-mexec-model=reactor`, or else `command`, and if the file has no world with this name, its first one. These worlds can have different parts of an interface, and the component gets all of them. If two worlds define the same function or type differently, the build fails and names them.

If the program imports compatible versions of an interface, the component only imports the newest one, as with `wasm-tools component new`. So a library with bindings for WASI 0.2.0, a program with bindings for 0.2.8, and libc, which uses 0.2.6, can pass handles to each other. Versions are compatible if they only differ after the first number that is not zero, such as 0.2.0 and 0.2.8, or 1.0.0 and 1.2.0. Pre-releases are only compatible with themselves. If the program imports from a version that no world has, a compatible one is used. Compatible versions can't define the same function or type differently: then the build fails and names it. The component keeps all versions that it exports.

If an object file has metadata for a world, the component can import functions, types, and interfaces of it that nothing uses. `-fwit-prune`, or `-Wl,--wit-prune`, leaves them out, as `wasm-tools component new` does. That makes the component a bit smaller, and it can run on a host that does not have these functions and resources. Programs for `wasm32-wasip2` with libc lack them without this option, too. The option can keep a function with a stream or a future that the program does not call, unlike `wasm-tools`: bindings of `wit-bindgen c` have the helpers for a type such as `stream<u8>` only once, and they belong to one of the functions with that type.

Strings are UTF-8. For UTF-16, or for Latin-1 where that is enough, pass `-fwit-string-encoding=utf16` or `-fwit-string-encoding=compact-utf16`, or `-Wl,--string-encoding,utf16` for a WIT file from `-Wl,--component-type,<file>`. Object files from `wit-bindgen c --string-encoding utf16` don't need this. libc and the standard library always use UTF-8, and so does other Zig code for interfaces that they use: those of `wasi:cli`, `wasi:filesystem`, `wasi:io`, and `wasi:sockets` in the versions 0.2.6 and 0.3.0. If they and your UTF-16 bindings use the same function of WASI, such as `get-environment` of `wasi:cli/environment@0.3.0`, the build fails and names it. With LLD, it also fails if only one of them can use it, so leave such interfaces out of the world there.

`--string-encoding` applies to all files from `--component-type`. For bindings with different encodings in one program, link the object file with the world instead, which `wit-bindgen c --string-encoding utf16` writes. Do not use the option for C#: `wit-bindgen csharp` always generates code for UTF-8, and .NET's own file for HTTP has UTF-8 bindings, too.

Some newer features of WIT need a flag of Wasmtime: `list<T, N>` needs `-W component-model-fixed-length-lists=y`, an interface with another name, such as `export extra: ops`, needs `-W component-model-implements=y`, getters and setters need `-W component-model-accessors=y`, and `error-context` needs `-W component-model-error-context=y`. Wasmtime 52 cannot read the message of an `error-context` on `wasm64-wasip3`.

An `[async-lift]` function returns `i32`, and its callback has the core signature `(i32, i32, i32) -> i32`. An `[async-lift-stackful]` function returns nothing. An async WIT function that uses the plain core name is synchronous and must return its result normally; if it imports `task.return`, the build fails and tells you to use `[async-lift-stackful]`.

While an export waits in `poll`, the host cannot start other calls in the instance. An `[async-lift]` export in C can return to the host instead: `__wasip3_poll_start` in `<wasi/poll-waitables.h>` adds what has to be waited for to the export's waitable set, and `__wasip3_poll_finish` gets the event in the callback. These functions are experimental too.

Experimental targets ship so that you can try them. Their interfaces and flags can change in any release.

## Verifying a download

See [the security policy](../SECURITY.md#verifying-a-release).

## Other releases in `cataggar/zig`

Official Zig releases are mirrored there unchanged from <https://ziglang.org/download/>. You can check them against the official Zig [minisign](https://jedisct1.github.io/minisign/) key:

```sh
ghr install cataggar/zig@v0.17.1 RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U
```
