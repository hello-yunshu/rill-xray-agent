#!/usr/bin/env python3
"""Helper: verify an installed tree really is the frozen native payload.

Test-side only (qualification/), never shipped and never invoked by the
installer. Reads the ELF header as data and compares implementation.json with
the bytes on disk so a compact or reordered JSON dump cannot fake the gate.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import struct
import sys
from pathlib import Path

MACHINE = {
    "x86_64-linux-musl": 62,
    "aarch64-linux-musl": 183,
    "arm-linux-musleabihf": 40,
}
CLASS = {
    "x86_64-linux-musl": 2,
    "aarch64-linux-musl": 2,
    "arm-linux-musleabihf": 1,
}
ENTRYPOINTS = (
    "rill-xray-agent",
    "rill-xray-agent-runtime",
    "rill-xray-agent-agent",
    "rill-xray-agent-apply",
    "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-root-policy",
    "rill-xray-agent-observer",
    "rill-xray-agent-manage",
    "rill-xray-agent-rillml",
    "rill-xray-agent-install",
)


def check_elf(path: Path, target: str) -> None:
    head = path.read_bytes()[:20]
    assert head[:4] == b"\x7fELF", f"{path}: not ELF"
    assert head[4] == CLASS[target], f"{path}: ELF class {head[4]}"
    assert head[5] == 1, f"{path}: not little endian"
    machine = struct.unpack("<H", head[18:20])[0]
    assert machine == MACHINE[target], f"{path}: machine {machine} != {MACHINE[target]}"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True, help="DESTDIR of a bootstrap install")
    ap.add_argument("--target", required=True, choices=sorted(MACHINE))
    ap.add_argument("--commit", required=True, help="expected buildCommit")
    args = ap.parse_args()

    root = Path(args.root)
    impl_path = root / "etc/rill-xray-agent/implementation.json"
    impl = json.loads(impl_path.read_text())
    assert impl["implementation"] == "zig", impl["implementation"]
    assert impl["target"] == args.target, (impl["target"], args.target)
    assert impl["buildCommit"] == args.commit, (impl["buildCommit"], args.commit)
    assert len(impl["sourceSha256"]) == 64, impl["sourceSha256"]
    files = impl["files"]

    for name in ENTRYPOINTS:
        path = root / "opt/rill-xray-agent/bin" / name
        assert path.is_file(), f"missing {path}"
        check_elf(path, args.target)
        record = files[name]
        raw = path.read_bytes()
        assert len(raw) == record["bytes"], (name, len(raw), record["bytes"])
        assert hashlib.sha256(raw).hexdigest() == record["sha256"], name

    # The long-running units execute the copies under bin/native/; they must be
    # byte-identical to the canonical entrypoint (never a stale leftover).
    for name in ("rill-xray-agent-runtime", "rill-xray-agent-agent",
                 "rill-xray-agent-auto-evaluate"):
        staged = root / "opt/rill-xray-agent/bin/native" / name
        assert staged.is_file(), f"missing {staged}"
        assert staged.read_bytes() == (root / "opt/rill-xray-agent/bin" / name).read_bytes(), name

    canonical = root / "opt/rill-xray-agent/bin/rill-xray-agent"
    check_elf(canonical, args.target)
    record = files["rill-xray-agent"]
    raw = canonical.read_bytes()
    assert len(raw) == record["bytes"], ("rill-xray-agent", len(raw), record["bytes"])
    assert hashlib.sha256(raw).hexdigest() == record["sha256"], "rill-xray-agent"

    payload = root / "opt/rill-xray-agent"
    stray = [p for p in payload.rglob("*.py")]
    assert not stray, f"python payload present: {stray[:3]}"
    print(f"native identity ok: {args.target} {len(ENTRYPOINTS)} entrypoints, no python payload")
    return 0


if __name__ == "__main__":
    sys.exit(main())
