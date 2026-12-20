#!/usr/bin/env python3
"""Apply a changed Xray Host Contract to the Agent integration.

The Xray full commit is recorded only as audit metadata.  Runtime config and
canonical identity consume the independently verified Host Contract digest.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
ANCHOR = ROOT / "integrations/xray_bash_onekey/UPSTREAM_ANCHOR.json"
CONFIG = ROOT / "config/default.json"
PROVENANCE = ROOT / "PROVENANCE/upstream.json"
REGIONS = {
    "install.sh#RILL_XRAY_AGENT_INTEGRATION": (
        b"# BEGIN RILL XRAY AGENT INTEGRATION",
        b"# END RILL XRAY AGENT INTEGRATION",
    ),
    "install.sh#RILL_XRAY_AGENT_RELEASE_SURFACE": (
        b"# BEGIN RILL XRAY AGENT RELEASE SURFACE",
        b"# END RILL XRAY AGENT RELEASE SURFACE",
    ),
}
INTEGRATION_SURFACE = "install.sh#RILL_XRAY_AGENT_INTEGRATION"


def valid_contract_digest(value: object) -> bool:
    """A Host Contract digest is lowercase hex SHA-256, never arbitrary text."""
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def load(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"invalid JSON {path}: {exc}") from exc


def write(path: Path, value: dict) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n")


def git_output(xray: Path, *args: str) -> str:
    return subprocess.check_output(("git", "-C", str(xray), *args), text=True).strip()


def reviewed_install_blob(xray: Path, commit: str) -> tuple[str, str]:
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise SystemExit("Xray review commit must be a full 40-character SHA")
    resolved = git_output(xray, "rev-parse", "--verify", f"{commit}^{{commit}}")
    if resolved != commit:
        raise SystemExit("Xray review commit did not resolve exactly")
    return resolved, git_output(xray, "rev-parse", f"{resolved}:install.sh")


def host_surface(blob: bytes, name: str = INTEGRATION_SURFACE) -> bytes:
    # The consumer checkout may use CRLF on Windows while GitHub serves the
    # reviewed source as LF. Hash the logical shell surface identically.
    begin, end = REGIONS[name]
    blob = blob.replace(b"\r\n", b"\n")
    start = blob.find(begin)
    end_marker = end + b"\n"
    end_at = blob.find(end_marker, start)
    if start < 0 or end_at < 0:
        raise SystemExit(f"Xray install.sh host surface markers are missing: {name}")
    return blob[start : end_at + len(end_marker)]


def package_sums() -> None:
    sums = ROOT / "PACKAGE_SHA256SUMS"
    rows = []
    # Local-only working directories (uploaded task attachments, worktrees,
    # caches) are never part of the released tree, so they must not enter the
    # package digest list -- otherwise a developer box and CI disagree.
    ignored_parts = {
        ".git",
        ".attachments",
        ".worktrees",
        "__pycache__",
        ".pytest_cache",
        "target",
        ".zig-cache",
        "zig-out",
    }
    for path in sorted(ROOT.rglob("*")):
        if not path.is_file() or path == sums or path.name.endswith(".pyc"):
            continue
        rel = path.relative_to(ROOT)
        if ignored_parts.intersection(rel.parts):
            continue
        data = path.read_bytes()
        if b"\0" not in data:
            data = data.replace(b"\r\n", b"\n")
        rows.append((rel.as_posix(), hashlib.sha256(data).hexdigest()))
    sums.write_text("".join(f"{digest}  {rel}\n" for rel, digest in rows))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--xray", type=Path, required=True)
    parser.add_argument("--xray-sha", required=True)
    parser.add_argument("--reviewed-at")
    parser.add_argument("--github-output", type=Path)
    args = parser.parse_args()
    xray = args.xray.resolve()
    reviewed_commit, reviewed_blob = reviewed_install_blob(xray, args.xray_sha)
    contract = load(xray / "repository_files/rill_integration/HOST_CONTRACT.json")
    digest = contract.get("digest")
    schema = contract.get("schemaVersion")
    semantic = contract.get("semanticVersion")
    if (schema, semantic) not in {(1, 1), (2, 2)}:
        raise SystemExit(f"unsupported Xray Host Contract: schema={schema} semantic={semantic}")
    if not valid_contract_digest(digest):
        raise SystemExit("invalid Xray Host Contract digest")
    surfaces = contract.get("hostOwnedFiles")
    expected_surfaces = {INTEGRATION_SURFACE} if schema == 1 else set(REGIONS)
    if not isinstance(surfaces, dict) or set(surfaces) != expected_surfaces:
        raise SystemExit(f"Xray Host Contract surfaces mismatch for schema {schema}")
    install_blob = (xray / "install.sh").read_bytes()
    for name in sorted(expected_surfaces):
        actual_surface_sha = hashlib.sha256(host_surface(install_blob, name)).hexdigest()
        if surfaces.get(name) != actual_surface_sha:
            raise SystemExit(f"Xray Host Contract does not match install.sh: {name}")

    anchor = load(ANCHOR)
    before = anchor.get("hostContractDigest")
    output = args.github_output.resolve() if args.github_output else None
    # Only the semantic contract digest may create an automated PR.  An
    # unrelated Xray commit (audit metadata drift) with the same verified host
    # surface must not produce a new branch or a new commit here.
    if before == digest:
        if anchor.get("reviewedCommit") != reviewed_commit:
            print(
                "NO_CHANGE (audit metadata drift only: "
                f"{anchor.get('reviewedCommit')} -> {reviewed_commit} keeps host contract {digest})"
            )
        else:
            print("NO_CHANGE")
        if output:
            output.parent.mkdir(parents=True, exist_ok=True)
            with output.open("a") as handle:
                handle.write("changed=false\n")
                handle.write(f"host_contract_digest={digest}\n")
        return 0

    reviewed_at = args.reviewed_at or dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    anchor.update({
        "hostContractDigest": digest,
        "hostContractSchema": schema,
        "hostContractSemanticVersion": semantic,
        "reviewedAt": reviewed_at,
        "reviewedCommit": reviewed_commit,
        "reviewedInstallScriptBlob": reviewed_blob,
    })
    write(ANCHOR, anchor)

    config = load(CONFIG)
    integration = config.setdefault("xrayIntegration", {})
    integration.pop("reviewedCommit", None)
    integration.update({
        "enabled": False,
        "observeOnly": True,
        "hostContractSchema": schema,
        "hostContractSemanticVersion": semantic,
        "hostContractDigest": digest,
        "upstreamRepository": contract["repository"],
    })
    write(CONFIG, config)

    provenance = load(PROVENANCE)
    provenance_xray = provenance.setdefault("xray", {})
    provenance_xray.update({
        "hostContractDigest": digest,
        "hostContractSchema": schema,
        "hostContractSemanticVersion": semantic,
        "reviewedAt": reviewed_at,
        "reviewedCommit": args.xray_sha,
        "reviewedInstallScriptBlob": reviewed_blob,
        "reviewedInstallScriptPath": "install.sh",
        "releaseRule": "The reviewed host-owned install.sh surface is identified by the independently verified Host Contract digest; full commit and blob values remain audit metadata only.",
    })
    write(PROVENANCE, provenance)

    subprocess.run((sys.executable, "scripts/sync_xray_payload.py"), cwd=ROOT, check=True)
    subprocess.run((sys.executable, "scripts/build_canonical_manifest.py"), cwd=ROOT, check=True)
    package_sums()
    print(f"UPDATED host contract {before or '<missing>'} -> {digest}")
    if output:
        output.parent.mkdir(parents=True, exist_ok=True)
        with output.open("a") as handle:
            handle.write("changed=true\n")
            handle.write(f"old_host_contract_digest={before or 'missing'}\n")
            handle.write(f"host_contract_digest={digest}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
