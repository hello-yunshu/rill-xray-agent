import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "integrations/xray_bash_onekey/repository_files/scripts/rill_xray_agent_manager.sh"

CLI_STUB = """#!/usr/bin/env bash
# mimic: rill-xray-agent --json <command> ...
shift
cmd="$1"; shift
case "$cmd" in
    mode)
        : > "${RXA_MODE_STATE}" && printf '%s' "$1" > "${RXA_MODE_STATE}" || true
        if [[ "${RXA_CLI_FAIL_MODE:-0}" == 1 ]]; then
            printf '%s\\n' '{"ok":false,"error":{"code":"modeRejected"}}'
            exit 1
        fi
        if [[ "${RXA_FORCE_RUNTIME_MODE:-}" != "" ]]; then
            printf '%s' "${RXA_FORCE_RUNTIME_MODE}" > "${RXA_RUNTIME_STATE}"
        else
            printf '%s' "$1" > "${RXA_RUNTIME_STATE}"
        fi
        printf '%s\\n' "{\\"ok\\":true,\\"result\\":{\\"mode\\":\\"$1\\"}}"
        ;;
    config)
        mode=$(cat "${RXA_RUNTIME_STATE}" 2>/dev/null || printf 'observe-only')
        printf '%s\n' "{\\"ok\\":true,\\"result\\":{\\"mode\\":\\"${mode}\\",\\"routeAssistEnabled\\":false,\\"boundedAutoAllowed\\":false}}"
        ;;
    *) exit 66 ;;
esac
"""

INSPECT_STUB = """#!/usr/bin/env python3
# Test-only stand-in for the native rill-xray-agent-inspect helper.
import json, os, socket, sys, tempfile
def lookup(d, path):
    for part in path.split('.'):
        if not isinstance(d, dict) or part not in d:
            return None
        d = d[part]
    return d
def render(v):
    if isinstance(v, bool):
        return 'true' if v else 'false'
    if v is None or isinstance(v, (dict, list)):
        raise SystemExit(1)
    return str(v)
def emit(root, paths, prefer_result):
    inner = root.get('result') if prefer_result and isinstance(root, dict) and isinstance(root.get('result'), dict) else root
    out = []
    for path in paths:
        v = lookup(inner, path)
        if v is None and prefer_result:
            v = lookup(root, path)
        if v is None:
            print(''); sys.exit(1)
        out.append(render(v))
    print(' '.join(out))
cmd = sys.argv[1]
if cmd == 'get':
    root = json.load(open(sys.argv[2])); emit(root, sys.argv[3:], False)
elif cmd == 'stdin-get':
    emit(json.load(sys.stdin), sys.argv[2:], False)
elif cmd == 'result-get':
    emit(json.load(sys.stdin), sys.argv[2:], True)
elif cmd == 'has':
    root = json.load(open(sys.argv[2]))
    for path in sys.argv[3:]:
        v = lookup(root, path)
        if v is None: sys.exit(1)
elif cmd == 'set':
    path, key, raw = sys.argv[2], sys.argv[3], sys.argv[4]
    data = json.load(open(path))
    if raw == 'true': data[key] = True
    elif raw == 'false': data[key] = False
    else:
        try: data[key] = int(raw)
        except ValueError: data[key] = raw
    fd, tmp = tempfile.mkstemp(prefix='.config.', dir=os.path.dirname(path))
    with os.fdopen(fd, 'w') as stream:
        json.dump(data, stream, sort_keys=True, separators=(',', ':'))
        stream.write('\\n'); stream.flush(); os.fsync(stream.fileno())
    os.chmod(tmp, 0o640); os.replace(tmp, path)
elif cmd == 'observe-valid':
    data = json.load(open(sys.argv[2]))
    assert data.get('capturedAtEpochSeconds', 0) >= __import__('time').time() - 3700
    assert 'xrayConfig' in data and 'services' in data
elif cmd == 'connect':
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.settimeout(2); s.connect(sys.argv[2]); s.close()
else:
    sys.exit(64)
"""

