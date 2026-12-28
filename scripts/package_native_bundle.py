#!/usr/bin/env python3
"""Package native wazig or wazigb (-Dflat -Dno-langref) into deterministic <flavor>-<target>.tzst archives."""

from __future__ import annotations

import argparse
import logging
from pathlib import Path
import shutil
import struct
import tempfile

import tzst

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
log = logging.getLogger(__name__)

VALID_FLAVORS = ("wazig", "wazigb")

NOTICE_PATH = Path(__file__).resolve().parent.parent / "src/link/Wasm/component/NOTICE"

FLAVOR_TARGETS: dict[str, tuple[str, ...]] = {
    "wazigb": ("x86_64-linux", "aarch64-linux", "aarch64-macos"),
    "wazig": (
        "x86_64-linux",
        "aarch64-linux",
        "aarch64-macos",
        "x86_64-macos",
        "x86_64-windows",
        "aarch64-windows",
    ),
}
ALL_TARGETS = (
    "x86_64-linux",
    "aarch64-linux",
    "aarch64-macos",
    "x86_64-macos",
    "x86_64-windows",
    "aarch64-windows",
)

TARGET_ELF_MACHINE: dict[str, int] = {
    "x86_64-linux": 62,  # EM_X86_64
    "aarch64-linux": 183,  # EM_AARCH64
}
ELF64_EHDR_STRUCT = struct.Struct("<16sHHIQQQIHHHHHH")
ET_EXEC = 2
ET_DYN = 3
PT_INTERP = 3

TARGET_MACHO_CPUTYPE: dict[str, int] = {
    "aarch64-macos": 0x0100000C,  # CPU_TYPE_ARM64
    "x86_64-macos": 0x01000007,  # CPU_TYPE_X86_64
}
MACHO64_HDR_STRUCT = struct.Struct("<IIIIIIII")
MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2

TARGET_PE_MACHINE: dict[str, int] = {
    "x86_64-windows": 0x8664,  # IMAGE_FILE_MACHINE_AMD64
    "aarch64-windows": 0xAA64,  # IMAGE_FILE_MACHINE_ARM64
}
PE32PLUS_OPT_MAGIC = 0x020B
IMAGE_FILE_EXECUTABLE_IMAGE = 0x0002
IMAGE_FILE_DLL = 0x2000

EXCLUDED_INSTALLED_EXTENSIONS = (
    ".expect",
    ".input",
    ".lzma",
    ".xz",
    ".tzif",
    ".tar",
    ".zip",
    ".idx",
    ".pack",
    ".ghr",
    ".minisig",
)

REQUIRED_COMMON_REL_MEMBERS = (
    "LICENSE",
    "NOTICE",
    "README.md",
    "lib/std/std.zig",
    "lib/compiler_rt.zig",
    "lib/c.zig",
    "lib/ubsan_rt.zig",
    "lib/compiler/Maker.zig",
    "lib/compiler/test_runner.zig",
    "lib/compiler/aro/aro.zig",
    "lib/zig.h",
    "lib/init/build.zig",
    "lib/libc/include/generic-musl/stdio.h",
    "lib/libc/include/generic-wasi/stdio.h",
    "lib/libc/include/generic-wasip2/netdb.h",
    "lib/libc/include/wazig-wasi/pthread.h",
    "lib/include/stddef.h",
    "lib/include/stdint.h",
)


def is_windows_target(target: str) -> bool:
    return target.endswith("-windows")


def exe_filename(flavor: str, target: str) -> str:
    return f"{flavor}.exe" if is_windows_target(target) else flavor


def bundle_name(flavor: str, target: str) -> str:
    return f"{flavor}-{target}"


def validate_flavor_and_target(flavor: str, target: str) -> None:
    if flavor not in VALID_FLAVORS:
        raise ValueError(f"Unsupported native flavor {flavor!r}; expected one of {VALID_FLAVORS}")
    allowed = FLAVOR_TARGETS[flavor]
    if target not in allowed:
        raise ValueError(f"Unsupported target {target!r} for flavor {flavor!r}; expected one of {allowed}")


