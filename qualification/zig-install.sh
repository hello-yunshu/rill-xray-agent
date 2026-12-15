#!/usr/bin/env bash
# RX-A: real Zig candidate install chain under a REAL systemd PID1.
#
# Runs INSIDE a systemd-PID1 container with the rill-xray-agent checkout mounted
# read-only at /repo. The native payload is the cross-compiled Zig distribution
# built from the SAME commit as this checkout (mounted at $ZIG_PAYLOAD).
#
# Proves, with the real installer and the real systemd units:
#   * a fresh install selects and runs the native Zig runtime,
#   * the running process is the installed Zig ELF (ExecStart + /proc/<pid>/exe
#     + digest against the installer record + ELF class/machine),
#   * business IPC works through the native runtime (health/config/diagnose plus
#     a register -> rootResult -> feedback closed loop),
#   * Zig->Zig upgrade, Zig->Python explicit switch, Python->Zig switch back,
#   * a tampered native payload fails closed and leaves the previous
#     implementation running,
#   * purge removes every managed path.
set -uo pipefail

PASS=0
FAIL=0
check() {
    local label=$1
    shift
    local out
    if out=$("$@" 2>&1); then
        PASS=$((PASS + 1))
        echo "[PASS] $label"
    else
        FAIL=$((FAIL + 1))
        echo "[FAIL] $label"
        # Keep the diagnostic line in the job log: a bare FAIL is not evidence.
        printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
    fi
}
check_log() {
    local label=$1
    shift
    if "$@" >>/tmp/zig-install.log 2>&1; then
        PASS=$((PASS + 1))
        echo "[PASS] $label"
    else
        FAIL=$((FAIL + 1))
        echo "[FAIL] $label"
    fi
}

SRC=${SRC:-/src}
ZIG_PAYLOAD=${ZIG_PAYLOAD:-}
EXPECT_COMMIT=${EXPECT_COMMIT:-}
INSTALL="$SRC/scripts/rill_xray_agent_install.sh"
UNINSTALL="$SRC/scripts/rill_xray_agent_uninstall.sh"
SERVICE=rill-xray-agent-runtime.service
CFG=/etc/rill-xray-agent/config.json
RECORD=/etc/rill-xray-agent/implementation.json
RUNTIME_SOCK=/run/rill-xray-agent/runtime.sock
AGENT_SOCK=/run/rill-xray-agent/agent.sock

: >/tmp/zig-install.log

host_triple() {
    case "$(uname -m)" in
        x86_64|amd64) echo x86_64-linux-musl ;;
        aarch64|arm64) echo aarch64-linux-musl ;;
        armv7l|armv7|armv8l) echo arm-linux-musleabihf ;;
        *) echo unknown ;;
    esac
}

run_install() {
    RILL_AGENT_ZIG_PAYLOAD="$ZIG_PAYLOAD" RILL_AGENT_EXPECT_BUILD_COMMIT="$EXPECT_COMMIT" \
        bash "$INSTALL" "$@"
}

wait_sock() {
    local sock=$1
    for _ in $(seq 1 40); do
        [[ -S "$sock" ]] && return 0
        sleep 0.25
    done
    return 1
}

runtime_pid() { systemctl show -p MainPID --value "$SERVICE"; }
runtime_exe() { readlink -f "/proc/$(runtime_pid)/exe"; }
runtime_exe_sha() { sha256sum "/proc/$(runtime_pid)/exe" | awk '{print $1}'; }

# Read one field out of the installer's implementation record.
rec() {
    python3 - "$RECORD" "$1" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
key = sys.argv[2]
if key == 'implementation':
    print(record['implementation'])
elif key == 'target':
    print(record['target'])
elif key == 'commit':
    print(record.get('buildCommit') or '')
elif key == 'runtimeSha':
    print(record['files']['rill-xray-agent-runtime']['sha256'])
else:
    raise SystemExit(f'unknown field {key}')
PY
}

