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
assert anchor["hostContractSchema"] == 1
required = [
    "repository_files/scripts/rill_xray_agent_manager.sh",
    "repository_files/scripts/rill_xray_agent_install.sh",
    "repository_files/scripts/rill_xray_agent_verify.sh",
    "repository_files/scripts/rill_xray_agent_uninstall.sh",
    "repository_files/scripts/rill_xray_agent_observe.py",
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

source_py = root / "python/rill_xray_agent"
payload_py = repository_files / "rill_payload/python/rill_xray_agent"
source_files = {p.name: p.read_bytes() for p in source_py.glob("*.py") if p.name.endswith(".py")}
for name, blob in source_files.items():
    payload_file = payload_py / name
    assert payload_file.is_file(), f"payload missing {name}"
    assert payload_file.read_bytes() == blob, f"payload drift: {name}"
for p in payload_py.glob("*.py"):
    assert p.name in source_files, f"stale payload file {p.name}"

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

init_blob = (source_py / "__init__.py").read_text()
m_version = re.search(r'__version__\s*=\s*["\']([^"\']+)["\']', init_blob)
assert m_version, "no package __version__"
version = (root / "VERSION").read_text().strip()
assert version == m_version.group(1), f"VERSION {version} != __version__"
candidate = json.loads((repository_files / "rill_payload/config/default.json").read_text())["candidate"]
assert candidate == m_version.group(1), f"payload candidate {candidate} != {m_version.group(1)}"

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

# The distribution must be self-sufficient: the default Zig implementation is
# installed from the bundle's whitelisted per-architecture payload, never from
# an external mount. Research binaries (native apply) must not ship.
native_entries = (
    "rill-xray-agent-agent",
    "rill-xray-agent-auto-evaluate",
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
assert not any("assets/zig/" in name and "/bin/rill-xray-agent-apply" in name for name in names)
assert not any(".zig-cache" in name or "zig-out" in name for name in names)

print(f"xray integration passed ({len(required)} required paths; "
      "source/payload/bundle/native/version drift-free)")
