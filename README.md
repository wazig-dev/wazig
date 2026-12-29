# wazig

**wazig** is an independent fork of the [Zig](https://ziglang.org) compiler focused on improving WebAssembly support. It is based on Zig 0.17.1.

This source tree builds three compilers:

- **`wazig`** runs natively on Linux, macOS, and Windows and includes LLVM, Clang, and LLD. Use it like `zig`.
- **`wazigb`** runs natively on Linux, and on macOS with Apple silicon, and uses only Zig's self-hosted backends, without LLVM.
- **`wazigi`** runs on WebAssembly (`wasm64-wasip3`), in a sandbox, without LLVM.

See [what has changed from Zig](wazig-changes.md).

## Disclaimer

This is an independent project. It is not affiliated with, sponsored by, or endorsed by the Zig Software Foundation, the upstream Zig project, or the W3C.

AI tools are used in the development of this project. Upstream Zig does not accept LLM-generated content, so please do not submit code from this repository upstream or report wazig bugs there. Report them in [this repository's issues](https://github.com/wazig-dev/wazig/issues) instead.

## Install

Install a release with [`ghr`](https://cataggar.github.io/ghr/) v0.11.1 or later:

```sh
ghr install wazig-dev/wazig@v1.0.0-beta.3
wazig env
```

Then use `wazig` where you would use `zig`. If you installed an earlier `wazig`, [uninstall it first](doc/installation.md#upgrading).

The [installation guide](doc/installation.md) has the commands for `wazigb` and `wazigi`, and explains what each compiler supports.

## Documentation

- [Installation](doc/installation.md): choosing a compiler, supported hosts and targets, and running `wazigi.wasm` directly with Wasmtime.
- [Building](doc/building.md): building the compilers and LLVM from source.
- [Debugging and testing](doc/debugging-and-testing.md): running the test suite and debugging.
- [`build.zig.zon`](doc/build.zig.zon.md): the package manifest format.
- [Release process](doc/releasing.md): building and publishing all three compilers from one tag.
- [Security policy](SECURITY.md): reporting vulnerabilities and verifying releases.

For the Zig language and standard library, see the [official Zig documentation](https://ziglang.org/learn/).

## License

wazig is available under the [MIT License](LICENSE), the same license as Zig. Most of this code was written by the [Zig contributors](https://codeberg.org/ziglang/zig). Bundled third-party code keeps its own licenses.
