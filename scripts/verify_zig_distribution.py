#!/usr/bin/env python3
"""Verify a freshly built native distribution and its canonical bundle.

Used by CI to prove that the bundle installed by the PID1/QEMU jobs is the one
built from THIS checkout: every payload manifest must carry the full workflow
commit, the tracked-source closure digest, and exactly the production
entrypoints (validated with the same strict checker the installer runs).

Run:
  python3 scripts/verify_zig_distribution.py --commit <sha> \
      --assets integrations/xray_bash_onekey/assets/zig \
      --bundle integrations/xray_bash_onekey/assets/rill-xray-agent-xray-bundle.tar.gz \
      [--sha-file /tmp/bundle.sha]
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import build_canonical_manifest as canonical  # noqa: E402
from zig_source_digest import digest as source_digest  # noqa: E402


def load_validator():
    spec = importlib.util.spec_from_file_location("native_payload_check", canonical.NATIVE_VALIDATOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--commit", required=True)
    parser.add_argument("--assets", default="integrations/xray_bash_onekey/assets/zig")
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--sha-file", default="")
    args = parser.parse_args()

    assets = Path(args.assets)
    if not assets.is_absolute():
        assets = ROOT / assets
    bundle = Path(args.bundle)
    if not bundle.is_absolute():
        bundle = ROOT / bundle
    if len(args.commit) != 40:
        raise SystemExit(f"commit must be a full 40-char SHA, got {args.commit!r}")
    expected_source = source_digest()
    validator = load_validator()
    for triple in canonical.NATIVE_TRIPLES:
        root = assets / triple
        manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
        if manifest["buildCommit"] != args.commit:
            raise SystemExit(f"{triple}: buildCommit {manifest['buildCommit']!r} != {args.commit!r}")
        if manifest["sourceSha256"] != expected_source:
            raise SystemExit(f"{triple}: sourceSha256 does not match the tracked Zig source closure")
        if sorted(entry["name"] for entry in manifest["files"]) != sorted(canonical.NATIVE_ENTRYPOINTS):
            raise SystemExit(f"{triple}: manifest files are not the production entrypoint set")
        validator.stage(str(root), triple, None, args.commit, expected_source)

    with tarfile.open(bundle, mode="r:gz") as tar:
        members = {member.name: member for member in tar.getmembers() if member.isfile()}
        for triple in canonical.NATIVE_TRIPLES:
            for rel, _mode in canonical.native_members(triple):
                wanted = f"{canonical.NATIVE_BUNDLE_PREFIX}/{triple}/{rel}"
                member = members.get(wanted)
                if member is None:
                    raise SystemExit(f"bundle is missing {wanted}")
                # Names alone are not enough: the bundle must carry the exact
                # bytes rebuilt from this checkout, not an older/different ELF.
                actual = tar.extractfile(member).read()
                expected = (assets / triple / rel).read_bytes()
                if actual != expected:
                    raise SystemExit(f"bundle member differs from rebuilt asset: {wanted}")
    digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
    if args.sha_file:
        Path(args.sha_file).write_text(digest + "\n", encoding="utf-8")
    print(f"distribution verified: commit={args.commit} source={expected_source[:12]} bundle={digest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
