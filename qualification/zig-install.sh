#!/usr/bin/env bash
# FZ-07: real native candidate install chain under a REAL systemd PID1 using
# ONLY the canonical distribution bundle. Python remains test-side only; the
# retired dual-implementation switch is asserted to fail closed.
#
# Runs INSIDE a systemd-PID1 container. The repo is mounted read-only at /repo
# for the test/qualification helpers ONLY; the installed payload must come from
# the real bundle through the real bootstrap:
#
#   RILL_XRAY_AGENT_BUNDLE_FILE=<bundle> RILL_XRAY_AGENT_BUNDLE_SHA256=<sha> \
#     bash <bootstrap> [--upgrade] [--impl zig|python]
#
# There is no external-payload escape hatch (no RILL_AGENT_ZIG_PAYLOAD) and no
# source-tree native payload: a bundle that does not carry assets/zig/<triple>
# fails closed, which is exactly the defect this suite guards.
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
expect_fail() {
    local label=$1 expected=$2
    shift 2
    local out rc
    out=$("$@" 2>&1)
    rc=$?
    if [[ $rc -eq 0 ]]; then
        FAIL=$((FAIL + 1)); echo "[FAIL] $label (unexpected success)"
        return
    fi
    if [[ -n "$expected" && $rc -ne "$expected" ]]; then
        FAIL=$((FAIL + 1)); echo "[FAIL] $label (rc=$rc, want $expected)"
        printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
        return
    fi
    PASS=$((PASS + 1)); echo "[PASS] $label"
}

BUNDLE=${BUNDLE:-/bundle/bundle.tar.gz}
BUNDLE_SHA=${BUNDLE_SHA:-}
BOOTSTRAP=${BOOTSTRAP:-/repo/integrations/xray_bash_onekey/repository_files/scripts/rill_xray_agent_bootstrap.sh}
IPC_CLIENT=${IPC_CLIENT:-/repo/qualification/zig-ipc-client.py}
EXPECT_COMMIT=${EXPECT_COMMIT:-}
FROZEN=${FROZEN:-0}
FROZEN_COPY=${FROZEN_COPY:-}
SERVICE=rill-xray-agent-runtime.service
CFG=/etc/rill-xray-agent/config.json
RECORD=/etc/rill-xray-agent/implementation.json
USER_DROPIN=/etc/systemd/system/rill-xray-agent-runtime.service.d/50-operator.conf
OUR_DROPIN=/etc/systemd/system/rill-xray-agent-runtime.service.d/10-implementation.conf
RUNTIME_SOCK=/run/rill-xray-agent/runtime.sock
AGENT_SOCK=/run/rill-xray-agent/agent.sock
STATE_DIR=/var/lib/rill-xray-agent-runtime
PROD_ARGS=(
    '--max-completed 4096'
    '--ledger-max-entries 65536'
    '--ledger-max-bytes 67108864'
    '--replay-protection-seconds 21600'
)

: >/tmp/zig-install.log

host_triple() {
    case "$(uname -m)" in
        x86_64|amd64) echo x86_64-linux-musl ;;
        aarch64|arm64) echo aarch64-linux-musl ;;
        armv7l|armv7|armv8l) echo arm-linux-musleabihf ;;
        *) echo unknown ;;
    esac
}
TRIPLE=$(host_triple)

# The bootstrap no longer contains or invokes Python. It requires a native
# helper whose identity is established outside the bundle. CI/qualification
# supplies the checkout's verified install entrypoint as the harness-pinned
# helper; a real deployment must instead pass RILL_XRAY_AGENT_HELPER_FILE plus
# an externally pinned RILL_XRAY_AGENT_HELPER_SHA256 (immutable release
# checksum/manifest). No helper bytes ever come from the bundle itself.
if [[ -z "${RILL_XRAY_AGENT_HELPER_FILE:-}" && -z "${RILL_XRAY_AGENT_INSTALL_HELPER:-}" ]]; then
    helper_candidate="/repo/integrations/xray_bash_onekey/assets/zig/$TRIPLE/bin/rill-xray-agent-install"
    if [[ -x "$helper_candidate" ]]; then
        export RILL_XRAY_AGENT_HELPER_FILE="$helper_candidate"
        export RILL_XRAY_AGENT_HELPER_SHA256="$(sha256sum "$helper_candidate" | awk '{print $1}')"
    fi
