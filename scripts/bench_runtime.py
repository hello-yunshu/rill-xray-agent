#!/usr/bin/env python3
"""Native runtime benchmark: startup, idle RSS, health latency and feedback RSS.

The Python reference implementation is retired, so this benchmark measures the
single production native runtime only. It launches the binary with isolated
state/txn/socket paths, waits for a real health response, then measures:

  * empty       - startup time, idle RSS, first health and 200 health calls
  * feedback40  - 40 register/rootResult/feedback mutations with a 64 KiB
                  terminalPayload each; RSS growth must stay bounded

Raw results are written to docs/bench/runtime-native.json (or --out).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_BINARY = ROOT / "zig/zig-out/bin/rill-xray-agent-runtime"
DEFAULT_OUT = ROOT / "docs/bench/runtime-native.json"
FIXED_NOW = 1700000000


def rss_kb(pid: int) -> int:
    try:
        for line in Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except OSError:
        pass
    return -1


def summarize(times: list[float]) -> dict:
    ordered = sorted(times)
    n = len(ordered)
    return {
        "n": n,
        "meanMs": round(sum(ordered) / n, 4),
        "p50Ms": round(ordered[n // 2], 4),
        "p95Ms": round(ordered[(n * 95) // 100], 4),
        "maxMs": round(ordered[-1], 4),
    }


class Runtime:
    def __init__(self, binary: Path):
        self.binary = binary
        self.base = Path(tempfile.mkdtemp(prefix="rxa-bench-"))
        self.state = self.base / "state"
        self.state.mkdir()
        self.sock = self.base / "rt.sock"
        self.log = open(self.base / "daemon.log", "wb")
        self.proc: subprocess.Popen | None = None
        self.env = dict(os.environ)
        self.env["RILL_TEST_NOW_EPOCH_SECONDS"] = str(FIXED_NOW)

    def start(self) -> tuple[float, int]:
        started = time.perf_counter()
        self.proc = subprocess.Popen([
            str(self.binary),
            "--state-root", str(self.state),
            "--txn-root", str(self.base / "txn"),
            "--socket", str(self.sock),
            "--allowed-uid", str(os.getuid()),
            "--max-concurrency", "16",
            "--observation-path", str(self.base / "obs.json"),
            "--timeline-dir", str(self.base / "timeline"),
            "--topology-path", str(self.base / "topo.json"),
            "--rillml-root", str(self.base / "rillml"),
            "--root-policy-projection", str(self.base / "rp.json"),
            "--auto-policy-path", str(self.state / "auto-policy.json"),
            "--route-history-path", str(self.state / "route-history.jsonl"),
            "--apply-spool-dir", str(self.base / "spool"),
        ], env=self.env, stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                self.log.flush()
                raise RuntimeError("runtime exited during startup:\n" + (self.base / "daemon.log").read_text(errors="replace"))
            if self.sock.exists():
                try:
                    out, _ = self.call("health")
                    if out.get("ok") is True:
                        return (time.perf_counter() - started) * 1000, rss_kb(self.proc.pid)
                except OSError:
                    pass
            time.sleep(0.001)
        raise RuntimeError("runtime did not become ready")

    def call(self, method: str, body: dict | None = None, rid: str = "bench") -> tuple[dict, float]:
        envelope = {"schemaVersion": 3, "requestId": rid, "method": method}
        if body is not None:
            envelope["body"] = body
        data = json.dumps(envelope, sort_keys=True, separators=(",", ":")).encode() + b"\n"
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(15)
            s.connect(str(self.sock))
            t0 = time.perf_counter()
            s.sendall(data)
            buf = b""
            while b"\n" not in buf:
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
            elapsed = (time.perf_counter() - t0) * 1000
        return json.loads(buf.split(b"\n", 1)[0]), elapsed

    def close(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=10)
        self.log.close()
        shutil.rmtree(self.base, ignore_errors=True)


def run_empty(binary: Path, rounds: int) -> dict:
    rt = Runtime(binary)
    try:
        startup_ms, idle_rss = rt.start()
        first, first_ms = rt.call("health", rid="first")
        if not first.get("ok"):
            raise RuntimeError(f"first health failed: {first}")
        latencies = []
        for i in range(rounds):
            out, ms = rt.call("health", rid=f"h{i}")
            if not out.get("ok"):
                raise RuntimeError(f"health failed: {out}")
            latencies.append(ms)
        return {
            "startupMs": round(startup_ms, 3),
            "idleRssKb": idle_rss,
            "rssAfterHealthKb": rss_kb(rt.proc.pid),
            "firstHealthMs": round(first_ms, 4),
            "health": summarize(latencies),
        }
    finally:
        rt.close()


def run_feedback(binary: Path, count: int, payload_bytes: int) -> dict:
    rt = Runtime(binary)
    try:
        rt.start()
        rss_before = rss_kb(rt.proc.pid)
        started = time.perf_counter()
        blob = "x" * payload_bytes
        for i in range(count):
            did = f"fb-{i}"
            for method, body in (
                ("register", {"decisionId": did, "capability": "route",
                              "modelGeneration": 1, "createdAtEpochSeconds": FIXED_NOW}),
                ("rootResult", {"decisionId": did, "result": {"status": "applied"}}),
                ("feedback", {"decisionId": did, "terminalPayload": {"blob": blob}}),
            ):
                out, _ = rt.call(method, body, rid=f"{method}-{i}")
                if not out.get("ok"):
                    raise RuntimeError(f"{method} failed: {out}")
        elapsed = (time.perf_counter() - started) * 1000
        rss_after = rss_kb(rt.proc.pid)
        return {
            "requests": count * 3,
            "payloadBytes": payload_bytes,
            "elapsedMs": round(elapsed, 1),
            "rssBeforeKb": rss_before,
            "rssAfterKb": rss_after,
            "rssGrowthKb": rss_after - rss_before,
        }
    finally:
        rt.close()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", type=Path, default=DEFAULT_BINARY)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    ap.add_argument("--rounds", type=int, default=200)
    ap.add_argument("--feedback-requests", type=int, default=40)
    ap.add_argument("--feedback-bytes", type=int, default=65536)
    args = ap.parse_args()
    binary = args.binary.resolve()
    if not binary.is_file():
        print(f"missing native runtime binary: {binary}", file=sys.stderr)
        return 1
    results = {
        "environment": {
            "kernel": os.uname().release,
            "machine": os.uname().machine,
            "python": sys.version.split()[0],
            "fixedNowEpochSeconds": FIXED_NOW,
            "rounds": args.rounds,
            "feedbackRequests": args.feedback_requests,
            "feedbackBytes": args.feedback_bytes,
        },
        "binary": {
            "path": str(binary.relative_to(ROOT)) if binary.is_relative_to(ROOT) else binary.name,
            "bytes": binary.stat().st_size,
            "sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
        },
        "scenarios": {
            "empty": run_empty(binary, args.rounds),
            "feedback": run_feedback(binary, args.feedback_requests, args.feedback_bytes),
        },
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(results, indent=2, sort_keys=True) + "\n")
    print(json.dumps(results, indent=2, sort_keys=True))
    print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
