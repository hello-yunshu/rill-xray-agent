#!/usr/bin/env python3
"""Native black-box tests for the Zig RillML consumer.

Set RXA_RILLML_NATIVE to the Linux helper. The test process generates signed
fixtures with the repository's Python reference signer, serves them from a
loopback-only TLS server, and executes the native binary for every operation.
No upstream repository, build, pin update, or external network access is used.
"""
from __future__ import annotations

import hashlib
import http.server
import json
import os
import shutil
import signal
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rxa_test_support as rillml_ed25519  # noqa: E402  (test-only signer/canonical helpers)
from rxa_test_support import canonical_bytes  # noqa: E402

NATIVE = os.environ.get("RXA_RILLML_NATIVE")
SEED = bytes(range(32))
KEY_ID = "native-test-2026-001"
PUB = rillml_ed25519.public_key_from_seed(SEED).hex()


def sign(payload):
    return rillml_ed25519.sign(SEED, canonical_bytes(payload)).hex()


def envelope(payload):
    return json.dumps({"payload": payload, "signature": sign(payload)}).encode()


def artifact(version="1.5.3", name="rill-runtime", data=b"#!/bin/sh\nexit 0\n",
             kind="runtime", artifact_id="rill-runtime", **over):
    value = {
        "kind": kind,
        "id": artifact_id,
        "version": version,
        "url": f"https://localhost:{{port}}/{name}",
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
    }
    if kind in ("runtime", "pm-adapter"):
        value.update(targetOs="linux", targetArch="x86_64", targetLibc="gnu")
    if kind in ("runtime", "model", "handler"):
        value["runtimeApiVersion"] = 2
    if kind == "handler":
        value.update(handlerApiVersion=1, minRuntimeVersion="1.0.0")
    if kind == "pm-adapter":
        value["pmAdapterProtocolVersion"] = 1
    value.update(over)
    return value


def index(artifacts, version="1.5.3", channel="stable", schema=3, key_id=KEY_ID):
    payload = {"schemaVersion": schema, "publisherKeyId": key_id,
               "channel": channel, "artifacts": artifacts}
    return envelope(payload)


