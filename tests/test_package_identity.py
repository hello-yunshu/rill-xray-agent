import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class Tests(unittest.TestCase):
    def test_identity(self):
        # Derive the expected version from the single version source
        # (python/rill_xray_agent/__init__.py::__version__) so the identity
        # check never drifts from the real package version.
        init = (ROOT / "python/rill_xray_agent/__init__.py").read_text()
        m = re.search(r'^__version__\s*=\s*"([^"]+)"', init, re.M)
        self.assertIsNotNone(m, "missing __version__ in __init__.py")
        self.assertEqual((ROOT / "VERSION").read_text().strip(), m.group(1))
        self.assertTrue((ROOT / "bin/rill-xray-agent").is_file())
        self.assertTrue((ROOT / "python/rill_xray_agent/runtime_service.py").is_file())

    def test_default_is_fail_closed(self):
        data = json.loads((ROOT / "config/default.json").read_text())
        self.assertEqual(data["mode"], "observe-only")
        self.assertFalse(data["routeAssistEnabled"])
        self.assertFalse(data["boundedAutoAllowed"])

    def test_forbidden_identity_is_absent(self):
        token = "i" + "d" + "l" + "e" + "l" + "e" + "o"
        identity_root = ROOT / "integrations/xray_bash_onekey"
        for path in ROOT.rglob("*"):
            if "__pycache__" in path.parts or path.suffix in {".pyc", ".pyo"}:
                continue
            if ".worktrees" in path.parts or (".zig-cache" in path.parts or "zig-out" in path.parts):
                continue
            if path == identity_root or identity_root in path.parents:
                continue
            if path.is_file() and path.suffix == ".log" and "qualification" in path.parts:
                continue
            # P0-5: route_executor.py is the SINGLE core module that hardcodes
            # the host contract (its DEFAULT_MANAGED_CONFIG_PATH) — the single
            # live truth, checked verbatim by test_observer_real_paths and
            # forbidden in every other core module. Exempt it here exactly like
            # the integration tree so the package-wide identity scan matches
            # that same rule.
            if path == ROOT / "python/rill_xray_agent/route_executor.py":
                continue
            self.assertNotIn(token, path.as_posix().lower())
            if path.is_file() and path.name != "PACKAGE_SHA256SUMS":
                self.assertNotIn(token, path.read_text(errors="ignore").lower(), str(path))


if __name__ == "__main__":
    unittest.main()
