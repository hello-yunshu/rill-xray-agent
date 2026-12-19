import os
import unittest
from pathlib import Path

from scripts.verify_package_sums import content_digest

ROOT = Path(__file__).resolve().parents[1]


class PackageSumLineEndingTests(unittest.TestCase):
    def test_source_launchers_are_executable(self):
        for path in (ROOT / "bin").glob("rill-xray-agent*"):
            self.assertTrue(os.access(path, os.X_OK), path)

    def test_text_digest_is_stable_across_lf_and_crlf(self):
        self.assertEqual(content_digest(b"first\nsecond\n"), content_digest(b"first\r\nsecond\r\n"))

    def test_binary_digest_preserves_crlf_bytes(self):
        self.assertNotEqual(content_digest(b"\x00first\nsecond\n"), content_digest(b"\x00first\r\nsecond\r\n"))


if __name__ == "__main__":
    unittest.main()
