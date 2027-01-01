# Releasing wazig

`wazig`, `wazigb`, and `wazigi` are released together in `wazig-dev/wazig` under one tag, built from one commit. The version, such as `v1.0.0-beta.2`, is wazig's own. The Zig version it is based on is `zig_version` in `build.zig`.

## Build a candidate

1. When everything else for the release is merged, open the release pull request. It is the last one before the tag. It adds the version to the [changelog](../wazig-changes.md), and updates the page with the [known limitations](known-limitations.md): the version at the top, limitations that are gone, and new ones. The README and the [installation guide](installation.md) install the latest release, so they need no new version.
2. Merge it, and wait for passing CI. Push a tag for its commit on `main`, named `vMAJOR.MINOR.PATCH`, optionally followed by `-beta.N` or `-rc.N`.
3. Run the staging workflow on that tag:

   ```sh
   gh workflow run stage-wazig-release.yml --repo wazig-dev/wazig --ref v1.0.0-beta.2
   ```

It builds `wazig`, `wazigb`, and `wazigi`, then runs the finished archives on every host in the [installation table](installation.md). If everything passes, it uploads a `release-candidate-<version>` artifact and attests its files. Its summary shows the commit and the SHA-256 of each file. It cannot create or change a GitHub Release.

The candidate has 11 files: `wazig-<arch>-<os>.tzst` for six hosts, `wazigb-<arch>-<os>.tzst` for three, `wazigi.tzst`, and `wazigi.tzst.ghr`. The names have no version, so a link such as <https://github.com/wazig-dev/wazig/releases/latest/download/wazig-x86_64-linux.tzst> always gets the latest release. Do not add checksum files, such as `SHA256SUMS`, or a `SOURCE.txt`: GitHub keeps the SHA-256 of each file, the attestation names the commit, and `ghr` checks both.

GitHub often has no arm64 or Intel macOS runner, so the macOS archives are built on Linux. Each macOS smoke test has its own job. If GitHub gives up on finding a runner, the run continues with a warning that names the archives which still need a manual test. A test that ran and failed still stops the run.

Pull requests that change the pipeline run the same jobs with a `0.0.0-ci.N` version and no attestation.

## Publish it

1. Check that the run built the commit the tag points to: the first two commands must print the same commit. Then download the artifact. The attestation of every file must verify.

   ```sh
   gh run view <run-id> --repo wazig-dev/wazig --json headSha -q .headSha
   git rev-parse 'v1.0.0-beta.2^{commit}'
   gh run download <run-id> --repo wazig-dev/wazig --name release-candidate-1.0.0-beta.2 --dir candidate
   cd candidate
   for file in *; do gh attestation verify "$file" --repo wazig-dev/wazig; done
   ```

2. Test every archive named by a missing-runner warning on a Mac with Python 3.12 or later, `zstd`, and Wasmtime 52, from the root of this repository. An Apple silicon Mac can test the Intel archive when Rosetta 2 is available. Do not publish if any command fails.

   ```sh
   python3 scripts/smoke_release.py candidate/wazig-aarch64-macos.tzst --flavor wazig --version 1.0.0-beta.2
   python3 scripts/smoke_release.py candidate/wazigb-aarch64-macos.tzst --flavor wazigb --version 1.0.0-beta.2
   python3 scripts/smoke_release.py candidate/wazig-x86_64-macos.tzst --flavor wazig --version 1.0.0-beta.2
   ```

3. Create a draft release with all 11 files. Do not use `--prerelease`, even for a beta: `ghr install` without a version only finds the latest normal release.

   ```sh
   gh release create v1.0.0-beta.2 --repo wazig-dev/wazig --verify-tag --draft --title "wazig v1.0.0-beta.2" --notes-file notes.md *
   ```

4. Check the draft, then publish it.
5. Install all three next to each other with the commands below, and run `version` and `env` on each. `version` prints the Zig version, and `env` has the wazig version as `wazig_version`. `ghr` cannot see a draft, so this is the first chance to test them.

Release notes start with the three or four most important changes, and say what got better since the last release, with measured numbers. Then they list the highlights, what to know when you upgrade, and the test results that are new. Under `### New known limitations`, they only name those that are new since the last release, and link to the page with the [known limitations](known-limitations.md) at that tag for all others. Limitations that are gone belong to the highlights.

Do not write sentences that are the same in the notes of each release, such as that it is a beta, which Zig version it is based on, which hosts are supported, what is experimental, or how to verify a file. They belong in the README, the installation guide, or the page with the known limitations. Only the install command and the links stay the same. The only install command is `ghr install wazig-dev/wazig@<tag>`. For the other compilers, the notes link to the installation guide at that tag.

With `ghr` v0.11.1 or later, each compiler is installed by name. `ghr` picks the archive for the computer and installs them side by side:

```sh
ghr install wazig-dev/wazig@v1.0.0-beta.2
ghr install wazig-dev/wazig/wazigb@v1.0.0-beta.2
ghr install wazig-dev/wazig/wazigi@v1.0.0-beta.2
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
