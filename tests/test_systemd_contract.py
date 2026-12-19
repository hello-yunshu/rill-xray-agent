import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT / "integrations/xray_bash_onekey/repository_files"
PAYLOAD = REPO / "rill_payload/systemd"


class SystemdContractTests(unittest.TestCase):
    def test_root_systemd_mirror_matches_payload_and_repository(self):
        root_units = {p.name: p.read_bytes() for p in (ROOT / "systemd").iterdir() if p.is_file()}
        payload_units = {p.name: p.read_bytes() for p in PAYLOAD.iterdir() if p.is_file()}
        repo_units = {p.name: p.read_bytes() for p in (REPO / "systemd").iterdir() if p.is_file()}
        self.assertEqual(root_units, payload_units)
        self.assertEqual(root_units, repo_units)

    def test_apply_unit_carries_managed_config_and_write_path(self):
        unit = (REPO / "systemd/rill-xray-agent-apply.service").read_text()
        self.assertIn("Environment=RILL_MANAGED_CONFIG=/etc/idleleo/conf/xray/config.json", unit)
        self.assertIn("/etc/idleleo/conf/xray", unit.split("ReadWritePaths=", 1)[1].splitlines()[0])

    def test_auto_evaluate_orders_after_runtime_directory_owner(self):
        unit = (REPO / "systemd/rill-xray-agent-auto-evaluate.service").read_text()
        self.assertIn("Requires=rill-xray-agent-runtime.service", unit)
        self.assertIn("After=local-fs.target rill-xray-agent-runtime.service", unit)

    def test_runtime_directories_are_not_world_readable(self):
        unit = (REPO / "systemd/rill-xray-agent-runtime.service").read_text()
        self.assertIn("RuntimeDirectoryMode=0750", unit)
        self.assertIn("StateDirectoryMode=0750", unit)


if __name__ == "__main__":
    unittest.main()
