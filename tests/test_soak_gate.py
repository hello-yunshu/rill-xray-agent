#!/usr/bin/env python3
"""Fast negative tests for the soak acceptance gate (RX-FINAL-06).

A load run may only be quoted as a pass when it actually finished: the runtime
must still be alive, the request/duration budget must be met, the samples must
be there and nothing may have failed. These tests pin that contract, including
the dangerous case "the runtime died early but every completed request
succeeded" which previously looked like a pass because only ``failures`` was
checked.

The integration cases use the committed x86_64 asset runtime and stay tiny
(hundreds of requests) so they run in seconds; they never restart the long
soak.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

import soak_ipc  # noqa: E402

BINARY = ROOT / 'integrations/xray_bash_onekey/assets/zig/x86_64-linux-musl/bin/rill-xray-agent-runtime'


def base(**overrides) -> dict:
    stats = {
        'failures': 0,
        'thread_errors': [],
        'daemon_alive_at_end': True,
        'requested_duration_seconds': 0,
        'duration_seconds': 5.0,
        'sample_interval_seconds': 0,
        'samples': 10,
        'requested_requests': 1000,
        'attempted_requests': 1000,
    }
    stats.update(overrides)
    return stats


class GateTests(unittest.TestCase):
    def test_clean_run_is_accepted(self):
        ok, reasons = soak_ipc.evaluate_completion(base())
        self.assertTrue(ok, reasons)
        self.assertEqual([], reasons)

    def test_runtime_exited_early_with_zero_failures_is_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(base(daemon_alive_at_end=False))
        self.assertFalse(ok, 'an early runtime exit must never pass')
        self.assertTrue(any('exited' in r for r in reasons), reasons)

    def test_unexpected_failures_are_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(base(failures=1))
        self.assertFalse(ok)
        self.assertTrue(any('failures' in r for r in reasons), reasons)

    def test_request_shortfall_is_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(base(attempted_requests=999))
        self.assertFalse(ok)
        self.assertTrue(any('request shortfall' in r for r in reasons), reasons)

    def test_duration_shortfall_is_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(
            base(requested_duration_seconds=3600, duration_seconds=12.0, sample_interval_seconds=30, samples=119))
        self.assertFalse(ok)
        self.assertTrue(any('duration shortfall' in r for r in reasons), reasons)

    def test_missing_samples_are_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(
            base(requested_duration_seconds=60, duration_seconds=60.0, sample_interval_seconds=5, samples=2))
        self.assertFalse(ok)
        self.assertTrue(any('missing samples' in r for r in reasons), reasons)

    def test_thread_error_is_rejected(self):
        ok, reasons = soak_ipc.evaluate_completion(base(thread_errors=['RuntimeError: boom']))
        self.assertFalse(ok)
        self.assertTrue(any('thread' in r for r in reasons), reasons)


@unittest.skipUnless(BINARY.is_file(), 'asset runtime missing')
class IntegrationTests(unittest.TestCase):
    """Real harness, tiny budgets: prove the process exit code follows the gate."""

    def run_soak(self, *args: str) -> tuple[int, dict]:
        with tempfile.TemporaryDirectory() as td:
            report = Path(td) / 'r.json'
            proc = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/soak_ipc.py'), '--binary', str(BINARY),
                 '--report-json', str(report), *args],
                capture_output=True, text=True, timeout=180)
            data = json.loads(report.read_text()) if report.is_file() else {}
            return proc.returncode, data

    def test_runtime_dying_mid_run_exits_non_zero(self):
        # A stub runtime that answers a few requests and then exits is the only
        # way to make the real harness see an early exit. The zero-failure
        # variant of this state is covered exactly by
        # GateTests.test_runtime_exited_early_with_zero_failures_is_rejected:
        # the harness must never accept "dead runtime + failures == 0".
        stub = (
            "import os, socket, sys, time\n"
            "a = sys.argv[1:]\n"
            "path = a[a.index('--socket') + 1]\n"
            "try:\n    os.unlink(path)\nexcept FileNotFoundError:\n    pass\n"
            "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)\n"
            "s.bind(path)\n"
            "s.listen(64)\n"
            "s.settimeout(0.2)\n"
            "end = time.time() + 0.4\n"
            "while time.time() < end:\n"
            "    try:\n        c, _ = s.accept()\n    except OSError:\n        continue\n"
            "    try:\n        buf = b''\n        c.settimeout(0.5)\n"
            "        while b'\\n' not in buf:\n"
            "            chunk = c.recv(65536)\n"
            "            if not chunk:\n                break\n            buf += chunk\n"
            "        c.sendall(b'{\"ok\":true,\"result\":{}}\\n')\n"
            "    except OSError:\n        pass\n"
            "    finally:\n        c.close()\n"
        )
        with tempfile.TemporaryDirectory() as td:
            stub_path = Path(td) / 'stub-runtime'
            stub_path.write_text('#!/usr/bin/env python3\n' + stub)
            stub_path.chmod(0o755)
            report = Path(td) / 'r.json'
            proc = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/soak_ipc.py'), '--binary', str(stub_path),
                 '--requests', '100000', '--duration-seconds', '3', '--sample-interval', '1',
                 '--report-json', str(report)],
                capture_output=True, text=True, timeout=180)
            data = json.loads(report.read_text())
        self.assertFalse(data['daemon_alive_at_end'], 'the stub must be seen as dead')
        self.assertFalse(data['completed'], data.get('completion_failures'))
        self.assertNotEqual(0, proc.returncode, 'an early runtime exit must not exit zero')

    def test_complete_request_run_exits_zero(self):
        rc, data = self.run_soak('--requests', '200')
        self.assertEqual(0, data.get('failures'))
        self.assertTrue(data.get('completed'), data.get('completion_failures'))
        self.assertEqual(0, rc)


if __name__ == '__main__':
    unittest.main()
