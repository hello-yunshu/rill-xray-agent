#!/usr/bin/env python3
"""Trusted identity of the Zig runtime source closure.

The canonical bundle pins native payload bytes by digest, but a digest alone
does not say which source produced them. ``sourceSha256`` closes that gap
without embedding a commit hash into the commit that contains the payload:
it is a deterministic hash over the tracked Zig build inputs (``zig/build.zig``
and ``zig/src/**``), so the payload's manifest can be checked against the
committed source tree at any time.

Used by ``scripts/build_zig_targets.sh`` (written into each payload manifest)
and by ``scripts/build_canonical_manifest.py`` (verified against the tree).

Run: python3 scripts/zig_source_digest.py
"""
from __future__ import annotations

import hashlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE_PATHS = ("zig/build.zig", "zig/src/")


def source_files() -> list[str]:
    listing = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "zig"],
        cwd=ROOT,
        check=True,
        capture_output=True,
    ).stdout.decode("utf-8")
    names = [name for name in listing.split("\0") if name]
    keep = [
        name for name in names
        if any(name == prefix or name.startswith(prefix) for prefix in SOURCE_PATHS)
        # Test-only sources never reach a shipped binary, so they must not move
        # the payload source identity. Without this, adding a unit test would
        # force a three-architecture rebuild and a re-pin for zero product bytes.
        and not Path(name).name.startswith("tests")
    ]
    if not keep:
        raise SystemExit("no tracked Zig sources found (is this a git checkout?)")
    return sorted(keep)


def digest() -> str:
    hasher = hashlib.sha256()
    for rel in source_files():
        raw = (ROOT / rel).read_bytes().replace(b"\r\n", b"\n")
        hasher.update(rel.encode("utf-8"))
        hasher.update(b"\0")
        hasher.update(hashlib.sha256(raw).hexdigest().encode("ascii"))
        hasher.update(b"\n")
    return hasher.hexdigest()


if __name__ == "__main__":
    print(digest())
    sys.exit(0)
