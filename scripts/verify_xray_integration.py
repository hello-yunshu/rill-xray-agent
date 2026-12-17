#!/usr/bin/env python3
from pathlib import Path
import hashlib
import json
import re
import subprocess
import tarfile

root = Path(__file__).resolve().parents[1]
integration = root / "integrations/xray_bash_onekey"
repository_files = integration / "repository_files"
anchor = json.loads((integration / "UPSTREAM_ANCHOR.json").read_text())
assert len(anchor["reviewedCommit"]) == 40
assert re.fullmatch(r"[0-9a-f]{64}", anchor["hostContractDigest"])
# The anchor may describe Host Contract v1 (integration surface only) or v2
# (integration + release surface).  The semantic version must agree with it.
assert anchor["hostContractSchema"] in (1, 2), anchor
assert anchor.get("hostContractSemanticVersion", anchor["hostContractSchema"]) == anchor["hostContractSchema"]
provenance = json.loads((root / "PROVENANCE/upstream.json").read_text())
assert provenance["xray"]["hostContractDigest"] == anchor["hostContractDigest"]
assert provenance["xray"].get("hostContractSchema", 1) == anchor["hostContractSchema"]
required = [
    "repository_files/scripts/rill_xray_agent_manager.sh",
    "repository_files/scripts/rill_xray_agent_install.sh",
    "repository_files/scripts/rill_xray_agent_verify.sh",
    "repository_files/scripts/rill_xray_agent_uninstall.sh",
    "repository_files/systemd/rill-xray-agent-xray-observe.service",
    "repository_files/systemd/rill-xray-agent-runtime.service",
    "assets/rill-xray-agent-xray-bundle.tar.gz",
    "tools/apply_to_repo.py",
    "tools/verify_repo.py",
]
for rel in required:
    assert (integration / rel).is_file(), rel
for path in (repository_files / "scripts").glob("*.sh"):
    assert subprocess.run(["bash", "-n", str(path)]).returncode == 0, path

bundle_path = integration / "assets/rill-xray-agent-xray-bundle.tar.gz"
with tarfile.open(bundle_path, "r:gz") as archive:
    for member in archive.getmembers():
        assert not member.issym() and not member.islnk()
        assert not member.name.startswith("/")
        assert ".." not in Path(member.name).parts

# R3: the Python reference implementation is retired. The source tree must not
# grow it back, and the canonical payload must never carry it.
assert not (root / "python" / "rill_xray_agent").exists(), \
    "retired Python business implementation reappeared in the source tree"
assert not (root / "python" / "rollback_bin").exists(), \
    "retired Python rollback launchers reappeared in the source tree"
payload_py = repository_files / "rill_payload/python/rill_xray_agent"
assert not payload_py.exists(), "retired Python implementation leaked into canonical payload"
assert not (repository_files / "scripts/rill_xray_agent_observe.py").exists()
payload_bin = repository_files / "rill_payload/bin"
assert not payload_bin.exists() or not any(payload_bin.iterdir()), \
    "rill_payload/bin must be empty: native entrypoints ship per-architecture under assets/zig"
source_bin = root / "bin"
for launcher in source_bin.glob("rill-xray-agent*"):
    text = launcher.read_text(errors="replace")
    assert not re.search(r"python3|sys\.path|from rill_xray_agent", text), \
        f"Python launcher leaked back: {launcher}"
    assert "zig-out" in text or "RILL_XRAY_AGENT_NATIVE_" in text, \
        f"source entrypoint does not forward to a native binary: {launcher}"

config_src = root / "config/default.json"
config_dst = repository_files / "rill_payload/config/default.json"
assert config_dst.is_file(), "payload config missing"
assert config_dst.read_bytes() == config_src.read_bytes(), "payload config drift: default.json"
config = json.loads(config_src.read_text())
integration_config = config["xrayIntegration"]
assert "reviewedCommit" not in integration_config
assert integration_config["hostContractSchema"] == anchor["hostContractSchema"]
assert integration_config["hostContractDigest"] == anchor["hostContractDigest"]

bootstrap = (repository_files / "scripts/rill_xray_agent_bootstrap.sh").read_text()
assert "RILL_XRAY_AGENT_BUNDLE_FILE" in bootstrap
assert "RILL_XRAY_AGENT_BUNDLE_URL" in bootstrap
assert "rill-xray-agent/main" not in bootstrap, "bootstrap must not discover mutable main"

# R3: VERSION is the single version source (the retired Python package used to
# carry a duplicate __version__); the payload candidate must match it.
version = (root / "VERSION").read_text().strip()
assert re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), f"invalid VERSION: {version}"
candidate = json.loads((repository_files / "rill_payload/config/default.json").read_text())["candidate"]
assert candidate == version, f"payload candidate {candidate} != VERSION {version}"

with tarfile.open(bundle_path, "r:gz") as archive:
    names = {member.name for member in archive.getmembers()}
tops = {n.split("/", 1)[0] for n in names}
assert tops == {"rill_payload", "scripts", "systemd", "assets"}, tops
for top in ("rill_payload", "scripts", "systemd"):
    base = repository_files / top
    expected = {f"{top}/{p.relative_to(base).as_posix()}" for p in base.rglob("*") if p.is_file()
                and p.name != "rill_xray_agent_bootstrap.sh"
                and "__pycache__" not in p.relative_to(base).parts
                and not p.name.endswith(".pyc")}
    missing = expected - names
    assert not missing, f"bundle missing {sorted(missing)[:5]}"

# The distribution is self-sufficient: every production entrypoint is a
# prebuilt static native binary in the exact per-architecture allowlist.
native_entries = canonical_native_entries = (
    "rill-xray-agent",
    "rill-xray-agent-agent",
    "rill-xray-agent-apply",
    "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-install",
    "rill-xray-agent-manage",
    "rill-xray-agent-observer",
    "rill-xray-agent-rillml",
    "rill-xray-agent-root-policy",
    "rill-xray-agent-runtime",
)
native_names = {n for n in names if n.startswith("assets/")}
expected_native = set()
for triple in ("x86_64-linux-musl", "aarch64-linux-musl", "arm-linux-musleabihf"):
    expected_native.add(f"assets/zig/{triple}/manifest.json")
    expected_native.add(f"assets/zig/{triple}/SHA256SUMS")
    expected_native |= {f"assets/zig/{triple}/bin/{name}" for name in native_entries}
assert native_names == expected_native, sorted(native_names ^ expected_native)[:10]
assert not any(name.endswith("-auditbench") for name in names)
assert not any(name.startswith("rill_payload/python/") for name in names)
assert not any(name.endswith("rill_xray_agent_observe.py") for name in names)
assert not any(".zig-cache" in name or "zig-out" in name for name in names)

print(f"xray integration passed ({len(required)} required paths; "
      "source/payload/bundle/native/version drift-free)")
