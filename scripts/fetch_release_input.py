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
LLVM = "https://github.com/wazig-dev/llvm/releases/download/v22.1.8-wazig.1/"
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
    "llvm-22.1.8-wazig.1-x86_64-linux.tar.xz": (LLVM, "5286a8915baab10785abe14b3c71c0ec8d1ae7f73df00029db138f306e849895"),
    "llvm-22.1.8-wazig.1-aarch64-linux.tar.xz": (LLVM, "8ea5903e51a95e5d2403027d4e11572ff8f97874533091729bd7c97acd7ead38"),
    "llvm-22.1.8-wazig.1-x86_64-macos.tar.xz": (LLVM, "0809778f82cdca7c752a8f7128291c3dfb76a3135fdd2827d120dbdd68d756a2"),
    "llvm-22.1.8-wazig.1-aarch64-macos.tar.xz": (LLVM, "0b53c7af31a0d2fee03468ee527ec222fa6a3fcff0951f44ca75d87235072940"),
    "llvm-22.1.8-wazig.1-x86_64-windows-msvc.zip": (LLVM, "b761088fb9fa95fafab2219bc5d4a9d6566f89f835a98685fdef52b3425a8ff5"),
    "llvm-22.1.8-wazig.1-aarch64-windows-msvc.zip": (LLVM, "406848f1fc9e70fbf4cd5deb20c6324fef8085103d012dfafc1f45e9cb87c4e9"),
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


def extract(archive: Path, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(out_dir)
        return
    with tarfile.open(archive, mode="r:*") as tf:
        tf.extractall(out_dir, filter="data")


def fetch(name: str, out_dir: Path) -> None:
    if name not in INPUTS:
        raise ValueError(f"{name!r} is not a pinned release input; add its SHA-256 to {Path(__file__).name}")
    base_url, expected = INPUTS[name]
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fetch-", dir=out_dir) as tmp:
        archive = Path(tmp) / name
        actual = download(base_url + name, archive)
        if actual != expected:
            raise ValueError(f"SHA-256 mismatch for {name}: expected {expected}, got {actual}")
        extract(archive, out_dir)
    log.info("Fetched %s (sha256:%s)", name, actual)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("names", nargs="+", help="Pinned archive file names")
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args(argv)
    for name in args.names:
        fetch(name, args.out_dir)


if __name__ == "__main__":
    sys.exit(main())
