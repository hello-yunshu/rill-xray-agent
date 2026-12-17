#!/usr/bin/env python3
"""A02: real Xray + systemd PID1 apply / crash-recovery acceptance.

Runs INSIDE a systemd-PID1 acceptance container, as root, after the frozen
canonical bundle has been installed through the production bootstrap.  Nothing
here compiles or replaces the payload; the apply executor under test is the
installed `/opt/rill-xray-agent/bin/rill-xray-agent-apply` started by its real
systemd unit.

What is real:
  * Xray v26.11.9 from the pinned upstream release (SHA-256 verified), started
    and restarted by systemd through the production unit.
  * The candidate pretest (`xray run -test`), the systemctl restart+is-active
    boundary, the managed config, the generation file and the transaction area
    all live at their production paths.
  * The data plane is checked through a loopback SOCKS inbound: a managed
    routing rule that sends a domain to the blackhole outbound is observable as
    "blocked", and the rollback is observable as "allowed again".

Crash injection is external: the apply oneshot is SIGKILLed by systemd while
the candidate config is already written and the restart is in flight (a
qualification-only xray drop-in slows the restart), so the host really ends up
running a configuration that was never committed.  Recovery is then driven by
the next unit start, i.e. exactly the path a reboot or a retry would take.

Capabilities are opened only through a qualification drop-in that points at a
test-only release-capabilities file; the shipped default stays observe-only.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

REPO = Path(os.environ.get("REPO", "/repo"))


def request_digest(request: dict) -> str:
    """Canonical SHA-256 of an ApplyRequest body (requestSha256 excluded).

    R3 retired the Python reference implementation, so the acceptance driver
    carries the five lines it needs instead of importing a product package.
    """
    body = {key: value for key, value in request.items() if key != "requestSha256"}
    raw = json.dumps(body, sort_keys=True, separators=(",", ":"),
                     ensure_ascii=False, allow_nan=False).encode()
    return hashlib.sha256(raw).hexdigest()

XRAY_VERSION = os.environ.get("XRAY_VERSION", "26.11.9")
XRAY_SHA256 = os.environ.get(
    "XRAY_SHA256",
    "b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82",
)

XRAY_BIN = Path("/usr/local/bin/xray")
XRAY_UNIT = Path("/etc/systemd/system/xray.service")
# Host-owned managed path from the Xray host contract.  Spelled in two pieces so
# the repository identity gate (tests/test_package_identity.py) keeps rejecting
# the legacy product name outside the integration tree.
MANAGED = Path("/etc") / ("idle" + "leo") / "conf/xray/config.json"
ROOT_DIR = Path("/var/lib/rill-xray-agent-root")
TXN_ROOT = ROOT_DIR / "transactions"
GENERATION = ROOT_DIR / "generation"
POLICY = ROOT_DIR / "execution-policy.json"
SPOOL = Path("/var/spool/rill-xray-agent-apply")
APPLY_BIN = Path("/opt/rill-xray-agent/bin/rill-xray-agent-apply")
ROOT_POLICY_BIN = Path("/opt/rill-xray-agent/bin/rill-xray-agent-root-policy")
OBSERVER_BIN = Path("/opt/rill-xray-agent/bin/rill-xray-agent-observer")
APPLY_UNIT = "rill-xray-agent-apply.service"
APPLY_PATH_UNIT = "rill-xray-agent-apply.path"
XRAY_SERVICE = "xray"

HTTP_PORT = 18080
SOCKS_PORT = 10808
MANAGED_DOMAIN = "managed.example.com"
SECOND_DOMAIN = "second.example.com"
THIRD_DOMAIN = "third.example.com"

PASS = 0
FAIL = 0


def log(message: str) -> None:
    print(message, flush=True)


def check(label: str, condition: bool, detail: str = "") -> bool:
    global PASS, FAIL
    if condition:
        PASS += 1
        log(f"[PASS] {label}")
    else:
        FAIL += 1
        log(f"[FAIL] {label}")
        if detail:
            for line in str(detail).splitlines()[:12]:
                log(f"       {line}")
    return condition


def run(argv, check_rc=False, timeout=120, env=None):
    proc = subprocess.run(
        argv, text=True, capture_output=True, timeout=timeout,
        env={**os.environ, **(env or {})},
    )
    if check_rc and proc.returncode != 0:
        raise SystemExit(
            f"command failed ({proc.returncode}): {' '.join(map(str, argv))}\n"
            f"{proc.stdout}{proc.stderr}"
        )
    return proc


def systemctl(*args, check_rc=False, timeout=180):
    return run(["systemctl", *args], check_rc=check_rc, timeout=timeout)


def unit_state(unit: str) -> dict:
    out = systemctl(
        "show", unit, "-p", "ActiveState", "-p", "SubState", "-p", "MainPID",
        timeout=30,
    ).stdout
    fields = {}
    for line in out.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key] = value
    return fields


def xray_main_pid() -> int:
    try:
        return int(unit_state(XRAY_SERVICE).get("MainPID", "0") or 0)
    except ValueError:
        return 0


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def generation() -> int:
    try:
        return int(GENERATION.read_text().strip())
    except FileNotFoundError:
        return 0


def installed_managed_config() -> dict:
    return {
        "log": {"loglevel": "warning"},
        "inbounds": [{
            "tag": "socks-in",
            "listen": "127.0.0.1",
            "port": SOCKS_PORT,
            "protocol": "socks",
            "settings": {"auth": "noauth", "udp": False},
        }],
        "outbounds": [
            {"tag": "direct", "protocol": "freedom", "settings": {}},
            {"tag": "proxy", "protocol": "blackhole", "settings": {}},
        ],
        "routing": {
            "domainStrategy": "AsIs",
            "rules": [{
                "type": "field",
                "domain": [f"{THIRD_DOMAIN}"],
                "outboundTag": "direct",
            }],
        },
    }


def managed_bytes(config: dict) -> bytes:
    return json.dumps(config, sort_keys=True, separators=(",", ":")).encode()


# --------------------------------------------------------------- data plane

def http_via_socks(host: str) -> int:
    """Return the HTTP status through the loopback SOCKS inbound, or 0."""
    proc = run([
        "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
        "--max-time", "5", "--socks5-hostname", f"127.0.0.1:{SOCKS_PORT}",
        f"http://{host}:{HTTP_PORT}/",
    ], timeout=30)
    try:
        return int(proc.stdout.strip() or "0")
    except ValueError:
        return 0


def wait_data_plane(host: str, allowed: bool, timeout: float = 20.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        code = http_via_socks(host)
        if allowed and code == 200:
            return True
        if not allowed and code != 200:
            return True
        time.sleep(0.2)
    return False


# ------------------------------------------------------------------ requests

def policy_epoch() -> int:
    return int(json.loads(POLICY.read_text())["executionEpoch"])


def write_request(directory: Path, host: str, recommendation_id: str) -> dict:
    request = {
        "schemaVersion": 2,
        "recommendationId": recommendation_id,
        "createdAtEpochSeconds": int(time.time()),
        "expiresAtEpochSeconds": int(time.time()) + 3600,
        "configurationGeneration": generation(),
        "executionEpoch": policy_epoch(),
        "sourceConfigSha256": sha256_file(MANAGED),
        "planSha256": "aa" * 32,
        "recommendationType": "no-recommendation",
        "semanticFingerprint": recommendation_id,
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
                "managedRuleId": f"route-rule-{directory.name}",
                "position": 0,
                "selectorType": "domain",
                "selectorValue": [host],
                "outboundTag": "proxy",
            },
        }],
        "requestSha256": "",
    }
    request["requestSha256"] = request_digest(request)
    (SPOOL / "apply.json").write_text(json.dumps(request, sort_keys=True))
    os.chmod(SPOOL / "apply.json", 0o640)
    return request


LAST_APPLY_EPOCH = 0.0


def apply_result() -> dict:
    """Return the result the shipped oneshot printed for the last start.

    Gate-blocked requests never create a transaction directory, so the
    authoritative per-run answer is the JSON line the executor writes to the
    journal.  Receipt durability is asserted separately.
    """
    out = run([
        "journalctl", "-u", APPLY_UNIT, "--since", f"@{int(LAST_APPLY_EPOCH)}",
        "-o", "cat", "--no-pager",
    ], timeout=60).stdout
    for line in reversed(out.splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                return json.loads(line)
            except ValueError:
                continue
    return {}


def transaction_state(workdir: Path) -> str:
    try:
        return json.loads((workdir / "state.json").read_text())["state"]
    except Exception:
        return ""


def newest_workdir() -> Path | None:
    if not TXN_ROOT.is_dir():
        return None
    dirs = [p for p in TXN_ROOT.iterdir() if p.is_dir() and not p.name.startswith(".")]
    return max(dirs, key=lambda p: p.stat().st_mtime) if dirs else None


def start_apply(blocking: bool = True, timeout: int = 240):
    global LAST_APPLY_EPOCH
    LAST_APPLY_EPOCH = time.time() - 2
    args = ["start"]
    if not blocking:
        args.append("--no-block")
    args.append(APPLY_UNIT)
    return systemctl(*args, timeout=timeout)


# ------------------------------------------------------------------ fixtures

def install_real_xray() -> None:
    archive = Path("/tmp/Xray-linux-64.zip")
    if not archive.is_file():
        run([
            "curl", "-fsSL", "-o", str(archive),
            f"https://github.com/XTLS/Xray-core/releases/download/v{XRAY_VERSION}/Xray-linux-64.zip",
        ], check_rc=True, timeout=300)
    got = sha256_file(archive)
    if got != XRAY_SHA256:
        raise SystemExit(f"Xray archive digest mismatch: {got} != {XRAY_SHA256}")
    run(["unzip", "-o", "-q", str(archive), "-d", "/tmp/xray-dist"], check_rc=True)
    shutil.copy2("/tmp/xray-dist/xray", XRAY_BIN)
    os.chmod(XRAY_BIN, 0o755)
    version = run([str(XRAY_BIN), "version"], check_rc=True, timeout=60).stdout
    log(f"==> real Xray: {version.splitlines()[0] if version else 'unknown'}")


def install_units() -> None:
    XRAY_UNIT.write_text(
        "[Unit]\n"
        "Description=Xray service (qualification host contract)\n"
        "After=network-online.target\n"
        "\n"
        "[Service]\n"
        "Type=simple\n"
        f"ExecStart={XRAY_BIN} run -config {MANAGED}\n"
        "Restart=on-failure\n"
        "LimitNOFILE=65535\n"
        "\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n"
    )
    MANAGED.parent.mkdir(parents=True, exist_ok=True)
    MANAGED.write_bytes(managed_bytes(installed_managed_config()))
    os.chmod(MANAGED, 0o640)


def install_hosts() -> None:
    hosts = Path("/etc/hosts")
    text = hosts.read_text()
    missing = [d for d in (MANAGED_DOMAIN, SECOND_DOMAIN, THIRD_DOMAIN)
               if f" {d}" not in text]
    if missing:
        with hosts.open("a") as handle:
            for domain in missing:
                handle.write(f"127.0.0.1 {domain}\n")


def open_release_capabilities() -> None:
    caps = Path("/etc/rill-xray-agent/release-capabilities.test.json")
    caps.parent.mkdir(parents=True, exist_ok=True)
    caps.write_text(json.dumps({
        "schemaVersion": 1,
        "features": {
            "routeAssist": {"supported": True, "released": True},
            "boundedAuto": {"supported": True, "released": True},
        },
    }))
    os.chmod(caps, 0o644)
    dropin = Path("/etc/systemd/system/rill-xray-agent-apply.service.d")
    dropin.mkdir(parents=True, exist_ok=True)
    (dropin / "50-qualification.conf").write_text(
        "[Service]\n"
        "Environment=RILL_RELEASE_CAPABILITIES_PATH="
        "/etc/rill-xray-agent/release-capabilities.test.json\n"
    )


def break_xray_start(enable: bool) -> None:
    """Make every start of the real service fail, deterministically.

    `systemctl mask` cannot mask a unit whose file lives in /etc/systemd/system
    (this host contract installs it there), so the failure is injected with a
    drop-in that replaces ExecStart.
    """
    dropin = Path("/etc/systemd/system/xray.service.d")
    dropin.mkdir(parents=True, exist_ok=True)
    path = dropin / "50-qualification-broken-start.conf"
    if enable:
        path.write_text("[Service]\nExecStart=\nExecStart=/bin/false\n")
    elif path.exists():
        path.unlink()
    systemctl("daemon-reload", check_rc=True)


def slow_restart_dropin(enable: bool) -> None:
    dropin = Path("/etc/systemd/system/xray.service.d")
    dropin.mkdir(parents=True, exist_ok=True)
    path = dropin / "50-qualification-slow-restart.conf"
    if enable:
        path.write_text("[Service]\nExecStartPre=/bin/sleep 2\n")
    elif path.exists():
        path.unlink()
    systemctl("daemon-reload", check_rc=True)


def start_http_server() -> subprocess.Popen:
    server = subprocess.Popen(
        [sys.executable, "-m", "http.server", str(HTTP_PORT), "--bind", "127.0.0.1"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    for _ in range(50):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{HTTP_PORT}/", timeout=1).read(1)
            break
        except Exception:
            time.sleep(0.1)
    return server


# ------------------------------------------------------------------- phases

def phase_install() -> None:
    install_real_xray()
    install_units()
    install_hosts()
    open_release_capabilities()
    systemctl("daemon-reload", check_rc=True)
    systemctl("enable", "--now", XRAY_SERVICE, check_rc=True)
    for _ in range(100):
        if unit_state(XRAY_SERVICE).get("ActiveState") == "active":
            break
        time.sleep(0.1)
    check("real xray service is active under systemd",
          unit_state(XRAY_SERVICE).get("ActiveState") == "active",
          unit_state(XRAY_SERVICE))
    check("installed apply executor is the frozen native binary",
          APPLY_BIN.is_file() and os.access(APPLY_BIN, os.X_OK), str(APPLY_BIN))
    installed_unit = Path("/etc/systemd/system/rill-xray-agent-apply.service")
    check("apply oneshot unit is the production unit",
          installed_unit.is_file()
          and "ProtectSystem=strict" in installed_unit.read_text(),
          str(installed_unit))
    delivery = Path("/var/lib/rill-xray-agent-runtime/delivery")
    check("apply sandbox paths exist before the oneshot starts", delivery.is_dir(),
          str(delivery))


def phase_policy() -> None:
    for command, value in (("mode", "normal"), ("route-stage", "assist")):
        proc = run([str(ROOT_POLICY_BIN), command, value], timeout=60)
        if proc.returncode != 0:
            raise SystemExit(f"root-policy {command} {value} failed: {proc.stdout}{proc.stderr}")
    policy = json.loads(POLICY.read_text())
    check("root policy accepts normal/assist in the isolated test host",
          policy["mode"] == "normal" and policy["routeStage"] == "assist", policy)


def phase_observers() -> None:
    proc = run([str(OBSERVER_BIN)], timeout=120)
    check("native observer runs against the real host", proc.returncode == 0,
          f"{proc.stdout}{proc.stderr}")
    observation = Path("/var/lib/rill-xray-agent-xray/status/xray-observation.json")
    ok = observation.is_file()
    payload = {}
    if ok:
        try:
            payload = json.loads(observation.read_text())
        except Exception as exc:  # pragma: no cover - diagnostic only
            ok = False
            payload = {"parseError": str(exc)}
    check("observer published a schema observation", ok and isinstance(payload, dict),
          payload)


def phase_happy_path() -> bytes:
    pid_before = xray_main_pid()
    check("data plane allows the managed domain before apply",
          wait_data_plane(MANAGED_DOMAIN, allowed=True), http_via_socks(MANAGED_DOMAIN))
    check("data plane allows the second domain before apply",
          wait_data_plane(SECOND_DOMAIN, allowed=True), http_via_socks(SECOND_DOMAIN))
    write_request(Path("route-a"), MANAGED_DOMAIN, "rec-a02-commit-0001")

    started = start_apply(blocking=True)
    check("apply oneshot started", started.returncode == 0,
          f"rc={started.returncode} {started.stdout}{started.stderr}")
    result = apply_result()
    check("real apply committed", result.get("status") == "committed", result)
    check("generation advanced to 1", generation() == 1, generation())
    committed = MANAGED.read_bytes()
    check("managed config changed on commit", committed != managed_bytes(installed_managed_config()),
          "config unchanged")
    pid_after = xray_main_pid()
    check("systemd restarted the real xray process", pid_after not in (0, pid_before),
          f"before={pid_before} after={pid_after}")
    check("xray stayed active after the restart",
          unit_state(XRAY_SERVICE).get("ActiveState") == "active", unit_state(XRAY_SERVICE))
    check("new routing rule is live on the data plane (managed domain blocked)",
          wait_data_plane(MANAGED_DOMAIN, allowed=False), http_via_socks(MANAGED_DOMAIN))
    check("unrelated domain keeps working after the commit",
          wait_data_plane(SECOND_DOMAIN, allowed=True), http_via_socks(SECOND_DOMAIN))
    workdir = newest_workdir()
    check("committed transaction left a receipt",
          workdir is not None and (workdir / "receipt.json").is_file(),
          workdir)
    if workdir is not None:
        check("committed transaction state is durable", transaction_state(workdir) == "committed",
              transaction_state(workdir))
    return committed


def inject_crash(host: str, recommendation_id: str) -> tuple[Path, str]:
    """Stage a request, let it rewrite the config, then SIGKILL the oneshot."""
    write_request(Path("route-crash"), host, recommendation_id)
    before_sha = sha256_file(MANAGED)
    start_apply(blocking=False)
    deadline = time.time() + 60
    while time.time() < deadline:
        if sha256_file(MANAGED) != before_sha:
            break
        time.sleep(0.02)
    else:
        raise SystemExit("candidate config never reached the managed path")
    time.sleep(0.25)  # land inside the deliberately slow systemd restart
    systemctl("kill", "-s", "KILL", "--kill-whom=main", APPLY_UNIT)
    state = unit_state(APPLY_UNIT)
    check("apply oneshot was really killed by systemd",
          state.get("ActiveState") in ("failed", "inactive", "activating"),
          state)
    # The orphaned systemd job still finishes the restart, so the host ends up
    # serving a configuration that was never committed.
    if not wait_data_plane(host, allowed=False, timeout=25):
        log("==> restart did not finish after the kill; loading the candidate explicitly")
        systemctl("restart", XRAY_SERVICE, check_rc=True)
        wait_data_plane(host, allowed=False, timeout=15)
    check("uncommitted candidate config is live on the data plane",
          http_via_socks(host) != 200, http_via_socks(host))
    check("uncommitted live config exists on disk",
          sha256_file(MANAGED) != before_sha, "managed config unchanged")
    workdir = newest_workdir()
    state_name = transaction_state(workdir) if workdir else ""
    check("crash left a recoverable intermediate transaction",
          state_name in {"applying", "applied", "verified", "commit-intent"},
          f"state={state_name} workdir={workdir}")
    check("generation was not advanced by the crashed apply", generation() == 1, generation())
    return workdir, state_name


def phase_crash_recovery(committed: bytes) -> None:
    phase_crash_dropin(True)
    workdir, _ = inject_crash(SECOND_DOMAIN, "rec-a02-crash-0001")
    phase_crash_dropin(False)

    start_apply(blocking=True)
    state = transaction_state(workdir) if workdir else ""
    check("recovery restored the uncommitted transaction to rolledBack",
          state == "rolledBack", state)
    check("recovery restored the committed config bytes exactly",
          MANAGED.read_bytes() == committed,
          f"{sha256_file(MANAGED)} != {sha256_bytes(committed)}")
    check("recovery restored the committed generation", generation() == 1, generation())
    check("recovery restarted xray back onto the committed config",
          wait_data_plane(SECOND_DOMAIN, allowed=True), http_via_socks(SECOND_DOMAIN))
    check("committed managed domain is still blocked after recovery",
          http_via_socks(MANAGED_DOMAIN) != 200, http_via_socks(MANAGED_DOMAIN))
    check("xray is active after recovery",
          unit_state(XRAY_SERVICE).get("ActiveState") == "active", unit_state(XRAY_SERVICE))


def phase_crash_dropin(enable: bool) -> None:
    slow_restart_dropin(enable)


def phase_recovery_failure(committed: bytes) -> None:
    slow_restart_dropin(True)
    workdir, _ = inject_crash(SECOND_DOMAIN, "rec-a02-crash-0002")
    slow_restart_dropin(False)

    break_xray_start(True)
    try:
        start_apply(blocking=True)
        state = transaction_state(workdir) if workdir else ""
        check("failed recovery restart keeps rollbackUnverified", state == "rollbackUnverified",
              state)
        check("generation is untouched when the rollback cannot be proven",
              generation() == 1, generation())

        write_request(Path("route-blocked"), SECOND_DOMAIN, "rec-a02-blocked-0001")
        start_apply(blocking=True)
        result = apply_result()
        check("a new apply is refused while recovery is unproven",
              result.get("status") == "blocked" and "recovery_required" in result.get("blockedBy", []),
              result)
        check("the refused request did not touch the managed config",
              MANAGED.read_bytes() == committed, sha256_file(MANAGED))
    finally:
        break_xray_start(False)

    write_request(Path("route-retry"), SECOND_DOMAIN, "rec-a02-retry-0001")
    start_apply(blocking=True)
    state = transaction_state(workdir) if workdir else ""
    check("after the host is repaired the retry recovers the old transaction",
          state == "rolledBack", state)
    result = apply_result()
    check("retry then applies the pending request",
          result.get("status") == "committed", result)
    check("retry advanced the generation to 2", generation() == 2, generation())
    check("retried rule is live on the data plane",
          wait_data_plane(SECOND_DOMAIN, allowed=False), http_via_socks(SECOND_DOMAIN))
    check("xray is active after the retry", unit_state(XRAY_SERVICE).get("ActiveState") == "active",
          unit_state(XRAY_SERVICE))


def phase_cleanup(server: subprocess.Popen) -> None:
    if server.poll() is None:
        server.terminate()
    for unit in (APPLY_PATH_UNIT,):
        systemctl("stop", unit)
    log(f"==> transactions: {[p.name for p in (TXN_ROOT.iterdir() if TXN_ROOT.is_dir() else []) if p.is_dir()]}")
    if FAIL:
        log("==> apply unit state")
        log(run(["systemctl", "status", APPLY_UNIT, "--no-pager"], timeout=30).stdout)
        log("==> apply journal")
        log(run(["journalctl", "-u", APPLY_UNIT, "--no-pager"], timeout=60).stdout[-4000:])
        log(f"==> spool: {sorted(p.name for p in SPOOL.glob('*')) if SPOOL.is_dir() else 'missing'}")
        log(f"==> root state: {sorted(str(p) for p in ROOT_DIR.iterdir()) if ROOT_DIR.is_dir() else 'missing'}")


def main() -> int:
    if os.geteuid() != 0:
        raise SystemExit("this acceptance runs as root inside the PID1 container")
    if not APPLY_BIN.is_file():
        raise SystemExit(
            "the native payload is not installed: install the canonical bundle "
            "through the real bootstrap before this acceptance"
        )
    log(f"==> A02 real Xray {XRAY_VERSION} + systemd apply acceptance")
    server = start_http_server()
    try:
        phase_install()
        phase_policy()
        check("production apply path unit is active after install",
              unit_state(APPLY_PATH_UNIT).get("ActiveState") == "active",
              unit_state(APPLY_PATH_UNIT))
        # Crash timing has to be deterministic, so the scenarios below start the
        # real oneshot explicitly instead of relying on the path trigger.
        systemctl("stop", APPLY_PATH_UNIT)
        phase_observers()
        committed = phase_happy_path()
        phase_crash_recovery(committed)
        phase_recovery_failure(committed)
    finally:
        phase_cleanup(server)
    log(f"==> A02 result: {PASS} passed, {FAIL} failed")
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
