# wazig Releases

Follow `doc/releasing.md`. `wazig`, `wazigc`, and `wazigl` are released together from `wazig-dev/wazig`, under one tag such as `v1.0.0-beta.1`, in one GitHub Release. Releases in `cataggar/zig` with tags such as `v0.17.1-wazig.1` are historical: do not add to them.

- Release notes include a `### Highlights` section, using unquoted `#<number>` (or `owner/repo#<number>`) references so GitHub auto-links them, plus the install commands, the known limitations, and what is experimental.
- Install commands need `ghr` v0.11.0 or later and select each compiler by name, such as `ghr install wazig-dev/wazig/wazigl@v1.0.0-beta.1`.
- Never replace a published file. Publish a new version instead.
