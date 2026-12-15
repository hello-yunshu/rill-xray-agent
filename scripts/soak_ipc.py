#!/usr/bin/env python3
"""Mixed-IPC soak: N requests over the native runtime socket, RSS watched.

Exercises the RX-06 concern (per-request allocation must not leak into the
process heap) and RX-09 (many sequential/parallel connections). Prints a
machine-readable summary so the numbers can be quoted in the report.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

FIXED_NOW = 1700000000


def proc_stat(pid: int) -> tuple[int, int, int]:
    """(VmRSS kB, Threads, open fds) for the daemon, or (-1, -1, -1)."""
    rss = threads = -1
    try:
        for line in Path(f'/proc/{pid}/status').read_text().splitlines():
            if line.startswith('VmRSS:'):
                rss = int(line.split()[1])
            elif line.startswith('Threads:'):
                threads = int(line.split()[1])
    except FileNotFoundError:
        return (-1, -1, -1)
    try:
        fds = len(list(Path(f'/proc/{pid}/fd').iterdir()))
    except (FileNotFoundError, PermissionError):
        fds = -1
    return (rss, threads, fds)


def rss_kb(pid: int) -> int:
    try:
        for line in Path(f'/proc/{pid}/status').read_text().splitlines():
            if line.startswith('VmRSS:'):
                return int(line.split()[1])
    except FileNotFoundError:
        return -1
    return -1


def call(sock_path: Path, envelope: dict, timeout: float = 10.0) -> dict:
    data = json.dumps(envelope, sort_keys=True, separators=(',', ':')).encode() + b'\n'
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(str(sock_path))
        s.sendall(data)
        buf = b''
        while b'\n' not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf.split(b'\n', 1)[0])


METHODS = [
    ('health', None),
    ('snapshot', None),
    ('doctorReport', None) if False else ('diagnose', None),
    ('routePlan', {'operations': []}),
    ('routeHistory', {'limit': 5}),
    ('rillmlStatus', None),
]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--binary', default='/tmp/dist/bin/rill-xray-agent-runtime')
    ap.add_argument('--requests', type=int, default=100000)
    ap.add_argument('--concurrency', type=int, default=1,
                    help='parallel client connections (default 1: sequential)')
    ap.add_argument('--methods', default='',
                    help='comma separated subset of methods (default: mixed)')
    ap.add_argument('--mutate-every', type=int, default=500,
                    help='every N requests run a register+feedback mutation pair')
    ap.add_argument('--duration-seconds', type=int, default=0,
                    help='run until this deadline (0 = just --requests); used for the 12h soak')
    ap.add_argument('--sample-interval', type=int, default=0,
                    help='seconds between RSS/fd/thread samples (default: 10 samples over the run)')
    ap.add_argument('--report-json', default='',
                    help='write the machine-readable summary (with completion flags) to this path')
    args = ap.parse_args()

    base = Path(tempfile.mkdtemp(prefix='rxa-soak-'))
    state = base / 'state'
    sock_path = base / 'rt.sock'
    env = dict(os.environ)
    env['RILL_TEST_NOW_EPOCH_SECONDS'] = str(FIXED_NOW)
    log = open(base / 'daemon.log', 'wb')
    # Minimal topology so routePlan succeeds (otherwise it is a counted
    # "topologyUnavailable" error rather than a leak signal).
    (base / 'topology.json').write_text(json.dumps({
        'schemaVersion': 2,
        'capturedAtEpochSeconds': FIXED_NOW,
        'configurationGeneration': 1,
        'wholeConfigSha256': 'ab' * 32,
        'wholeConfigSafeDigest': 'ab' * 32,
        'routingRulesCount': 0,
        'rules': [],
        'inbounds': [],
        'outbounds': [],
    }, sort_keys=True) + '\n')
    proc = subprocess.Popen([
        args.binary,
        '--state-root', str(state),
        '--txn-root', str(base / 'txn'),
        '--socket', str(sock_path),
        '--allowed-uid', str(os.getuid()),
        '--max-concurrency', str(max(16, args.concurrency * 2)),
        '--observation-path', str(base / 'observation.json'),
        '--timeline-dir', str(base / 'timeline'),
        '--topology-path', str(base / 'topology.json'),
        '--rillml-root', str(base / 'rillml'),
        '--root-policy-projection', str(base / 'root-policy.json'),
        '--auto-policy-path', str(state / 'auto-policy.json'),
        '--route-history-path', str(state / 'route-history.jsonl'),
        '--apply-spool-dir', str(base / 'spool'),
    ], env=env, stdout=log, stderr=subprocess.STDOUT)
    try:
        deadline = time.time() + 15
        while time.time() < deadline and not sock_path.exists():
            if proc.poll() is not None:
                log.flush()
                print((base / 'daemon.log').read_text(), file=sys.stderr)
                return 1
            time.sleep(0.02)
        rss_start = rss_kb(proc.pid)
        t0 = time.time()
        failures = 0
        per_method = {}
        samples = []
        mix = METHODS
        if args.methods:
            wanted = {m.strip() for m in args.methods.split(',') if m.strip()}
            mix = [m for m in METHODS if m[0] in wanted]
        lock = threading.Lock()
        progress = {'done': 0}
        deadline = time.time() + args.duration_seconds if args.duration_seconds else None
        step = max(args.requests // 10, 1)

        def one(i: int) -> None:
            nonlocal failures
            name, body = mix[i % len(mix)]
            env_out = {'schemaVersion': 3, 'requestId': f'r{i}', 'method': name}
            if body is not None:
                env_out['body'] = body
            try:
                out = call(sock_path, env_out)
                if not out.get('ok', False):
                    with lock:
                        failures += 1
                        per_method[name] = per_method.get(name, 0) + 1
            except Exception:
                with lock:
                    failures += 1
                    per_method[name] = per_method.get(name, 0) + 1
            if args.mutate_every and i and i % args.mutate_every == 0:
                did = f'm{i}'
                try:
                    reg = call(sock_path, {
                        'schemaVersion': 3, 'requestId': f'reg{i}', 'method': 'register',
                        'body': {'decisionId': did, 'capability': 'route',
                                 'modelGeneration': 1, 'createdAtEpochSeconds': FIXED_NOW},
                    })
                    fb = call(sock_path, {
                        'schemaVersion': 3, 'requestId': f'fb{i}', 'method': 'feedback',
                        'body': {'decisionId': did, 'outcome': 'success'},
                    })
                    # A mutation that is silently rejected would hide a real
                    # regression, so it counts as a soak failure.
                    if not reg.get('ok', False) or not fb.get('ok', False):
                        with lock:
                            failures += 1
                            per_method['mutation'] = per_method.get('mutation', 0) + 1
                except Exception:
                    with lock:
                        failures += 1
                        per_method['mutation'] = per_method.get('mutation', 0) + 1

        def worker(w: int) -> None:
            i = w
            while True:
                if proc.poll() is not None:
                    return
                if deadline is None and i >= args.requests:
                    return
                if deadline is not None and time.time() >= deadline:
                    return
                one(i)
                with lock:
                    progress['done'] += 1
                i += workers

        workers = max(args.concurrency, 1)
        threads = [
            threading.Thread(target=worker, args=(w,), daemon=True)
            for w in range(workers)
        ]
        for t in threads:
            t.start()
        next_sample = step
        next_sample_at = time.time() + (args.sample_interval or 0)
        while any(t.is_alive() for t in threads):
            time.sleep(0.02)
            with lock:
                processed = progress['done']
            if args.sample_interval:
                if time.time() >= next_sample_at:
                    rss, nthreads, fds = proc_stat(proc.pid)
                    samples.append((processed, rss, nthreads, fds))
                    next_sample_at = time.time() + args.sample_interval
            else:
                while processed >= next_sample and next_sample <= args.requests:
                    rss, nthreads, fds = proc_stat(proc.pid)
                    samples.append((next_sample, rss, nthreads, fds))
                    next_sample += step
            if proc.poll() is not None:
                break
        for t in threads:
            t.join()
        if proc.poll() is not None:
            log.flush()
            tail = (base / 'daemon.log').read_text(errors='replace')[-3000:]
            print(f'daemon exited during the soak (rc={proc.returncode})', file=sys.stderr)
            print(tail, file=sys.stderr)
        elapsed = time.time() - t0
        rss_end = rss_kb(proc.pid)
        log.flush()
        log.close()
        def slope(points):
            if len(points) < 2:
                return 0.0
            return round((points[-1][1] - points[0][1]) / max(points[-1][0] - points[0][0], 1), 2)

        quarter = max(len(samples) // 4, 1)
        processed_total = progress['done']
        daemon_alive = proc.poll() is None
        summary = {
            'requests': processed_total - failures,
            'failures': failures,
            'seconds': round(elapsed, 2),
            'rate_per_sec': round(processed_total / elapsed, 1),
            'duration_seconds': round(elapsed, 1),
            # Completion markers: only a run that reached its deadline with the
            # daemon still alive and zero failures may be reported as complete.
            'requested_duration_seconds': args.duration_seconds,
            'completed': bool(daemon_alive and failures == 0 and
                              (not args.duration_seconds or elapsed >= args.duration_seconds - 5)),
            'daemon_alive_at_end': daemon_alive,
            'finished_at_epoch_seconds': int(time.time()),
            'rss_start_kb': rss_start,
            'rss_end_kb': rss_end,
            'rss_growth_kb': rss_end - rss_start,
            # Warm-up (first quarter) vs steady state (second half). A leak keeps
            # a positive steady-state slope; a high-water mark flattens out.
            'rss_slope_warmup_kb_per_req': slope(samples[:quarter]),
            'rss_slope_steady_kb_per_req': slope(samples[len(samples) // 2:]),
            'threads_end': samples[-1][2] if samples else -1,
            'fds_end': samples[-1][3] if samples else -1,
            'failures_by_method': per_method,
            'samples': samples,
        }
        if args.report_json:
            Path(args.report_json).write_text(json.dumps(summary, sort_keys=True, indent=2) + '\n')
        print(json.dumps(summary, sort_keys=True))
        return 0 if failures == 0 else 2
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        try:
            text = (base / 'daemon.log').read_text(errors='replace')
            leaks = [ln for ln in text.splitlines() if 'leaked' in ln]
            if leaks:
                print(f'leaked allocations at exit: {len(leaks)}', file=sys.stderr)
                for ln in leaks[:5]:
                    print('  ' + ln, file=sys.stderr)
        except FileNotFoundError:
            pass
        shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__':
    raise SystemExit(main())
