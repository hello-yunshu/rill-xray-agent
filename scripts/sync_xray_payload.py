#!/usr/bin/env python3
"""Sync Rill source (config + Python payload) into the Xray integration
payload, rebuild the bundle, and pin the bootstrap SHA. Reproducible output:
fixed mtime, sorted entries. config/default.json mirrors byte-identically
into rill_payload/config/default.json; stale payload config entries fail.
Integration systemd units are intentionally NOT mirrored from standalone."""
import hashlib
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

ROOT = Path(__file__).resolve().parents[1]
SOURCE_CONFIG = ROOT / 'config' / 'default.json'
SOURCE_PROVENANCE = ROOT / 'PROVENANCE' / 'upstream.json'
SOURCE_PY = ROOT / 'python' / 'rill_xray_agent'
REPO_FILES = ROOT / 'integrations' / 'xray_bash_onekey' / 'repository_files'
PAYLOAD_CONFIG_DIR = REPO_FILES / 'rill_payload' / 'config'
PAYLOAD_CONFIG = PAYLOAD_CONFIG_DIR / 'default.json'
PAYLOAD_PROVENANCE_DIR = REPO_FILES / 'rill_payload' / 'PROVENANCE'
PAYLOAD_PROVENANCE = PAYLOAD_PROVENANCE_DIR / 'upstream.json'
PAYLOAD_PY = REPO_FILES / 'rill_payload' / 'python' / 'rill_xray_agent'
ASSETS = ROOT / 'integrations' / 'xray_bash_onekey' / 'assets'
BOOTSTRAP = REPO_FILES / 'scripts' / 'rill_xray_agent_bootstrap.sh'
BUNDLE_NAME = 'rill-xray-agent-xray-bundle.tar.gz'


def canonical_bytes(data: bytes) -> bytes:
    """Use stable bytes for text across Windows and Linux checkouts."""
    if b'\0' not in data:
        return data.replace(b'\r\n', b'\n')
    return data


def sync_config() -> list[str]:
    """Mirror the root config/default.json into the canonical Xray payload.

    Byte-identical, deterministic, change-reported. The payload mirror must
    never silently diverge: any file left over from an earlier source state
    is a fail (not silently preserved).
    """
    if not SOURCE_CONFIG.is_file():
        raise SystemExit(f'missing source config: {SOURCE_CONFIG}')
    changed = []
    if (not PAYLOAD_CONFIG.exists()
            or canonical_bytes(PAYLOAD_CONFIG.read_bytes()) != canonical_bytes(SOURCE_CONFIG.read_bytes())):
        PAYLOAD_CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SOURCE_CONFIG, PAYLOAD_CONFIG)
        changed.append('config: default.json')
    stale = [p.name for p in sorted(PAYLOAD_CONFIG_DIR.glob('*.json'))
             if p.name != 'default.json' and not (ROOT / 'config' / p.name).exists()]
    if stale:
        raise SystemExit(f'stale payload config entries (failing closed): {", ".join(stale)}')
    return changed


def sync_provenance() -> list[str]:
    """Ship the audited release identity with the installed payload."""
    if not SOURCE_PROVENANCE.is_file():
        raise SystemExit(f'missing source provenance: {SOURCE_PROVENANCE}')
    if (not PAYLOAD_PROVENANCE.exists()
            or canonical_bytes(PAYLOAD_PROVENANCE.read_bytes()) != canonical_bytes(SOURCE_PROVENANCE.read_bytes())):
        PAYLOAD_PROVENANCE_DIR.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SOURCE_PROVENANCE, PAYLOAD_PROVENANCE)
        return ['provenance: upstream.json']
    return []


def sync_payload() -> list[str]:
    """Remove retired Python/launcher payload files from the canonical payload.

    Python reference/tests may remain in the source checkout, but are not a
    second production release target. The explicit removal contract lets a
    downstream synchronizer delete only these owned payload subtrees. The
    empty rill_payload/bin directory is kept for installer staging semantics;
    actual entrypoints ship as verified static ELFs under assets/zig.
    """
    changed = []
    if PAYLOAD_PY.exists():
        shutil.rmtree(PAYLOAD_PY)
        changed.append('payload-remove-tree: python/rill_xray_agent')
    rollback = REPO_FILES / 'rill_payload' / 'python' / 'rollback_bin'
    if rollback.exists():
        shutil.rmtree(rollback)
        changed.append('payload-remove-tree: python/rollback_bin')
    python_root = REPO_FILES / 'rill_payload' / 'python'
    if python_root.exists():
        shutil.rmtree(python_root)
        changed.append('payload-remove-tree: python')
    payload_bin = REPO_FILES / 'rill_payload' / 'bin'
    if payload_bin.exists():
        for entry in payload_bin.iterdir():
            if entry.is_file() or entry.is_symlink():
                entry.unlink()
                changed.append(f'payload-remove-file: bin/{entry.name}')
            elif entry.is_dir():
                shutil.rmtree(entry)
                changed.append(f'payload-remove-tree: bin/{entry.name}')
    return changed


def build_bundle() -> bytes:
    """Build THE canonical bundle (single implementation).

    The bundle layout is shared with the manifest builder so the distributed
    artifact and the pinned manifest can never drift: payload mirrors, scripts,
    systemd units and the whitelisted ``assets/zig/<triple>`` native payloads.
    """
    import build_canonical_manifest
    return build_canonical_manifest.build_bundle()


def write_bundle() -> str:
    """Build the payload once; the caller supplies the expected digest."""
    blob = build_bundle()
    digest = hashlib.sha256(blob).hexdigest()
    for path in (ASSETS / BUNDLE_NAME, REPO_FILES / 'assets' / BUNDLE_NAME):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(blob)
    return digest


def main() -> None:
    changed = sync_config()
    changed += sync_provenance()
    changed += sync_payload()
    digest = write_bundle()
    print('synced payload:')
    for c in changed:
        print('  ', c)
    print(f'bundle: {ASSETS / BUNDLE_NAME} -> {digest}')


if __name__ == '__main__':
    main()
