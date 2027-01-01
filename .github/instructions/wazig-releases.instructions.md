# wazig Releases

Follow `doc/releasing.md`. `wazig` (native, with LLVM), `wazigb` (native, without LLVM), and `wazigi` (WebAssembly) are released together from `wazig-dev/wazig`, under one tag such as `v1.0.0-beta.2`, in one GitHub Release. Releases in `cataggar/zig` with tags such as `v0.17.1-wazig.1` are historical: do not add to them.

- Release notes include a `### Highlights` section, using unquoted `#<number>` (or `owner/repo#<number>`) references so GitHub auto-links them, plus the install command. Under `### New known limitations`, they only name limitations that are new since the last release, and link to `doc/known-limitations.md` at that tag for all others. The release pull request updates that page and the changelog. It is the last one before the tag.
- Release notes have no sentence that is the same in each release, such as that it is a beta, the Zig version, the supported hosts, what is experimental, or how to verify a file. Only the install command and the links stay the same.
- Install commands need `ghr` v0.11.1 or later. The code block in the release notes has only one line, without a comment: `ghr install wazig-dev/wazig@<tag>`. Link to the installation guide at that tag for `wazigb` and `wazigi`, which are selected by name, such as `ghr install wazig-dev/wazig/wazigb`.
- Link to `ghr` as <https://cataggar.github.io/ghr/>.
- A release has only the 11 files that staging makes: `wazig-<arch>-<os>.tzst`, `wazigb-<arch>-<os>.tzst`, `wazigi.tzst`, and `wazigi.tzst.ghr`. Their names have no version, and every archive is `.tzst`, even for Windows. Do not publish `SHA256SUMS`, `SOURCE.txt`, or other checksum files.
- Never replace a published file. Publish a new version instead.
