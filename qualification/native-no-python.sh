#!/usr/bin/env bash
# FZ-06/G6: executed INSIDE a systemd PID1 image with no python/python2/zig.
# No interpreter is installed or invoked here. The bundle and externally pinned
# helper are mounted read-only; only the Agent's own shell/native paths run.
set -uo pipefail

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "[PASS] $1"; }
bad()  { FAIL=$((FAIL+1)); echo "[FAIL] $1"; }
check() { local label=$1; shift; if "$@" >/tmp/nopy-check.out 2>&1; then ok "$label"; else bad "$label"; tail -3 /tmp/nopy-check.out | sed 's/^/       /'; fi; }

BUNDLE=${BUNDLE:?}
BUNDLE_SHA=${BUNDLE_SHA:?}
HELPER=${HELPER:?}
HELPER_SHA=${HELPER_SHA:?}
BOOTSTRAP=${BOOTSTRAP:?}
# Harness convenience: callers often compute host-side paths while mounting
# the evidence tree at /rxa inside the PID1 container. Translate that prefix;
# production callers simply pass paths visible on the target host.
if [[ "$BUNDLE" == /mnt/storage/rxa-full-zig/* && -d /rxa ]]; then BUNDLE=/rxa/${BUNDLE#/mnt/storage/rxa-full-zig/}; fi
if [[ "$HELPER" == /mnt/storage/rxa-full-zig/* && -d /rxa ]]; then HELPER=/rxa/${HELPER#/mnt/storage/rxa-full-zig/}; fi
if [[ "$BOOTSTRAP" == /mnt/storage/rxa-full-zig/* && -d /rxa ]]; then BOOTSTRAP=/rxa/${BOOTSTRAP#/mnt/storage/rxa-full-zig/}; fi

for x in python python2 python3 zig; do
    if command -v "$x" >/dev/null 2>&1; then bad "$x must be absent"; else ok "$x absent"; fi
done
for p in /usr/bin/python3 /usr/local/bin/python3 /usr/bin/python2 /usr/bin/zig; do
    [[ ! -e "$p" ]] && ok "absent $p" || bad "unexpected $p"
done
check "PID1 is systemd" test "$(ps -p 1 -o comm=)" = systemd

export RILL_XRAY_AGENT_BUNDLE_FILE="$BUNDLE"
export RILL_XRAY_AGENT_BUNDLE_SHA256="$BUNDLE_SHA"
export RILL_XRAY_AGENT_HELPER_FILE="$HELPER"
export RILL_XRAY_AGENT_HELPER_SHA256="$HELPER_SHA"

if bash "$BOOTSTRAP" 2>&1 | tee /var/tmp/nopy-install.log; then ok "fresh native install"; else bad "fresh native install"; tail -20 /var/tmp/nopy-install.log; fi
check "runtime active" systemctl is-active --quiet rill-xray-agent-runtime
check "agent active" systemctl is-active --quiet rill-xray-agent-agent
pid=$(systemctl show -p MainPID --value rill-xray-agent-runtime)
exe=$(readlink -f "/proc/$pid/exe")
check "runtime exe is installed native ELF" test "$exe" = /opt/rill-xray-agent/bin/native/rill-xray-agent-runtime
check "no Python payload tree" test ! -e /opt/rill-xray-agent/python
if find /opt/rill-xray-agent -name '*.py' -o -name 'python3' | grep -q .; then bad "no Python files in install tree"; else ok "no Python files in install tree"; fi
check "CLI health JSON" bash -c '/opt/rill-xray-agent/bin/rill-xray-agent --json health | grep -q "\"status\": \"ready\""'
check "CLI canApply stays closed" bash -c '/opt/rill-xray-agent/bin/rill-xray-agent --json health | grep -q "\"canApply\": false"'
check "root policy native" /opt/rill-xray-agent/bin/rill-xray-agent-root-policy status
check "manage status native" bash -c '/opt/rill-xray-agent/bin/rill-xray-agent-manage status-json | grep -q "\"installed\":true"'
check "observer native" /opt/rill-xray-agent/bin/rill-xray-agent-observer
check "verify-live" /opt/rill-xray-agent/bin/rill-xray-agent-manage verify-live
check "RillML status native" bash -c '/opt/rill-xray-agent/bin/rill-xray-agent --json rillml status | grep -q "\"available\""'
check "RillML isolated entrypoint native" /opt/rill-xray-agent/bin/rill-xray-agent-rillml --rillml-root /var/lib/rill-xray-agent-rillml status
if /opt/rill-xray-agent/bin/rill-xray-agent --impl python >/tmp/nopy-impl.out 2>&1; then bad "CLI --impl python rejected"; else rc=$?; [[ $rc -eq 2 ]] && ok "CLI --impl python rc=2" || bad "CLI --impl python rc=$rc"; fi
if RILL_AGENT_IMPL=python bash /etc/rill-xray-agent/scripts/rill_xray_agent_install.sh --upgrade >/tmp/nopy-installer-impl.out 2>&1; then bad "installer --impl python rejected"; else rc=$?; [[ $rc -eq 64 ]] && ok "installer RILL_AGENT_IMPL=python rc=64" || bad "installer impl rc=$rc"; fi

check "upgrade" bash "$BOOTSTRAP" --upgrade
check "runtime active after upgrade" systemctl is-active --quiet rill-xray-agent-runtime
check "health after upgrade" bash -c '/opt/rill-xray-agent/bin/rill-xray-agent --json health | grep -q "\"status\": \"ready\""'
check "ordinary uninstall" bash /etc/rill-xray-agent/scripts/rill_xray_agent_uninstall.sh
check "payload removed after uninstall" test ! -e /opt/rill-xray-agent
check "config retained after uninstall" test -f /etc/rill-xray-agent/config.json

echo "NO-PYTHON PID1 TOTALS: $PASS PASS, $FAIL FAIL"
[[ $FAIL -eq 0 ]]