class Response:
    def __init__(self, body=b"", status=200, headers=None, delay=0.0, failures=0, failure_status=503):
        self.body = body
        self.status = status
        self.headers = headers or {}
        self.delay = delay
        self.failures = failures
        self.failure_status = failure_status
        self.seen = 0


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        server = self.server
        with server.lock:
            server.requests.append(self.path)
            response = server.routes.get(self.path.split("?", 1)[0])
        if response is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if response.delay:
            time.sleep(response.delay)
        with server.lock:
            response.seen += 1
            status = response.failure_status if response.seen <= response.failures else response.status
        self.send_response(status)
        for key, value in response.headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(response.body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(response.body)


class NativeRillMLTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not NATIVE or not Path(NATIVE).is_file():
            raise unittest.SkipTest("set RXA_RILLML_NATIVE to the native Linux helper")
        cls.tmp = Path(tempfile.mkdtemp(prefix="rxa-native-rillml-test-"))
        cert = cls.tmp / "cert.pem"
        key = cls.tmp / "key.pem"
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=localhost", "-addext",
            "subjectAltName=DNS:localhost,IP:127.0.0.1", "-keyout", str(key),
            "-out", str(cert),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.cert = cert
        cls.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.httpd.daemon_threads = True
        cls.httpd.routes = {}
        cls.httpd.requests = []
        cls.httpd.lock = threading.Lock()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        cls.httpd.socket = context.wrap_socket(cls.httpd.socket, server_side=True)
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()
        cls.port = cls.httpd.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="rillml-root-", dir=self.tmp))
        with self.httpd.lock:
            self.httpd.routes = {}
            self.httpd.requests = []

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def url(self, path):
        return f"https://localhost:{self.port}{path}"

    def mount(self, path, body, **kw):
        with self.httpd.lock:
            self.httpd.routes[path] = Response(body, **kw)

    def mount_index(self, raw):
        self.mount("/stable-index.json", raw)

    def env(self, extra=None):
        env = os.environ.copy()
        env.update({
            "RILLML_TEST_ALLOW_NONROOT": "1",
            "RILLML_TEST_ALLOW_LOCALHOST": "1",
            "RILLML_TEST_ALLOW_ARTIFACT_LOCALHOST": "1",
            "RILLML_TEST_KEY_ID": KEY_ID,
            "RILLML_TEST_PUBLIC_KEY": PUB,
            "RILLML_TEST_EXPECTED_RELEASE": "1.5.3",
            "RILLML_TEST_INDEX_URL": self.url("/stable-index.json"),
            "RILLML_TEST_PLATFORM": "linux/x86_64/gnu",
            "RILLML_TEST_CURL": "/usr/bin/curl",
            "RILLML_TEST_CURL_CA": str(self.cert),
        })
        if extra:
            env.update(extra)
        return env

    def run_raw(self, *args, env=None, timeout=90):
        return subprocess.run(
            [NATIVE, "--rillml-root", str(self.root), *args],
            env=self.env(env), text=True, capture_output=True, timeout=timeout,
        )

    def call(self, *args, env=None, check=True, timeout=90, allow_success=False):
        proc = self.run_raw(*args, env=env, timeout=timeout)
        try:
            out = json.loads(proc.stdout)
        except Exception as exc:
            self.fail(f"non-JSON native output rc={proc.returncode} stdout={proc.stdout!r} stderr={proc.stderr!r}: {exc}")
        if check and (proc.returncode != 0 or not out.get("ok")):
            self.fail(f"native command failed rc={proc.returncode}: {json.dumps(out, sort_keys=True)} stderr={proc.stderr!r}")
        if not check and not allow_success:
            self.assertNotEqual(proc.returncode, 0, out)
            self.assertFalse(out["ok"])
            self.assertEqual(out["schemaVersion"], 3)
            self.assertEqual(out["requestId"], "local")
            return out
        if allow_success and out.get("ok"):
            return out["result"]
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(out["ok"])
        return out["result"]

    def runtime(self, version="1.5.3", data=b"#!/bin/sh\nexit 0\n", **over):
        name = over.pop("name", "rill-runtime")
        a = artifact(version=version, data=data, name=name, **over)
        # Test URLs point at the loopback TLS origin, never at the example host.
        a["url"] = self.url(f"/{name}")
        return a

    def serve_artifacts(self, artifacts, data):
        for a in artifacts:
            path = a["url"].split("localhost:", 1)[1]
            path = path[path.index("/"):]
            self.mount(path, data)

    def install_fixture(self, versions=("1.5.3",), script=b"#!/bin/sh\nexit 0\n"):
        arts = [self.runtime(version=v, data=script, name=f"runtime-{v}") for v in versions]
        raw = index(arts)
        self.mount_index(raw)
        self.serve_artifacts(arts, script)
        return arts

    def test_01_root_required_and_empty_status(self):
        env = self.env({"RILLML_TEST_ALLOW_NONROOT": "0"})
        proc = subprocess.run([NATIVE, "--rillml-root", str(self.root), "status"],
                              env=env, text=True, capture_output=True, timeout=20)
        out = json.loads(proc.stdout)
        self.assertEqual(out["error"]["code"], "rootRequired")
        result = self.call("status")
        self.assertTrue(result["supported"])
        self.assertFalse(result["available"])
        self.assertIsNone(result["current"])

    def test_02_resolve_and_tampered_signature(self):
        art = self.runtime()
        self.mount_index(index([art]))
        result = self.call("resolve")
        self.assertEqual(result["selectedReleaseVersion"], "1.5.3")
        self.assertEqual(result["artifact"]["id"], "rill-runtime")
        raw = bytearray(index([art]))
        raw[-10] = ord('0') if raw[-10] != ord('0') else ord('1')
        self.mount_index(bytes(raw))
        out = self.call("resolve", check=False)
        self.assertEqual(out["error"]["code"], "rillmlError")

    def test_02b_unknown_publisher_fails_closed_without_fixture_trust(self):
        # Production trust resolution: with no fixture override the native
        # consumer must resolve the anchor from the signed publisherKeyId and
        # reject an id outside the pinned rotation table. No key enumeration
        # and no "first key that verifies" behaviour.
        art = self.runtime()
        self.mount_index(index([art]))
        env = self.env()
        env.pop("RILLML_TEST_KEY_ID", None)
        env.pop("RILLML_TEST_PUBLIC_KEY", None)
        proc = subprocess.run(
            [NATIVE, "--rillml-root", str(self.root), "resolve"],
            env=env, text=True, capture_output=True, timeout=60,
        )
        out = json.loads(proc.stdout)
        self.assertNotEqual(proc.returncode, 0)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "rillmlError")
        self.assertEqual(out["error"]["reason"], "rillmlValidation")

    def test_02c_rotated_publisher_id_requires_its_own_key(self):
        # A fixture signed with the test key must not pass while claiming the
        # rotated production publisher id: id and key are bound 1:1.
        art = self.runtime()
        self.mount_index(index([art], key_id="rillml-examples-2026-002"))
        out = self.call("resolve", check=False)
        self.assertEqual(out["error"]["code"], "rillmlError")
        self.assertEqual(out["error"]["reason"], "rillmlValidation")

    def test_03_install_upgrade_reinstall_rollback_and_downgrade(self):
        self.install_fixture(versions=("1.5.2",))
        first = self.call("install", env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.2"})
        self.assertTrue(first["activated"])
        self.assertEqual(first["status"]["current"]["version"], "1.5.2")
        self.assertIsNone(first["status"]["rollback"])

        # Replace the signed index with 1.5.3 and its bytes.
        self.install_fixture(versions=("1.5.3",))
        second = self.call("install", env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.3"})
        self.assertEqual(second["status"]["current"]["version"], "1.5.3")
        self.assertEqual(second["status"]["rollback"]["version"], "1.5.2")
        artifact_requests_before = sum(not p.endswith("stable-index.json") for p in self.httpd.requests)
        same = self.call("upgrade")
        self.assertFalse(same["upgraded"])
        self.assertEqual(same["reason"], "already-current")
        self.assertEqual(sum(not p.endswith("stable-index.json") for p in self.httpd.requests), artifact_requests_before)
        requests_before_reinstall = len(self.httpd.requests)
        reused = self.call("reinstall")
        self.assertTrue(reused["reused"])
        self.assertEqual(len(self.httpd.requests), requests_before_reinstall)

        rolled = self.call("rollback")
        self.assertTrue(rolled["rolledBack"])
        self.assertEqual(rolled["status"]["current"]["version"], "1.5.2")
        # Python's rollback moves rollback -> current; it does not preserve
        # the replaced current as a second rollback generation.
        self.assertIsNone(rolled["status"]["rollback"])

        # Current is 1.5.2 but the index now offers 1.5.1.
        self.install_fixture(versions=("1.5.3",))
        self.call("install", "--allow-downgrade")
        self.install_fixture(versions=("1.5.1",))
        self.call("install", check=False, env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.1"})
        self.call("upgrade", check=False, env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.1"})
        allowed = self.call("install", "--allow-downgrade", env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.1"})
        self.assertEqual(allowed["status"]["current"]["version"], "1.5.1")

    def test_04_checksum_and_failed_probe_preserve_current(self):
        script = b"#!/bin/sh\nexit 0\n"
        self.install_fixture(versions=("1.5.3",), script=script)
        self.call("install")
        bad = self.runtime(version="1.5.3", name="broken")
        bad["sha256"] = "00" * 32
        self.mount_index(index([bad]))
        self.mount("/broken", script)
        self.call("install", check=False)
        status = self.call("status")
        self.assertTrue(status["available"], json.dumps({
            "status": status,
            "state": (self.root / "state.json").read_text() if (self.root / "state.json").exists() else None,
            "tree": [str(p.relative_to(self.root)) for p in self.root.rglob("*")],
        }, sort_keys=True))
        self.assertEqual(status["current"]["version"], "1.5.3")

        slow = b"#!/bin/sh\nsleep 10\n"
        bad_probe = self.runtime(version="1.5.3", name="slow", data=slow)
        self.mount_index(index([bad_probe]))
        self.mount("/slow", slow)
        env = {"RILLML_TEST_PROBE_TIMEOUT_MS": "100"}
        self.call("install", check=False, env=env, timeout=30)
        status = self.call("status")
        self.assertEqual(status["current"]["version"], "1.5.3")

    def test_05_https_redirect_downgrade_rejected(self):
        art = self.runtime()
        self.mount("/stable-index.json", b"", status=302,
                   headers={"Location": "http://localhost/evil"})
        out = self.call("resolve", check=False)
        self.assertEqual(out["error"]["code"], "rillmlError")

    def test_06_handshake_real_ndjson_probe(self):
        script = b"""#! /usr/bin/python3
import json, sys
if len(sys.argv) > 1 and sys.argv[1] == 'serve':
    for line in sys.stdin:
        req = json.loads(line)
        if req['method'] == 'handshake':
            print(json.dumps({'kind':'handshake','requestId':req['requestId'],
              'apiVersion':2,'runtimeVersion':'1.5.3','modelPackVersion':'9.0.0',
              'handlerVersion':'8.0.0','modelPackId':'m','handlerId':'h',
              'effectiveCapabilities':['health']}), flush=True)
        else:
            print(json.dumps({'kind':'health','requestId':req['requestId'],
              'apiVersion':2,'healthy':True}), flush=True)
else:
    sys.exit(0)
"""
        runtime = self.runtime(data=script, name="handshake-runtime")
        model_data = b"model-fixture"
        handler_data = b"handler-fixture"
        model = artifact(kind="model", artifact_id="rillml.example.default",
                         version="9.0.0", data=model_data, name="model")
        handler = artifact(kind="handler", artifact_id="rillml.echo.handler",
                           version="8.0.0", data=handler_data, name="handler")
        for a in (runtime, model, handler):
            a["url"] = self.url("/" + a["url"].rsplit("/", 1)[-1])
        self.mount_index(index([runtime, model, handler]))
        self.mount("/handshake-runtime", script)
        self.mount("/model", model_data)
        self.mount("/handler", handler_data)
        result = self.call("install", "--probe", "handshake")
        self.assertEqual(result["probe"]["probe"], "handshake")
        self.assertTrue(result["status"]["available"])

    def test_07_index_shape_platform_and_api_fail_closed(self):
        good = self.runtime()
        cases = []
        cases.append(("schema", index([good], schema=2)))
        cases.append(("channel", index([good], channel="candidate")))
        other_key = rillml_ed25519.public_key_from_seed(bytes(32)).hex()
        # A wrong trusted key makes the otherwise valid signature fail.
        self.mount_index(index([good]))
        out = self.call("resolve", env={"RILLML_TEST_PUBLIC_KEY": other_key}, check=False)
        self.assertFalse(out["ok"])
        for label, raw in cases:
            with self.subTest(label=label):
                self.mount_index(raw)
                self.call("resolve", check=False)
        for label, changes in (
            ("arch", {"targetArch": "aarch64"}),
            ("libc", {"targetLibc": "musl"}),
            ("api", {"runtimeApiVersion": 1}),
            ("id", {"id": "rill-runtime-musl"}),
        ):
            with self.subTest(label=label):
                bad = self.runtime(**changes)
                self.mount_index(index([bad]))
                self.call("resolve", check=False)
        self.mount_index(index([good, dict(good)]))
        self.call("resolve", check=False)
        self.mount_index(index([good]))
        self.call("resolve", env={"RILLML_TEST_PLATFORM": "linux/aarch64/gnu"}, check=False)

    def test_08_unsafe_urls_and_artifact_bounds(self):
        good = self.runtime()
        for url in ("http://example.com/a", "https://user:pass@example.com/a",
                    "https://example.com/a#frag", "https://127.0.0.1/a"):
            bad = dict(good)
            bad["url"] = url
            payload = {"schemaVersion": 3, "publisherKeyId": KEY_ID,
                       "channel": "stable", "artifacts": [bad]}
            # Re-sign so this isolates URL policy, not signature verification.
            self.mount_index(envelope(payload))
            env = {"RILLML_TEST_ALLOW_ARTIFACT_LOCALHOST": "0"} if url.startswith("https://127.0.0.1") else None
            self.call("resolve", check=False, env=env)
        oversized = self.runtime(size=129 * 1024 * 1024)
        self.mount_index(index([oversized]))
        self.call("install", check=False)

    def test_09_lock_and_unsafe_tree_are_not_bypassed(self):
        script = b"#!/bin/sh\nexit 0\n"
        art = self.runtime(name="locked-runtime", data=script)
        self.mount_index(index([art]))
        self.mount("/locked-runtime", script)
        # A foreign flock blocks the writer instead of permitting unlocked I/O.
        import fcntl
        self.root.mkdir(parents=True, exist_ok=True)
        lock_path = self.root / ".lifecycle.lock"
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            out = self.call("install", check=False, timeout=30)
            self.assertFalse(out["ok"])
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        # A symlinked current directory is rejected, never followed.
        self.call("install")
        current = self.root / "current"
        current.rename(self.root / "current-real")
        current.symlink_to(self.root / "current-real")
        status = self.call("status", allow_success=True)
        self.assertFalse(status["available"])
        self.assertIsNone(status["current"])
        self.assertIn(status["unavailableReason"], ("unsafe-path", "unverified-current"))

    def test_10_sigkill_recovery_restores_previous_generation(self):
        self.install_fixture(versions=("1.5.2",))
        self.call("install", env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.2"})
        self.install_fixture(versions=("1.5.3",))
        proc = subprocess.Popen(
            [NATIVE, "--rillml-root", str(self.root), "install"],
            env=self.env({"RILLML_TEST_CRASH": "after-current-rename"}),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        self.assertEqual(proc.wait(timeout=30), -signal.SIGKILL)
        status = self.call("status")
        self.assertEqual(status["unavailableReason"], "recovery-required")
        recovered = self.call("rollback") if False else self.call("install", env={
            "RILLML_TEST_EXPECTED_RELEASE": "1.5.3"})
        # install performs recovery before resolving; after recovery the 1.5.3
        # candidate is installed normally and preserves the restored 1.5.2.
        self.assertTrue(recovered["activated"])
        status = self.call("status")
        self.assertEqual(status["current"]["version"], "1.5.3")
        self.assertEqual(status["rollback"]["version"], "1.5.2")

    def test_12_ipc_line_bound_and_bad_json_via_handshake(self):
        # A handshake response is one JSON object on the first line. Padding
        # an unknown string field exercises the exact line-byte bound without
        # changing any required field semantics.
        for size, should_pass in ((1024 * 1024, True), (1024 * 1024 + 1, False)):
            # Compute padding from the exact compact response so the emitted
            # NDJSON line (including '\n') hits the requested byte count.
            base = {"kind": "handshake", "requestId": "rillml-probe-handshake",
                    "apiVersion": 2, "runtimeVersion": "1.5.3",
                    "modelPackVersion": "9.0.0", "handlerVersion": "8.0.0",
                    "effectiveCapabilities": ["health"], "padding": ""}
            overhead = len(json.dumps(base, separators=(",", ":"))) + 1
            pad = size - overhead
            base["padding"] = "a" * pad
            response_literal = json.dumps(base, separators=(",", ":"))
            assert len(response_literal.encode()) + 1 == size
            response_path = self.root / f"handshake-response-{size}.json"
            response_path.write_text(response_literal + "\n")
            script = f"""#! /usr/bin/python3
import json, sys
response = open({str(response_path)!r}, 'rb').read()
for line in sys.stdin:
    req=json.loads(line)
    if req['method']=='handshake':
        sys.stdout.buffer.write(response)
        sys.stdout.buffer.flush()
    else:
        print(json.dumps({{'kind':'health','requestId':req['requestId'],'apiVersion':2,'healthy':True}}), flush=True)
"""
            name = f"ipc-{size}"
            runtime = self.runtime(data=script.encode(), name=name)
            model_data, handler_data = b"m", b"h"
            model = artifact(kind="model", artifact_id="rillml.example.default", version="9.0.0", data=model_data, name=f"model-{size}")
            handler = artifact(kind="handler", artifact_id="rillml.echo.handler", version="8.0.0", data=handler_data, name=f"handler-{size}")
            for a in (runtime, model, handler):
                a["url"] = self.url("/" + a["url"].rsplit("/", 1)[-1])
            self.mount_index(index([runtime, model, handler]))
            self.mount(f"/{name}", script.encode())
            self.mount(f"/model-{size}", model_data)
            self.mount(f"/handler-{size}", handler_data)
            result = self.call("install", "--probe", "handshake", check=should_pass)
            if should_pass:
                self.assertEqual(result["probe"]["probe"], "handshake")
            else:
                self.assertFalse(result["ok"])

    def test_13_download_content_length_and_actual_body_bounds(self):
        script = b"x" * 100
        art = self.runtime(data=script, name="too-big")
        art["size"] = 8
        art["sha256"] = hashlib.sha256(b"12345678").hexdigest()
        self.mount_index(index([art]))
        self.mount("/too-big", script, headers={"Content-Length": "100"})
        out = self.call("install", check=False)
        self.assertIn(out["error"]["reason"], ("rillmlDownload", "rillmlValidation"))
        # A correct Content-Length but body above the artifact's declared size
        # is cut off by FSIZE and must fail before activation.
        art["size"] = 8
        art["sha256"] = "00" * 32
        self.mount_index(index([art]))
        self.mount("/too-big", script)
        self.call("install", check=False)

    def test_14_concurrent_install_serializes(self):
        script = b"#!/bin/sh\nexit 0\n"
        self.install_fixture(versions=("1.5.3",), script=script)
        procs = [subprocess.Popen([NATIVE, "--rillml-root", str(self.root), "install"],
                                  env=self.env(), stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) for _ in range(2)]
        results = [p.wait(timeout=60) for p in procs]
        self.assertEqual(results, [0, 0], [p.stderr.read() for p in procs])
        status = self.call("status")
        self.assertTrue(status["available"])
        self.assertEqual(status["current"]["version"], "1.5.3")

    def test_16_download_retry_budget_and_nonretryable_404(self):
        script = b"#!/bin/sh\nexit 0\n"
        art = self.runtime(name="retry-runtime", data=script)
        self.mount_index(index([art]))
        response = Response(script, failures=2)
        self.mount("/retry-runtime", script)
        with self.httpd.lock:
            self.httpd.routes["/retry-runtime"] = response
        self.call("install")
        self.assertEqual(response.seen, 3)

        missing = self.runtime(name="missing-runtime", data=script)
        self.mount_index(index([missing]))
        not_found = Response(b"", status=404)
        with self.httpd.lock:
            self.httpd.routes["/missing-runtime"] = not_found
        self.call("install", check=False)
        self.assertEqual(not_found.seen, 1)

    def test_17_probe_eof_bad_json_and_timeout_cleanup(self):
        for label, script in (
            ("eof", b"#!/bin/sh\nexit 7\n"),
            ("badjson", b"#!/bin/sh\necho not-json\nexit 1\n"),
            ("slow", b"#!/bin/sh\ntrap '' TERM\nwhile :; do sleep 1; done\n"),
        ):
            art = self.runtime(name=f"probe-{label}", data=script)
            self.mount_index(index([art]))
            self.mount(f"/probe-{label}", script)
            env = {"RILLML_TEST_PROBE_TIMEOUT_MS": "150"} if label == "slow" else None
            started = time.monotonic()
            out = self.call("install", check=False, env=env, timeout=30)
            self.assertEqual(out["error"]["reason"], "rillmlProbe")
            if label == "slow":
                self.assertLess(time.monotonic() - started, 10)
        # No sleep child from the timed-out process group should remain.
        time.sleep(0.2)
        ps = subprocess.run(["ps", "-eo", "args"], capture_output=True, text=True, check=True)
        self.assertNotIn("while :; do sleep 1", ps.stdout)

    def test_15_corrupt_or_foreign_state_blocks_mutation(self):
        self.root.mkdir(parents=True, exist_ok=True)
        (self.root / ".lifecycle.lock").write_text("")
        (self.root / "state.json").write_text("{broken")
        self.install_fixture()
        out = self.call("install", check=False)
        self.assertEqual(out["error"]["reason"], "rillmlStateInvalid")
        self.assertFalse((self.root / "current").exists())

    def test_11_committed_txn_and_corrupt_journal(self):
        self.install_fixture(versions=("1.5.2",))
        self.call("install", env={"RILLML_TEST_EXPECTED_RELEASE": "1.5.2"})
        self.install_fixture(versions=("1.5.3",))
        proc = subprocess.Popen(
            [NATIVE, "--rillml-root", str(self.root), "install"],
            env=self.env({"RILLML_TEST_CRASH": "after-commit"}),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        self.assertEqual(proc.wait(timeout=30), -signal.SIGKILL)
        status = self.call("status")
        self.assertEqual(status["unavailableReason"], "recovery-required")
        self.assertFalse(status["available"])
        txns = list(self.root.glob(".txn-*"))
        self.assertEqual(len(txns), 1)
        # A committed journal is discarded by the next lifecycle recovery.
        self.call("rollback")
        self.assertEqual(list(self.root.glob(".txn-*")), [])

        txn = self.root / ".txn-corrupt"
        txn.mkdir()
        (txn / "journal.json").write_text("{not-json")
        before = sorted(p.name for p in txn.iterdir())
        out = self.call("rollback", check=False)
        self.assertFalse(out["ok"])
        self.assertTrue(txn.is_dir())
        self.assertEqual(sorted(p.name for p in txn.iterdir()), before)
        status = self.call("status")
        self.assertEqual(status["unavailableReason"], "recovery-required")


if __name__ == "__main__":
    unittest.main(verbosity=2)