OBSERVE_STUB = """#!/usr/bin/env python3
import json, os, sys, time
if os.environ.get('RXA_OBSERVE_FAIL') == '1':
    sys.exit(7)
out = os.environ['RXA_STATUS']
data = {
    "schemaVersion": 1,
    "capturedAtEpochSeconds": int(time.time()),
    "xrayConfig": {"present": False},
    "services": {"xray": {"ok": False}},
}
with open(out, "w") as stream:
    json.dump(data, stream, sort_keys=True)
print("ok")
"""

ROOT_POLICY_STUB = """#!/usr/bin/env bash
# mimic: rill-xray-agent-root-policy <command> ...
# Tracks the authoritative mode in RXA_ROOT_POLICY_STATE and the routeStage in
# RXA_ROOT_POLICY_STAGE_STATE. RXA_ROOT_POLICY_FAIL makes every mutating
# command fail closed (missing/corrupt-helper probe).
STATE="${RXA_ROOT_POLICY_STATE}"
STAGE="${RXA_ROOT_POLICY_STAGE_STATE}"
cmd="$1"; shift
case "$cmd" in
    status)
        mode=$(cat "${STATE}" 2>/dev/null || printf 'observe-only')
        stage=$(cat "${STAGE}" 2>/dev/null || printf 'observe')
        auto=$(cat "${AUTO_STATE}" 2>/dev/null || printf 'false')
        [[ "$auto" == true ]] || auto=false
        printf '{"schemaVersion":1,"ok":true,"command":"status","policy":{"mode":"%s","routeStage":"%s","autoConfirmed":%s,"executionEpoch":0}}\\n' "$mode" "$stage" "$auto"
        ;;
    mode)
        if [[ "${RXA_ROOT_POLICY_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf '%s' "${1:-}" > "${STATE}" || true
        printf '{"schemaVersion":1,"ok":true,"command":"mode"}\\n'
        ;;
    safe-disable)
        if [[ "${RXA_ROOT_POLICY_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf '%s' 'safe-disabled' > "${STATE}" || true
        printf '{"schemaVersion":1,"ok":true,"command":"safe-disable"}\\n'
        ;;
    route-stage)
        if [[ "${RXA_ROOT_POLICY_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf '%s' "${1:-}" > "${STAGE}" || true
        printf '{"schemaVersion":1,"ok":true,"command":"route-stage"}\\n'
        ;;
    confirm-auto)
        if [[ "${RXA_ROOT_POLICY_FAIL:-0}" == 1 ]]; then exit 1; fi
        printf '%s' true > "${AUTO_STATE}"
        printf '{"schemaVersion":1,"ok":true,"command":"%s"}\\n' "$cmd"
        ;;
    revoke-auto|acknowledge-fuse)
        if [[ "${RXA_ROOT_POLICY_FAIL:-0}" == 1 ]]; then exit 1; fi
        [[ "$cmd" == revoke-auto ]] && printf '%s' false > "${AUTO_STATE}"
        printf '{"schemaVersion":1,"ok":true,"command":"%s"}\\n' "$cmd"
        ;;
    *) exit 66 ;;
esac
"""

SYSCTL_STUB = """#!/usr/bin/env bash
# Fake systemctl used by same-mode repair tests. Unit state is tracked by
# files under RXA_SYS_STATE: active/<unit> and enabled/<unit>.
STATE="${RXA_SYS_STATE}"
cmd="$1"; shift
fail() {
    local u
    for u in $RXA_SYSCTL_FAIL_UNITS; do
        [[ "$1" == "$u" ]] && return 0
    done
    return 1
}
case "$cmd" in
    enable)
        now=0
        [[ "$1" == "--now" ]] && { now=1; shift; }
        for u in "$@"; do
            if fail "$u"; then
                echo "enable $u failed" >&2
                exit 1
            fi
            mkdir -p "$STATE/enabled"
            touch "$STATE/enabled/$u"
            (( now )) && { mkdir -p "$STATE/active"; touch "$STATE/active/$u"; }
        done
        exit 0
        ;;
    disable)
        now=0
        [[ "$1" == "--now" ]] && { now=1; shift; }
        for u in "$@"; do
            if fail "$u"; then
                echo "disable $u failed" >&2
                exit 1
            fi
            rm -f "$STATE/enabled/$u"
            (( now )) && rm -f "$STATE/active/$u"
        done
        exit 0
        ;;
    is-active)
        quiet=0
        [[ "$1" == "--quiet" ]] && { quiet=1; shift; }
        if [[ -e "$STATE/active/$1" ]]; then
            [[ $quiet -eq 0 ]] && echo active
            exit 0
        fi
        [[ $quiet -eq 0 ]] && echo inactive
        exit 3
        ;;
    is-enabled)
        quiet=0
        [[ "$1" == "--quiet" ]] && { quiet=1; shift; }
        if [[ -e "$STATE/enabled/$1" ]]; then
            [[ $quiet -eq 0 ]] && echo enabled
            exit 0
        fi
        [[ $quiet -eq 0 ]] && echo disabled
        exit 1
        ;;
    daemon-reload) exit 0 ;;
    *) exit 0 ;;
esac
"""

