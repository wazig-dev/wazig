# wazig

**wazig** is an independent fork of the [Zig](https://ziglang.org) compiler focused on improving WebAssembly support. It is based on Zig 0.17.1.

This source tree builds three compilers:

- **`wazig`** runs on WebAssembly (`wasm64-wasip3`) and uses Zig's self-hosted backends, without LLVM.
- **`wazigc`** runs natively on Linux and uses Zig's self-hosted backends, without LLVM.
- **`wazigl`** runs natively on Linux, macOS, and Windows and includes LLVM, Clang, and LLD, adding C and C++ support.

See [what has changed from Zig](doc/wazig-changes.md).

## Disclaimer

This is an independent project. It is not affiliated with, sponsored by, or endorsed by the Zig Software Foundation, the upstream Zig project, or the W3C.

AI tools are used in the development of this project. Upstream Zig does not accept LLM-generated content, so please do not submit code from this repository upstream or report wazig bugs there. Report them in [this repository's issues](https://github.com/wazig-dev/wazig/issues) instead.

## Install

Releases have not moved to this repository yet. Until they do, install `wazig` from [`cataggar/zig`](https://github.com/cataggar/zig/releases) with [`ghr`](https://github.com/cataggar/ghr) v0.10.2 or later. Running it requires [Wasmtime](https://wasmtime.dev/).

```sh
ghr install cataggar/zig@v0.17.1-wazig.1
wazig version
```

`wazigc` and the native `wazigl` have not been released under those names yet. The [installation guide](doc/installation.md) covers what each compiler supports.

## Documentation

- [Installation](doc/installation.md): choosing a compiler, supported hosts and targets, and running `wazig.wasm` directly with Wasmtime.
- [Building](doc/building.md): building the compilers and LLVM from source.
- [Debugging and testing](doc/debugging-and-testing.md): running the test suite and debugging.
- [`build.zig.zon`](doc/build.zig.zon.md): the package manifest format.
- [Release process](doc/releasing.md): building and publishing all three compilers from one tag.
- [Security policy](SECURITY.md): reporting vulnerabilities and verifying releases.

For the Zig language and standard library, see the [official Zig documentation](https://ziglang.org/learn/).

## License

wazig is available under the [MIT License](LICENSE), the same license as Zig. Most of this code was written by the [Zig contributors](https://codeberg.org/ziglang/zig). Bundled third-party code keeps its own licenses.
