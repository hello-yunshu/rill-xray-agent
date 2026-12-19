import tempfile
import unittest
from pathlib import Path

from scripts import build_qualification_subject as subject


class QualificationSubjectTests(unittest.TestCase):
    def test_native_harness_files_all_exist(self):
        files = subject.collect_files(list(subject.RILL_HARNESS_FILES), subject.ROOT)
        self.assertTrue(files)
        self.assertTrue(any(p.name == "run_native_tests.py" for p in files))
        self.assertFalse(any(p.name == "run_python_tests.py" for p in files))

    def test_native_subject_is_deterministic_with_fake_xray_tree(self):
        with tempfile.TemporaryDirectory() as td:
            xray = Path(td)
            (xray / "scripts").mkdir()
            (xray / ".github/workflows").mkdir(parents=True)
            (xray / ".github/test").mkdir()
            (xray / "assets").mkdir()
            (xray / "rill_payload").mkdir()
            (xray / "systemd").mkdir()
            (xray / "install.sh").write_text("#!/bin/sh\n")
            (xray / "scripts/rill_xray_agent_bootstrap.sh").write_text("#!/bin/sh\n")
            (xray / "assets/rill-xray-agent-xray-bundle.tar.gz").write_bytes(b"fixture")
            (xray / "rill_payload/config.json").write_text("{}\n")
            (xray / "systemd/unit.service").write_text("[Unit]\n")
            for rel in subject.XRAY_HARNESS_WORKFLOWS:
                (xray / rel).write_text("name: fixture\n")
            (xray / ".github/test/test_rill_fixture.sh").write_text("#!/bin/sh\n")
            first = subject.build_subject(xray, "a" * 40, "b" * 40)
            second = subject.build_subject(xray, "c" * 40, "d" * 40)
            self.assertEqual(first["subjectId"], second["subjectId"])
            self.assertEqual(first["rill"]["bundleSha256"], subject.sha256_file(subject.BUNDLE))
            self.assertEqual(first["xray"]["installShSha256"], subject.sha256_bytes(b"#!/bin/sh\n"))


if __name__ == "__main__":
    unittest.main()
