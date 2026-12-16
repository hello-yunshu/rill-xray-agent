#!/usr/bin/env python3
"""Verify the declared host-owned Xray install surface at its reviewed commit."""

from __future__ import annotations

import hashlib
import json
import urllib.error
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PROVENANCE = ROOT / "PROVENANCE" / "upstream.json"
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


def host_surface(blob: bytes, name: str) -> bytes:
    begin, end = REGIONS[name]
    blob = blob.replace(b"\r\n", b"\n")
    start = blob.find(begin)
    end_marker = end + b"\n"
    end_at = blob.find(end_marker, start)
    if start < 0 or end_at < 0:
        raise SystemExit(f"Xray Host Contract markers are missing: {name}")
    return blob[start : end_at + len(end_marker)]


def canonical_contract_payload(contract: dict) -> bytes:
    return json.dumps(
        {key: value for key, value in contract.items() if key != "digest"},
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")


def main() -> int:
    data = json.loads(PROVENANCE.read_text())
    anchor = data["xray"]
    commit = anchor["reviewedCommit"]
    path = anchor["reviewedInstallScriptPath"]
    expected = anchor["reviewedInstallScriptBlob"]
    host_digest = anchor["hostContractDigest"]
    if len(commit) != 40 or len(expected) != 40 or len(host_digest) != 64 or not path:
        raise SystemExit("invalid Xray host-surface provenance anchor")
    url = f"https://raw.githubusercontent.com/{anchor['repository']}/{commit}/{path}"
    request = urllib.request.Request(url, headers={"User-Agent": "rill-xray-agent-provenance/1"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            blob = response.read()
            # reviewedInstallScriptBlob is a Git blob object ID, not a raw
            # SHA-1 of the HTTP response bytes.
            actual = hashlib.sha1(
                f"blob {len(blob)}\0".encode() + blob
            ).hexdigest()
    except (urllib.error.URLError, TimeoutError) as exc:
        raise SystemExit(f"unable to verify Xray host-surface blob: {exc}") from exc
    if actual != expected:
        raise SystemExit(
            f"Xray host-surface blob drift: {path}@{commit} has {actual}, expected {expected}"
        )
    contract_url = f"https://raw.githubusercontent.com/{anchor['repository']}/{commit}/repository_files/rill_integration/HOST_CONTRACT.json"
    request = urllib.request.Request(contract_url, headers={"User-Agent": "rill-xray-agent-provenance/1"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            contract = json.loads(response.read())
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        raise SystemExit(f"unable to verify Xray Host Contract: {exc}") from exc
    schema = contract.get("schemaVersion")
    semantic = contract.get("semanticVersion")
    if (schema, semantic) not in {(1, 1), (2, 2)}:
        raise SystemExit(f"unsupported Xray Host Contract: schema={schema} semantic={semantic}")
    surfaces = contract.get("hostOwnedFiles")
    expected_names = (
        {"install.sh#RILL_XRAY_AGENT_INTEGRATION"}
        if schema == 1
        else set(REGIONS)
    )
    if not isinstance(surfaces, dict) or set(surfaces) != expected_names:
        raise SystemExit(f"Xray Host Contract surfaces mismatch for schema {schema}")
    surfaces_ok = all(
        surfaces[name] == hashlib.sha256(host_surface(blob, name)).hexdigest()
        for name in sorted(expected_names)
    )
    actual_contract_digest = hashlib.sha256(canonical_contract_payload(contract)).hexdigest()
    if not surfaces_ok or actual_contract_digest != host_digest or contract.get("digest") != host_digest:
        raise SystemExit("Xray Host Contract does not match the reviewed install.sh source")
    if anchor.get("hostContractSchema") not in (None, schema):
        raise SystemExit("Xray Host Contract schema drifted from the provenance anchor")
    print(json.dumps({"repository": anchor["repository"], "commit": commit,
                      "path": path, "blob": actual, "hostContractDigest": host_digest}, sort_keys=True))
    print("PASS: reviewed Xray host-owned install surface is byte-anchored")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
