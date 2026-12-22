# wazig Releases

Follow `doc/releasing.md`. `wazig`, `wazigc`, and `wazigl` are released together from `wazig-dev/wazig`, under one tag such as `v1.0.0-beta.1`, in one GitHub Release. Releases in `cataggar/zig` with tags such as `v0.17.1-wazig.1` are historical: do not add to them.

- Release notes include a `### Highlights` section, using unquoted `#<number>` (or `owner/repo#<number>`) references so GitHub auto-links them, plus the install commands, the known limitations, and what is experimental.
- Each install command names its archive, because all three compilers share the tag. `wazigc` and `wazigl` also need an `?id=`; `wazig` does not.
- Never replace a published file. Publish a new version instead.
