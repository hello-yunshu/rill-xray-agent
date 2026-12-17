#!/usr/bin/env python3
"""Native black-box matrix for the production Apply executor.

Set RXA_APPLY_NATIVE to the isolated `-Dapply-test-hooks` build. The request,
managed config, release manifest and root policy are produced with the Python
reference helpers (contract fixtures only, never a behavioural oracle): every
decision below is taken by the native binary.

Covers: valid manual commit, release gate closed, corrupted generation,
restart failure rollback, unfinished-transaction recovery refusal and spool
symlink rejection -- with byte-level assertions on the managed config,
generation, transaction area and spool.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rxa_test_support import file_sha256, request_digest  # noqa: E402  (test-only helpers)

NATIVE = os.environ.get("RXA_APPLY_NATIVE")
# Optional: point at a real Xray build to prove the committed config is valid
# for the actual server as well as for the isolated fixture.
REAL_XRAY = os.environ.get("RXA_REAL_XRAY")
MANAGED_ID = "route-managed-0001"


def managed_tag(managed_id: str) -> str:
    import hashlib
    return "rill-managed-" + hashlib.sha256(managed_id.encode()).hexdigest()[:24]


def managed_config_bytes() -> bytes:
    return json.dumps({
        "log": {"loglevel": "warning"},
        "routing": {
            "rules": [
                {"type": "field", "domain": ["user.example.com"],
                 "outboundTag": "direct"},
                {"tag": managed_tag(MANAGED_ID), "type": "field",
                 "domain": ["managed.example.com"], "outboundTag": "proxy"},
            ],
        },
    }, sort_keys=True, separators=(",", ":")).encode()


FAKE_XRAY = """#!/bin/sh
# Isolated xray fixture: real argument shape, deterministic outcome.
here=$(dirname "$0")
case "$1" in
  run)
    shift
    cfg=''
    while [ $# -gt 0 ]; do
      case "$1" in
        -config) shift; cfg=$1 ;;
      esac
      shift
    done
    [ -f "$here/fail-pretest" ] && exit 1
    [ -s "$cfg" ] || exit 1
    exit 0
    ;;
  restart)
    if [ -f "$here/fail-restart-once" ]; then
      rm -f "$here/fail-restart-once"
      exit 1
    fi
    [ -f "$here/fail-restart" ] && exit 1
    exit 0
    ;;
