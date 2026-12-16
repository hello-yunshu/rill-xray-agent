"""Python oracle vs native Zig equivalence suite.

Every case runs the Python reference implementation and the Zig twin against
equivalent inputs and asserts the normalized JSON, the error envelope and the
on-disk byte layout. Random operation/request ids and timestamps are frozen so
the comparison is exact where the contract is deterministic.

Run with: python3 scripts/run_zig_equivalence.py
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from harness import REPO, ZIG_BIN, RuntimePair, canonical, normalized  # noqa: E402

# The installed bin/ payload now ships the native Zig binaries; the Python
# reference/rollback launchers live in python/rollback_bin and are the oracle.
PY_CLI = {
    'apply': REPO / 'python' / 'rollback_bin' / 'rill-xray-agent-apply',
    'root-policy': REPO / 'python' / 'rollback_bin' / 'rill-xray-agent-root-policy',
}
ZIG_CLI = {
    'apply': ZIG_BIN / 'rill-xray-agent-apply',
    'root-policy': ZIG_BIN / 'rill-xray-agent-root-policy',
}
FIXED_NOW = 1700000000


def zig_available():
    return all((ZIG_BIN / f'rill-xray-agent-{n}').exists()
               for n in ('runtime', 'agent', 'apply', 'auto-evaluate', 'root-policy'))


def py_env():
    env = dict(os.environ)
    env['PYTHONPATH'] = f'{REPO}:{REPO / "python"}'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    return env


def run_py_clocked(script, args, now=FIXED_NOW):
    """Run a Python entrypoint with time.time pinned to `now`."""
    code = (
        'import runpy,sys,time\n'
        f'time.time=lambda:{int(now)}\n'
        f'sys.argv={json.dumps([str(script)] + [str(a) for a in args])}\n'
        f'runpy.run_path({json.dumps(str(script))}, run_name="__main__")\n'
    )
    return subprocess.run([sys.executable, '-c', code], capture_output=True,
                          text=True, env=py_env())


def run_zig(script, args, now=FIXED_NOW, extra_env=None):
    env = dict(os.environ)
    env['RILL_TEST_NOW_EPOCH_SECONDS'] = str(now)
    if extra_env:
        env.update(extra_env)
    return subprocess.run([str(script)] + [str(a) for a in args],
                          capture_output=True, text=True, env=env)


TOPO = {
    'schemaVersion': 2,
    'capturedAtEpochSeconds': FIXED_NOW,
    'configurationGeneration': 1,
    'wholeConfigSha256': 'ab' * 32,
    'wholeConfigSafeDigest': 'ab' * 32,
    'routingRulesCount': 2,
    'rules': [
        {'ruleIndex': 0, 'ruleKind': 'domain', 'position': 0,
         'selectorTypes': ['domain'], 'selectorDigests': {'domain': 'cd' * 32},
         'predicateDigest': 'ef' * 32, 'outboundTag': 'direct',
         'hasCatchAll': False, 'isManaged': False},
        {'ruleIndex': 1, 'ruleKind': 'other', 'position': 1,
         'selectorTypes': [], 'selectorDigests': {},
         'predicateDigest': '12' * 32, 'outboundTag': 'block',
         'hasCatchAll': True, 'isManaged': False},
    ],
    'managedRouteIntent': {'managedRules': []},
}

OBSERVATION = {
    'capturedAtEpochSeconds': FIXED_NOW,
    'xrayConfig': {'present': True, 'safe': True, 'sha256': '11' * 32,
                   'files': 3, 'size': 1234},
    'nginxConfig': {'present': False},
    'installConfig': {'present': True, 'safe': True},
    'xrayValidation': {'ok': True, 'returnCode': 0},
    'nginxValidation': {'ok': True, 'returnCode': 0},
    'services': {'xray': {'ok': True}, 'nginx': {'ok': False}},
}


@unittest.skipUnless(zig_available(), 'zig binaries are not built')
class Equivalence(unittest.TestCase):
    def assertPair(self, pair, method, body=None):
        py, zig = pair.call(method, body)
        self.assertEqual(normalized(py), normalized(zig),
                         f'{method} diverged\npy : {canonical(normalized(py))}\nzig: {canonical(normalized(zig))}')
        return py, zig

    # 1 ------------------------------------------------------------------
    def test_read_only_surface(self):
        with RuntimePair() as pair:
            for method in ('health', 'metrics', 'config', 'inspect', 'snapshot',
                           'timeline', 'routeStatus', 'autoStatus',
                           'routeHistory'):
                self.assertPair(pair, method)
            # `fallback` is the one intentional contract change: production no
            # longer ships a Python payload, so the native surface reports
            # null while the Python oracle still reports its own launcher.
            # Assert both exact values and full equivalence of every other
            # field instead of skipping the method or ignoring the diff.
            py, zig = pair.call('rillmlStatus')
            py_norm, zig_norm = normalized(py), normalized(zig)
            self.assertEqual(py_norm['result'].pop('fallback'), 'portable-python')
            self.assertIsNone(zig_norm['result'].pop('fallback'))
            self.assertEqual(py_norm, zig_norm, 'rillmlStatus diverged beyond fallback')
            py, _ = self.assertPair(pair, 'mode', {'mode': 'bogus'})
            self.assertFalse(py['ok'])
            self.assertEqual(py['error']['code'], 'contractViolation')

    def test_forbidden_method(self):
        with RuntimePair() as pair:
            envelope = {'schemaVersion': 3, 'requestId': 'r', 'method': 'nope'}
            py = pair.service.handle(envelope, os.getuid())
            zig = pair._call_zig(envelope)
            self.assertEqual(normalized(py), normalized(zig))

    # 2 ------------------------------------------------------------------
    def test_write_state_machine_and_bytes(self):
        with RuntimePair() as pair:
            for method, body in (
                ('mode', {'mode': 'normal'}),
                ('register', {'decisionId': 'dec-1', 'capability': 'route',
                              'modelGeneration': 7,
                              'createdAtEpochSeconds': FIXED_NOW}),
                ('inspect', {'decisionId': 'dec-1'}),
                ('rootResult', {'decisionId': 'dec-1',
                                'result': {'status': 'applied', 'detail': {'a': 1}}}),
                ('feedback', {'decisionId': 'dec-1', 'outcome': 'success'}),
                ('routeStage', {'stage': 'auto'}),
                ('autoConfirm', {}),
                ('snapshot', None),
            ):
                self.assertPair(pair, method, body)

            for rel in ('runtime-state.json',
                        'audit/events-000001.jsonl',
                        'audit/head.json',
                        'route-history.jsonl',
                        'auto-policy.json'):
                a = pair.py_root / rel
                b = pair.zig_root / rel
                self.assertEqual(a.exists(), b.exists(), f'presence diverged: {rel}')
                if a.exists():
                    self.assertEqual(a.read_bytes(), b.read_bytes(),
                                     f'byte layout diverged: {rel}')

            # Closed sub-decisions must use identical digest-derived filenames.
            pa = sorted(p.name for p in (pair.py_root / 'closed-ledger').iterdir())
            pb = sorted(p.name for p in (pair.zig_root / 'closed-ledger').iterdir())
            self.assertEqual(pa, pb)

    def test_error_envelopes(self):
        with RuntimePair() as pair:
            self.assertPair(pair, 'feedback', {'decisionId': 'ghost', 'outcome': 'success'})
            pair.call('register', {'decisionId': 'dup', 'capability': 'route',
                                   'modelGeneration': 1,
                                   'createdAtEpochSeconds': FIXED_NOW})
            self.assertPair(pair, 'register', {'decisionId': 'dup', 'capability': 'doctor',
                                              'modelGeneration': 2,
                                              'createdAtEpochSeconds': FIXED_NOW})
            self.assertPair(pair, 'rootResult', {'decisionId': 'dup',
                                                 'result': {'status': 'applied'}})
            self.assertPair(pair, 'rootResult', {'decisionId': 'dup',
                                                 'result': {'status': 'other'}})

    # 3 ------------------------------------------------------------------
    def test_route_doctor_surface(self):
        with RuntimePair() as pair:
            pair.write('topology.json', TOPO)
            pair.write('observation.json', OBSERVATION)
            pair.call('routePlan', {'operations': []})
            py, _ = pair.call('routePlan', {'operations': [
                {'op': 'routingRule.insert',
                 'params': {'position': 2, 'selectorType': 'domain',
                            'selectorValue': 'example.com',
                            'outboundTag': 'direct'}}]})
            rid = py['result']['plan']['recommendationId']
            for method, body in (
                ('routePlan', {'operations': []}),
                ('routeApprove', {'recommendationId': rid, 'operations': []}),
                ('routeReject', {'recommendationId': rid,
                                 'reasonCode': 'operator-rejected'}),
                ('routeStage', {'stage': 'auto'}),
                ('autoConfirm', {}),
                ('autoStatus', None),
                ('autoProduce', None),
                ('diagnose', None),
                ('routeHistory', {'limit': 100}),
                ('snapshot', None),
            ):
                self.assertPair(pair, method, body)

    def test_route_plan_topology_unavailable(self):
        with RuntimePair() as pair:
            self.assertPair(pair, 'routePlan', {'operations': []})

    def test_timeline_projection(self):
        with RuntimePair() as pair:
            from rill_xray_agent.event_journal import EventJournal
            journal = EventJournal(pair.base / 'timeline', now=FIXED_NOW)
            for etype in ('baseline_observed', 'xray_config_changed',
                          'xray_validation_failed'):
                journal.append_event({'schemaVersion': 1, 'eventType': etype,
                                      'details': {'k': etype}})
            py, _ = self.assertPair(pair, 'timeline', {'limit': 50})
            self.assertTrue(py['result']['available'])
            self.assertEqual(len(py['result']['events']), 3)
            self.assertPair(pair, 'diagnose', None)

    def test_audit_corruption_health(self):
        from rill_xray_agent.audit import AuditLog

        def build(root):
            shutil.rmtree(root, ignore_errors=True)
            (root / 'audit').mkdir(parents=True)
            log = AuditLog(root / 'audit')
            for i in range(3):
                log.append('test.event', details={'i': i}, now=FIXED_NOW)
            # Corrupt a COMPLETE historical line: the chain must fail closed.
            seg = root / 'audit' / 'events-000001.jsonl'
            lines = seg.read_text().splitlines()
            lines[1] = lines[1].replace('"eventType"', '"eventTypeX"')
            seg.write_text('\n'.join(lines) + '\n')

        with RuntimePair() as pair:
            for root in (pair.py_root, pair.zig_root):
                build(root)
            py, zig = pair.call('health')
            self.assertEqual(normalized(py), normalized(zig))
            self.assertIn('audit_chain_invalid', py['result']['reasons'])

    # 4 ------------------------------------------------------------------
    def test_apply_empty_spool_cli(self):
        base = Path(tempfile.mkdtemp(prefix='zx-apply-'))
        try:
            pargs = ['--state-root', base / 'pystate', '--transaction-root',
                     base / 'pytxn', '--spool-dir', base / 'pyspool']
            zargs = ['--state-root', base / 'zgstate', '--txn-root',
                     base / 'zgtxn', '--spool-dir', base / 'zgspool']
            for d in ('pyspool', 'zgspool'):
                (base / d).mkdir(parents=True)
            py = run_py_clocked(PY_CLI['apply'], pargs)
            # The native executor is the production apply service now: an empty
            # spool is a normal "nothing to do" outcome with a structured,
            # non-mutating result -- not the retired experimental exit code 78.
            zig = run_zig(ZIG_CLI['apply'], zargs)
            self.assertEqual(zig.returncode, 0, zig.stderr)
            self.assertEqual(py.returncode, zig.returncode)
            self.assertEqual(json.loads(py.stdout), json.loads(zig.stdout))
            result = json.loads(zig.stdout)
            self.assertEqual(result['status'], 'blocked')
            self.assertEqual(result['blockedBy'], ['no_pending_request'])
            self.assertEqual(sorted(result), ['blockedBy', 'committedAtEpochSeconds',
                                              'schemaVersion', 'status'])
            # Zero state, zero transaction and zero spool mutation.
            self.assertEqual(sorted(p.name for p in (base / 'zgspool').iterdir()), [])
            self.assertFalse((base / 'zgtxn').exists() and any((base / 'zgtxn').iterdir()))
            self.assertFalse((base / 'zgstate').exists() and any((base / 'zgstate').iterdir()))
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_root_policy_cli(self):
        base = Path(tempfile.mkdtemp(prefix='zx-rp-'))
        try:
            pyroot, zigroot = base / 'py', base / 'zig'
            pyroot.mkdir()
            zigroot.mkdir()
            commands = [['status'], ['confirm-auto'], ['acknowledge-fuse'],
                        ['reset'], ['mode', 'safe-disabled'],
                        ['route-stage', 'assist'], ['status']]
            for cmd in commands:
                py = run_py_clocked(PY_CLI['root-policy'], [
                    '--root-dir', pyroot, '--projection', pyroot / 'proj.json'] + cmd)
                zig = run_zig(ZIG_CLI['root-policy'], [
                    '--root-dir', zigroot, '--projection', zigroot / 'proj.json'] + cmd)
                self.assertEqual(py.returncode, zig.returncode, f'{cmd} exit')
                self.assertEqual(py.stdout, zig.stdout, f'{cmd} stdout')
            for rel in ('execution-policy.json', 'proj.json',
                        'auto-execution-ledger.json',
                        'audit/events-000001.jsonl', 'audit/head.json'):
                a = pyroot / rel
                b = zigroot / rel
                self.assertEqual(a.exists(), b.exists(), rel)
                if a.exists():
                    self.assertEqual(a.read_bytes(), b.read_bytes(), rel)
        finally:
            shutil.rmtree(base, ignore_errors=True)

    # ACL -----------------------------------------------------------------
    def test_forbidden_peer(self):
        base = Path(tempfile.mkdtemp(prefix='zx-acl-'))
        proc = None
        try:
            sock = base / 'runtime.sock'
            env = dict(os.environ)
            env['RILL_TEST_NOW_EPOCH_SECONDS'] = str(FIXED_NOW)
            proc = subprocess.Popen([
                str(ZIG_BIN / 'rill-xray-agent-runtime'),
                '--state-root', str(base / 'state'),
                '--txn-root', str(base / 'txn'),
                '--socket', str(sock),
                '--allowed-uid', '424242',
                '--observation-path', str(base / 'obs.json'),
                '--timeline-dir', str(base / 'timeline'),
                '--topology-path', str(base / 'topo.json'),
                '--rillml-root', str(base / 'rillml'),
                '--root-policy-projection', str(base / 'rp.json'),
                '--auto-policy-path', str(base / 'state/auto-policy.json'),
                '--route-history-path', str(base / 'state/rh.jsonl'),
                '--apply-spool-dir', str(base / 'spool'),
            ], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
            deadline = time.time() + 10
            while time.time() < deadline and not sock.exists():
                if proc.poll() is not None:
                    self.fail(proc.stderr.read().decode())
                time.sleep(0.02)
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(str(sock))
            s.sendall(b'{"schemaVersion":3,"requestId":"r","method":"health"}\n')
            data = b''
            while b'\n' not in data:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            s.close()
            out = json.loads(data.split(b'\n', 1)[0])
            self.assertFalse(out['ok'])
            self.assertEqual(out['error']['code'], 'forbiddenPeer')
            log = (base / 'state' / 'access-log.jsonl').read_text().strip().splitlines()[-1]
            self.assertFalse(json.loads(log)['ok'])
        finally:
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
            shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
