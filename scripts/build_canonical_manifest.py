#!/usr/bin/env python3
"""Build or verify the canonical cross-repo sync manifest.

Single source of truth is this Rill repository. The manifest pins every
payload file Xray consumes (payload mirrors, repository_files scripts,
systemd units, native Zig payloads, bundle copies) plus the reproducible
bundle digest, so a consumer (Xray CI) can byte-verify its installed tree
against a pinned Rill commit. ``canonicalDigest`` is the runtime identity used
by cross-repository automation; audit-only provenance is deliberately excluded.

The distribution bundle is self-sufficient: it carries ``assets/zig/<triple>``
for the three supported targets (exact whitelist: ``manifest.json``,
``SHA256SUMS`` and the production entrypoints). Without it the installer's
default Zig implementation could never be installed from a real download, so
the bundle contents are verified member-by-member here.

Run: python3 scripts/build_canonical_manifest.py          # (re)write manifest
     python3 scripts/build_canonical_manifest.py --check  # verify tree matches
"""
import argparse
import gzip
import hashlib
import importlib.util
import io
import json
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INTEGRATION = ROOT / "integrations" / "xray_bash_onekey"
REPO_FILES = INTEGRATION / "repository_files"
ASSETS_DIR = INTEGRATION / "assets"
BUNDLE_NAME = "rill-xray-agent-xray-bundle.tar.gz"
MANIFEST = INTEGRATION / "CANONICAL_MANIFEST.json"
BUNDLE_EXCLUDE = {"rill_xray_agent_bootstrap.sh"}
BUNDLE_TOPS = ("rill_payload", "scripts", "systemd")
CANONICAL_METADATA_PREFIXES = (
    "source/PROVENANCE/",
    "repository_files/rill_payload/PROVENANCE/",
)
CANONICAL_DERIVED_PATHS = frozenset({
    # The deterministic bundle contains the payload provenance for install
    # auditability.  Its hash is therefore derived from both runtime files and
    # excluded metadata, so it must not feed back into runtime identity.
    "repository_files/assets/rill-xray-agent-xray-bundle.tar.gz",
})

