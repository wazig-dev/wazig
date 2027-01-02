import hashlib
import io
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import fetch_release_input


class FetchReleaseInputTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.name = "tool.tar.xz"
        archive = self.root / self.name
        with tarfile.open(archive, "w:xz") as tf:
            for member in ("tool/bin/llc", "tool/lib/libLLVM.a"):
                info = tarfile.TarInfo(member)
                info.size = 1
                tf.addfile(info, io.BytesIO(b"x"))
        self.digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.base_url = self.root.as_uri() + "/"

    def fetch(self, digest: str) -> Path:
        out_dir = self.root / "out"
        with mock.patch.dict(fetch_release_input.INPUTS, {self.name: (self.base_url, digest)}):
            fetch_release_input.fetch(self.name, out_dir)
        return out_dir

    def test_extracts_everything(self) -> None:
        out_dir = self.fetch(self.digest)
        self.assertTrue((out_dir / "tool/bin/llc").is_file())
        self.assertTrue((out_dir / "tool/lib/libLLVM.a").is_file())
        self.assertEqual([p.name for p in out_dir.iterdir()], ["tool"])

    def test_mismatched_digest_extracts_nothing(self) -> None:
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            self.fetch("0" * 64)
        self.assertEqual(list((self.root / "out").iterdir()), [])

    def test_rejects_unpinned_input(self) -> None:
        with self.assertRaisesRegex(ValueError, "not a pinned release input"):
            fetch_release_input.fetch("unknown.tar.xz", self.root / "out")


if __name__ == "__main__":
    unittest.main()
