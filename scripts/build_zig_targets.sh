#!/usr/bin/env bash
# Cross-compile the five native Zig entrypoints for the OpenWrt musl targets.
#
# Produces, per target:
#   dist/zig/<target>/bin/rill-xray-agent-{runtime,agent,auto-evaluate,root-policy}
#   dist/zig/<target>/SHA256SUMS          (sha256sum format, sorted)
#   dist/zig/<target>/manifest.json       (target, cpu, files, sizes, digests,
#                                          buildCommit, sourceSha256)
#
# The benchmark-only auditbench binary and the research ``apply`` entrypoint are
# removed from the distribution tree: production Apply is the complete Python
# executor, so the native apply binary must never ship as a production entry.
# Only the shipped entrypoints are covered by SHA256SUMS/manifest.json, and the
# finished manifest is self-checked with the same strict validator the
# installer uses (scripts/native_payload_check.py).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Pinned toolchain: the native tree targets the latest Zig stable release.
# Override with ZIG=/path/to/zig, e.g. for a locally unpacked 0.17.1 tarball.
ZIG_VERSION_EXPECTED="0.17.1"
ZIG="${ZIG:-$(command -v zig || true)}"
if [[ -z "$ZIG" ]]; then
  echo "error: zig not found (set ZIG=/path/to/zig-$ZIG_VERSION_EXPECTED/zig)" >&2
  exit 1
fi
ZIG_VERSION="$("$ZIG" version)"
if [[ "$ZIG_VERSION" != "$ZIG_VERSION_EXPECTED" ]]; then
  echo "error: zig $ZIG_VERSION found, $ZIG_VERSION_EXPECTED required" >&2
  exit 1
fi
OUT="${OUT_DIR:-$ROOT/integrations/xray_bash_onekey/assets/zig}"
# Commit the payload was built from. CI sets this to the workflow's SHA so the
# installer can prove the distribution it installs was built from this commit;
# a local rebuild leaves it empty (a commit cannot contain its own hash).
BUILD_COMMIT="${BUILD_COMMIT:-}"
# Trusted source identity: a deterministic digest over the tracked Zig build
# inputs. It lets the installer/manifest checker tie payload bytes to the
# committed source tree without embedding a commit hash into itself.
SOURCE_SHA256="$(python3 "$ROOT/scripts/zig_source_digest.py")"

# target | cpu ("" = Zig default/baseline)
TARGETS=(
  "x86_64-linux-musl|"
  "aarch64-linux-musl|"
  "arm-linux-musleabihf|cortex_a7"
)

rm -rf "$OUT"
mkdir -p "$OUT"

for entry in "${TARGETS[@]}"; do
  target="${entry%%|*}"
  cpu="${entry#*|}"
  dest="$OUT/$target"
  echo "+ $ZIG build -Dtarget=$target ${cpu:+-Dcpu=$cpu}"
  args=(-Dtarget="$target")
  if [[ -n "$cpu" ]]; then
    args+=(-Dcpu="$cpu")
  fi
  ( cd "$ROOT/zig" && "$ZIG" build "${args[@]}" --release=safe --prefix "$dest" -Daudit-legacy-scan=false )
  rm -f "$dest/bin/rill-xray-agent-auditbench" "$dest/bin/rill-xray-agent-apply"

  (
    cd "$dest/bin"
    sha256sum rill-xray-agent-agent rill-xray-agent-auto-evaluate \
      rill-xray-agent-root-policy rill-xray-agent-runtime | sort -k2 > ../SHA256SUMS
  )

  ZIG_VERSION="$ZIG_VERSION" TARGET="$target" CPU="$cpu" DEST="$dest" BUILD_COMMIT="$BUILD_COMMIT" \
    SOURCE_SHA256="$SOURCE_SHA256" \
    python3 - <<'PY'
import hashlib, json, os
from pathlib import Path
dest = Path(os.environ['DEST'])
files = []
for path in sorted((dest / 'bin').iterdir()):
    if not path.is_file():
        continue
    raw = path.read_bytes()
    files.append({'name': path.name, 'bytes': len(raw),
                  'sha256': hashlib.sha256(raw).hexdigest()})
manifest = {
    'schemaVersion': 1,
    'target': os.environ['TARGET'],
    'cpu': os.environ['CPU'] or 'baseline',
    'zigVersion': os.environ['ZIG_VERSION'],
    'optimize': 'ReleaseSafe',
    'linkage': 'static',
    'buildCommit': os.environ.get('BUILD_COMMIT') or '',
    'sourceSha256': os.environ['SOURCE_SHA256'],
    'files': files,
}
(dest / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(f"  {os.environ['TARGET']}: {len(files)} binaries")
PY
  python3 "$ROOT/integrations/xray_bash_onekey/repository_files/scripts/native_payload_check.py" \
    --root "$dest" --triple "$target" --check
done

echo "wrote $OUT"
