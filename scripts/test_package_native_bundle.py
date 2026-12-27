from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import package_native_bundle as pkg
import tzst


def make_fake_elf64(e_machine: int, *, with_interp: bool = False) -> bytes:
    """Build a minimal ELF64 little-endian header with optional PT_INTERP program header."""
    e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
    phentsize = 56
    phdrs = [
        # PT_LOAD = 1
        struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, 128, 128, 0x1000),
    ]
    if with_interp:
        phdrs.append(struct.pack("<IIQQQQQQ", pkg.PT_INTERP, 4, 0, 0, 0, 16, 16, 1))
    ehdr = pkg.ELF64_EHDR_STRUCT.pack(
        e_ident,
        pkg.ET_EXEC,
        e_machine,
        1,
        0x401000,
        pkg.ELF64_EHDR_STRUCT.size,
        0,
        0,
        pkg.ELF64_EHDR_STRUCT.size,
        phentsize,
        len(phdrs),
        0,
        0,
        0,
    )
    return ehdr + b"".join(phdrs) + b"fake-elf64-code"


def make_fake_macho64(cputype: int, *, filetype: int = pkg.MH_EXECUTE) -> bytes:
    """Build a minimal little-endian 64-bit Mach-O header."""
    hdr = pkg.MACHO64_HDR_STRUCT.pack(pkg.MH_MAGIC_64, cputype, 0, filetype, 0, 0, 0, 0)
    return hdr + b"fake-macho64-code"


def make_fake_pe64(
    machine: int = 0x8664,
    *,
    opt_magic: int = pkg.PE32PLUS_OPT_MAGIC,
    characteristics: int = pkg.IMAGE_FILE_EXECUTABLE_IMAGE,
) -> bytes:
    """Build a minimal PE32+ executable header."""
    pe_offset = 0x80
    dos_hdr = bytearray(pe_offset)
    dos_hdr[0:2] = b"MZ"
    struct.pack_into("<I", dos_hdr, 0x3C, pe_offset)
    coff = struct.pack("<HHIIIHH", machine, 1, 0, 0, 0, 240, characteristics)
    opt = struct.pack("<H", opt_magic) + b"\x00" * 238
    return bytes(dos_hdr) + b"PE\x00\x00" + coff + opt + b"fake-pe64-code"


