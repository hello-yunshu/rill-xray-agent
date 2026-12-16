#!/usr/bin/env bash
# Cross-compile the complete native production entrypoint allowlist for the
# supported musl targets. The benchmark-only auditbench is removed. Only shipped
# entrypoints enter SHA256SUMS/manifest.json; the finished payload is checked by
# the same native verifier used by installation.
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
  rm -f "$dest/bin/rill-xray-agent-auditbench"
  ENTRIES=(
    rill-xray-agent
    rill-xray-agent-agent
    rill-xray-agent-apply
    rill-xray-agent-auto-evaluate
    rill-xray-agent-install
    rill-xray-agent-manage
    rill-xray-agent-observer
    rill-xray-agent-rillml
    rill-xray-agent-root-policy
    rill-xray-agent-runtime
  )
  for entry in "${ENTRIES[@]}"; do
    [[ -x "$dest/bin/$entry" ]] || { echo "missing production entry: $entry" >&2; exit 1; }
  done

  (
    cd "$dest/bin"
    sha256sum "${ENTRIES[@]}" | sort -k2 > ../SHA256SUMS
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
  if [[ "$target" == "x86_64-linux-musl" && "$(uname -m)" == "x86_64" ]]; then
    "$dest/bin/rill-xray-agent-install" payload \
      --root "$dest" --triple "$target" \
      ${BUILD_COMMIT:+--expect-commit "$BUILD_COMMIT"} >/dev/null
  else
    python3 "$ROOT/integrations/xray_bash_onekey/repository_files/scripts/native_payload_check.py" \
      --root "$dest" --triple "$target" --check
  fi
done

echo "wrote $OUT"