esac
exit 1
"""


class ApplyCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not NATIVE or not Path(NATIVE).is_file():
            raise unittest.SkipTest("set RXA_APPLY_NATIVE to the apply hook build")

    def setUp(self):
        self.td = Path(tempfile.mkdtemp(prefix="rxa-apply-native-"))
        self.state = self.td / "state"
        self.txn = self.td / "txn"
        self.spool = self.td / "spool"
        self.spool.mkdir(parents=True)
        self.managed = self.td / "managed.json"
        self.managed.write_bytes(managed_config_bytes())
        self.xray = self.td / "fake-xray"
        self.xray.write_text(FAKE_XRAY)
        self.xray.chmod(0o755)
        self.caps = self.td / "caps.json"
        self.write_caps(True)
        self.root = self.td / "root"
        # Root-owned execution policy fixture: mode change then stage change,
        # so executionEpoch is 2 (the retired reference policy bumped once per
        # transition). Written as data on purpose: the test must not depend on
        # a second implementation of the policy state machine.
        self.root.mkdir(parents=True, exist_ok=True)
        self.execution_epoch = 2
        (self.root / "execution-policy.json").write_text(json.dumps({
            "schemaVersion": 1,
            "executionEpoch": self.execution_epoch,
            "autoConfirmed": False,
            "autoConfirmedAtEpochSeconds": None,
            "mode": "normal",
            "routeStage": "assist",
        }))
        self.projection = self.td / "proj" / "execution-policy.json"
        self.generation = self.state / "generation"

    def write_caps(self, released: bool) -> None:
        self.caps.write_text(json.dumps({
            "schemaVersion": 1,
            "features": {
                "routeAssist": {"supported": True, "released": released},
                "boundedAuto": {"supported": True, "released": released},
            },
        }))

    def request(self, **over):
        req = {
            "schemaVersion": 2,
            "recommendationId": "rec-apply-native-0001",
            "createdAtEpochSeconds": 1000,
            "expiresAtEpochSeconds": 9999999999,
            "configurationGeneration": self.current_generation(),
            "executionEpoch": self.execution_epoch,
            "sourceConfigSha256": file_sha256(self.managed),
            "planSha256": "aa" * 32,
            "recommendationType": "no-recommendation",
            "semanticFingerprint": "rec-apply-native-0001",
            "policySnapshotDigest": "bb" * 32,
            "applyType": "manual",
            "mode": "normal",
            "effectiveStage": "assist",
            "releaseSnapshot": {
                "routeAssist": {"supported": True, "released": True},
                "boundedAuto": {"supported": True, "released": True},
            },
            "operations": [{
                "op": "routingRule.insert",
                "managedScope": True,
                "params": {
                    "managedRuleId": MANAGED_ID,
                    "position": 1,
                    "selectorType": "domain",
                    "selectorValue": ["new.example.com"],
                    "outboundTag": "proxy",
                },
            }],
            "requestSha256": "",
        }
        req.update(over)
        req["requestSha256"] = request_digest(req)
        return req

    def current_generation(self) -> int:
        try:
            return int(self.generation.read_text().strip())
        except FileNotFoundError:
            return 0
        except ValueError:
            return -1

    def stage(self, request) -> None:
        (self.spool / "apply.json").write_text(json.dumps(request, sort_keys=True))

    def run_apply(self):
        argv = [
            NATIVE,
            "--state-root", str(self.state),
            "--txn-root", str(self.txn),
            "--spool-dir", str(self.spool),
            "--managed-config", str(self.managed),
            "--release-capabilities", str(self.caps),
            "--root-dir", str(self.root),
            "--projection", str(self.projection),
            "--generation", str(self.generation),
            "--xray-bin", str(self.xray),
        ]
        env = dict(os.environ)
        env["RILL_APPLY_TEST_PROCESS"] = "1"
        env["RILL_TEST_NOW_EPOCH_SECONDS"] = "1000"
        proc = subprocess.run(argv, env=env, text=True, capture_output=True, timeout=120)
        try:
            return proc, json.loads(proc.stdout)
        except Exception as exc:  # pragma: no cover - diagnostic only
            self.fail(f"non-JSON apply output rc={proc.returncode} "
                      f"stdout={proc.stdout!r} stderr={proc.stderr!r}: {exc}")

    def tearDown(self):
        import shutil
        shutil.rmtree(self.td, ignore_errors=True)

    # ------------------------------------------------------------------ cases
    def test_01_manual_commit_changes_live_config_and_generation(self):
        before = self.managed.read_bytes()
        self.stage(self.request())
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "committed", json.dumps(out))
        after = self.managed.read_bytes()
        self.assertNotEqual(before, after, "managed config must change on commit")
        live = json.loads(after)
        tags = [rule.get("tag") for rule in live["routing"]["rules"]]
        self.assertIn(managed_tag(MANAGED_ID), tags)
        # Existing operator rule is preserved.
        self.assertEqual(live["routing"]["rules"][0]["domain"], ["user.example.com"])
        self.assertEqual(out["nextConfigurationGeneration"], 1)
        self.assertEqual(self.current_generation(), 1)
        self.assertTrue((self.spool / "apply.done").exists())
        workdirs = [p for p in self.txn.iterdir() if p.is_dir() and not p.name.startswith(".")]
        self.assertEqual(len(workdirs), 1)
        for name in ("state.json", "result.json", "receipt.json", "commit-bundle.json"):
            self.assertTrue((workdirs[0] / name).is_file(), name)
        if REAL_XRAY:
            real = subprocess.run(
                [REAL_XRAY, "run", "-test", "-config", str(self.managed)],
                text=True, capture_output=True, timeout=120,
            )
            self.assertEqual(real.returncode, 0,
                             f"real Xray rejected the committed config: {real.stdout}{real.stderr}")

    def test_02_release_gate_closed_writes_nothing(self):
        self.write_caps(False)
        before = self.managed.read_bytes()
        self.stage(self.request())
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "blocked")
        self.assertIn("feature_not_released", out["blockedBy"])
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertFalse(self.generation.exists())
        self.assertFalse(self.txn.exists() and any(self.txn.iterdir()))
        self.assertTrue((self.spool / "apply.done").exists())

    def test_03_corrupt_generation_blocks_without_writes(self):
        self.state.mkdir(parents=True, exist_ok=True)
        self.generation.write_text("not-a-number\n")
        before = self.managed.read_bytes()
        # The request itself claims the legitimate initial generation; the
        # executor must refuse to guess when the file cannot be parsed.
        self.stage(self.request(configurationGeneration=0))
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "blocked", json.dumps(out))
        self.assertIn("generation_unavailable", out["blockedBy"])
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertEqual(self.generation.read_text().strip(), "not-a-number")
        self.assertFalse(self.txn.exists() and any(self.txn.iterdir()))

    def test_04_restart_failure_rolls_back_bytes_and_generation(self):
        before = self.managed.read_bytes()
        # First restart (after apply) fails, the rollback restart succeeds.
        (self.td / "fail-restart-once").write_text("1")
        self.stage(self.request())
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "rolledBack", json.dumps(out))
        self.assertEqual(self.managed.read_bytes(), before, "live bytes must be restored")
        self.assertEqual(self.current_generation(), 0)
        self.assertFalse((self.spool / "apply.json").exists())

    def test_04b_rollback_restart_failure_is_reported_unverified(self):
        before = self.managed.read_bytes()
        (self.td / "fail-restart").write_text("1")
        self.stage(self.request())
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "rejected", json.dumps(out))
        self.assertIn("RollbackUnverified", out["blockedBy"])
        # Bytes are still restored even when the service state is uncertain.
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertEqual(self.current_generation(), 0)

    def test_05_unfinished_transaction_refuses_new_request(self):
        before = self.managed.read_bytes()
        work = self.txn / ("0" * 64)
        work.mkdir(parents=True)
        (work / "state.json").write_text(json.dumps({"schemaVersion": 1, "state": "applying"}))
        self.stage(self.request())
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "blocked")
        self.assertIn("recovery_required", out["blockedBy"])
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertFalse(self.generation.exists())

    def test_06_spool_symlink_is_rejected(self):
        before = self.managed.read_bytes()
        target = self.td / "elsewhere.json"
        target.write_text(json.dumps(self.request()))
        (self.spool / "apply.json").symlink_to(target)
        proc, out = self.run_apply()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(out["status"], "rejected")
        self.assertEqual(self.managed.read_bytes(), before)
        self.assertFalse(self.generation.exists())
        self.assertTrue((self.spool / "apply.json").is_symlink(),
                        "the unsafe spool entry must not be consumed")


if __name__ == "__main__":
    unittest.main()
