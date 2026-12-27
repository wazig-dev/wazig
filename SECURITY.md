# Security policy

## Reporting a vulnerability

Report vulnerabilities in wazig privately through [GitHub's private vulnerability reporting](https://github.com/wazig-dev/wazig/security/advisories/new). Please do not open a public issue.

Include the output of `wazig env`, the host and target, the Wasmtime version if one is involved, and the smallest input that shows the problem. Remove environment variables you do not want to share from the `env` output.

wazig is not affiliated with the Zig Software Foundation. Report a problem here first unless you can reproduce it with an official Zig release. Report vulnerabilities in Wasmtime to the [Bytecode Alliance](https://bytecodealliance.org/security).

## Supported versions

Until 1.0.0 is released, only the newest prerelease receives fixes. The releases in [`cataggar/zig`](https://github.com/cataggar/zig/releases) are historical and do not receive fixes.

## Scope

These are vulnerabilities:

- wazig generates code that breaks the memory safety, sandboxing, or `ReleaseSafe` checks that correct source code should have.
- Compiling source code, or parsing an object file, archive, or WIT file, runs code or writes outside the output and cache directories without `build.zig` or a similar opt-in.
- Release archives, checksums, or attestations can be tampered with without detection.

These are bugs, and belong in a normal issue: compiler crashes and hangs on malformed input, and undefined behavior in `ReleaseFast` or `ReleaseSmall` programs whose source code has undefined behavior.

`build.zig` files run with your permissions in `wazig` and `wazigb`, exactly as in Zig. Only build projects you trust.

## The `wazigi` sandbox

`wazig` and `wazigb` are native programs and do not run in a sandbox. `wazigi` runs inside Wasmtime. The command that `ghr` installs gives it read and write access to the current directory and its own `lib/` directory, and it can read your environment variables. It has no network access and cannot start processes. Use a current [Wasmtime release](https://docs.wasmtime.dev/stability-release.html); older ones have published advisories.

## Verifying a release

Releases built from `wazig-dev/wazig` have GitHub build provenance attestations, which show which commit and workflow built each file. `ghr` checks them, and the SHA-256 digest that GitHub keeps for each file, when it installs a release. To check a file yourself:

```sh
gh attestation verify wazigi.tzst --repo wazig-dev/wazig
```

The archives are not signed with minisign, and the macOS and Windows executables are not code signed.