class PackageNativeBundleTests(unittest.TestCase):
    def make_fake_flat_prefix(
        self,
        root: Path,
        target: str = "x86_64-linux",
        *,
        exe_bytes: bytes | None = None,
        with_interp: bool = False,
    ) -> Path:
        prefix = root / f"stage3-{target}"
        prefix.mkdir(parents=True, exist_ok=True)

        if exe_bytes is None:
            if target in pkg.TARGET_ELF_MACHINE:
                exe_bytes = make_fake_elf64(pkg.TARGET_ELF_MACHINE[target], with_interp=with_interp)
            elif target in pkg.TARGET_MACHO_CPUTYPE:
                exe_bytes = make_fake_macho64(pkg.TARGET_MACHO_CPUTYPE[target])
            elif target in pkg.TARGET_PE_MACHINE:
                exe_bytes = make_fake_pe64(pkg.TARGET_PE_MACHINE[target])
            else:
                raise AssertionError(f"Unhandled target {target}")

        exe_name = "zig.exe" if pkg.is_windows_target(target) else "zig"
        exe = prefix / exe_name
        exe.write_bytes(exe_bytes)
        if not pkg.is_windows_target(target):
            exe.chmod(0o755)

        (prefix / "LICENSE").write_text("MIT License\n", encoding="utf-8")
        (prefix / "README.md").write_text("# Zig\n", encoding="utf-8")

        lib_dir = prefix / "lib"
        for rel in pkg.REQUIRED_COMMON_REL_MEMBERS:
            if not rel.startswith("lib/"):
                continue
            dst = prefix / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text(f"// {rel}\n", encoding="utf-8")

        # Native libc headers should be preserved in the full -Dflat lib/ bundle.
        glibc_hdr = lib_dir / "libc" / "include" / "x86_64-linux-gnu" / "gnu" / "stubs.h"
        glibc_hdr.parent.mkdir(parents=True, exist_ok=True)
        glibc_hdr.write_text("/* glibc stubs */\n", encoding="utf-8")
        return prefix

    def test_packages_wazigb_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "dist"
            for target in pkg.FLAVOR_TARGETS["wazigb"]:
                prefix = self.make_fake_flat_prefix(root, target=target)
                archive = pkg.package_bundle("wazigb", target, prefix, out_dir)
                bundle_name = f"wazigb-{target}"
                self.assertEqual(archive, out_dir / f"{bundle_name}.tzst")

                members = pkg.verify_bundle(archive, "wazigb", target)
                self.assertIn(f"{bundle_name}/wazigb", members)
                self.assertNotIn(f"{bundle_name}/zig", members)
                self.assertIn(f"{bundle_name}/LICENSE", members)
                self.assertIn(f"{bundle_name}/README.md", members)
                self.assertIn(f"{bundle_name}/lib/std/std.zig", members)
                self.assertIn(f"{bundle_name}/lib/libc/include/x86_64-linux-gnu/gnu/stubs.h", members)
                self.assertFalse(any(m.startswith(f"{bundle_name}/doc/") for m in members))
                self.assertEqual(list(out_dir.glob("*.minisig")), [])

    def test_packages_all_wazig_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "dist"
            for target in pkg.FLAVOR_TARGETS["wazig"]:
                prefix = self.make_fake_flat_prefix(root, target=target)
                archive = pkg.package_bundle("wazig", target, prefix, out_dir)
                bundle_name = f"wazig-{target}"
                expected_exe = "wazig.exe" if target.endswith("-windows") else "wazig"
                unrenamed = "zig.exe" if target.endswith("-windows") else "zig"

                self.assertEqual(archive, out_dir / f"{bundle_name}.tzst")
                members = pkg.verify_bundle(archive, "wazig", target)
                self.assertIn(f"{bundle_name}/{expected_exe}", members)
                self.assertNotIn(f"{bundle_name}/{unrenamed}", members)
                self.assertIn(f"{bundle_name}/LICENSE", members)
                self.assertIn(f"{bundle_name}/README.md", members)
                self.assertIn(f"{bundle_name}/lib/std/std.zig", members)
                self.assertEqual(list(out_dir.glob("*.minisig")), [])

            with tzst.reader(out_dir / "wazig-x86_64-windows.tzst") as tf:
                modes = {info.name: info.mode for info in tf}
            self.assertEqual(modes["wazig-x86_64-windows/wazig.exe"], 0o755)
            self.assertEqual(modes["wazig-x86_64-windows/lib"], 0o755)
            self.assertEqual(modes["wazig-x86_64-windows/lib/std/std.zig"], 0o644)

    def test_packages_with_python_zstd_without_zstd_command(self) -> None:
        try:
            from compression import zstd  # noqa: F401
        except ImportError:
            self.skipTest("needs Python 3.14 or later")
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(tzst, "zstd_command", return_value=None):
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="aarch64-windows")
            archive = pkg.package_bundle("wazig", "aarch64-windows", prefix, root / "dist")
            self.assertLessEqual(tzst.window_size(archive), tzst.MAX_WINDOW)
            self.assertIn("wazig-aarch64-windows/wazig.exe", pkg.verify_bundle(archive, "wazig", "aarch64-windows"))

    def test_rejects_window_larger_than_ghr_allows(self) -> None:
        try:
            from compression import zstd
        except ImportError:
            self.skipTest("needs Python 3.14 or later")
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "big-window.tzst"
            with zstd.open(archive, "wb", options={zstd.CompressionParameter.window_log: tzst.WINDOW_LOG + 1}) as f:
                f.write(b"x" * 1024)
            self.assertEqual(tzst.window_size(archive), 2 * tzst.MAX_WINDOW)
            with self.assertRaisesRegex(ValueError, "zstd window"):
                tzst.check_window(archive)

    def test_rejects_unsupported_targets_for_wazigb(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-macos")
            with self.assertRaisesRegex(ValueError, "Unsupported target 'x86_64-macos' for flavor 'wazigb'"):
                pkg.package_bundle("wazigb", "x86_64-macos", prefix, root / "dist")

    def test_rejects_wrong_elf_architecture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-linux")
            with self.assertRaisesRegex(ValueError, "e_machine mismatch"):
                pkg.package_bundle("wazigb", "aarch64-linux", prefix, root / "dist")

    def test_rejects_dynamically_linked_elf_with_pt_interp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-linux", with_interp=True)
            with self.assertRaisesRegex(ValueError, "PT_INTERP"):
                pkg.package_bundle("wazig", "x86_64-linux", prefix, root / "dist")

    def test_rejects_wrong_macho_architecture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="aarch64-macos")
            with self.assertRaisesRegex(ValueError, "Mach-O cputype mismatch"):
                pkg.package_bundle("wazig", "x86_64-macos", prefix, root / "dist")

    def test_rejects_wrong_pe_architecture_and_dll(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad_arch = self.make_fake_flat_prefix(
                root / "bad_arch",
                target="x86_64-windows",
                exe_bytes=make_fake_pe64(machine=0xAA64),
            )
            with self.assertRaisesRegex(ValueError, "PE machine mismatch"):
                pkg.package_bundle("wazig", "x86_64-windows", bad_arch, root / "dist1")

            bad_dll = self.make_fake_flat_prefix(
                root / "bad_dll",
                target="x86_64-windows",
                exe_bytes=make_fake_pe64(characteristics=pkg.IMAGE_FILE_EXECUTABLE_IMAGE | pkg.IMAGE_FILE_DLL),
            )
            with self.assertRaisesRegex(ValueError, "not DLL"):
                pkg.package_bundle("wazig", "x86_64-windows", bad_dll, root / "dist2")

    def test_rejects_unexpected_doc_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-linux")
            (prefix / "doc").mkdir()
            (prefix / "doc" / "langref.html").write_text("<html/>\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "Unexpected doc/ directory"):
                pkg.package_bundle("wazigb", "x86_64-linux", prefix, root / "dist")

    def test_rejects_excluded_testdata_extension_in_lib(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-linux")
            (prefix / "lib" / "std" / "bad.tzif").write_bytes(b"tzif")
            with self.assertRaisesRegex(ValueError, "Forbidden file extension"):
                pkg.package_bundle("wazig", "x86_64-linux", prefix, root / "dist")

    def test_rejects_stale_minisig_in_out_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = self.make_fake_flat_prefix(root, target="x86_64-linux")
            out_dir = root / "dist"
            out_dir.mkdir(parents=True)
            (out_dir / "wazigb-x86_64-linux.tzst.minisig").write_text("sig\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "minisig"):
                pkg.package_bundle("wazigb", "x86_64-linux", prefix, out_dir)


if __name__ == "__main__":
    unittest.main()
