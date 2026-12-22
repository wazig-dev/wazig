# Installing `wazig`, `wazigc`, and `wazigl`

| Compiler | Runs on | LLVM | Best for |
| --- | --- | --- | --- |
| [`wazig`](#wazig) | [Wasmtime](https://wasmtime.dev/) 52 | No | Compiling Zig to WebAssembly in a sandbox |
| [`wazigc`](#wazigc) | Linux x86_64 and aarch64 | No | Projects with a `build.zig`, without C or C++ |
| [`wazigl`](#wazigl) | Linux and macOS x86_64 and aarch64, Windows x86_64 | Yes | Projects with C or C++, and optimized native code |

Download a [release](https://github.com/wazig-dev/wazig/releases), or install one with [`ghr`](https://github.com/cataggar/ghr) v0.10.2 or later. All three compilers can be installed next to each other and next to `zig`.

If you installed an earlier `wazig` or `wazigl` from `cataggar/zig`, remove it first with `ghr uninstall cataggar/zig/wazig` or `ghr uninstall cataggar/zig/wazigl`.

## Versions

wazig has its own version, separate from the Zig version it is based on:

- `wazig version`, `builtin.wazig_version`, and `builtin.wazig_version_string` give the wazig version. Code that also has to build with Zig can check for them with `@hasDecl(builtin, "wazig_version")`.
- `builtin.zig_version` and `builtin.zig_version_string` give the Zig version, 0.17.1. Packages that check for a Zig version, and `minimum_zig_version` in `build.zig.zon`, use this one.
- `wazig env` shows both.

Releases before `v1.0.0-beta.1` report a combined version such as `0.17.1-wazig.1` everywhere.

## `wazig`

```sh
ghr install wazig-dev/wazig/wazig.tar.zst@v1.0.0-beta.1
wazig version
```

`wazig` runs as a `wasm64-wasip3` component. WASI cannot start other processes, so it compiles but cannot run anything:

| Works | Does not work |
| --- | --- |
| `build-exe`, `build-lib`, `build-obj` | `build`, `init`, `fetch` |
| `test --test-no-exec` | `run`, and `test` without `--test-no-exec` |
| `translate-c`, `fmt` | Compiling C or C++ source |

It can only see files in the current directory, so unset `ZIG_GLOBAL_CACHE_DIR` and `ZIG_LOCAL_CACHE_DIR` if they point somewhere else.

It can target WebAssembly and Linux. WASI cannot mark a file as executable, so run `chmod +x` on Linux programs it builds. Its archive leaves out the files needed to target macOS and Windows.

### Running it directly with Wasmtime

Each release has a `wazig.tar.zst` archive, which holds `wazig.wasm` and `lib/`, and a `wazig.tar.zst.ghr` file, which tells `ghr` how to run it. To run it yourself, extract the archive and mount its `lib/` directory at `/lib`:

```sh
mkdir wazig
zstd -dc wazig.tar.zst | tar -C wazig -xf -
wasmtime run \
  -W component-model-memory64=y \
  -W component-model-async=y \
  -W component-model-async-stackful=y \
  -W component-model-more-async-builtins=y \
  -W component-model-error-context=y \
  -W max-wasm-stack=67108864 \
  -W async-stack-size=67108864 \
  -S p3=y \
  -S cli-exit-with-code=y \
  -S inherit-env=y \
  --dir=wazig/lib::/lib \
  --dir=. \
  wazig/wazig.wasm build-exe hello.zig -target wasm32-wasi
```

Releases are tested with Wasmtime 52.0.0. These flags turn on Wasmtime features that are still experimental, so other versions may not work. Avoid 50.0.0 through 50.0.4, which have [published security advisories](https://github.com/bytecodealliance/wasmtime/security/advisories).

## `wazigc`

`wazigc` is a static Linux executable that uses only Zig's self-hosted backends. It used to be called `zigc`. Use `aarch64` instead of `x86_64` on Arm:

```sh
ghr install wazig-dev/wazig/wazigc-x86_64-linux-1.0.0-beta.1.tar.zst@v1.0.0-beta.1 "?id=wazig-dev/wazig/wazigc"
wazigc version
```

It cannot compile C or C++ source or build projects that ask for LLVM, for example with `.use_llvm = true`. It cannot link musl libc, and the programs it builds for macOS and Windows do not work. On aarch64, `wazigc build test` does not work, but `wazigc test` does. It is built without LLVM, so it compiles more slowly than `wazigl`: the first `wazigc build` of a new project takes about 25 seconds on a 16-core machine.

## `wazigl`

`wazigl` is a native executable with LLVM, Clang, and LLD built in. It replaces the WebAssembly `wazigl` in `cataggar/zig`. Choose the archive for your computer:

```sh
ghr install wazig-dev/wazig/wazigl-aarch64-macos-1.0.0-beta.1.tar.zst@v1.0.0-beta.1 "?id=wazig-dev/wazig/wazigl"
wazigl version
```

The others are `x86_64-macos`, `x86_64-linux`, and `aarch64-linux` with `.tar.zst`, and `x86_64-windows` with `.zip`.

On macOS, do not pass `-fno-llvm` for native programs: macOS refuses to load the result.

C++ exceptions do not work on WASI, as in Zig. Pass `-cflags -fno-exceptions --` before C++ source files, or the link fails with an undefined `__cxa_allocate_exception` symbol.

## Targeting WASI

| Target | Status | Flags for `wasmtime run` |
| --- | --- | --- |
| `wasm32-wasi` (Preview 1) | Tested | None |
| `wasm32-wasip2` | Tested | None |
| `wasm32-wasip3` | Experimental | `-S p3=y -W component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y` |
| `wasm64-wasip3` | Experimental | The same, plus `-W component-model-memory64=y` |

Threads on Preview 3 also need `-fno-single-threaded` when compiling and `-W component-model-threading=y` when running. With `wazigl`, add `-fno-llvm` too: LLVM does not support thread-local variables there, so C and C++ code compiled by `wazigl` shares its `_Thread_local` variables between threads. Sockets also need `-S inherit-network=y`, and DNS lookups need `-S allow-ip-name-lookup=y`.

To build a component from your own WIT with `wazigl` (`-mexec-model=reactor` and `-fwit-path`), add `-fno-llvm`, or keep LLVM and add `-fno-entry -rdynamic`. Without either, the link fails with `entry symbol not defined: _initialize`. Do not use `-fno-entry` alone: the build succeeds, but the component is missing its exports and does not load.

Experimental targets ship so that you can try them. Their interfaces and flags can change in any release.

## Verifying a download

See [the security policy](../SECURITY.md#verifying-a-release).

## Other releases in `cataggar/zig`

Official Zig releases are mirrored there unchanged from <https://ziglang.org/download/>. You can check them against the official Zig [minisign](https://jedisct1.github.io/minisign/) key:

```sh
ghr install cataggar/zig@v0.17.1 RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U
```
