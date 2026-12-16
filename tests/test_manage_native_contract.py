#!/usr/bin/env python3
"""Black-box contract tests for the native manager/verify helper.

Python is test-side only. Every business decision under test is executed by
rill-xray-agent-manage; no shell/Python reference implementation is consulted.
"""
from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "integrations/xray_bash_onekey/repository_files/scripts/rill_xray_agent_manager.sh"
DEFAULT_BIN = ROOT / "zig/zig-out/bin/rill-xray-agent-manage"
BIN = Path(os.environ.get(
    "RILL_XRAY_AGENT_MANAGE",
    DEFAULT_BIN if DEFAULT_BIN.is_file() else "/tmp/rxa-manage-check",
))


def run_manage(*args: str, env: dict | None = None) -> subprocess.CompletedProcess:
    base = dict(os.environ)
    base.pop("RILL_XRAY_AGENT_CLI", None)
    if env:
        base.update(env)
    return subprocess.run([str(BIN), *args], env=base, capture_output=True, text=True, timeout=20)


class FakeRuntime:
    def __init__(self, path: Path, result: dict | None = None, method: str = "config",
                 request_id: str | None = None, schema: int = 3):
        self.path = path
        self.result = result or {"mode": "observe-only", "routeAssistEnabled": False,
                                 "boundedAutoAllowed": False}
        self.method = method
        self.request_id = request_id
        self.schema = schema
        self.requests: list[dict] = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(str(path))
        self.server.listen(4)
        self.server.settimeout(5)
        self.thread = threading.Thread(target=self._loop, daemon=True)
        self.thread.start()

    def _loop(self) -> None:
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn:
                data = b""
                while b"\n" not in data and len(data) < 1_048_576:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                if not data:
                    continue
                try:
                    request = json.loads(data.split(b"\n", 1)[0])
                    self.requests.append(request)
                    response = {"schemaVersion": self.schema,
                                "requestId": self.request_id or request.get("requestId"),
                                "method": self.method,
                                "ok": True, "result": self.result}
                    conn.sendall(json.dumps(response).encode() + b"\n")
                except Exception:
                    return

    def close(self) -> None:
        try:
            self.server.close()
        except OSError:
            pass
        try:
            self.path.unlink()
        except FileNotFoundError:
            pass