def validate_static_elf64_binary(exe_path: Path, target: str) -> None:
    """Ensure exe_path is a static little-endian ELF64 executable matching target."""
    if target not in TARGET_ELF_MACHINE:
        raise ValueError(f"Unsupported ELF target {target!r}")
    if not exe_path.is_file():
        raise FileNotFoundError(f"Missing staged compiler binary: {exe_path}")

    with exe_path.open("rb") as f:
        ehdr_bytes = f.read(ELF64_EHDR_STRUCT.size)
        if len(ehdr_bytes) < ELF64_EHDR_STRUCT.size:
            raise ValueError(f"Binary {exe_path} is too small to be an ELF64 executable ({len(ehdr_bytes)} bytes)")

        (
            e_ident,
            e_type,
            e_machine,
            _e_version,
            _e_entry,
            e_phoff,
            _e_shoff,
            _e_flags,
            _e_ehsize,
            e_phentsize,
            e_phnum,
            _e_shentsize,
            _e_shnum,
            _e_shstrndx,
        ) = ELF64_EHDR_STRUCT.unpack(ehdr_bytes)

        if e_ident[:4] != b"\x7fELF":
            raise ValueError(f"Invalid ELF magic header in {exe_path}: {e_ident[:4]!r}")
        if e_ident[4] != 2 or e_ident[5] != 1 or e_ident[6] != 1:
            raise ValueError(f"Expected little-endian ELF64 v1 header in {exe_path}, got e_ident={e_ident[:7]!r}")
        if e_type not in (ET_EXEC, ET_DYN):
            raise ValueError(f"Expected ELF executable (ET_EXEC/ET_DYN) in {exe_path}, got e_type={e_type}")

        expected_machine = TARGET_ELF_MACHINE[target]
        if e_machine != expected_machine:
            raise ValueError(
                f"ELF e_machine mismatch for {target} in {exe_path}: expected {expected_machine}, got {e_machine}"
            )

        if e_phnum > 0:
            if e_phentsize < 56:
                raise ValueError(f"Invalid ELF64 program header entry size in {exe_path}: {e_phentsize}")
            f.seek(e_phoff)
            phdr_table = f.read(e_phnum * e_phentsize)
            if len(phdr_table) < e_phnum * e_phentsize:
                raise ValueError(f"Truncated ELF64 program header table in {exe_path}")
            for i in range(e_phnum):
                (p_type,) = struct.unpack_from("<I", phdr_table, i * e_phentsize)
                if p_type == PT_INTERP:
                    raise ValueError(f"Expected statically linked ELF binary in {exe_path}, found PT_INTERP segment")


