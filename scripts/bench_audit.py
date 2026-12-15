#!/usr/bin/env python3
"""Audit-chain append benchmark: Python oracle vs Zig legacy vs Zig optimized.

Generates a real, fsync-committed audit chain with the optimized Zig writer,
copies it three ways, and measures M appends per side. Raw per-append times are
recorded so the report can quote p50/p95/max, not just a mean.

Environment: run on the same host/filesystem for a fair comparison. The chain
directories live under a temporary directory; only the JSON results are written
into the repository (docs/bench/audit-append.json).
"""
from __future__ import annotations
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ZIG_OPT = ROOT / 'zig' / 'zig-out' / 'bin' / 'rill-xray-agent-auditbench'
ZIG_LEG = ROOT / 'zig' / 'zig-out-legacy' / 'bin' / 'rill-xray-agent-auditbench'
OUT = ROOT / 'docs' / 'bench' / 'audit-append.json'
FIXED_NOW = 1700000000
COUNTS = [0, 1000, 10000]
APPENDS = 20


def stats(times_ms):
    ordered = sorted(times_ms)
    n = len(ordered)
    return {
        'appends': n,
        'totalMs': round(sum(ordered), 3),
        'meanMs': round(sum(ordered) / n, 4),
        'p50Ms': round(ordered[n // 2], 4),
        'p95Ms': round(ordered[(n * 95) // 100], 4),
        'maxMs': round(ordered[-1], 4),
    }


def gen(dir_path, count):
    t0 = time.perf_counter()
    subprocess.run([str(ZIG_OPT), 'gen', '--dir', str(dir_path), '--count', str(count)],
                   check=True, stdout=subprocess.DEVNULL)
    return round((time.perf_counter() - t0) * 1000, 1)


def zig_bench(binary, dir_path, count):
    raw = subprocess.check_output(
        [str(binary), 'bench', '--dir', str(dir_path), '--count', str(count),
         '--appends', str(APPENDS)], text=True)
    return json.loads(raw)


def py_bench(dir_path, count):
    sys.path.insert(0, str(ROOT / 'python'))
    from rill_xray_agent.audit import AuditLog
    log = AuditLog(dir_path)
    times = []
    for k in range(APPENDS):
        t0 = time.perf_counter()
        log.append('bench.event', details={'i': count + k}, now=FIXED_NOW)
        times.append((time.perf_counter() - t0) * 1000)
    return stats(times)


def py_verify(dir_path):
    sys.path.insert(0, str(ROOT / 'python'))
    from rill_xray_agent.audit import AuditLog
    log = AuditLog(dir_path)
    t0 = time.perf_counter()
    info = log.verify()
    return {'verify': 'full', 'ms': round((time.perf_counter() - t0) * 1000, 3),
            'events': info['events']}


def main():
    if not ZIG_OPT.exists() or not ZIG_LEG.exists():
        print('missing auditbench binaries; build zig-out and zig-out-legacy', file=sys.stderr)
        return 1
    work = Path(tempfile.mkdtemp(prefix='zx-bench-'))
    results = {'environment': {
        'host': os.uname().nodename,
        'kernel': os.uname().release,
        'machine': os.uname().machine,
        'python': sys.version.split()[0],
        'zig': subprocess.check_output(
            [str(Path.home() / '.local/lib/python3.13/site-packages/ziglang/zig'), 'version'],
            text=True).strip(),
        'filesystem': str(work),
        'fixedNow': FIXED_NOW,
        'appendsPerCase': APPENDS,
    }, 'cases': []}
    try:
        for count in COUNTS:
            src = work / f'chain-{count}'
            gen_ms = gen(src, count)
            case = {'events': count, 'generationMs': gen_ms}
            py_dir = work / f'py-{count}'
            leg_dir = work / f'legacy-{count}'
            opt_dir = work / f'opt-{count}'
            shutil.copytree(src, py_dir)
            shutil.copytree(src, leg_dir)
            shutil.copytree(src, opt_dir)
            case['python'] = py_bench(py_dir, count)
            case['zigLegacy'] = zig_bench(ZIG_LEG, leg_dir, count)
            case['zigOptimized'] = zig_bench(ZIG_OPT, opt_dir, count)
            if count:
                verdict_dir = work / f'verify-{count}'
                shutil.copytree(src, verdict_dir)
                case['verifyPython'] = py_verify(verdict_dir)
                case['verifyZigFull'] = json.loads(subprocess.check_output(
                    [str(ZIG_OPT), 'verify', '--dir', str(verdict_dir)], text=True))
                case['verifyZigIncremental'] = json.loads(subprocess.check_output(
                    [str(ZIG_OPT), 'verify-inc', '--dir', str(verdict_dir)], text=True))
            results['cases'].append(case)
            print(json.dumps(case, sort_keys=True), flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(results, indent=2, sort_keys=True) + '\n')
    print(f'wrote {OUT}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