# Native payload contract (shared with the shipped validator).
NATIVE_TRIPLES = ("x86_64-linux-musl", "aarch64-linux-musl", "arm-linux-musleabihf")
NATIVE_ENTRYPOINTS = (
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
NATIVE_META = ("manifest.json", "SHA256SUMS")
NATIVE_BUNDLE_PREFIX = "assets/zig"
NATIVE_VALIDATOR = REPO_FILES / "scripts" / "native_payload_check.py"


def native_members(triple: str) -> list[tuple[str, int]]:
    """Exact whitelist of files shipped for one architecture."""
    members = [(name, 0o644) for name in NATIVE_META]
    members += [(f"bin/{name}", 0o755) for name in NATIVE_ENTRYPOINTS]
    return members


def native_root(triple: str) -> Path:
    return ASSETS_DIR / "zig" / triple


# Top-level source dirs that must be byte-identical to their payload mirrors.
# FZ-06: bin/ is no longer mirrored into the payload. Production entrypoints are
# the prebuilt static ELFs under assets/zig/<triple>/bin; the source-tree bin/
# wrappers only exec a local zig/zig-out build and are pinned as source instead.
MIRROR_PAIRS = [
    (ROOT / "config", REPO_FILES / "rill_payload/config"),
    (ROOT / "systemd", REPO_FILES / "rill_payload/systemd"),
]

# Top-level files pinned as-is (schema/version metadata, no payload mirror).
PINNED_SOURCES = [
    ROOT / "bin",
    ROOT / "schemas",
    ROOT / "PROVENANCE",
    ROOT / "VERSION",
]


def sha_bytes(blob: bytes) -> str:
    return hashlib.sha256(canonical_content(blob)).hexdigest()


def canonical_content(blob: bytes) -> bytes:
    """Make text payload bytes stable across CRLF and LF checkouts."""
    if b"\0" not in blob:
        return blob.replace(b"\r\n", b"\n")
    return blob


def subprocess_check(argv: list[str]) -> str:
    return subprocess.run(argv, cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def build_bundle() -> bytes:
    git_modes = {}
    prefix = REPO_FILES.relative_to(ROOT).as_posix() + "/"
    listing = subprocess_check([
        "git", "ls-files", "--stage", "--", *(prefix + top for top in BUNDLE_TOPS)
    ])
    for line in listing.splitlines():
        metadata, rel = line.split("\t", 1)
        mode, _blob, _stage = metadata.split()
        git_modes[rel.removeprefix(prefix)] = int(mode, 8) & 0o7777
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for top in BUNDLE_TOPS:
            base = REPO_FILES / top
            files = sorted(
                p for p in base.rglob("*")
                if p.is_file()
                and p.name not in BUNDLE_EXCLUDE
                and ".git" not in p.relative_to(base).parts
                and "__pycache__" not in p.relative_to(base).parts
            )
            for p in files:
                rel = p.relative_to(base).as_posix()
                _add_member(tar, f"{top}/{rel}", p.read_bytes(),
                            git_modes.get(f"{top}/{rel}", p.stat().st_mode & 0o7777))
        # Native payloads: explicit per-architecture whitelist, never a whole
        # assets tree (no bundle copy, no research binaries, no caches).
        for triple in NATIVE_TRIPLES:
            base = native_root(triple)
            for rel, mode in native_members(triple):
                path = base / rel
                if not path.is_file():
                    raise SystemExit(f"native payload missing: {path}")
                _add_member(tar, f"{NATIVE_BUNDLE_PREFIX}/{triple}/{rel}", path.read_bytes(), mode)
    out = io.BytesIO()
    with gzip.GzipFile(fileobj=out, mode="wb", compresslevel=9, mtime=0) as gz:
        gz.write(raw.getvalue())
    return out.getvalue()


def _add_member(tar: tarfile.TarFile, name: str, data: bytes, mode: int) -> None:
    data = canonical_content(data)
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mtime = 0
    info.mode = mode
    info.uid = info.gid = 0
    tar.addfile(info, io.BytesIO(data))


def expected_bundle_members() -> set[str]:
    raws = subprocess_check([
        "git", "ls-files", "--", *(REPO_FILES.relative_to(ROOT).as_posix() + "/" + top for top in BUNDLE_TOPS)
    ]).splitlines()
    prefix = REPO_FILES.relative_to(ROOT).as_posix() + "/"
    names = {
        rel.removeprefix(prefix) for rel in raws
        if Path(rel).name not in BUNDLE_EXCLUDE
        # Retired Python implementation/launchers were deleted from the
        # payload; their git index entries remain until the candidate commit
        # but must not be expected as bundle members.
        and not rel.removeprefix(prefix).startswith(
            ("rill_payload/bin/", "rill_payload/python/"))
        and rel.removeprefix(prefix) != "scripts/rill_xray_agent_observe.py"
    }
    for triple in NATIVE_TRIPLES:
        names |= {f"{NATIVE_BUNDLE_PREFIX}/{triple}/{rel}" for rel, _mode in native_members(triple)}
    return names


def load_validator():
    spec = importlib.util.spec_from_file_location("native_payload_check", NATIVE_VALIDATOR)
    if spec is None or spec.loader is None:
        raise SystemExit(f"cannot load {NATIVE_VALIDATOR}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def hash_tree(root: Path, key_prefix: str, out: dict[str, str]) -> None:
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        if "__pycache__" in p.parts or p.name.endswith(".pyc"):
            continue
        out[f"{key_prefix}{p.relative_to(root).as_posix()}"] = sha_bytes(p.read_bytes())


def canonical_digest(files: dict[str, str]) -> str:
    """Hash runtime identity while excluding audit/provenance metadata."""
    identity = {
        key: value
        for key, value in files.items()
        if not any(key.startswith(prefix) for prefix in CANONICAL_METADATA_PREFIXES)
        and key not in CANONICAL_DERIVED_PATHS
    }
    encoded = json.dumps(
        {"schemaVersion": 1, "files": dict(sorted(identity.items()))},
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return sha_bytes(encoded)


def source_digest() -> str:
    sys_path = str(ROOT / "scripts")
    import sys
    if sys_path not in sys.path:
        sys.path.insert(0, sys_path)
    from zig_source_digest import digest
    return digest()


def native_payloads() -> dict:
    validator = load_validator()
    payloads = {}
    for triple in NATIVE_TRIPLES:
        root = native_root(triple)
        # Same strict validator the installer runs: schema, allowlist,
        # uniqueness, sizes, digests, ELF class/endianness/machine, ARM
        # hard-float, static linkage.
        validator.stage(str(root), triple, None, "", "")
        manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
        payloads[triple] = {
            "sourceSha256": manifest["sourceSha256"],
            "buildCommit": manifest["buildCommit"],
            "files": {entry["name"]: entry["sha256"] for entry in manifest["files"]},
        }
    return payloads


def compute_manifest() -> dict:
    files: dict[str, str] = {}
    # Mirror sources first (authoritative originals).
    for src, dst in MIRROR_PAIRS:
        if not src.is_dir():
            raise SystemExit(f"missing source dir {src}")
        if not dst.is_dir():
            raise SystemExit(f"missing mirror dir {dst}")
        src_map: dict[str, str] = {}
        hash_tree(src, "", src_map)
        dst_map: dict[str, str] = {}
        hash_tree(dst, "", dst_map)
        if src_map != dst_map:
            drift = {k for k in set(src_map) | set(dst_map) if src_map.get(k) != dst_map.get(k)}
            raise SystemExit(f"mirror drift {src} vs {dst}: {sorted(drift)[:10]}")
        for k, v in src_map.items():
            files[f"source/{src.relative_to(ROOT).as_posix()}/{k}"] = v
    for pinned in PINNED_SOURCES:
        if pinned.is_dir():
            hash_tree(pinned, f"source/{pinned.relative_to(ROOT).as_posix()}/", files)
        else:
            files[f"source/{pinned.relative_to(ROOT).as_posix()}"] = sha_bytes(pinned.read_bytes())
    # repository_files payload/scripts/systemd/assets (+.github for the mirror).
    # .github is deliberately EXCLUDED from the canonical byte scope: it holds
    # the Xray-consumer workflow whose RILL_CANONICAL_COMMIT pin would make the
    # manifest self-referential (pinning the commit that contains the pin).
    # Xray host-owned CI orchestration is verified by the consuming workflow
    # against the manifest, never mirrored back as canonical payload.
    for top in ("rill_payload", "scripts", "systemd", "assets"):
        base = REPO_FILES / top
        if not base.exists():
            continue
        hash_tree(base, f"repository_files/{top}/", files)
    # Native payload identity: the exact files the bundle carries, plus the
    # source closure digest that produced them.
    for triple in NATIVE_TRIPLES:
        base = native_root(triple)
        for rel, _mode in native_members(triple):
            files[f"native/zig/{triple}/{rel}"] = sha_bytes((base / rel).read_bytes())
    bundle = build_bundle()
    return {
        "schemaVersion": 1,
        # No sourceCommit here: provenance is anchored externally by the Xray
        # consumer workflow's RILL_CANONICAL_COMMIT pin (the commit that owns
        # this manifest). Embedding it would be stale or self-referential.
        "bundleSha256": sha_bytes(bundle),
        "canonicalDigest": canonical_digest(files),
        "nativePayloads": native_payloads(),
        "files": dict(sorted(files.items())),
    }


def manifest_entry_path(rel: str) -> Path:
    if rel.startswith("source/"):
        return ROOT / rel[len("source/"):]
    if rel.startswith("repository_files/"):
        return REPO_FILES / rel[len("repository_files/"):]
    if rel.startswith("native/"):
        return INTEGRATION / rel
    raise SystemExit(f"unexpected manifest key {rel}")


def check_bootstrap_contract() -> None:
    bootstrap = REPO_FILES / "scripts/rill_xray_agent_bootstrap.sh"
    text = bootstrap.read_text()
    if "RILL_XRAY_AGENT_BUNDLE_FILE" not in text or "RILL_XRAY_AGENT_BUNDLE_URL" not in text:
        raise SystemExit("bootstrap must require an explicit bundle file or URL")
    if "rill-xray-agent/main" in text:
        raise SystemExit("bootstrap must not discover mutable rill-xray-agent/main")


def check_bundle_copies(bundle_sha: str) -> None:
    copies = [
        ASSETS_DIR / BUNDLE_NAME,
        REPO_FILES / "assets" / BUNDLE_NAME,
    ]
    blobs = []
    for path in copies:
        if not path.is_file():
            raise SystemExit(f"bundle missing: {path}")
        blobs.append(path.read_bytes())
    if blobs[0] != blobs[1]:
        raise SystemExit("two bundle copies differ (assets/ vs repository_files/assets/)")
    if sha_bytes(blobs[0]) != bundle_sha:
        raise SystemExit("bundle sha != canonical manifest bundleSha256")
    _check_bundle_members(ASSETS_DIR / BUNDLE_NAME)


def _check_bundle_members(bundle: Path) -> None:
    """Every shipped member must be an expected regular file, nothing else."""
    wanted = expected_bundle_members()
    with tarfile.open(bundle, mode="r:gz") as tar:
        seen: set[str] = set()
        for member in tar.getmembers():
            if not member.isfile():
                raise SystemExit(f"bundle contains a non-regular member: {member.name}")
            if member.name.startswith("/") or ".." in Path(member.name).parts:
                raise SystemExit(f"bundle member escapes the extraction root: {member.name}")
            if member.name in seen:
                raise SystemExit(f"bundle contains a duplicate member: {member.name}")
            seen.add(member.name)
    if seen != wanted:
        missing = sorted(wanted - seen)
        extra = sorted(seen - wanted)
        raise SystemExit(f"bundle member drift: missing={missing[:5]} extra={extra[:5]}")


def verify() -> int:
    if not MANIFEST.is_file():
        raise SystemExit(f"missing {MANIFEST}")
    committed = json.loads(MANIFEST.read_text())
    current = compute_manifest()
    drift = {k for k in set(committed["files"]) | set(current["files"])
             if committed["files"].get(k) != current["files"].get(k)}
    if drift:
        raise SystemExit(f"payload drift vs canonical manifest: {sorted(drift)[:10]}")
    if committed["bundleSha256"] != current["bundleSha256"]:
        raise SystemExit("bundle drift vs canonical manifest")
    if committed.get("canonicalDigest") != current["canonicalDigest"]:
        raise SystemExit("canonical digest drift vs canonical manifest")
    expected_source = source_digest()
    for triple, payload in current["nativePayloads"].items():
        if payload["sourceSha256"] != expected_source:
            raise SystemExit(
                f"{triple}: payload sourceSha256 does not match the committed Zig source tree "
                "(rebuild the payload with scripts/build_zig_targets.sh)"
            )
        if committed.get("nativePayloads", {}).get(triple) != payload:
            raise SystemExit(f"{triple}: native payload identity drift vs canonical manifest")
    check_bundle_copies(committed["bundleSha256"])
    check_bootstrap_contract()
    print(f"canonical payload sync passed: {len(committed['files'])} files, "
          f"bundle {committed['bundleSha256'][:12]}, "
          f"native payloads {len(current['nativePayloads'])} targets")
    return 0


def build() -> None:
    manifest = compute_manifest()
    MANIFEST.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print(f"wrote {MANIFEST} (files={len(manifest['files'])}, "
          f"bundle={manifest['bundleSha256'][:12]})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.check:
        raise SystemExit(verify())
    build()