def validate_macho64_binary(exe_path: Path, target: str) -> None:
    """Ensure exe_path is a 64-bit little-endian Mach-O executable matching target."""
    if target not in TARGET_MACHO_CPUTYPE:
        raise ValueError(f"Unsupported Mach-O target {target!r}")
    if not exe_path.is_file():
        raise FileNotFoundError(f"Missing staged compiler binary: {exe_path}")

    with exe_path.open("rb") as f:
        hdr_bytes = f.read(MACHO64_HDR_STRUCT.size)
    if len(hdr_bytes) < MACHO64_HDR_STRUCT.size:
        raise ValueError(f"Binary {exe_path} is too small to be a Mach-O 64-bit executable ({len(hdr_bytes)} bytes)")

    magic, cputype, _cpusubtype, filetype, _ncmds, _sizeofcmds, _flags, _reserved = MACHO64_HDR_STRUCT.unpack(hdr_bytes)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Invalid Mach-O 64-bit magic in {exe_path}: {magic:#x}")
    if filetype != MH_EXECUTE:
        raise ValueError(f"Expected Mach-O executable (MH_EXECUTE=2) in {exe_path}, got filetype={filetype}")
    expected_cpu = TARGET_MACHO_CPUTYPE[target]
    if cputype != expected_cpu:
        raise ValueError(
            f"Mach-O cputype mismatch for {target} in {exe_path}: expected {expected_cpu:#x}, got {cputype:#x}"
        )


def validate_pe64_binary(exe_path: Path, target: str) -> None:
    """Ensure exe_path is a PE32+ executable matching target."""
    if target not in TARGET_PE_MACHINE:
        raise ValueError(f"Unsupported PE target {target!r}")
    if not exe_path.is_file():
        raise FileNotFoundError(f"Missing staged compiler binary: {exe_path}")

    with exe_path.open("rb") as f:
        dos_hdr = f.read(0x40)
        if len(dos_hdr) < 0x40 or dos_hdr[:2] != b"MZ":
            raise ValueError(f"Invalid MZ DOS header in {exe_path}")
        (pe_offset,) = struct.unpack_from("<I", dos_hdr, 0x3C)
        f.seek(pe_offset)
        pe_hdr = f.read(26)

    if len(pe_hdr) < 26 or pe_hdr[:4] != b"PE\x00\x00":
        raise ValueError(f"Invalid PE signature in {exe_path} at offset {pe_offset:#x}")

    machine, _num_sections, _ts, _sym_ptr, _num_syms, opt_size, characteristics = struct.unpack_from("<HHIIIHH", pe_hdr, 4)
    (opt_magic,) = struct.unpack_from("<H", pe_hdr, 24)

    expected_machine = TARGET_PE_MACHINE[target]
    if machine != expected_machine:
        raise ValueError(
            f"PE machine mismatch for {target} in {exe_path}: expected {expected_machine:#x}, got {machine:#x}"
        )
    if opt_size < 2 or opt_magic != PE32PLUS_OPT_MAGIC:
        raise ValueError(f"Expected PE32+ optional header ({PE32PLUS_OPT_MAGIC:#x}) in {exe_path}, got {opt_magic:#x}")
    if not (characteristics & IMAGE_FILE_EXECUTABLE_IMAGE) or (characteristics & IMAGE_FILE_DLL):
        raise ValueError(f"Expected PE executable (not DLL) in {exe_path}, got characteristics={characteristics:#x}")


def validate_native_binary(exe_path: Path, target: str) -> None:
    if target in TARGET_ELF_MACHINE:
        validate_static_elf64_binary(exe_path, target)
    elif target in TARGET_MACHO_CPUTYPE:
        validate_macho64_binary(exe_path, target)
    elif target in TARGET_PE_MACHINE:
        validate_pe64_binary(exe_path, target)
    else:
        raise ValueError(f"Unsupported native target {target!r}")


def stage_native_bundle(stage_prefix: Path, bundle_dir: Path, flavor: str, target: str) -> None:
    """Stage zig[.exe] -> <flavor>[.exe], LICENSE, NOTICE, README.md, and full lib/ into bundle_dir."""
    if not stage_prefix.is_dir():
        raise FileNotFoundError(f"Missing stage prefix directory: {stage_prefix}")
    if (stage_prefix / "doc").exists():
        raise ValueError(f"Unexpected doc/ directory in {stage_prefix}; build with -Dno-langref")

    src_exe_name = "zig.exe" if is_windows_target(target) else "zig"
    dst_exe_name = exe_filename(flavor, target)
    exe_src = stage_prefix / src_exe_name
    if not exe_src.is_file():
        alt = stage_prefix / dst_exe_name
        if alt.is_file():
            exe_src = alt
    validate_native_binary(exe_src, target)

    lib_src = stage_prefix / "lib"
    if not lib_src.is_dir():
        raise FileNotFoundError(f"Missing flat lib/ directory in {stage_prefix}: {lib_src}")

    bundle_dir.mkdir(parents=True, exist_ok=True)
    exe_dst = bundle_dir / dst_exe_name
    shutil.copy2(exe_src, exe_dst)
    exe_dst.chmod(0o755)

    for top_file in ("LICENSE", "README.md"):
        src = stage_prefix / top_file
        if not src.is_file():
            raise FileNotFoundError(f"Missing required flat bundle file: {src}")
        shutil.copy2(src, bundle_dir / top_file)
    shutil.copyfile(NOTICE_PATH, bundle_dir / "NOTICE")

    lib_dst = bundle_dir / "lib"
    shutil.copytree(lib_src, lib_dst, symlinks=False)

    for path in lib_dst.rglob("*"):
        if not path.is_file():
            continue
        for ext in EXCLUDED_INSTALLED_EXTENSIONS:
            if path.name.endswith(ext):
                raise ValueError(f"Forbidden file extension {ext!r} found in staged library: {path}")


def create_tzst(staging_root: Path, name: str, archive_path: Path) -> None:
    """Create a deterministic .tzst archive with a window of at most 8 MiB, for ghr."""
    with tzst.writer(archive_path) as tf:
        tzst.add_tree(tf, staging_root / name, name)


def verify_bundle(archive_path: Path, flavor: str, target: str) -> list[str]:
    """Verify archive integrity and expected member layout."""
    validate_flavor_and_target(flavor, target)
    if not archive_path.is_file():
        raise FileNotFoundError(f"Missing archive: {archive_path}")
    tzst.check_window(archive_path)

    name = bundle_name(flavor, target)
    bundle_prefix = f"{name}/"
    dst_exe = exe_filename(flavor, target)
    unrenamed_exe = "zig.exe" if is_windows_target(target) else "zig"

    members: list[str] = []
    exe_mode: int | None = None

    with tzst.reader(archive_path) as tf:
        for info in tf:
            norm = info.name.strip().lstrip("./").rstrip("/")
            if not norm:
                continue
            members.append(norm)
            if norm == f"{bundle_prefix}{dst_exe}":
                exe_mode = info.mode

    member_set = set(members)
    for member in members:
        if member != name and not member.startswith(bundle_prefix):
            raise ValueError(f"Archive {archive_path} contains member outside {bundle_prefix}: {member}")
        if member.endswith((".ghr", ".minisig", ".sigstore.json")):
            raise ValueError(f"Archive {archive_path} must not contain sidecar/signature file: {member}")
        if member == f"{bundle_prefix}{unrenamed_exe}":
            raise ValueError(f"Archive {archive_path} must rename '{unrenamed_exe}' binary to '{dst_exe}'")
        if member == f"{bundle_prefix}doc" or member.startswith(f"{bundle_prefix}doc/"):
            raise ValueError(f"Archive {archive_path} must not include doc/ (-Dno-langref)")

    required = (dst_exe,) + REQUIRED_COMMON_REL_MEMBERS
    for rel in required:
        expected = f"{bundle_prefix}{rel}"
        if expected not in member_set:
            raise ValueError(f"Archive {archive_path} is missing required member {expected}")

    if exe_mode is None or (exe_mode & 0o111) == 0:
        raise ValueError(f"Archive {archive_path} binary {bundle_prefix}{dst_exe} is not executable (mode={exe_mode!r})")

    return members


def package_bundle(flavor: str, target: str, stage_prefix: Path, out_dir: Path) -> Path:
    """Stage and package <flavor>-<target>.tzst into out_dir."""
    validate_flavor_and_target(flavor, target)

    out_dir.mkdir(parents=True, exist_ok=True)
    for stale in out_dir.glob("*.minisig"):
        raise ValueError(f"Refusing to package while .minisig file exists in {out_dir}: {stale}")

    name = bundle_name(flavor, target)
    archive_path = out_dir / f"{name}.tzst"

    with tempfile.TemporaryDirectory(prefix=f"stage-{name}-", dir=out_dir) as tmp_dir:
        staging_root = Path(tmp_dir)
        stage_native_bundle(stage_prefix, staging_root / name, flavor, target)
        create_tzst(staging_root, name, archive_path)

    members = verify_bundle(archive_path, flavor, target)
    log.info(
        "Packaged %s (%d bytes, %d archive entries)",
        archive_path,
        archive_path.stat().st_size,
        len(members),
    )
    return archive_path


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--flavor", required=True, choices=VALID_FLAVORS, help="Native release flavor (wazig or wazigb)")
    parser.add_argument("--target", required=True, choices=ALL_TARGETS, help="Native target platform")
    parser.add_argument(
        "--stage-prefix",
        required=True,
        type=Path,
        help="Path to the -Dflat -Dno-langref stage prefix containing zig[.exe], lib/, LICENSE, and README.md",
    )
    parser.add_argument(
        "--out-dir",
        default=Path("dist"),
        type=Path,
        help="Output directory for <flavor>-<target>.tzst",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> None:
    args = parse_args(argv)
    package_bundle(args.flavor, args.target, args.stage_prefix, args.out_dir)


if __name__ == "__main__":
    main()