class ManageNativeContractTest(unittest.TestCase):
    def setUp(self) -> None:
        if not (BIN.is_file() and os.access(BIN, os.X_OK)):
            self.fail(f"native manage binary missing: {BIN}; build zig first")
        self._tmp = tempfile.TemporaryDirectory(prefix="rxa-manage-native-")
        self.tmp = Path(self._tmp.name)
        self.config = self.tmp / "config.json"
        self.config.write_text(json.dumps({
            "schemaVersion": 4,
            "mode": "observe-only",
            "routeStage": "observe",
            "routeAssistEnabled": False,
            "boundedAutoAllowed": False,
        }))
        self.status = self.tmp / "observation.json"
        self.sock_dir = self.tmp / "sockets"
        self.sock_dir.mkdir()
        self.env = {
            "RILL_XRAY_AGENT_CONFIG": str(self.config),
            "RILL_XRAY_AGENT_STATUS": str(self.status),
            "RILL_XRAY_AGENT_SOCKET_DIR": str(self.sock_dir),
            "RILL_XRAY_AGENT_NO_SYSTEMD": "1",
            "RILL_XRAY_AGENT_OBSERVER": str(self.tmp / "observer-missing"),
        }

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def observation(self, age: int = 0) -> None:
        self.status.write_text(json.dumps({
            "capturedAtEpochSeconds": int(time.time()) - age,
            "xrayConfig": {},
            "services": {},
        }))

    def test_config_set_is_sorted_and_boolean_typed(self) -> None:
        proc = run_manage("config-set", "boundedAutoAllowed", "false", env=self.env)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        raw = self.config.read_text()
        self.assertTrue(raw.endswith("\n"))
        self.assertEqual(raw, json.dumps(json.loads(raw), sort_keys=True,
                                         separators=(",", ":")) + "\n")
        self.assertIs(json.loads(raw)["boundedAutoAllowed"], False)
        self.assertEqual(run_manage("config-get", "mode", env=self.env).stdout.strip(),
                         "observe-only")

    def test_observer_freshness_structure_and_stale_fail_closed(self) -> None:
        self.observation()
        self.assertEqual(run_manage("observe-valid", env=self.env).returncode, 0)
        self.observation(7200)
        self.assertNotEqual(run_manage("observe-valid", env=self.env).returncode, 0)
        self.status.write_text(json.dumps({"capturedAtEpochSeconds": int(time.time())}))
        self.assertNotEqual(run_manage("observe-valid", env=self.env).returncode, 0)
        self.status.write_text("not json")
        self.assertNotEqual(run_manage("observe-valid", env=self.env).returncode, 0)

    def test_real_ipc_config_contract(self) -> None:
        runtime = FakeRuntime(self.sock_dir / "runtime.sock")
        try:
            proc = run_manage("runtime-mode", "observe-only", env=self.env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(runtime.requests[-1]["schemaVersion"], 3)
            self.assertEqual(runtime.requests[-1]["method"], "config")
            self.assertTrue(runtime.requests[-1]["requestId"].startswith("manage-config-"))
            self.assertEqual(runtime.requests[-1]["body"], {})
        finally:
            runtime.close()

    def test_ipc_wrong_method_and_request_id_are_rejected(self) -> None:
        runtime = FakeRuntime(self.sock_dir / "runtime.sock", method = "health")
        try:
            self.assertNotEqual(run_manage("runtime-mode", "observe-only", env=self.env).returncode, 0)
        finally:
            runtime.close()
        runtime = FakeRuntime(self.sock_dir / "runtime.sock", request_id = "unexpected")
        try:
            self.assertNotEqual(run_manage("runtime-mode", "observe-only", env=self.env).returncode, 0)
        finally:
            runtime.close()

    def test_live_contract_requires_real_ipc_not_just_listener(self) -> None:
        self.observation()
        # A listener that accepts but never answers is not a valid Runtime.
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.sock_dir / "runtime.sock"))
        server.listen(1)
        server.settimeout(5)
        try:
            proc = run_manage("verify-live", env=self.env)
            self.assertNotEqual(proc.returncode, 0)
        finally:
            server.close()
            try:
                (self.sock_dir / "runtime.sock").unlink()
            except FileNotFoundError:
                pass

    def test_auto_status_requires_root_authority_and_released_gate(self) -> None:
        release = self.tmp / "release.json"
        release.write_text(json.dumps({"schemaVersion": 1, "features": {
            "boundedAuto": {"supported": True, "released": False},
            "routeAssist": {"supported": True, "released": False},
        }}))
        root_policy = self.tmp / "root-policy"
        root_state = self.tmp / "root-mode"
        root_state.write_text("normal")
        root_policy.write_text(f"""#!/usr/bin/env bash
cmd="$1"
case "$cmd" in
 status)
   mode=$(cat "{root_state}")
   printf '%s\n' '{{"schemaVersion":1,"ok":true,"policy":{{"mode":"'"$mode"'","routeStage":"auto","autoConfirmed":true,"executionEpoch":7}}}}'
   ;;
 *) exit 64 ;;
esac
""")
        root_policy.chmod(0o755)
        runtime = FakeRuntime(self.sock_dir / "runtime.sock", result={
            "autoConfirmed": True, "configuredStage": "auto"})
        try:
            env = dict(self.env)
            env.update({"RILL_XRAY_AGENT_ROOT_POLICY_HELPER": str(root_policy),
                        "RILL_XRAY_AGENT_RELEASE_MANIFEST": str(release)})
            proc = run_manage("auto-status", env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            body = json.loads(proc.stdout)["autoStatus"]
            self.assertFalse(body["effective"])
            self.assertEqual(body["rootAuthoritative"]["executionEpoch"], 7)
            release.write_text(json.dumps({"schemaVersion": 1, "features": {
                "boundedAuto": {"supported": True, "released": True},
                "routeAssist": {"supported": True, "released": False},
            }}))
            proc = run_manage("auto-status", env=env)
            self.assertTrue(json.loads(proc.stdout)["autoStatus"]["effective"])
            root_state.write_text("observe-only")
            proc = run_manage("auto-status", env=env)
            self.assertFalse(json.loads(proc.stdout)["autoStatus"]["effective"])
        finally:
            runtime.close()

    def test_shell_dispatch_uses_native_status_without_python(self) -> None:
        self.observation()
        proc = subprocess.run(
            ["bash", "-c", f'source "{MANAGER}"; rxa_dispatch status'],
            env={**os.environ, **self.env, "RILL_XRAY_AGENT_MANAGE": str(BIN)},
            capture_output=True, text=True, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        status = json.loads(proc.stdout)
        self.assertTrue(status["installed"])
        self.assertEqual(status["mode"], "observe-only")
        self.assertFalse(status["routeAssistEnabled"])


if __name__ == "__main__":
    unittest.main()
