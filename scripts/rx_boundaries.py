#!/usr/bin/env python3
"""RX-FINAL-06 boundary fixtures for the native runtime.

Isolated, small-capacity fixtures that prove the production limits actually take
effect, without filling the real 64 MiB ledger:

  * ledger capacity (max-completed eviction -> closed ledger) is enforced,
  * pending-registry admission is bounded and never evicts silently,
  * replayed decisions are idempotent while a different identity for the same
    decision id is rejected (the replay-protection behaviour),
  * 50 real service start/stop cycles leave no orphan process, socket or
    unrecoverable state.

Each scenario runs its own daemon in a temp tree; nothing touches the host
service. The machine-readable report carries ``completed`` only when every
assertion passed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXED_NOW = 1700000000


def call(sock_path: Path, method: str, body: dict | None = None, timeout: float = 15.0) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(str(sock_path))
        request = {'schemaVersion': 3, 'requestId': f'{method}-{time.time_ns()}',
                   'method': method}
        if body is not None:
            request['body'] = body
        s.sendall((json.dumps(request) + '\n').encode())
        buf = b''
        while b'\n' not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    assert buf, f'{method}: empty response'
    return json.loads(buf.split(b'\n', 1)[0])


class Daemon:
    def __init__(self, binary: Path, extra: list[str]):
        self.binary = binary
        self.extra = extra
        self.base = Path(tempfile.mkdtemp(prefix='rx-boundary-'))
        self.state = self.base / 'state'
        self.sock = self.base / 'rt.sock'
        self.proc: subprocess.Popen | None = None
        self.log = open(self.base / 'daemon.log', 'wb')
        (self.base / 'topology.json').write_text(json.dumps({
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

    def start(self) -> None:
        env = dict(os.environ)
        env['RILL_TEST_NOW_EPOCH_SECONDS'] = str(FIXED_NOW)
        self.proc = subprocess.Popen([
            str(self.binary),
            '--state-root', str(self.state),
            '--txn-root', str(self.base / 'txn'),
            '--socket', str(self.sock),
            '--allowed-uid', str(os.getuid()),
            '--max-concurrency', '8',
            '--observation-path', str(self.base / 'observation.json'),
            '--timeline-dir', str(self.base / 'timeline'),
            '--topology-path', str(self.base / 'topology.json'),
            '--rillml-root', str(self.base / 'rillml'),
            '--root-policy-projection', str(self.base / 'root-policy.json'),
            '--auto-policy-path', str(self.state / 'auto-policy.json'),
            '--route-history-path', str(self.state / 'route-history.jsonl'),
            '--apply-spool-dir', str(self.base / 'spool'),
            *self.extra,
        ], env=env, stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.time() + 20
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f'daemon exited: {self.proc.returncode}')
            if self.sock.exists():
                # The file may be a stale socket from a previous controlled
                # exit; only a real connect+health answer counts as "up".
                try:
                    if call(self.sock, 'health', timeout=2.0).get('ok') is True:
                        return
                except OSError:
                    pass
            time.sleep(0.02)
        raise RuntimeError('daemon socket never became connectable')

    def stop(self) -> int:
        assert self.proc is not None
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        return self.proc.returncode

    def close(self) -> None:
        try:
            self.stop()
        finally:
            self.log.close()
            shutil.rmtree(self.base, ignore_errors=True)


def register(d: Daemon, did: str, capability='route', generation=1) -> dict:
    return call(d.sock, 'register', {
        'decisionId': did, 'capability': capability,
        'modelGeneration': generation, 'createdAtEpochSeconds': FIXED_NOW,
    })


def close_decision(d: Daemon, did: str) -> dict:
    call(d.sock, 'rootResult', {'decisionId': did, 'result': {'status': 'applied'}})
    return call(d.sock, 'feedback', {'decisionId': did, 'outcome': 'success'})


def ledger_files(d: Daemon) -> int:
    path = d.state / 'closed-ledger'
    return len(list(path.glob('*.json'))) if path.is_dir() else 0


def scenario_ledger_entries(binary: Path) -> dict:
    d = Daemon(binary, ['--max-completed', '0', '--ledger-max-entries', '1'])
    try:
        d.start()
        assert call(d.sock, 'health')['ok'] is True
        assert register(d, 'ledger-a')['ok'] is True
        assert close_decision(d, 'ledger-a')['ok'] is True
        first = ledger_files(d)
        assert first == 1, first
        assert register(d, 'ledger-b')['ok'] is True
        rejected = close_decision(d, 'ledger-b')
        assert rejected['ok'] is False, rejected
        # The closed ledger rejects the write once the cap is reached; the
        # envelope must carry a stable, diagnosable code (never a silent pass).
        assert rejected['error']['code'] in ('contractViolation', 'operationError'), rejected
        assert ledger_files(d) == 1, ledger_files(d)
        return {'completed': True, 'ledger_entries_at_cap': first,
                'rejection_code': rejected['error']['code']}
    finally:
        d.close()


def scenario_ledger_bytes(binary: Path) -> dict:
    d = Daemon(binary, ['--max-completed', '0', '--ledger-max-bytes', '400'])
    try:
        d.start()
        assert register(d, 'bytes-a')['ok'] is True
        assert close_decision(d, 'bytes-a')['ok'] is True
        assert register(d, 'bytes-b')['ok'] is True
        rejected = close_decision(d, 'bytes-b')
        assert rejected['ok'] is False, rejected
        total = sum(p.stat().st_size for p in (d.state / 'closed-ledger').glob('*.json'))
        assert total <= 400, total
        return {'completed': True, 'ledger_bytes_at_cap': total,
                'rejection_code': rejected['error']['code']}
    finally:
        d.close()


def scenario_pending(binary: Path) -> dict:
    d = Daemon(binary, ['--max-pending', '2'])
    try:
        d.start()
        assert register(d, 'pending-a')['ok'] is True
        assert register(d, 'pending-b')['ok'] is True
        full = register(d, 'pending-c')
        assert full['ok'] is False, full
        assert full['error']['code'] == 'pendingCapacityExhausted', full
        retry = register(d, 'pending-a')
        assert retry['ok'] is True and retry['result']['result']['status'] == 'idempotent', retry
        assert close_decision(d, 'pending-a')['ok'] is True
        admitted = register(d, 'pending-c')
        assert admitted['ok'] is True, admitted
        return {'completed': True, 'cap': 2, 'rejection_code': full['error']['code'],
                'idempotent_retry': True, 'admitted_after_close': True}
    finally:
        d.close()


def scenario_replay(binary: Path) -> dict:
    d = Daemon(binary, ['--max-completed', '4096', '--replay-protection-seconds', '60'])
    try:
        d.start()
        first = register(d, 'replay-a', capability='route', generation=1)
        assert first['ok'] is True and first['result']['result']['status'] == 'registered', first
        same = register(d, 'replay-a', capability='route', generation=1)
        assert same['ok'] is True and same['result']['result']['status'] == 'idempotent', same
        conflict = register(d, 'replay-a', capability='dns', generation=1)
        assert conflict['ok'] is False, conflict
        assert conflict['error']['code'] == 'contractViolation', conflict
        assert close_decision(d, 'replay-a')['ok'] is True
        # Replay of a CLOSED decision is answered from its tombstone.
        closed_replay = register(d, 'replay-a', capability='route', generation=1)
        assert closed_replay['ok'] is True, closed_replay
        assert closed_replay['result']['result']['status'] == 'idempotent', closed_replay
        closed_conflict = register(d, 'replay-a', capability='dns', generation=1)
        assert closed_conflict['ok'] is False, closed_conflict
        assert closed_conflict['error']['code'] == 'contractViolation', closed_conflict
        return {'completed': True, 'same_identity': 'idempotent',
                'different_identity': 'contractViolation',
                'closed_replay': 'idempotent', 'closed_conflict': 'contractViolation',
                'replay_protection_seconds': 60}
    finally:
        d.close()


def scenario_restarts(binary: Path, cycles: int) -> dict:
    """`cycles` real start/stop cycles: normal, with mutations, and with a
    stalled client. A stalled connection beyond the drain window is a
    documented controlled exit (74), not an orphan: the next start must recover
    and serve health without manual cleanup."""
    d = Daemon(binary, ['--max-concurrency', '8'])
    exits = []
    slow_exits = []
    fd_peak = 0
    normal_cycles = max(cycles - 5, 1)
    try:
        for index in range(normal_cycles):
            d.start()
            assert call(d.sock, 'health')['ok'] is True
            fd_peak = max(fd_peak, len(list(Path(f'/proc/{d.proc.pid}/fd').iterdir())))
            if index % 5 == 0:
                assert register(d, f'restart-{index}')['ok'] is True
                assert close_decision(d, f'restart-{index}')['ok'] is True
            rc = d.stop()
            exits.append(rc)
            assert rc == 0, (index, rc)
            assert not d.sock.exists(), 'socket left behind after a clean shutdown'
        for index in range(cycles - normal_cycles):
            d.start()
            assert call(d.sock, 'health')['ok'] is True
            stalled = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            stalled.connect(str(d.sock))
            started = time.time()
            rc = d.stop()
            elapsed = time.time() - started
            stalled.close()
            slow_exits.append(rc)
            # A worker still holding the stalled connection may exceed the drain
            # window; that is the documented controlled exit path (74), and it
            # must still terminate promptly and leave no orphan process.
            assert rc in (0, 74), (index, rc)
            assert elapsed < 25, elapsed
        assert d.proc.poll() is not None, 'orphan runtime process'
        d.start()
        assert call(d.sock, 'health')['ok'] is True
        assert call(d.sock, 'snapshot')['ok'] is True
        rc = d.stop()
        assert rc == 0
        assert not d.sock.exists(), 'socket left behind after the final shutdown'
        return {'completed': True, 'cycles': cycles,
                'normal_cycles': normal_cycles, 'slow_connection_cycles': len(slow_exits),
                'non_zero_exits': sum(1 for r in exits if r != 0),
                'slow_connection_exits': slow_exits,
                'fd_peak': fd_peak, 'state_recovered_after_cycles': True}
    finally:
        d.close()


SCENARIOS = {
    'ledger-entries': scenario_ledger_entries,
    'ledger-bytes': scenario_ledger_bytes,
    'pending': scenario_pending,
    'replay': scenario_replay,
}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', default='zig/zig-out/bin/rill-xray-agent-runtime')
    parser.add_argument('--report-json', default='')
    parser.add_argument('--restart-cycles', type=int, default=50)
    parser.add_argument('--only', default='')
    parser.add_argument('--zig-tests', action='store_true',
                        help='also run the isolated audit-capacity Zig suite and record it')
    args = parser.parse_args()
    binary = Path(args.binary).resolve()
    if not binary.is_file():
        print(f'missing runtime binary: {binary}', file=sys.stderr)
        return 1
    selected = dict(SCENARIOS)
    if args.only:
        wanted = {name.strip() for name in args.only.split(',') if name.strip()}
        selected = {name: fn for name, fn in SCENARIOS.items() if name in wanted}
        if 'restarts' in wanted:
            selected['restarts'] = None
    results = {}
    failed = 0
    for name, fn in selected.items():
        if name == 'restarts':
            continue
        try:
            results[name] = fn(binary)
            print(f'[PASS] {name}: {json.dumps(results[name], sort_keys=True)}')
        except Exception as exc:  # noqa: BLE001 - the report must record the failure
            failed += 1
            results[name] = {'completed': False, 'error': str(exc)}
            print(f'[FAIL] {name}: {exc}', file=sys.stderr)
    if not args.only or 'restarts' in args.only:
        try:
            results['restarts'] = scenario_restarts(binary, args.restart_cycles)
            print(f"[PASS] restarts: {json.dumps(results['restarts'], sort_keys=True)}")
        except Exception as exc:  # noqa: BLE001
            failed += 1
            results['restarts'] = {'completed': False, 'error': str(exc)}
            print(f'[FAIL] restarts: {exc}', file=sys.stderr)
    report = {
        'binary': str(binary),
        'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
        'finished_at_epoch_seconds': int(time.time()),
        'completed': failed == 0 and all(r.get('completed') for r in results.values()),
        'failed_scenarios': failed,
        'scenarios': results,
    }
    if args.zig_tests:
        # The audit-capacity boundary is a small isolated fixture on the
        # production API (multi-segment rollover, refusal at the cap, restart
        # recovery), so the boundary report records the Zig suite outcome rather
        # than re-implementing that fixture here.
        zig = os.environ.get('ZIG', 'zig')
        proc = subprocess.run([zig, 'build', 'test', '--summary', 'all'], cwd=ROOT / 'zig',
                              capture_output=True, text=True)
        tail = (proc.stdout + proc.stderr).strip().splitlines()[-3:]
        report['zig_tests'] = {'ok': proc.returncode == 0, 'detail': ' | '.join(tail)}
        if proc.returncode != 0:
            report['completed'] = False
    if args.report_json:
        Path(args.report_json).write_text(json.dumps(report, sort_keys=True, indent=2) + '\n')
    print(json.dumps({'completed': report['completed'], 'failed': failed}))
    return 0 if report['completed'] else 2


if __name__ == '__main__':
    raise SystemExit(main())
