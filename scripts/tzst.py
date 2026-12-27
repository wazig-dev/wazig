"""Write and read the .tzst (zstd-compressed tar) archives that wazig releases ship.

The `zstd` command is used when it is on PATH. Otherwise Python 3.14's `compression.zstd` is,
for hosts such as GitHub's windows-11-arm runner that have Python but no `zstd`.
"""

from __future__ import annotations

from collections.abc import Iterator
import contextlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tarfile

LEVEL = 19
# ghr decompresses with an 8 MiB window, so an archive must not need a larger one.
WINDOW_LOG = 23
MAX_WINDOW = 1 << WINDOW_LOG
ZSTD_MAGIC = 0xFD2FB528


def zstd_command() -> str | None:
    return shutil.which("zstd")


def _python_zstd():
    try:
        from compression import zstd
    except ImportError as e:
        raise RuntimeError("Install zstd, or use Python 3.14 or later, to handle .tzst archives") from e
    return zstd


def normalize(info: tarfile.TarInfo) -> tarfile.TarInfo:
    """Drop ownership and times, and keep only whether a file is executable."""
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = 0
    info.pax_headers = {}
    info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
    return info


def add_tree(tf: tarfile.TarFile, path: Path, arcname: str) -> None:
    """Add path, and everything under it in name order, so that archives are reproducible."""
    tf.add(path, arcname=arcname, recursive=False, filter=normalize)
    if path.is_dir() and not path.is_symlink():
        for child in sorted(path.iterdir(), key=lambda p: p.name):
            add_tree(tf, child, f"{arcname}/{child.name}")


@contextlib.contextmanager
def writer(archive_path: Path) -> Iterator[tarfile.TarFile]:
    """Yield a streaming tar writer whose output is compressed into archive_path."""
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    zstd = zstd_command()
    if zstd is not None:
        cmd = [zstd, f"-{LEVEL}", f"--zstd=wlog={WINDOW_LOG}", "-T0", "-q", "-f", "-o", str(archive_path)]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE) as proc:
            assert proc.stdin is not None
            with tarfile.open(fileobj=proc.stdin, mode="w|", format=tarfile.PAX_FORMAT) as tf:
                yield tf
            proc.stdin.close()
        if proc.returncode != 0:
            raise RuntimeError(f"zstd exited with status {proc.returncode}")
        return

    pyzstd = _python_zstd()
    param = pyzstd.CompressionParameter
    options = {param.compression_level: LEVEL, param.window_log: WINDOW_LOG}
    if param.nb_workers.bounds()[1] > 0:
        options[param.nb_workers] = os.cpu_count() or 1
    with pyzstd.open(archive_path, "wb", options=options) as f:
        with tarfile.open(fileobj=f, mode="w|", format=tarfile.PAX_FORMAT) as tf:
            yield tf


@contextlib.contextmanager
def reader(archive_path: Path) -> Iterator[tarfile.TarFile]:
    """Yield a streaming tar reader for archive_path. The whole archive is decompressed and checked."""
    zstd = zstd_command()
    if zstd is not None:
        with subprocess.Popen([zstd, "-dcq", str(archive_path)], stdout=subprocess.PIPE) as proc:
            assert proc.stdout is not None
            with tarfile.open(fileobj=proc.stdout, mode="r|") as tf:
                yield tf
            proc.stdout.read()
            proc.stdout.close()
        if proc.returncode != 0:
            raise RuntimeError(f"zstd exited with status {proc.returncode} while reading {archive_path}")
        return

    pyzstd = _python_zstd()
    with pyzstd.open(archive_path, "rb") as f:
        with tarfile.open(fileobj=f, mode="r|") as tf:
            yield tf
        while f.read(1 << 20):
            pass


def window_size(archive_path: Path) -> int:
    """Return the window size that the first zstd frame of archive_path needs."""
    with archive_path.open("rb") as f:
        header = f.read(18)
    if len(header) < 6 or struct.unpack_from("<I", header)[0] != ZSTD_MAGIC:
        raise ValueError(f"{archive_path} does not start with a zstd frame")
    descriptor = header[4]
    if not descriptor & 0x20:
        exponent, mantissa = header[5] >> 3, header[5] & 7
        base = 1 << (10 + exponent)
        return base + (base >> 3) * mantissa
    # A single-segment frame has no window descriptor; its window is its content size.
    offset = 5 + (0, 1, 2, 4)[descriptor & 3]
    size_bytes = (1, 2, 4, 8)[descriptor >> 6]
    size = int.from_bytes(header[offset : offset + size_bytes], "little")
    return size + 256 if size_bytes == 2 else size


def check_window(archive_path: Path) -> None:
    size = window_size(archive_path)
    if size > MAX_WINDOW:
        raise ValueError(f"{archive_path} needs a {size}-byte zstd window; ghr allows {MAX_WINDOW}")
