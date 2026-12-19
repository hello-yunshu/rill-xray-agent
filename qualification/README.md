# Qualification evidence

## Current native 1.0.1 subject

`qualification/QUALIFICATION_SUBJECT.json` is the generator-verified native
1.0.1 qualification subject (schemaVersion 2):

- subjectId `5b959db69fa3f9eb8f057dba6b3d5918693458279a84719b22e0e5d2181256d7`
- Rill source/build commit `2690256aaaddddeb0f3ce7b08bcd5de91509dff0`
- bundle `11d08427ee138ff4796dff9011eb21a9a7a9732bff63ffb4b83861182c3e007c`
- canonical manifest digest `30d7f37ae452de863f137078442f14deffdab5c11cc01f05f8bb6ae813d3622d`
- production tree `4a8090f16aaca9b7d31696f81a1594a272f0a1686d023c7663bbb90f29dfde0b`
- harness: rill `c83f529bce…` / xray `e35d1df1a6…` / combined `0798ccc201…`
- Xray reviewed commit `c8c34da3bfe0338deb5fc46f66cb3f551c21294c`
  (read-only checkout; Xray was not modified)

Regenerate / verify with:

```bash
python3 scripts/build_qualification_subject.py --xray-dir <Xray checkout> --check
```

The generator covers the static-Zig production surface (`VERSION`, `bin/`,
`config/`, `schemas/`, `systemd/`, `zig/src`, `zig/build.zig`, three native
payloads, `CANONICAL_MANIFEST.json`) and the native test/boundary harness.
`executedAt` is metadata only and is excluded from the subjectId.

## Verification status for 1.0.1

Local source/process gates, native unit tests, boundary fixtures and
distribution verification pass on the candidate. Docker systemd-PID1, QEMU ARM
install+IPC, real-host/VM and 12-hour soak on the exact 1.0.1 runtime are not
yet reported as PASS; see `docs/RELEASE_GATES.md` and `KNOWN_LIMITATIONS.md`.
No `.sig` Release assets are produced; only `SHA256SUMS` is attached.

## Historical August 2026 Python evidence (retained for provenance)

The `*-1.0.0.log`, `round-01..20.log`, `five-mode-*.log`,
`debian12-pid1.log`, `ubuntu2404-pid1.log`, `bootstrap-delivery.log`,
`upgrade-v010-rc1.log`, `upgrade-v010-0.9.0.log`, `debian12-oi*.log`,
`ubuntu2404-oi*.log` and `deterministic-A/B.sha256` files were produced for the
retired Python implementation / earlier milestones (v0.1.0, 0.9.0, RC, and the
August 2026 Python subject bundle `14371ba7d078…`). They are retained as
historical evidence only and do **not** describe the current native 1.0.1
subject. All qualification in this directory is Docker-only unless explicitly
stated; no bare-metal/VM claim is made.