fi

run_install() {
    RILL_XRAY_AGENT_BUNDLE_FILE="$BUNDLE" \
    RILL_XRAY_AGENT_BUNDLE_SHA256="$BUNDLE_SHA" \
    RILL_AGENT_EXPECT_BUILD_COMMIT="$EXPECT_COMMIT" \
        bash "$BOOTSTRAP" "$@"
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
elif key == 'source':
    print(record.get('sourceSha256') or '')
elif key == 'runtimeSha':
    print(record['files']['rill-xray-agent-runtime']['sha256'])
else:
    raise SystemExit(f'unknown field {key}')
PY
}

is_zig() { [[ "$(rec implementation)" == zig ]]; }
is_python() { [[ "$(rec implementation)" == python ]]; }
target_matches() { [[ "$(rec target)" == "$TRIPLE" ]]; }
commit_matches() {
    [[ -n "$EXPECT_COMMIT" ]] || return 0
    [[ "$(rec commit)" == "$EXPECT_COMMIT" ]]
}
source_identity_present() {
    local value
    value=$(rec source)
    [[ "$value" =~ ^[0-9a-f]{64}$ ]]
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
exec_start_keeps_limits() {
    local args
    args=$(systemctl show -p ExecStart --value "$SERVICE")
    local want
    for want in "${PROD_ARGS[@]}"; do
        case "$args" in *"$want"*) ;; *) return 1 ;; esac
    done
}
proc_cmdline_keeps_limits() {
    local args
    args=$(tr '\0' ' ' < "/proc/$(runtime_pid)/cmdline")
    local want
    for want in "${PROD_ARGS[@]}"; do
        case "$args" in *"$want"*) ;; *) return 1 ;; esac
    done
}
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
user_dropin_intact() {
    [[ -f "$USER_DROPIN" ]] && cmp -s "$USER_DROPIN" /tmp/operator-dropin.sha
}

# Closed-loop business IPC against the real socket. Fails on any error envelope.
ipc_closed_loop() {
    python3 - "$RUNTIME_SOCK" <<'PY'
import json, socket, sys, time
path = sys.argv[1]

def call(method, body=None):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    try:
        s.connect(path)
        req = {'schemaVersion': 3, 'requestId': method, 'method': method}
        if body is not None:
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
did = 'zig-install-e2e-' + str(time.time_ns())
r = call('register', {'decisionId': did, 'capability': 'route',
                      'modelGeneration': 7, 'createdAtEpochSeconds': 1700000000})
assert r.get('ok') is True and r['result']['result']['status'] in ('registered', 'idempotent'), r
r = call('rootResult', {'decisionId': did, 'result': {'status': 'applied', 'detail': {'a': 1}}})
assert r.get('ok') is True, r
r = call('feedback', {'decisionId': did, 'outcome': 'success'})
assert r.get('ok') is True and r['result']['result'].get('accepted') is True, r
r = call('inspect', {'decisionId': did})
assert r.get('ok') is True, r
print('ipc-closed-loop-ok')
PY
}

# Build a tampered copy of the real bundle (mutating one member) so the
# installer, not the bootstrap SHA gate, must reject it.
tamper_bundle() {
    local mode=$1 out=$2
    python3 - "$BUNDLE" "$TRIPLE" "$out" "$mode" <<'PY'
import io, json, sys, tarfile
src, triple, out, mode = sys.argv[1:5]
runtime = f'assets/zig/{triple}/bin/rill-xray-agent-runtime'
manifest = f'assets/zig/{triple}/manifest.json'
raw = io.BytesIO()
with tarfile.open(src, 'r:gz') as tar, tarfile.open(fileobj=raw, mode='w', format=tarfile.GNU_FORMAT) as dst:
    for member in tar.getmembers():
        data = tar.extractfile(member).read()
        if member.name == runtime and mode == 'binary':
            data = data[:-1] + bytes([data[-1] ^ 0xFF])
        elif member.name == manifest and mode == 'manifest':
            parsed = json.loads(data.decode())
            parsed['trustedVendorSignature'] = 'self-signed'
            data = (json.dumps(parsed, indent=2) + '\n').encode()
        info = tarfile.TarInfo(member.name)
        info.size = len(data)
        info.mtime = 0
        info.mode = member.mode
        info.uid = info.gid = 0
        dst.addfile(info, io.BytesIO(data))
with open(out, 'wb') as stream:
    import gzip
    with gzip.GzipFile(fileobj=stream, mode='wb', compresslevel=9, mtime=0) as gz:
        gz.write(raw.getvalue())
PY
    sha256sum "$out" | awk '{print $1}'
}