is_zig() { [[ "$(rec implementation)" == zig ]]; }
is_python() { [[ "$(rec implementation)" == python ]]; }
target_matches() { [[ "$(rec target)" == "$(host_triple)" ]]; }
commit_matches() {
    [[ -n "$EXPECT_COMMIT" ]] || return 1
    case "$(rec commit)" in
        "$EXPECT_COMMIT"*) return 0 ;;
        *) return 1 ;;
    esac
}
is_native_exe() { [[ "$(runtime_exe)" == "/opt/rill-xray-agent/bin/native/rill-xray-agent-runtime" ]]; }
is_python_exe() {
    case "$(runtime_exe)" in
        */python3*) return 0 ;;
        *) return 1 ;;
    esac
}
running_sha_matches() { [[ "$(runtime_exe_sha)" == "$(rec runtimeSha)" ]]; }
exec_start_native() { systemctl show -p ExecStart --value "$SERVICE" | grep -q '/opt/rill-xray-agent/bin/native/rill-xray-agent-runtime'; }
exec_start_python() { systemctl show -p ExecStart --value "$SERVICE" | grep -q '/opt/rill-xray-agent/bin/rill-xray-agent-runtime'; }
elf_matches_host() {
    python3 - "$(runtime_exe)" <<'PY'
import platform, struct, sys
want = {'x86_64': (2, 62), 'aarch64': (2, 183), 'armv7l': (1, 40)}[platform.machine()]
raw = open(sys.argv[1], 'rb').read(64)
assert raw[:4] == b'\x7fELF', raw[:4]
cls, machine = raw[4], struct.unpack_from('<H', raw, 18)[0]
assert (cls, machine) == want, (cls, machine, want)
PY
}
mode_is() { python3 -c 'import json,sys;assert json.load(open(sys.argv[1]))["mode"]==sys.argv[2]' "$CFG" "$1"; }

# Closed-loop business IPC against the real socket. Fails on any error envelope.
ipc_closed_loop() {
    python3 - "$RUNTIME_SOCK" <<'PY'
import json, socket, sys

path = sys.argv[1]

def call(method, **body):
    # One connection per request: the runtime serves one frame per connection.
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    try:
        s.connect(path)
        req = {'schemaVersion': 3, 'requestId': method, 'method': method}
        if body:
            req['body'] = body
        s.sendall((json.dumps(req) + '\n').encode())
        buf = b''
        while b'\n' not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    finally:
        s.close()
    assert buf, f'{method}: empty response'
    return json.loads(buf.split(b'\n', 1)[0])

for method in ('health', 'config', 'diagnose', 'metrics'):
    r = call(method)
    assert r.get('ok') is True, (method, r)
did = 'zig-install-e2e-' + str(__import__('time').time_ns())
r = call('register', decisionId=did, capability='route',
         modelGeneration=7, createdAtEpochSeconds=1700000000)
assert r.get('ok') is True and r['result']['result']['status'] in ('registered', 'idempotent'), r
r = call('rootResult', decisionId=did, result={'status': 'applied', 'detail': {'a': 1}})
assert r.get('ok') is True, r
r = call('feedback', decisionId=did, outcome='success')
assert r.get('ok') is True and r['result']['result'].get('accepted') is True, r
r = call('inspect', decisionId=did)
assert r.get('ok') is True, r
print('ipc-closed-loop-ok')
PY
}

echo "=== RX-A native install suite ==="
echo "src=$SRC payload=$ZIG_PAYLOAD expect_commit=$EXPECT_COMMIT arch=$(uname -m)"
check "PID1 is systemd" bash -c '[[ "$(ps -p 1 -o comm=)" == "systemd" ]]'

# ---------------------------------------------------------------- fresh install
echo "=== phase 1: fresh install selects native Zig ==="
check_log "fresh install (--impl zig) rc=0" run_install --impl zig
check "implementation record is zig" is_zig
check "implementation target matches host" target_matches
check "recorded build commit matches expected" commit_matches
check "unit active" systemctl is-active --quiet "$SERVICE"
check "ExecStart points at bin/native" exec_start_native
check "/proc/<pid>/exe is the installed native runtime" is_native_exe
check "running binary digest == installer record" running_sha_matches
check "running ELF class/machine matches the host target" elf_matches_host
check "runtime socket connects" wait_sock "$RUNTIME_SOCK"
check "agent socket connects" wait_sock "$AGENT_SOCK"
check "business IPC closed loop" ipc_closed_loop
check "audit chain written by the native runtime" bash -c 'test -s /var/lib/rill-xray-agent-runtime/audit/events-000001.jsonl && test -f /var/lib/rill-xray-agent-runtime/audit/head.json'
check "runtime answers the JSON contract" bash -c 'RILL_XRAY_AGENT_CONFIG=/etc/rill-xray-agent/config.json /opt/rill-xray-agent/bin/rill-xray-agent --json config | python3 -c "import json,sys;d=json.load(sys.stdin);assert d.get(\"ok\") is not False, d"'
check "config mode observe-only" mode_is observe-only
check "production Apply stays the Python executor" bash -c 'grep -q "bin/rill-xray-agent-apply" /etc/systemd/system/rill-xray-agent-apply.service && ! test -e /opt/rill-xray-agent/bin/native/rill-xray-agent-apply'

