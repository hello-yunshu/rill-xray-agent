import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT / "integrations/xray_bash_onekey/repository_files"
PAYLOAD = REPO / "rill_payload/systemd"


class SystemdContractTests(unittest.TestCase):
    def test_root_systemd_mirror_matches_payload(self):
        root_units = {p.name: p.read_bytes() for p in (ROOT / "systemd").iterdir() if p.is_file()}
        payload_units = {p.name: p.read_bytes() for p in PAYLOAD.iterdir() if p.is_file()}
        self.assertEqual(root_units, payload_units)

    def test_installed_apply_unit_carries_managed_config_and_write_path(self):
        unit = (REPO / "systemd/rill-xray-agent-apply.service").read_text()
        self.assertIn("Environment=RILL_MANAGED_CONFIG=", unit)
        self.assertIn("/conf/xray/config.json", unit)
        write_paths = unit.split("ReadWritePaths=", 1)[1].splitlines()[0]
        self.assertIn("/conf/xray", write_paths)

    def test_installed_observer_units_watch_host_xray_config(self):
        for name in (
            "rill-xray-agent-xray-observe.service",
            "rill-xray-agent-xray-observe.path",
            "rill-xray-agent-xray-observe.timer",
        ):
            self.assertTrue((REPO / "systemd" / name).is_file(), name)
        path_unit = (REPO / "systemd/rill-xray-agent-xray-observe.path").read_text()
        self.assertIn("/conf/xray/config.json", path_unit)

    def test_auto_evaluate_orders_after_runtime_directory_owner(self):
        for base in (REPO / "systemd", ROOT / "systemd"):
            unit = (base / "rill-xray-agent-auto-evaluate.service").read_text()
            self.assertIn("Requires=rill-xray-agent-runtime.service", unit)
            self.assertIn("After=local-fs.target rill-xray-agent-runtime.service", unit)

    def test_runtime_directories_are_not_world_readable(self):
        for base in (REPO / "systemd", ROOT / "systemd"):
            unit = (base / "rill-xray-agent-runtime.service").read_text()
            self.assertIn("RuntimeDirectoryMode=0750", unit)
            self.assertIn("StateDirectoryMode=0750", unit)


if __name__ == "__main__":
    unittest.main()
