# Releasing wazig

`wazig`, `wazigc`, and `wazigl` are released together in `wazig-dev/wazig` under one tag, built from one commit. The version, such as `v1.0.0-beta.1`, is wazig's own. The Zig version it is based on is `zig_version` in `build.zig`.

## Build a candidate

1. Update the versions in the README, the [installation guide](installation.md), and the [changelog](wazig-changes.md) first. The archives contain the README, and the tag keeps the guide as it is.
2. Choose a reviewed commit on `main` with passing CI. Push a tag for it named `vMAJOR.MINOR.PATCH`, optionally followed by `-beta.N` or `-rc.N`.
3. Run the staging workflow on that tag:

   ```sh
   gh workflow run stage-wazig-release.yml --repo wazig-dev/wazig --ref v1.0.0-beta.1
   ```

It builds `wazig`, `wazigc`, and `wazigl`, then runs the finished archives on every host in the [installation table](installation.md). If everything passes, it uploads a `release-candidate-<version>` artifact and attests its files. It cannot create or change a GitHub Release.

Pull requests that change the pipeline run the same jobs with a `0.0.0-ci.N` version and no attestation.

## Publish it

1. Download the artifact and check it. `SOURCE.txt` must name the commit the tag points to.

   ```sh
   gh run download <run-id> --repo wazig-dev/wazig --name release-candidate-1.0.0-beta.1 --dir candidate
   cd candidate
   sha256sum --check SHA256SUMS
   cat SOURCE.txt
   gh attestation verify wazig.tar.zst --repo wazig-dev/wazig
   ```

2. Create a draft release with all 11 files. Use `--prerelease` for a beta or release candidate.

   ```sh
   gh release create v1.0.0-beta.1 --repo wazig-dev/wazig --verify-tag --draft --prerelease --title "wazig v1.0.0-beta.1" --notes-file notes.md *
   ```

3. Check the draft, then publish it.
4. Install all three next to each other with the commands from the release notes, and run `version` on each. `ghr` cannot see a draft, so this is the first chance to test them.

Release notes list the highlights, the tested hosts and Wasmtime version, the known limitations, and what is experimental.

All three compilers share a tag, so each install command must name its archive. The native ones also need an `?id=` so that they can be installed side by side. `ghr` works out the ID of `wazig` itself:

```sh
ghr install wazig-dev/wazig/wazig.tar.zst@v1.0.0-beta.1
ghr install wazig-dev/wazig/wazigc-x86_64-linux-1.0.0-beta.1.tar.zst@v1.0.0-beta.1 "?id=wazig-dev/wazig/wazigc"
ghr install wazig-dev/wazig/wazigl-aarch64-macos-1.0.0-beta.1.tar.zst@v1.0.0-beta.1 "?id=wazig-dev/wazig/wazigl"
```

Never replace a published file. Fix problems in a new beta, release candidate, or patch release.

## Updating a build input

Toolchains, `ghr`, and Wasmtime are pinned by SHA-256 in `scripts/fetch_release_input.py`. Take Zig's digests from <https://ziglang.org/download/index.json>.

## Planned policy for 1.0

This is a proposal, not a promise yet.

- **Stable:** installing and upgrading, the documented commands, and the host and target combinations marked as tested in the [installation guide](installation.md).
- **Not covered:** the Zig language and standard library, which follow upstream Zig, anything marked experimental, and cache or object files from another version.
- **Releases:** frequent major versions, like [Wasmtime](https://docs.wasmtime.dev/stability-release.html), each after a release candidate. A new major version does not always break something. Patch releases only contain compatible fixes.
- **Support:** security fixes for the latest major version only. Long-term support can come later if there is capacity for it.
