#!/usr/bin/env bash
# Cross-compile the five native Zig entrypoints for the OpenWrt musl targets.
#
# Produces, per target:
#   dist/zig/<target>/bin/rill-xray-agent-{runtime,agent,apply,auto-evaluate,root-policy}
#   dist/zig/<target>/SHA256SUMS          (sha256sum format, sorted)
#   dist/zig/<target>/manifest.json       (target, cpu, files, sizes, digests)
#
# The benchmark-only auditbench binary is removed from the distribution tree so
# only the shipped entrypoints are covered by SHA256SUMS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/lib/python3.13/site-packages/ziglang/zig}"
OUT="$ROOT/integrations/xray_bash_onekey/assets/zig"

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
  ( cd "$ROOT/zig" && "$ZIG" build "${args[@]}" --prefix "$dest" -Daudit-legacy-scan=false )
  rm -f "$dest/bin/rill-xray-agent-auditbench"

  (
    cd "$dest/bin"
    sha256sum rill-xray-agent-agent rill-xray-agent-apply \
      rill-xray-agent-auto-evaluate rill-xray-agent-root-policy \
      rill-xray-agent-runtime | sort -k2 > ../SHA256SUMS
  )

  ZIG_VERSION="$("$ZIG" version)" TARGET="$target" CPU="$cpu" DEST="$dest" \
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
    'files': files,
}
(dest / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(f"  {os.environ['TARGET']}: {len(files)} binaries")
PY
done

echo "wrote $OUT"
