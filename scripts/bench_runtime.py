#!/usr/bin/env python3
"""Startup / RSS / health round-trip benchmark: Python runtime vs Zig runtime.

Both runtimes are launched with only state/txn/socket overridden, so every
other path resolves to the same production defaults (missing in this
environment). Two scenarios:

  empty   - fresh state root
  chain10k- a valid 10k-event audit chain is pre-planted; the first health
            call pays the (initial) chain verification cost

Raw results are written to docs/bench/runtime.json.
"""
from __future__ import annotations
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
PY_RUNTIME = ROOT / 'bin' / 'rill-xray-agent-runtime'
ZIG_RUNTIME = ROOT / 'zig' / 'zig-out' / 'bin' / 'rill-xray-agent-runtime'
ZIG_BENCH = ROOT / 'zig' / 'zig-out' / 'bin' / 'rill-xray-agent-auditbench'
OUT = ROOT / 'docs' / 'bench' / 'runtime.json'
ENVELOPE = b'{"schemaVersion":3,"requestId":"bench","method":"health"}\n'


def py_env():
    env = dict(os.environ)
    env['PYTHONPATH'] = f'{ROOT}:{ROOT / "python"}'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    return env


def rss_kb(pid):
    try:
        for line in Path(f'/proc/{pid}/status').read_text().splitlines():
            if line.startswith('VmRSS:'):
                return int(line.split()[1])
    except OSError:
        pass
    return None


def wait_ready(proc, sock_path, timeout=20.0):
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout:
        if proc.poll() is not None:
            raise RuntimeError('runtime exited during startup')
        if sock_path.exists():
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(str(sock_path))
                s.close()
                return (time.perf_counter() - t0) * 1000
            except OSError:
                s.close()
        time.sleep(0.005)
    raise RuntimeError('runtime did not become ready')


def one_health(sock_path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    try:
        s.connect(str(sock_path))
        t0 = time.perf_counter()
        s.sendall(ENVELOPE)
        data = b''
        while b'\n' not in data:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        elapsed = (time.perf_counter() - t0) * 1000
        if b'"ok":true' not in data:
            raise RuntimeError('health not ok')
        return elapsed
    finally:
        s.close()


def summarize(times):
    ordered = sorted(times)
    n = len(ordered)
    return {'n': n, 'meanMs': round(sum(ordered) / n, 4),
            'p50Ms': round(ordered[n // 2], 4),
            'p95Ms': round(ordered[(n * 95) // 100], 4),
            'maxMs': round(ordered[-1], 4)}


def run_impl(name, argv, make_env, base, rounds, chain_events=None, extra_args=None):
    state = base / f'{name}-state'
    txn = base / f'{name}-txn'
    sock = base / f'{name}.sock'
    state.mkdir(parents=True, exist_ok=True)
    txn.mkdir(parents=True, exist_ok=True)
    if chain_events:
        subprocess.run([str(ZIG_BENCH), 'gen', '--dir', str(state / 'audit'),
                        '--count', str(chain_events)], check=True, stdout=subprocess.DEVNULL)
    proc = subprocess.Popen([str(a) for a in argv] + (extra_args or []) + [
        '--state-root', str(state), '--socket', str(sock),
    ] + (['--transaction-root', str(txn)] if name == 'python' else ['--txn-root', str(txn)]),
        env=make_env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        startup_ms = wait_ready(proc, sock)
        idle_rss = rss_kb(proc.pid)
        times = [one_health(sock) for _ in range(rounds)]
        after_rss = rss_kb(proc.pid)
        return {
            'startupMs': round(startup_ms, 3),
            'idleRssKb': idle_rss,
            'rssAfterRequestsKb': after_rss,
            'firstHealthMs': round(times[0], 4),
            'health': summarize(times[1:]) if len(times) > 1 else summarize(times),
        }
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
        if proc.stderr is not None:
            proc.stderr.close()
        shutil.rmtree(state, ignore_errors=True)
        shutil.rmtree(txn, ignore_errors=True)


def main():
    if not ZIG_RUNTIME.exists():
        print('missing zig runtime binary', file=sys.stderr)
        return 1
    work = Path(tempfile.mkdtemp(prefix='zx-runtime-bench-'))
    results = {'environment': {
        'host': os.uname().nodename, 'kernel': os.uname().release,
        'machine': os.uname().machine, 'python': sys.version.split()[0],
        'rounds': {'empty': 200, 'chain10k': 40},
    }, 'scenarios': {}}
    zig_env = dict(os.environ)
    zig_env['RILL_TEST_NOW_EPOCH_SECONDS'] = '1700000000'
    zig_acl = ['--allowed-uid', str(os.getuid())]
    try:
        results['scenarios']['empty'] = {
            'python': run_impl('python', [sys.executable, str(PY_RUNTIME)], py_env(),
                               work, 200),
            'zig': run_impl('zig', [str(ZIG_RUNTIME)], zig_env, work, 200,
                            extra_args=zig_acl),
        }
        results['scenarios']['chain10k'] = {
            'python': run_impl('python', [sys.executable, str(PY_RUNTIME)], py_env(),
                               work, 40, chain_events=10000),
            'zig': run_impl('zig', [str(ZIG_RUNTIME)], zig_env, work, 40,
                            chain_events=10000, extra_args=zig_acl),
        }
    finally:
        shutil.rmtree(work, ignore_errors=True)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(results, indent=2, sort_keys=True) + '\n')
    print(json.dumps(results, indent=2, sort_keys=True))
    print(f'wrote {OUT}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
