#!/usr/bin/env python3
from __future__ import annotations

import os
import random
import shutil
import signal
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENV = dict(os.environ)
ENV["PYTHONDONTWRITEBYTECODE"] = "1"
ENV["PYTHONHASHSEED"] = "0"
# R3: the Python reference business implementation is retired, so no test may
# import it. PYTHONPATH carries the repository root only (tests/ is added by the
# runner itself for the test-only support module).
ENV.pop("PYTHONPATH", None)
# Behavioral tests that used to execute the Python observer now drive the
# native entrypoint. CI builds zig-out before invoking this suite; local runs
# may point RXA_OBSERVER_NATIVE at an equivalent binary.
def native_test_binary(name: str) -> Path | None:
    """Prefer a fresh local build; on x86_64 Linux fall back to the committed
    static production payload so source-gate consumers do not need Zig just
    to execute the native behavior suite. Nothing is skipped if absent."""
    local = ROOT / "zig" / "zig-out" / "bin" / name
    if local.is_file():
        return local
    if sys.platform.startswith("linux") and os.uname().machine in {"x86_64", "amd64"}:
        shipped = (ROOT / "integrations/xray_bash_onekey/assets/zig/"
                   "x86_64-linux-musl/bin" / name)
        if shipped.is_file():
            return shipped
    return None


_native_manage = native_test_binary("rill-xray-agent-manage")
if _native_manage is not None and not ENV.get("RILL_XRAY_AGENT_MANAGE"):
    ENV["RILL_XRAY_AGENT_MANAGE"] = str(_native_manage)
_native_observer = native_test_binary("rill-xray-agent-observer")
if _native_observer is not None and not ENV.get("RXA_OBSERVER_NATIVE"):
    ENV["RXA_OBSERVER_NATIVE"] = str(_native_observer)

commands = [
    ([sys.executable, "scripts/validate_schemas.py"], 30),
    ([sys.executable, "scripts/run_native_tests.py"], 180),
    ([sys.executable, "scripts/verify_xray_integration.py"], 90),
    ([sys.executable, "scripts/verify_no_build_gate.py", "--root", "."], 30),
    ([sys.executable, "scripts/verify_project_memory.py"], 30),
    ([sys.executable, "scripts/verify_package_tree.py"], 30),
    ([sys.executable, "scripts/verify_package_sums.py"], 30),
    ([sys.executable, "scripts/bench_summary.py", "--check"], 30),
    ([sys.executable, "scripts/build_canonical_manifest.py", "--check"], 30),
]
seed = int(os.environ.get("RILL_GATE_ORDER_SEED", "0"))
head = commands[:-1]
if seed:
    random.Random(seed).shuffle(head)
commands = head + [commands[-1]]


def cleanup() -> None:
    for path in list(ROOT.rglob("__pycache__")):
        if path.exists():
            shutil.rmtree(path)
    for path in list(ROOT.rglob("*.pyc")):
        path.unlink(missing_ok=True)


for command, timeout in commands:
    print("+", " ".join(command), f"(timeout={timeout}s)", flush=True)
    process = subprocess.Popen(command, cwd=ROOT, env=ENV, start_new_session=True)
    try:
        returncode = process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=3)
        raise SystemExit(124)
    cleanup()
    if returncode:
        raise SystemExit(returncode)
print(f"all source/process gates passed; seed={seed}; real-host gates remain open")