# ---------------------------------------------------------------- zig -> zig
echo "=== phase 2: Zig -> Zig upgrade preserves state and identity ==="
BEFORE_PID=$(runtime_pid)
BEFORE_SHA=$(rec runtimeSha)
printf 'zig-upgrade-sentinel\n' >/var/lib/rill-xray-agent-runtime/zig-upgrade-sentinel
check_log "upgrade (--impl zig) rc=0" run_install --upgrade --impl zig
check "state sentinel retained across upgrade" test -f /var/lib/rill-xray-agent-runtime/zig-upgrade-sentinel
check "recorded runtime digest unchanged" test "$(rec runtimeSha)" = "$BEFORE_SHA"
check "process restarted (new PID)" test "$(runtime_pid)" != "$BEFORE_PID"
check "still native after upgrade" exec_start_native
check "running digest still matches record" running_sha_matches
check "business IPC after upgrade" ipc_closed_loop

# ---------------------------------------------------------------- zig -> python
echo "=== phase 3: explicit switch to the complete Python implementation ==="
check_log "upgrade (--impl python) rc=0" run_install --upgrade --impl python
check "implementation record is python" is_python
check "ExecStart is the Python entrypoint" exec_start_python
check "native drop-in removed" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service.d/10-implementation.conf'
check "running interpreter is Python" is_python_exe
check "business IPC on the Python implementation" ipc_closed_loop

# ---------------------------------------------------------------- negative
echo "=== phase 4: tampered native payload fails closed ==="
rm -rf /tmp/tampered && cp -a "$ZIG_PAYLOAD" /tmp/tampered
python3 - /tmp/tampered/bin/rill-xray-agent-runtime <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
raw = bytearray(p.read_bytes())
raw[-1] ^= 0xFF
p.write_bytes(raw)
PY
if RILL_AGENT_ZIG_PAYLOAD=/tmp/tampered bash "$INSTALL" --upgrade --impl zig >>/tmp/zig-install.log 2>&1; then
    FAIL=$((FAIL + 1)); echo "[FAIL] tampered payload is rejected"
else
    PASS=$((PASS + 1)); echo "[PASS] tampered payload is rejected"
fi
check "previous implementation still recorded as python" is_python
check "service still active after rejected upgrade" systemctl is-active --quiet "$SERVICE"
check "business IPC still works after rejected upgrade" ipc_closed_loop

# ---------------------------------------------------------------- python -> zig
echo "=== phase 5: explicit switch back to native Zig ==="
check_log "upgrade (--impl zig) rc=0" run_install --upgrade --impl zig
check "implementation record is zig again" is_zig
check "ExecStart native again" exec_start_native
check "running digest matches record again" running_sha_matches
check "business IPC after switching back" ipc_closed_loop
check "state sentinel still present" test -f /var/lib/rill-xray-agent-runtime/zig-upgrade-sentinel

# ---------------------------------------------------------------- uninstall
echo "=== phase 6: purge removes every managed path ==="
check_log "purge rc=0" bash "$UNINSTALL" --purge
check "runtime unit removed" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service'
check "native payload removed" bash -c '! test -e /opt/rill-xray-agent'
check "implementation record removed" bash -c '! test -e /etc/rill-xray-agent/implementation.json'

echo "=== PID1 still systemd at end ==="
check "PID1 still systemd" bash -c '[[ "$(ps -p 1 -o comm=)" == "systemd" ]]'

echo "=== totals ==="
echo "ZIG INSTALL suite: $PASS PASS, $FAIL FAIL"
if ((FAIL == 0)); then
    echo "ZIG INSTALL SUITE ALL PASS"
    exit 0
fi
echo "ZIG INSTALL SUITE FAILURES"
echo "--- zig-install.log (last 80 lines) ---"
tail -80 /tmp/zig-install.log
exit 1
