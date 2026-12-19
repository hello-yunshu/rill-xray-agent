#!/usr/bin/env python3
"""Audit-chain append benchmark: native legacy scan vs native incremental scan.

The retired Python oracle is not used. Build both native auditbench binaries:

  cd zig
  zig build --release=safe --prefix zig-out
  zig build --release=safe -Daudit-legacy-scan=true --prefix zig-out-legacy

Then run this script on the same host/filesystem. Raw per-append timings are
recorded so the report can quote p50/p95/max, not just a mean.

Output: docs/bench/audit-append-native.json
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ZIG_OPT = ROOT / "zig" / "zig-out" / "bin" / "rill-xray-agent-auditbench"
ZIG_LEG = ROOT / "zig" / "zig-out-legacy" / "bin" / "rill-xray-agent-auditbench"
DEFAULT_OUT = ROOT / "docs" / "bench" / "audit-append-native.json"
FIXED_NOW = 1700000000
COUNTS = [0, 1000, 10000]
APPENDS = 20


def stats(times_ms: list[float]) -> dict:
    ordered = sorted(times_ms)
    n = len(ordered)
    return {
        "appends": n,
        "totalMs": round(sum(ordered), 3),
        "meanMs": round(sum(ordered) / n, 4),
        "p50Ms": round(ordered[n // 2], 4),
        "p95Ms": round(ordered[(n * 95) // 100], 4),
        "maxMs": round(ordered[-1], 4),
    }


def gen(dir_path: Path, count: int) -> float:
    t0 = time.perf_counter()
    subprocess.run([str(ZIG_OPT), "gen", "--dir", str(dir_path), "--count", str(count)],
                   check=True, stdout=subprocess.DEVNULL)
    return round((time.perf_counter() - t0) * 1000, 1)


def zig_bench(binary: Path, dir_path: Path, count: int) -> dict:
    raw = subprocess.check_output(
        [str(binary), "bench", "--dir", str(dir_path), "--count", str(count),
         "--appends", str(APPENDS)], text=True)
    return json.loads(raw)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args()
    if not ZIG_OPT.exists() or not ZIG_LEG.exists():
        print("missing auditbench binaries; build zig/zig-out and zig/zig-out-legacy", file=sys.stderr)
        return 1
    work = Path(tempfile.mkdtemp(prefix="rxa-audit-bench-"))
    results = {
        "environment": {
            "kernel": os.uname().release,
            "machine": os.uname().machine,
            "python": sys.version.split()[0],
            "fixedNow": FIXED_NOW,
            "appendsPerCase": APPENDS,
        },
        "cases": [],
    }
    try:
        for count in COUNTS:
            src = work / f"chain-{count}"
            gen_ms = gen(src, count)
            case = {"events": count, "generationMs": gen_ms}
            leg_dir = work / f"legacy-{count}"
            opt_dir = work / f"opt-{count}"
            shutil.copytree(src, leg_dir)
            shutil.copytree(src, opt_dir)
            case["zigLegacy"] = zig_bench(ZIG_LEG, leg_dir, count)
            case["zigOptimized"] = zig_bench(ZIG_OPT, opt_dir, count)
            if count:
                verdict_dir = work / f"verify-{count}"
                shutil.copytree(src, verdict_dir)
                case["verifyZigFull"] = json.loads(subprocess.check_output(
                    [str(ZIG_OPT), "verify", "--dir", str(verdict_dir)], text=True))
                case["verifyZigIncremental"] = json.loads(subprocess.check_output(
                    [str(ZIG_OPT), "verify-inc", "--dir", str(verdict_dir)], text=True))
            results["cases"].append(case)
            print(json.dumps(case, sort_keys=True), flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(results, indent=2, sort_keys=True) + "\n")
    print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
