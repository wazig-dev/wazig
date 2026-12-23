#!/usr/bin/env python3
"""Download a pinned release-build input, verify its SHA-256, and extract it."""

from __future__ import annotations

import argparse
import hashlib
import logging
from pathlib import Path
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import zipfile

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
log = logging.getLogger(__name__)

ZIG = "https://github.com/cataggar/zig/releases/download/v0.17.1/"
LLVM = "https://github.com/cataggar/llvm/releases/download/llvm-zig-22.1.8-p1/"
GHR = "https://github.com/cataggar/ghr/releases/download/v0.11.1/"
WASMTIME = "https://github.com/bytecodealliance/wasmtime/releases/download/v52.0.0/"

# The Zig digests are the ones published in https://ziglang.org/download/index.json.
INPUTS: dict[str, tuple[str, str]] = {
    "zig-x86_64-linux-0.17.1.tar.xz": (ZIG, "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a"),
    "zig-aarch64-linux-0.17.1.tar.xz": (ZIG, "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795"),
    "zig-x86_64-macos-0.17.1.tar.xz": (ZIG, "9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7"),
    "zig-aarch64-macos-0.17.1.tar.xz": (ZIG, "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d"),
    "zig-x86_64-windows-0.17.1.zip": (ZIG, "b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e"),
    "zig-aarch64-windows-0.17.1.zip": (ZIG, "4789895bdb1e312a2ea73b2a7c0a0cc8d2ab62ba6976e834a7c54cf443377c15"),
    "llvm-zig-22.1.8-p1-x86_64-linux.tar.xz": (LLVM, "d425e7ba2675485a9bc91142ebe01d6041f207bd65d63f2e4b0be9874e30d8d2"),
    "llvm-zig-22.1.8-p1-aarch64-linux.tar.xz": (LLVM, "3ad7b07e751789b331785a45690927de189838d5d4784b06c15c5ac26a9587c5"),
    "llvm-zig-22.1.8-p1-x86_64-macos.tar.xz": (LLVM, "8c0a4dbf8c4269aa416b6f7407350d24a02ec58ce5e9d6d2cf0a01eda9aee393"),
    "llvm-zig-22.1.8-p1-aarch64-macos.tar.xz": (LLVM, "ed943306af7b2dd7a6eca08f4306c2e27f0a11bd11ff22a2111675c2af0d0d84"),
    "llvm-zig-22.1.8-p1-x86_64-windows-msvc.zip": (LLVM, "03efd444580c3e588b75a7bc6aa14f37b37c89cae91116b8713d6465e162a6c8"),
    "llvm-zig-22.1.8-p1-aarch64-windows-msvc.zip": (LLVM, "0044ea6e93c60c02cdbecefb436677bf6cb3a755debf5fec94de70c9ea2ada34"),
    "ghr-0.11.1-linux-x64.tar.gz": (GHR, "8c781315c5503ffe736692da32d4373b92e241da3c93d889bf11e7ed3b94c56f"),
    "wasmtime-v52.0.0-x86_64-linux.tar.xz": (WASMTIME, "40b9eea23f28010d0de957433dd90bb55e00f985a130b96eb4c4255c8328dab7"),
}


def download(url: str, dest: Path, attempts: int = 4) -> str:
    """Download url to dest and return its SHA-256 hex digest, retrying transient failures."""
    for attempt in range(1, attempts + 1):
        digest = hashlib.sha256()
        try:
            with urllib.request.urlopen(url, timeout=60) as response, dest.open("wb") as out:
                while chunk := response.read(1024 * 1024):
                    digest.update(chunk)
                    out.write(chunk)
            return digest.hexdigest()
        except (urllib.error.URLError, TimeoutError, ConnectionError) as err:
            if attempt == attempts:
                raise
            log.warning("Attempt %d for %s failed: %s", attempt, url, err)
            time.sleep(2**attempt)
    raise AssertionError("unreachable")


def is_toolchain_binary(member: str) -> bool:
    """Whether member is in the bin/ directory of an archive with a single top-level directory."""
    parts = member.split("/")
    return len(parts) >= 2 and parts[1] == "bin"


def extract(archive: Path, out_dir: Path, exclude_bin: bool) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(out_dir, [m for m in zf.namelist() if not (exclude_bin and is_toolchain_binary(m))])
        return
    with tarfile.open(archive, mode="r:*") as tf:
        tf.extractall(
            out_dir,
            (m for m in tf if not (exclude_bin and is_toolchain_binary(m.name))),
            filter="data",
        )


def fetch(name: str, out_dir: Path, exclude_bin: bool = False) -> None:
    if name not in INPUTS:
        raise ValueError(f"{name!r} is not a pinned release input; add its SHA-256 to {Path(__file__).name}")
    base_url, expected = INPUTS[name]
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fetch-", dir=out_dir) as tmp:
        archive = Path(tmp) / name
        actual = download(base_url + name, archive)
        if actual != expected:
            raise ValueError(f"SHA-256 mismatch for {name}: expected {expected}, got {actual}")
        extract(archive, out_dir, exclude_bin)
    log.info("Fetched %s (sha256:%s)", name, actual)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("names", nargs="+", help="Pinned archive file names")
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--exclude-bin", action="store_true", help="Skip the archive's bin/ directory")
    args = parser.parse_args(argv)
    for name in args.names:
        fetch(name, args.out_dir, args.exclude_bin)


if __name__ == "__main__":
    sys.exit(main())
