#!/usr/bin/env python3
"""Payload size gate for the native (Zig) artifacts.

Each shipped entrypoint is a static binary; the budget keeps the OpenWrt
payload sane and catches accidental debug bloat (which must never ship).
"""
from __future__ import annotations

import argparse
import pathlib
import sys

# ReleaseSafe static musl budget per entrypoint.
PER_BINARY_LIMIT = 8 * 1024 * 1024
# Total budget is derived from the shipped entrypoint count, not from the old
# four-entrypoint era. The canonical payload now ships ten independent static
# entrypoints (runtime, agent, cli, apply, auto-evaluate, root-policy, observer,
# manage, rillml, install), each a separate binary on purpose: the trust
# boundary of the installer helper and the privilege boundary of root-policy/
# apply must not collapse into one multi-call binary.
#
# Measured ReleaseSafe x86_64-linux-musl (worst arch, largest binaries):
#   10 entries, max single 7,193,808 B (runtime), total 53,842,416 B (~51.4 MiB)
# ARM builds are ~47.4 MB total (smaller). 60 MiB keeps a real ceiling (still
# below 10 x per-binary cap) while leaving ~17% headroom so a genuine debug or
# accidental-bloat regression still fails the gate.
TOTAL_LIMIT = 60 * 1024 * 1024


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--dist', default='zig/zig-out')
    args = ap.parse_args()
    dist = pathlib.Path(args.dist)
    if not dist.exists():
        print(f'error: {dist} not found', file=sys.stderr)
        return 1
    total = 0
    bad = []
    # The canonical CLI binary has no suffix, so glob both shapes; missing it
    # would silently exempt the largest user-facing entrypoint.
    candidates = sorted(set(dist.rglob('rill-xray-agent-*')) | set(dist.rglob('rill-xray-agent')))
    for path in candidates:
        if not path.is_file():
            continue
        # The audit benchmark driver is a local benchmarking tool, never part of
        # the shipped payload, so it does not consume the payload budget.
        if path.name.endswith('-auditbench'):
            continue
        size = path.stat().st_size
        total += size
        print(f'{path.relative_to(dist)!s:60s} {size:>10d}')
        if size > PER_BINARY_LIMIT:
            bad.append((str(path), size))
    print(f'{"total":60s} {total:>10d}')
    if bad:
        print(f'error: over per-binary budget {PER_BINARY_LIMIT}: {bad}', file=sys.stderr)
        return 1
    if total > TOTAL_LIMIT:
        print(f'error: over total budget {TOTAL_LIMIT}: {total}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
