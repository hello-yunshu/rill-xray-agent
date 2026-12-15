import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ZIG_BIN = REPO / 'zig' / 'zig-out' / 'bin'
FIXED_NOW = 1700000000


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False)


def _normalize(value, key=None):
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            if k == 'requestId':
                out[k] = '<rid>'
            elif k == 'operationId':
                out[k] = None if v is None else '<opid>'
            elif k == 'auditEventHash':
                out[k] = None if v is None else '<hash>'
            elif k == 'id' and isinstance(v, str) and v.split(':', 1)[0] in {'approve', 'reject', 'auto'}:
                out[k] = v.rsplit(':', 1)[0] + ':<uuid>'
            elif k in ('activeConnections', 'availableSlots'):
                # The Zig twin counts the in-flight metrics request itself; the
                # Python oracle is invoked via handle() without the accept loop.
                out[k] = '<conn>'
            else:
                out[k] = _normalize(v, k)
        return out
    if isinstance(value, list):
        return [_normalize(v, key) for v in value]
    return value


def normalized(value):
    return _normalize(value)


class RuntimePair:
    """A Python oracle RuntimeService and a native Zig runtime on twin roots."""

    def __init__(self, base_dir=None, extra_zig_args=None, python_kwargs=None):
        self.base = Path(base_dir or tempfile.mkdtemp(prefix='zxs-eq-'))
        self.py_root = self.base / 'py-state'
        self.zig_root = self.base / 'zig-state'
        self.txn = self.base / 'txn'
        self.py_root.mkdir(parents=True, exist_ok=True)
        self.zig_root.mkdir(parents=True, exist_ok=True)
        self.socket_path = self.base / 'runtime.sock'
        self.extra_zig_args = list(extra_zig_args or [])
        self.python_kwargs = dict(python_kwargs or {})
        self.proc = None
        self._patch = None
        self.service = None

    def __enter__(self):
        from unittest import mock
        self._patch = mock.patch('time.time', return_value=FIXED_NOW)
        self._patch.start()
        from rill_xray_agent.runtime_service import RuntimeService
        kwargs = dict(
            peer_creds=False,
            allowed_uids=[os.getuid()],
            observation_path=str(self.base / 'observation.json'),
            timeline_dir=str(self.base / 'timeline'),
            topology_path=str(self.base / 'topology.json'),
            rillml_root=str(self.base / 'rillml'),
            root_policy_projection_path=str(self.base / 'root-policy.json'),
            auto_policy_path=str(self.py_root / 'auto-policy.json'),
            route_history_path=str(self.py_root / 'route-history.jsonl'),
            apply_spool_dir=str(self.base / 'spool'),
            release_capabilities=_release(),
        )
        kwargs.update(self.python_kwargs)
        self.service = RuntimeService(str(self.py_root), str(self.txn), **kwargs)
        self._start_zig()
        return self

    def _start_zig(self):
        env = dict(os.environ)
        env['RILL_TEST_NOW_EPOCH_SECONDS'] = str(FIXED_NOW)
        args = [
            str(ZIG_BIN / 'rill-xray-agent-runtime'),
            '--state-root', str(self.zig_root),
            '--txn-root', str(self.txn),
            '--socket', str(self.socket_path),
            '--allowed-uid', str(os.getuid()),
            '--observation-path', str(self.base / 'observation.json'),
            '--timeline-dir', str(self.base / 'timeline'),
            '--topology-path', str(self.base / 'topology.json'),
            '--rillml-root', str(self.base / 'rillml'),
            '--root-policy-projection', str(self.base / 'root-policy.json'),
            '--auto-policy-path', str(self.zig_root / 'auto-policy.json'),
            '--route-history-path', str(self.zig_root / 'route-history.jsonl'),
            '--apply-spool-dir', str(self.base / 'spool'),
        ]
        if _release_path(self.base):
            args += ['--release-capabilities', str(_release_path(self.base))]
        args += self.extra_zig_args
        self.proc = subprocess.Popen(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        deadline = time.time() + 10
        while time.time() < deadline:
            if self.socket_path.exists():
                return
            if self.proc.poll() is not None:
                raise RuntimeError(f'zig runtime exited: {self.proc.stderr.read().decode()}')
            time.sleep(0.02)
        raise RuntimeError('zig runtime did not create its socket')

    def _call_zig(self, envelope):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(10)
        s.connect(str(self.socket_path))
        try:
            s.sendall((canonical(envelope) + '\n').encode())
            data = b''
            while b'\n' not in data:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            return json.loads(data.split(b'\n', 1)[0])
        finally:
            s.close()

    def call(self, method, body=None, uid=None):
        envelope = {'schemaVersion': 3, 'requestId': 'req-fixed', 'method': method}
        if body is not None:
            envelope['body'] = body
        py = self.service.handle(envelope, os.getuid() if uid is None else uid)
        zig = self._call_zig(envelope)
        return py, zig

    def __exit__(self, *exc):
        if self.proc is not None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
            for stream in (self.proc.stdout, self.proc.stderr):
                if stream is not None:
                    stream.close()
        if self.service is not None:
            self.service._stop.set()
            self.service.pool.shutdown(wait=True)
            sock = getattr(self.service, '_socket', None)
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
        if self._patch is not None:
            self._patch.stop()
        return False

    def write(self, name, value):
        path = self.base / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value, indent=2) + '\n', encoding='utf-8')
        return path


def _release():
    from rill_xray_agent.release_capabilities import ReleaseCapabilities
    return ReleaseCapabilities()


def _release_path(base):
    path = base / 'release-capabilities.json'
    if not path.exists():
        path.write_text(json.dumps({
            'schemaVersion': 1,
            'features': {
                'routeAssist': {'supported': True, 'released': False},
                'boundedAuto': {'supported': True, 'released': False},
            },
        }, indent=2) + '\n', encoding='utf-8')
    return path


def cleanup(pair):
    if pair.base.exists():
        shutil.rmtree(pair.base, ignore_errors=True)