run_tampered() {
    local bundle=$1 sha=$2
    RILL_XRAY_AGENT_BUNDLE_FILE="$bundle" RILL_XRAY_AGENT_BUNDLE_SHA256="$sha" \
        RILL_AGENT_EXPECT_BUILD_COMMIT="$EXPECT_COMMIT" \
        bash "$BOOTSTRAP" --upgrade --impl zig
}

echo "=== RX-FINAL native install suite (canonical bundle only) ==="
echo "bundle=$BUNDLE sha=${BUNDLE_SHA:0:12} expect_commit=$EXPECT_COMMIT arch=$(uname -m)"
if [[ ! -f "$BUNDLE" || ! "$BUNDLE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "缺少最终 bundle 或其 SHA-256" >&2
    exit 2
fi
check "PID1 is systemd" bash -c '[[ "$(ps -p 1 -o comm=)" == "systemd" ]]'
frozen_bundle_sha() {
    [[ "$(sha256sum "$BUNDLE" | awk '{print $1}')" == "$BUNDLE_SHA" ]]
}
frozen_copies_identical() {
    [[ -n "$FROZEN_COPY" && -f "$FROZEN_COPY" ]] || return 1
    cmp -s "$BUNDLE" "$FROZEN_COPY"
}
if [[ "$FROZEN" == 1 ]]; then
    # Item 4: the artifact under test must be the one committed to the repo,
    # byte for byte (no rebuild, no replaced payload).
    check "frozen bundle sha256 matches its pinned digest" frozen_bundle_sha
    check "frozen bundle is byte-identical to the committed copy" frozen_copies_identical
fi
check "bundle carries the native payload for this architecture" bash -c '
    python3 - "$1" "$2" <<'"'"'PY'"'"'
import sys, tarfile
names = set(tarfile.open(sys.argv[1]).getnames())
need = {f"assets/zig/{sys.argv[2]}/manifest.json", f"assets/zig/{sys.argv[2]}/SHA256SUMS"}
need |= {f"assets/zig/{sys.argv[2]}/bin/{n}" for n in
         ("rill-xray-agent", "rill-xray-agent-agent", "rill-xray-agent-apply",
          "rill-xray-agent-auto-evaluate", "rill-xray-agent-install",
          "rill-xray-agent-manage", "rill-xray-agent-observer",
          "rill-xray-agent-rillml", "rill-xray-agent-root-policy",
          "rill-xray-agent-runtime")}
missing = need - names
assert not missing, missing
PY' bash "$BUNDLE" "$TRIPLE"

# An operator-authored override in the SAME .service.d directory must survive
# install, upgrade, implementation switches, rollback, uninstall and purge.
install -d -m 0755 "$(dirname "$USER_DROPIN")"
printf '[Service]\n# operator-owned override, must never be removed by Rill\nEnvironment=RILL_OPERATOR_SENTINEL=1\n' > "$USER_DROPIN"
cp "$USER_DROPIN" /tmp/operator-dropin.sha

# ---------------------------------------------------------------- fresh install
echo "=== phase 1: fresh install from the bundle selects native Zig ==="
check_log "fresh install via bootstrap (default zig) rc=0" run_install
check "implementation record is zig" is_zig
check "implementation target matches host" target_matches
check "recorded build commit matches expected exactly" commit_matches
check "recorded source identity present" source_identity_present
check "unit active" systemctl is-active --quiet "$SERVICE"
check "ExecStart points at bin/native" exec_start_native
check "ExecStart keeps production limits" exec_start_keeps_limits
check "/proc/<pid>/cmdline keeps production limits" proc_cmdline_keeps_limits
check "/proc/<pid>/exe is the installed native runtime" is_native_exe
check "running binary digest == installer record" running_sha_matches
check "running ELF class/machine matches the host target" elf_matches_host
check "runtime socket connects" wait_sock "$RUNTIME_SOCK"
check "agent socket connects" wait_sock "$AGENT_SOCK"
check "business IPC closed loop" ipc_closed_loop
check "audit chain written by the native runtime" bash -c 'test -s /var/lib/rill-xray-agent-runtime/audit/events-000001.jsonl && test -f /var/lib/rill-xray-agent-runtime/audit/head.json'
check "runtime state records the native implementation" bash -c 'python3 -c "import json;d=json.load(open(\"/etc/rill-xray-agent/implementation.json\"));assert d[\"implementation\"]==\"zig\",d"'
check "config mode observe-only" mode_is observe-only
check "production Apply unit uses the native executor" bash -c 'grep -q "bin/rill-xray-agent-apply" /etc/systemd/system/rill-xray-agent-apply.service && test -x /opt/rill-xray-agent/bin/rill-xray-agent-apply'
# ReadWritePaths= in the shipped unit fails the whole oneshot (226/NAMESPACE)
# when a listed path is missing, so the installer owns that directory.
check "apply delivery directory exists before any apply" test -d /var/lib/rill-xray-agent-runtime/delivery
check "operator drop-in untouched after install" user_dropin_intact
check "installer-owned drop-in exists" test -f "$OUR_DROPIN"

# ---------------------------------------------------------------- zig -> zig
echo "=== phase 2: Zig -> Zig upgrade preserves state, identity and limits ==="
BEFORE_PID=$(runtime_pid)
BEFORE_SHA=$(rec runtimeSha)
printf 'zig-upgrade-sentinel\n' >"$STATE_DIR/zig-upgrade-sentinel"
check_log "upgrade via bootstrap rc=0" run_install --upgrade
check "state sentinel retained across upgrade" test -f "$STATE_DIR/zig-upgrade-sentinel"
check "recorded runtime digest unchanged" test "$(rec runtimeSha)" = "$BEFORE_SHA"
check "process restarted (new PID)" test "$(runtime_pid)" != "$BEFORE_PID"
check "still native after upgrade" exec_start_native
check "limits preserved after upgrade" exec_start_keeps_limits
check "running digest still matches record" running_sha_matches
check "business IPC after upgrade" ipc_closed_loop
check "operator drop-in untouched after upgrade" user_dropin_intact

# ------------------------------------------------- retired Python dual impl
echo "=== phase 3: Python implementation selection is rejected explicitly ==="
expect_fail "--impl python rejected with rc=64" 64 run_install --upgrade --impl python
expect_fail "RILL_AGENT_IMPL=python rejected with rc=64" 64 \
    env RILL_AGENT_IMPL=python RILL_XRAY_AGENT_BUNDLE_FILE="$BUNDLE" \
        RILL_XRAY_AGENT_BUNDLE_SHA256="$BUNDLE_SHA" \
        bash "$BOOTSTRAP" --upgrade
check "native record unchanged after rejection" is_zig
check "native ExecStart unchanged after rejection" exec_start_native
check "business IPC after rejected Python selection" ipc_closed_loop
check "operator drop-in untouched after rejection" user_dropin_intact

# ------------------------------------------- post-commit failure injection
echo "=== phase 4: injected post-commit failure rolls back the native payload ==="
EXPECTED_ZIG_SHA=$(runtime_exe_sha)
check_log "injected failure is reported as an upgrade failure" expect_fail "injected post-commit rollback" "" \
    env RILL_AGENT_TEST_FAIL_AFTER_RESTART=1 RILL_XRAY_AGENT_BUNDLE_FILE="$BUNDLE" \
        RILL_XRAY_AGENT_BUNDLE_SHA256="$BUNDLE_SHA" RILL_AGENT_EXPECT_BUILD_COMMIT="$EXPECT_COMMIT" \
        bash "$BOOTSTRAP" --upgrade --impl zig
check "rollback restored the previous native implementation" is_zig
check "rollback restored the native ExecStart" exec_start_native
check "rollback restored the previous runtime binary identity" test "$(runtime_exe_sha)" = "$EXPECTED_ZIG_SHA"
check "service is active after rollback" systemctl is-active --quiet "$SERVICE"
check "business IPC works after rollback" ipc_closed_loop
check "operator drop-in untouched after rollback" user_dropin_intact
check "no half-written implementation record" bash -c 'python3 -c "import json;json.load(open(\"/etc/rill-xray-agent/implementation.json\"))"'
check "upgrade transaction directories are cleaned or retained consistently" bash -c '
    python3 - <<PY
import pathlib
root = pathlib.Path("/var/lib/rill-xray-agent-root/transactions")
for path in root.glob(".upgrade-*"):
    assert (path / "prepared").exists() or (path / "committed").exists(), path
PY'

# ---------------------------------------------------------------- tamper
echo "=== phase 5: tampered payloads fail closed before any host change ==="
TAMPER_TMP=/tmp/tamper
rm -rf "$TAMPER_TMP" && mkdir -p "$TAMPER_TMP"
BIN_SHA=$(tamper_bundle binary "$TAMPER_TMP/bundle-binary.tar.gz")
check_log "tampered binary rejected by the installer" expect_fail "tampered binary" "66" \
    run_tampered "$TAMPER_TMP/bundle-binary.tar.gz" "$BIN_SHA"
check "previous native implementation still recorded" is_zig
check "service still active after rejected upgrade" systemctl is-active --quiet "$SERVICE"
check "business IPC still works after rejected upgrade" ipc_closed_loop
MANIFEST_SHA=$(tamper_bundle manifest "$TAMPER_TMP/bundle-manifest.tar.gz")
check_log "manifest with an unknown field rejected" expect_fail "unknown manifest field" "66" \
    run_tampered "$TAMPER_TMP/bundle-manifest.tar.gz" "$MANIFEST_SHA"
check "previous native implementation still recorded (manifest tamper)" is_zig

# ------------------------------------------------- reinstall after rejection
echo "=== phase 6: valid native upgrade still converges after rejections ==="
check_log "upgrade (--impl zig) rc=0" run_install --upgrade --impl zig
check "implementation record is zig" is_zig
check "ExecStart native" exec_start_native
check "limits preserved after upgrade" exec_start_keeps_limits
check "/proc/<pid>/cmdline limits after upgrade" proc_cmdline_keeps_limits
check "running digest matches record" running_sha_matches
check "business IPC after upgrade" ipc_closed_loop
check "state sentinel still present" test -f "$STATE_DIR/zig-upgrade-sentinel"
check "operator drop-in untouched after upgrade" user_dropin_intact

# ---------------------------------------------------------------- uninstall
echo "=== phase 7: ordinary uninstall keeps config/state and user overrides ==="
check_log "ordinary uninstall rc=0" bash /etc/rill-xray-agent/scripts/rill_xray_agent_uninstall.sh
check "runtime unit removed" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service'
check "native payload removed" bash -c '! test -e /opt/rill-xray-agent'
check "implementation record removed" bash -c '! test -e /etc/rill-xray-agent/implementation.json'
check "installer-owned drop-in removed" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service.d/10-implementation.conf'
check "operator drop-in preserved by ordinary uninstall" user_dropin_intact
check "config retained by ordinary uninstall" test -f "$CFG"
check "runtime state retained by ordinary uninstall" test -d "$STATE_DIR"

echo "=== phase 8: reinstall then purge removes every managed path ==="
check_log "reinstall via bootstrap rc=0" run_install
check "native runtime active again" systemctl is-active --quiet "$SERVICE"
check_log "purge rc=0" bash /etc/rill-xray-agent/scripts/rill_xray_agent_uninstall.sh --purge
check "runtime unit removed after purge" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service'
check "native payload removed after purge" bash -c '! test -e /opt/rill-xray-agent'
check "implementation record removed after purge" bash -c '! test -e /etc/rill-xray-agent/implementation.json'
check "installer-owned drop-in removed after purge" bash -c '! test -e /etc/systemd/system/rill-xray-agent-runtime.service.d/10-implementation.conf'
check "config removed by purge" bash -c '! test -e /etc/rill-xray-agent/config.json'
check "operator drop-in preserved by purge" user_dropin_intact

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
