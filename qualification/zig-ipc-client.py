#!/usr/bin/env python3
"""Closed-loop business IPC client used by the cross-architecture install gate.

Speaks the production runtime protocol over the real Unix socket: read-only
methods plus a full register -> rootResult -> feedback -> inspect decision
cycle. Exits non-zero on any error envelope or malformed response.
"""
import json
import os
import socket
import sys
import time


def call(path, method, **body):
    """One connection per request: the runtime serves exactly one frame per
    connection and closes it."""
    request = {"schemaVersion": 3, "requestId": method, "method": method}
    if body:
        request["body"] = body
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(20)
    try:
        sock.connect(path)
        sock.sendall((json.dumps(request) + "\n").encode())
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(65536)
            if not chunk:
                break
            buf += chunk
    finally:
        sock.close()
    if not buf:
        raise SystemExit(f"{method}: empty response")
    return json.loads(buf.split(b"\n", 1)[0])


def main(path):
    for method in ("health", "config", "diagnose", "metrics"):
        reply = call(path, method)
        if reply.get("ok") is not True:
            raise SystemExit(f"{method}: {reply}")
    decision = f"arch-e2e-{os.getpid()}-{time.time_ns()}"
    reply = call(path, "register", decisionId=decision, capability="route",
                 modelGeneration=7, createdAtEpochSeconds=1700000000)
    status = (reply.get("result") or {}).get("result", {}).get("status")
    if reply.get("ok") is not True or status not in ("registered", "idempotent"):
        raise SystemExit(f"register: {reply}")
    reply = call(path, "rootResult", decisionId=decision,
                 result={"status": "applied", "detail": {"a": 1}})
    if reply.get("ok") is not True:
        raise SystemExit(f"rootResult: {reply}")
    reply = call(path, "feedback", decisionId=decision, outcome="success")
    if reply.get("ok") is not True or (reply.get("result") or {}).get("result", {}).get("accepted") is not True:
        raise SystemExit(f"feedback: {reply}")
    reply = call(path, "inspect", decisionId=decision)
    if reply.get("ok") is not True:
        raise SystemExit(f"inspect: {reply}")
    print("ipc-closed-loop-ok")


if __name__ == "__main__":
    main(sys.argv[1])
