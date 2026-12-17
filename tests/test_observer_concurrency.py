"""Observer exactly-once concurrency, driven only by the native observer.

R3 retired the Python reference implementation, so this test no longer imports
its journal/lock/transition primitives. The contract it proves is unchanged:

  * two (and three) independent observer processes contending on the SAME host
    state record the SAME real transition exactly once: one journal event, no
    duplicate sequence, no duplicate transitionId, no lingering checkpoint;
  * a second, settled run appends nothing;
  * the cross-process lock stays a root-owned regular file and a symlinked lock
    path is refused (defence against a pre-planted link).

The journal is read as data (``events-<n>.jsonl`` segments) instead of through
a second implementation.
"""
import json
import os
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OBSERVER = Path(os.environ.get(
    "RXA_OBSERVER_NATIVE", ROOT / "zig/zig-out/bin/rill-xray-agent-observer"))
CHECKPOINT_NAME = "pending-observation-transition.json"


def journal_events(history: Path):
    events = []
    if not history.is_dir():
        return events
    for segment in sorted(history.glob("events-*.jsonl")):
        for line in segment.read_text().splitlines():
            line = line.strip()
            if line:
                events.append(json.loads(line))
    return events


class ObserverConcurrencyTests(unittest.TestCase):
    def setUp(self):
        if not OBSERVER.is_file():
            self.fail(f"native observer missing: {OBSERVER}; build zig first")
        self._td = tempfile.TemporaryDirectory(prefix="rxa-conc-")
        self.root = Path(self._td.name)
        self.host = self.root / "host"
        (self.host / "conf/xray").mkdir(parents=True)
        (self.host / "conf/xray/config.json").write_text('{"inbounds":[]}')
        self.history = self.root / "history"
        self.out = self.root / "status" / "xray-observation.json"
        self.out.parent.mkdir(parents=True, exist_ok=True)
        self.checkpoint = self.out.parent / CHECKPOINT_NAME
        self.lock = self.out.parent / ".observer.lock"
        self.topology = self.out.parent / "route-topology.json"
        self.generation = self.root / "generation"

    def tearDown(self):
        self._td.cleanup()

    def env(self, lock=None):
        env = dict(os.environ)
        env["RILL_XRAY_HOST_ROOT"] = str(self.host)
        env["RILL_XRAY_AGENT_OUTPUT"] = str(self.out)
        env["RILL_XRAY_AGENT_HISTORY"] = str(self.history)
        env["RILL_XRAY_AGENT_LOCK"] = str(lock or self.lock)
        env["RILL_XRAY_AGENT_TOPOLOGY"] = str(self.topology)
        env["RILL_XRAY_AGENT_GENERATION"] = str(self.generation)
        return env

    def run_concurrent(self, count):
        processes = [subprocess.Popen([str(OBSERVER)], env=self.env(),
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                     for _ in range(count)]
        for proc in processes:
            _, err = proc.communicate(timeout=60)
            self.assertEqual(proc.returncode, 0, err)

    def assert_exactly_once(self, expected=1):
        events = journal_events(self.history)
        self.assertEqual(len(events), expected, events)
        self.assertEqual(events[0]["eventType"], "baseline_observed")
        ids = [e.get("transitionId") for e in events]
        self.assertEqual(len(ids), len(set(ids)), f"duplicate transitionId: {ids}")
        sequences = [e.get("sequence") for e in events]
        self.assertEqual(len(sequences), len(set(sequences)), f"duplicate sequence: {sequences}")
        self.assertFalse(self.checkpoint.exists(), "checkpoint must not linger")
        self.assertTrue(self.out.is_file())
        observed = json.loads(self.out.read_text())
        self.assertTrue(observed.get("xrayConfig", {}).get("present"), observed)

    def test_two_observers_same_transition_exactly_once(self):
        self.run_concurrent(2)
        self.assert_exactly_once(1)

    def test_three_observers_same_transition_exactly_once(self):
        self.run_concurrent(3)
        self.assert_exactly_once(1)

    def test_settled_second_run_appends_nothing(self):
        self.run_concurrent(2)
        self.assert_exactly_once(1)
        self.run_concurrent(1)
        self.assert_exactly_once(1)

    def test_observer_lock_is_regular_and_reusable(self):
        self.run_concurrent(1)
        self.assertTrue(self.lock.is_file())
        self.assertFalse(self.lock.is_symlink())
        # Re-acquirable: a second run opens the same lock path and succeeds.
        self.run_concurrent(1)
        self.assertTrue(self.lock.is_file())

    def test_observer_refuses_symlinked_lock(self):
        target = self.root / "lock-target"
        target.write_text("do-not-touch")
        planted = self.root / "planted.lock"
        planted.symlink_to(target)
        before = journal_events(self.history)
        proc = subprocess.run([str(OBSERVER)], env=self.env(lock=planted),
                              capture_output=True, timeout=60)
        self.assertNotEqual(proc.returncode, 0, "a symlinked lock must be refused")
        self.assertEqual(target.read_text(), "do-not-touch")
        self.assertEqual(journal_events(self.history), before)
        self.assertFalse(self.out.exists(), "refused run must not write an observation")


if __name__ == "__main__":
    unittest.main()
