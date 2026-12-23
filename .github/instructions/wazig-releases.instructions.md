# wazig Releases

Follow `doc/releasing.md`. `wazig` (native, with LLVM), `wazigb` (native, without LLVM), and `wazigi` (WebAssembly) are released together from `wazig-dev/wazig`, under one tag such as `v1.0.0-beta.2`, in one GitHub Release. Releases in `cataggar/zig` with tags such as `v0.17.1-wazig.1` are historical: do not add to them.

- Release notes include a `### Highlights` section, using unquoted `#<number>` (or `owner/repo#<number>`) references so GitHub auto-links them, plus the install commands, the known limitations, and what is experimental.
- Install commands need `ghr` v0.11.1 or later. `ghr install wazig-dev/wazig` installs `wazig`, and the others are selected by name, such as `ghr install wazig-dev/wazig/wazigb`.
- Never replace a published file. Publish a new version instead.