UNITS = (
    "rill-xray-agent-runtime.service",
    "rill-xray-agent-agent.service",
    "rill-xray-agent-xray-observe.path",
    "rill-xray-agent-xray-observe.timer",
    "rill-xray-agent-auto-evaluate.path",
)


class ModeTransaction(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="rxa-mode-")
        self.tmp = Path(self._tmp.name)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.config = self.home / "config.json"
        self.status = self.tmp / "status.json"
        self.mode_state = self.tmp / "mode.cli"
        self.runtime_state = self.tmp / "runtime.state"
        self.runtime_state.write_text("observe-only")
        self.sys_state = self.tmp / "sys"
        (self.sys_state / "active").mkdir(parents=True)
        (self.sys_state / "enabled").mkdir(parents=True)
        self.cli = self.tmp / "rill-xray-agent"
        self.inspect = self.tmp / "rill-xray-agent-inspect"
        self.observe = self.tmp / "observe.py"
        self.sysctl = self.tmp / "systemctl"
        self.root_policy = self.tmp / "rill-xray-agent-root-policy"
        self.root_policy_state = self.tmp / "root-policy.state"
        self.root_policy_state.write_text("observe-only")
        self.root_policy_stage_state = self.tmp / "root-policy-stage.state"
        self.root_policy_stage_state.write_text("observe")
        self.root_policy_auto_state = self.tmp / "root-policy-auto.state"
        self.root_policy_auto_state.write_text("false")
        self.cli.write_text(CLI_STUB)
        self.inspect.write_text(INSPECT_STUB)
        self.observe.write_text(OBSERVE_STUB)
        self.sysctl.write_text(SYSCTL_STUB)
        self.root_policy.write_text(ROOT_POLICY_STUB)
        self.cli.chmod(0o755)
        self.inspect.chmod(0o755)
        self.observe.chmod(0o755)
        self.sysctl.chmod(0o755)
        self.root_policy.chmod(0o755)
        self._env = dict(os.environ)
        self._env.update(
            {
                "RILL_XRAY_AGENT_HOME": str(self.home),
                "RILL_XRAY_AGENT_CONFIG": str(self.config),
                "RILL_XRAY_AGENT_STATUS": str(self.status),
                "RILL_XRAY_AGENT_CLI": str(self.cli),
                "RILL_XRAY_AGENT_INSPECT": str(self.inspect),
                "RILL_XRAY_AGENT_OBSERVER": str(self.observe),
                "RILL_XRAY_AGENT_NO_SYSTEMD": "0",
                "RILL_XRAY_AGENT_ROOT_POLICY_HELPER": str(self.root_policy),
                "PATH": f"{self.tmp}:/usr/bin:/bin",
                "RXA_MODE_STATE": str(self.mode_state),
                "RXA_RUNTIME_STATE": str(self.runtime_state),
                "RXA_STATUS": str(self.status),
                "RXA_SYS_STATE": str(self.sys_state),
                "RXA_ROOT_POLICY_STATE": str(self.root_policy_state),
                "RXA_ROOT_POLICY_STAGE_STATE": str(self.root_policy_stage_state),
                "AUTO_STATE": str(self.root_policy_auto_state),
            }
        )

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def mode(self) -> str:
        return json.loads(self.config.read_text())["mode"]

    def runtime(self) -> str:
        return self.runtime_state.read_text()

    def root_policy_mode(self) -> str:
        return self.root_policy_state.read_text()

    def root_policy_stage(self) -> str:
        return self.root_policy_stage_state.read_text()

    def config_stage(self) -> str:
        return json.loads(self.config.read_text())["routeStage"]

    def active(self, unit: str) -> bool:
        return (self.sys_state / "active" / unit).exists()

    def apply(self, *args: str) -> int:
        proc = subprocess.run(
            ["bash", "-c", f'source "{MANAGER}"; rxa_apply_mode "$@"', "x", *args],
            env=self._env,
            capture_output=True,
            text=True,
        )
        return proc.returncode

    def apply_stage(self, *args: str) -> int:
        proc = subprocess.run(
            ["bash", "-c", f'source "{MANAGER}"; rxa_apply_route_stage "$@"', "x", *args],
            env=self._env,
            capture_output=True,
            text=True,
        )
        return proc.returncode

    def apply_auto(self, cmd: str) -> int:
        proc = subprocess.run(
            ["bash", "-c", f'source "{MANAGER}"; rxa_{cmd} "$@"', "x"],
            env=self._env,
            capture_output=True,
            text=True,
        )
        return proc.returncode

    def seed_ready_observe(self, mode: str = "observe-only") -> None:
        """Bring config, Runtime and all units/observation into a converged state."""
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "mode": mode, "routeAssistEnabled": False,
                        "boundedAutoAllowed": False, "routeStage": "observe"})
        )
        self.runtime_state.write_text(mode)
        for u in UNITS:
            (self.sys_state / "active" / u).touch()
            (self.sys_state / "enabled" / u).parent.mkdir(exist_ok=True)
            (self.sys_state / "enabled" / u).touch()
        data = {"schemaVersion": 1, "capturedAtEpochSeconds": int(time.time()),
                "xrayConfig": {"present": False}, "services": {"xray": {"ok": False}}}
        self.status.write_text(json.dumps(data))
        return mode

    def test_fresh_install_observe_only_enables_all_units(self):
        # Fresh install: config defaults to observe-only (written by
        # rxa_config_init), Runtime follows through the WAL transaction, and
        # every unit must actually be brought active -- not short-circuited.
        self.assertEqual(self.apply("observe-only"), 0)
        self.assertEqual(self.mode(), "observe-only")
        self.assertEqual(self.runtime(), "observe-only")
        for u in UNITS:
            self.assertTrue(self.active(u), u)
            self.assertTrue((self.sys_state / "enabled" / u).exists(), u)
        self.assertTrue(self.active("rill-xray-agent-runtime.service"))

    def test_same_mode_agent_stopped_is_repaired(self):
        self.seed_ready_observe()
        (self.sys_state / "active" / "rill-xray-agent-agent.service").unlink()
        self.assertEqual(self.apply("observe-only"), 0)
        self.assertTrue(self.active("rill-xray-agent-agent.service"))

    def test_same_mode_observe_path_disabled_is_repaired(self):
        self.seed_ready_observe()
        (self.sys_state / "active" / "rill-xray-agent-xray-observe.path").unlink()
        (self.sys_state / "enabled" / "rill-xray-agent-xray-observe.path").unlink()
        self.assertEqual(self.apply("observe-only"), 0)
        self.assertTrue(self.active("rill-xray-agent-xray-observe.path"))

    def test_same_mode_observe_timer_disabled_is_repaired(self):
        self.seed_ready_observe()
        (self.sys_state / "active" / "rill-xray-agent-xray-observe.timer").unlink()
        (self.sys_state / "enabled" / "rill-xray-agent-xray-observe.timer").unlink()
        self.assertEqual(self.apply("observe-only"), 0)
        self.assertTrue(self.active("rill-xray-agent-xray-observe.timer"))

    def test_same_mode_stale_observation_refreshed(self):
        self.seed_ready_observe()
        stale = {"schemaVersion": 1, "capturedAtEpochSeconds": int(time.time()) - 7200,
                 "xrayConfig": {"present": False}, "services": {"xray": {"ok": False}}}
        self.status.write_text(json.dumps(stale))
        self.assertEqual(self.apply("observe-only"), 0)
        fresh = json.loads(self.status.read_text())
        self.assertGreaterEqual(fresh["capturedAtEpochSeconds"], int(time.time()) - 60)

    def test_same_mode_runtime_drift_repaired(self):
        self.seed_ready_observe()
        self.runtime_state.write_text("normal")
        self.assertEqual(self.apply("observe-only"), 0)
        self.assertEqual(self.runtime(), "observe-only")

    def test_safe_disabled_repeat_converges_and_stays_disabled(self):
        self.seed_ready_observe("safe-disabled")
        for u in ("rill-xray-agent-agent.service", "rill-xray-agent-xray-observe.path",
                  "rill-xray-agent-xray-observe.timer", "rill-xray-agent-auto-evaluate.path"):
            (self.sys_state / "active" / u).unlink()
        self.assertEqual(self.apply("safe-disabled"), 0)
        self.assertFalse(self.active("rill-xray-agent-agent.service"))
        self.assertFalse(self.active("rill-xray-agent-xray-observe.path"))
        self.assertFalse(self.active("rill-xray-agent-xray-observe.timer"))
        self.assertFalse(self.active("rill-xray-agent-auto-evaluate.path"))
        self.assertEqual(self.apply("safe-disabled"), 0)
        self.assertEqual(self.mode(), "safe-disabled")

    def test_switch_to_normal_commits_all_parties(self):
        # P0-8: the ROOT execution policy must be synced FIRST as part of the
        # mode transaction, before the Runtime/units are touched.
        self.assertEqual(self.apply("normal"), 0)
        self.assertEqual(self.mode(), "normal")
        self.assertEqual(self.runtime(), "normal")
        self.assertEqual(self.mode_state.read_text(), "normal")
        self.assertEqual(self.root_policy_mode(), "normal")

    def test_runtime_rejection_rolls_back(self):
        self._env["RXA_FORCE_RUNTIME_MODE"] = "1"
        self.assertEqual(self.apply("normal"), 1)
        self.assertEqual(self.mode(), "observe-only")
        self.assertEqual(self.mode_state.read_text(), "observe-only")
        # P0-8: authority and preference must stay in lockstep; the root
        # execution policy rolls back to the previous mode too.
        self.assertEqual(self.root_policy_mode(), "observe-only")

    def test_observe_failure_rolls_back(self):
        self._env["RXA_OBSERVE_FAIL"] = "1"
        self.assertEqual(self.apply("normal"), 1)
        self.assertEqual(self.mode(), "observe-only")
        self.assertEqual(self.runtime(), "observe-only")
        self.assertEqual(self.mode_state.read_text(), "observe-only")
        self.assertEqual(self.root_policy_mode(), "observe-only")

    def test_missing_root_policy_helper_fails_closed(self):
        # P0-8: a missing/corrupt root-policy helper aborts the transition
        # BEFORE any Runtime/unit/config mutation (no half-state).
        self._env["RXA_ROOT_POLICY_FAIL"] = "1"
        self.assertEqual(self.apply("normal"), 1)
        self.assertEqual(self.mode(), "observe-only")
        self.assertEqual(self.runtime(), "observe-only")
        self.assertEqual(self.root_policy_mode(), "observe-only")

    def test_invalid_mode_rejected(self):
        self.assertEqual(self.apply("bogus"), 64)
        self.assertFalse(self.config.exists())

    def test_same_mode_unit_activation_failure_rolls_back(self):
        self.seed_ready_observe()
        (self.sys_state / "active" / "rill-xray-agent-agent.service").unlink()
        self._env["RXA_SYSCTL_FAIL_UNITS"] = "rill-xray-agent-agent.service rill-xray-agent-xray-observe.path rill-xray-agent-xray-observe.timer rill-xray-agent-auto-evaluate.path"
        self.assertNotEqual(self.apply("observe-only"), 0)
        self.assertEqual(self.mode(), "observe-only")
        self.assertEqual(self.root_policy_mode(), "observe-only")

    def test_route_stage_commits_all_parties(self):
        # P0-8: routeStage is a three-party transaction; the root execution
        # policy (authority) is advanced first and the configured preference
        # follows. The Runtime shadow is best-effort (never an authority).
        self.assertEqual(self.apply_stage("assist"), 0)
        self.assertEqual(self.root_policy_stage(), "assist")
        self.assertEqual(self.config_stage(), "assist")

    def test_route_stage_root_policy_failure_fails_closed(self):
        # P0-8: a missing/corrupt root-policy helper aborts the routeStage
        # transition BEFORE the configured preference changes (no half-state).
        self._env["RXA_ROOT_POLICY_FAIL"] = "1"
        self.assertEqual(self.apply_stage("auto"), 1)
        self.assertEqual(self.root_policy_stage(), "observe")
        self.assertEqual(self.config_stage(), "observe")

    def test_route_stage_invalid_rejected(self):
        self.assertEqual(self.apply_stage("bogus"), 64)
        self.assertFalse(self.config.exists())

    def test_route_stage_same_stage_noop_when_policy_agrees(self):
        # Re-asserting the same preference is a no-op only when the root
        # policy already agrees; otherwise the drift is repaired below.
        self.seed_ready_observe()
        self.root_policy_stage_state.write_text("assist")
        self.assertEqual(self.apply_stage("assist"), 0)
        self.assertEqual(self.root_policy_stage(), "assist")
        self.assertEqual(self.config_stage(), "assist")

    def test_route_stage_drift_repaired_when_policy_disagrees(self):
        # Preference says assist but the root policy still says observe:
        # the transition must repair the root policy to match.
        self.seed_ready_observe()
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "mode": "normal", "routeAssistEnabled": False,
                        "boundedAutoAllowed": False, "routeStage": "assist"})
        )
        self.assertEqual(self.apply_stage("assist"), 0)
        self.assertEqual(self.root_policy_stage(), "assist")
        self.assertEqual(self.config_stage(), "assist")

    def test_auto_confirm_requires_auto_stage(self):
        # P0-8: real auto authority comes from root-policy confirm-auto, but
        # it is refused unless the configured routeStage preference is auto.
        self.seed_ready_observe()
        self.assertEqual(self.apply_auto("apply_auto_confirm"), 64)

    def test_auto_confirm_after_stage_auto(self):
        self.seed_ready_observe()
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "mode": "normal", "routeAssistEnabled": False,
                        "boundedAutoAllowed": False, "routeStage": "auto"})
        )
        self.assertEqual(self.apply_auto("apply_auto_confirm"), 0)
        self.assertEqual(self.apply_auto("apply_auto_revoke"), 0)
        self.assertEqual(self.root_policy_auto_state.read_text(), "false")
        self.assertEqual(self.apply_auto("acknowledge_fuse"), 0)

    def test_upgrade_revoke_clears_root_authoritative_auto_confirmation(self):
        # Upgrade must revoke the root policy even when the configured mode is
        # otherwise unchanged; a Runtime-local shadow flag is not sufficient.
        self.seed_ready_observe("normal")
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "mode": "normal", "routeAssistEnabled": False,
                        "boundedAutoAllowed": False, "routeStage": "auto"})
        )
        self.assertEqual(self.apply_auto("apply_auto_confirm"), 0)
        self.assertEqual(self.root_policy_auto_state.read_text(), "true")
        self.assertEqual(self.apply_auto("apply_auto_revoke"), 0)
        self.assertEqual(self.root_policy_auto_state.read_text(), "false")

    def test_auto_confirm_fails_closed_on_missing_helper(self):
        self.seed_ready_observe()
        self.config.write_text(
            json.dumps({"schemaVersion": 1, "mode": "normal", "routeAssistEnabled": False,
                        "boundedAutoAllowed": False, "routeStage": "auto"})
        )
        self._env["RXA_ROOT_POLICY_FAIL"] = "1"
        self.assertEqual(self.apply_auto("apply_auto_confirm"), 1)


if __name__ == "__main__":
    unittest.main()
