#!/usr/bin/env python3
"""Mixed-IPC load/stability harness for the native runtime socket.

Exercises the RX-06 concern (per-request allocation must not leak into the
process heap), RX-09 (many sequential/parallel connections) and the RX-FINAL-06
stability gate (100k sequential, >=20k concurrent, >=60 minutes of real mixed
load with alternating large/small requests).

Every run reports machine-readable completion flags, real RSS/VmHWM, threads,
open fds, request counts and latency percentiles so the numbers can be quoted
in the report. ``completed`` is true only when the requested duration/deadline
was actually reached with the daemon alive and zero unexpected failures.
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
import threading
import time
from pathlib import Path

FIXED_NOW = 1700000000


def evaluate_completion(stats: dict) -> tuple[bool, list[str]]:
    """Decide whether a run may be reported as a completed acceptance pass.

    Pure function so the gate itself is unit-testable: a run that exited early,
    fell short of its request/duration budget, lost its samples, raised inside a
    test thread or saw any unexpected failure can never pass, even when
    ``failures`` is zero.
    """
    reasons: list[str] = []
    if stats.get('failures'):
        reasons.append(f"unexpected failures: {stats['failures']}")
    if stats.get('thread_errors'):
        reasons.append(f"test thread errors: {stats['thread_errors']}")
    if not stats.get('daemon_alive_at_end'):
        reasons.append('runtime exited before the run finished')
    requested_duration = stats.get('requested_duration_seconds') or 0
    if requested_duration:
        if stats.get('duration_seconds', 0) < requested_duration:
            reasons.append(
                f"duration shortfall: {stats.get('duration_seconds')} < {requested_duration}s")
        expected_samples = int(requested_duration / max(stats.get('sample_interval_seconds') or 1, 1)) + 1
        minimum_samples = max(2, int(expected_samples * 0.9))
        if stats.get('samples', 0) < minimum_samples:
            reasons.append(
                f"missing samples: {stats.get('samples')} < {minimum_samples}")
    else:
        requested = stats.get('requested_requests') or 0
        if requested and stats.get('attempted_requests', 0) < requested:
            reasons.append(
                f"request shortfall: {stats.get('attempted_requests')} < {requested}")
        if stats.get('samples', 0) < 2:
            reasons.append(f"missing samples: {stats.get('samples')} < 2")
    return (not reasons, reasons)


def proc_stat(pid: int) -> tuple[int, int, int, int]:
    """(VmRSS kB, VmHWM kB, Threads, open fds) for the daemon, or -1s."""
    rss = hwm = threads = -1
    try:
        for line in Path(f'/proc/{pid}/status').read_text().splitlines():
            if line.startswith('VmRSS:'):
                rss = int(line.split()[1])
            elif line.startswith('VmHWM:'):
                hwm = int(line.split()[1])
            elif line.startswith('Threads:'):
                threads = int(line.split()[1])
    except FileNotFoundError:
        return (-1, -1, -1, -1)
    try:
        fds = len(list(Path(f'/proc/{pid}/fd').iterdir()))
    except (FileNotFoundError, PermissionError):
        fds = -1
    return (rss, hwm, threads, fds)


def percentile(sorted_values: list[float], fraction: float) -> float:
    if not sorted_values:
        return -1.0
    index = min(int(len(sorted_values) * fraction), len(sorted_values) - 1)
    return round(sorted_values[index], 3)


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
    ap.add_argument('--big-every', type=int, default=0,
                    help='every N requests send one legal large request (128 KiB body)')
    ap.add_argument('--duration-seconds', type=int, default=0,
                    help='run until this deadline (0 = just --requests); used for the long soak')
    ap.add_argument('--sample-interval', type=int, default=0,
                    help='seconds between RSS/fd/thread samples (default: 10 samples over the run)')
    ap.add_argument('--report-json', default='',
                    help='write the machine-readable summary (with completion flags) to this path')
    ap.add_argument('--label', default='',
                    help='free-form label recorded in the report (workload name)')
    ap.add_argument('--daemon-log-out', default='',
                    help='copy the (otherwise temporary) daemon log to this path before exit')
    args = ap.parse_args()
    binary = Path(args.binary)
    if not binary.is_file():
        print(f'missing runtime binary: {binary}', file=sys.stderr)
        return 1
    binary_sha = hashlib.sha256(binary.read_bytes()).hexdigest()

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
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and not sock_path.exists():
            if proc.poll() is not None:
                log.flush()
                print((base / 'daemon.log').read_text(), file=sys.stderr)
                return 1
            time.sleep(0.02)
        rss_start = rss_kb(proc.pid)
        # Monotonic clock: wall-clock jumps (NTP, suspend) must never make a
        # short run look like it reached its deadline.
        t0 = time.monotonic()
        failures = 0
        per_method = {}
        samples = []
        error_codes: dict[str, int] = {}
        first_error: dict[str, str] = {}
        latencies: list[float] = []
        latency_by_kind = {'big': [], 'small': []}
        mix = METHODS
        if args.methods:
            wanted = {m.strip() for m in args.methods.split(',') if m.strip()}
            mix = [m for m in METHODS if m[0] in wanted]
        lock = threading.Lock()
        progress = {'done': 0}
        thread_errors: list[str] = []
        deadline = time.monotonic() + args.duration_seconds if args.duration_seconds else None
        step = max(args.requests // 10, 1)

        def one(i: int) -> None:
            nonlocal failures
            big = bool(args.big_every) and i and i % args.big_every == 0
            if big:
                # A legal large request (128 KiB inspection id) alternated with
                # the small ones: this is memory behaviour, not an error path.
                name, body = 'inspect', {'decisionId': 'big-' + ('x' * 131072) + f'-{i}'}
            else:
                name, body = mix[i % len(mix)]
            env_out = {'schemaVersion': 3, 'requestId': f'r{i}', 'method': name}
            if body is not None:
                env_out['body'] = body
            started = time.perf_counter()
            try:
                out = call(sock_path, env_out)
                if not out.get('ok', False):
                    error = (out.get('error') or {})
                    code = f"{name}:{error.get('code', 'unknown')}"
                    with lock:
                        failures += 1
                        per_method[name] = per_method.get(name, 0) + 1
                        error_codes[code] = error_codes.get(code, 0) + 1
                        first_error.setdefault(code, error.get('message', ''))
            except Exception as exc:
                with lock:
                    failures += 1
                    per_method[name] = per_method.get(name, 0) + 1
                    code = f'{name}:exception:{type(exc).__name__}'
                    error_codes[code] = error_codes.get(code, 0) + 1
                    first_error.setdefault(code, str(exc))
            finally:
                elapsed_ms = (time.perf_counter() - started) * 1000.0
                with lock:
                    latencies.append(elapsed_ms)
                    if big:
                        latency_by_kind['big'].append(elapsed_ms)
                    else:
                        latency_by_kind['small'].append(elapsed_ms)
            if args.mutate_every and i and i % args.mutate_every == 0:
                did = f'm{i}'
                try:
                    reg = call(sock_path, {
                        'schemaVersion': 3, 'requestId': f'reg{i}', 'method': 'register',
                        'body': {'decisionId': did, 'capability': 'route',
                                 'modelGeneration': 1, 'createdAtEpochSeconds': FIXED_NOW},
                    })
                    root_result = call(sock_path, {
                        'schemaVersion': 3, 'requestId': f'root{i}', 'method': 'rootResult',
                        'body': {'decisionId': did, 'result': {'status': 'applied',
                                                              'detail': {'soak': i}}},
                    })
                    fb = call(sock_path, {
                        'schemaVersion': 3, 'requestId': f'fb{i}', 'method': 'feedback',
                        'body': {'decisionId': did, 'outcome': 'success'},
                    })
                    # A mutation that is silently rejected would hide a real
                    # regression, so it counts as a soak failure.
                    if not (reg.get('ok', False) and root_result.get('ok', False)
                            and fb.get('ok', False)):
                        with lock:
                            failures += 1
                            per_method['mutation'] = per_method.get('mutation', 0) + 1
                            for label, response in (('register', reg), ('rootResult', root_result),
                                                    ('feedback', fb)):
                                if not response.get('ok', False):
                                    code = f"mutation:{label}:{(response.get('error') or {}).get('code', 'unknown')}"
                                    error_codes[code] = error_codes.get(code, 0) + 1
                                    first_error.setdefault(code, (response.get('error') or {}).get('message', ''))
                except Exception as exc:
                    with lock:
                        failures += 1
                        per_method['mutation'] = per_method.get('mutation', 0) + 1
                        code = f'mutation:exception:{type(exc).__name__}'
                        error_codes[code] = error_codes.get(code, 0) + 1
                        first_error.setdefault(code, str(exc))

        def worker(w: int) -> None:
            i = w
            try:
                while True:
                    if proc.poll() is not None:
                        return
                    if deadline is None and i >= args.requests:
                        return
                    if deadline is not None and time.monotonic() >= deadline:
                        return
                    one(i)
                    with lock:
                        progress['done'] += 1
                    i += workers
            except BaseException as exc:  # never let a dead thread look complete
                with lock:
                    thread_errors.append(f'{type(exc).__name__}: {exc}')

        workers = max(args.concurrency, 1)
        threads = [
            threading.Thread(target=worker, args=(w,), daemon=True)
            for w in range(workers)
        ]
        for t in threads:
            t.start()
        next_sample = step
        next_sample_at = time.monotonic() + (args.sample_interval or 0)
        while any(t.is_alive() for t in threads):
            time.sleep(0.02)
            with lock:
                processed = progress['done']
            if args.sample_interval:
                if time.monotonic() >= next_sample_at:
                    rss, hwm, nthreads, fds = proc_stat(proc.pid)
                    samples.append((processed, rss, hwm, nthreads, fds, round(time.monotonic() - t0, 1)))
                    next_sample_at = time.monotonic() + args.sample_interval
            else:
                while processed >= next_sample and next_sample <= args.requests:
                    rss, hwm, nthreads, fds = proc_stat(proc.pid)
                    samples.append((next_sample, rss, hwm, nthreads, fds, round(time.monotonic() - t0, 1)))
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
        elapsed = time.monotonic() - t0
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
        ordered = sorted(latencies)
        hwm = max((sample[2] for sample in samples), default=-1)
        summary = {
            'label': args.label,
            'requests': processed_total - failures,
            'attempted_requests': processed_total,
            'failures': failures,
            'seconds': round(elapsed, 2),
            'rate_per_sec': round(processed_total / elapsed, 1),
            'duration_seconds': round(elapsed, 1),
            'concurrency': args.concurrency,
            # Completion markers: only a run that reached its real deadline with
            # the daemon still alive, zero unexpected failures and real samples
            # may be reported as complete.
            'requested_duration_seconds': args.duration_seconds,
            'completed': False,  # decided below by evaluate_completion()
            'daemon_alive_at_end': daemon_alive,
            'started_at_epoch_seconds': int(time.time() - elapsed),
            'finished_at_epoch_seconds': int(time.time()),
            'binary': str(binary),
            'binary_sha256': binary_sha,
            'rss_start_kb': rss_start,
            'rss_end_kb': rss_end,
            'rss_growth_kb': rss_end - rss_start,
            'rss_hwm_kb': hwm,
            # Warm-up (first quarter) vs steady state (second half). A leak keeps
            # a positive steady-state slope; a high-water mark flattens out.
            'rss_slope_warmup_kb_per_req': slope(samples[:quarter]),
            'rss_slope_steady_kb_per_req': slope(samples[len(samples) // 2:]),
            'threads_end': samples[-1][3] if samples else -1,
            'fds_end': samples[-1][4] if samples else -1,
            'latency_ms_p50': percentile(ordered, 0.50),
            'latency_ms_p95': percentile(ordered, 0.95),
            'latency_ms_p99': percentile(ordered, 0.99),
            'latency_ms_max': round(ordered[-1], 3) if ordered else -1.0,
            'big_requests': len(latency_by_kind['big']),
            'big_latency_ms_p95': percentile(sorted(latency_by_kind['big']), 0.95),
            'small_latency_ms_p95': percentile(sorted(latency_by_kind['small']), 0.95),
            'failures_by_method': per_method,
            'error_codes': error_codes,
            'first_error_messages': first_error,
            'sample_interval_seconds': args.sample_interval,
            'samples': samples,
            'sample_count': len(samples),
            'requested_requests': args.requests,
            'daemon_args': proc.args if isinstance(proc.args, list) else [],
            'thread_errors': thread_errors,
        }
        completed, reasons = evaluate_completion({
            'failures': failures,
            'thread_errors': thread_errors,
            'daemon_alive_at_end': daemon_alive,
            'requested_duration_seconds': args.duration_seconds,
            'duration_seconds': round(elapsed, 2),
            'sample_interval_seconds': args.sample_interval,
            'samples': len(samples),
            'requested_requests': args.requests,
            'attempted_requests': processed_total,
        })
        summary['completed'] = completed
        summary['completion_failures'] = reasons
        if args.report_json:
            Path(args.report_json).write_text(json.dumps(summary, sort_keys=True, indent=2) + '\n')
        print(json.dumps(summary, sort_keys=True))
        if reasons:
            print('soak not accepted: ' + '; '.join(reasons), file=sys.stderr)
        # Exit code 0 is reserved for a fully accepted run: zero failures is not
        # enough when the runtime died, the budget was missed or samples are
        # missing.
        return 0 if completed else 3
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
        if args.daemon_log_out:
            try:
                shutil.copyfile(base / 'daemon.log', args.daemon_log_out)
            except OSError:
                pass
        shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__':
    raise SystemExit(main())
