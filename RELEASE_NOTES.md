# Rill Xray Agent 1.0.1 Release Notes

1.0.1 patch release. Native Zig 1.0 line; security, recovery, installer and
payload-size fixes. `v1.0.0` tag and Release assets remain unchanged.

## Highlights

- Fixed request-arena lifetime/UAF in auto/root policy state and unbounded
  process-heap growth from accepted feedback payloads.
- Hardened root transaction recovery and replay guards, fd-relative
  `O_NOFOLLOW` delivery writes, strict health scanning and fuse acknowledgment.
- Fixed installer lock/recovery/reinstall boundaries, aligned systemd units,
  and hardened the host-contract sync workflow.
- Stripped ReleaseSafe production binaries: three-arch payload ~153.7 MB →
  ~18.0 MB, bundle ~46.1 MB → ~7.97 MB; idle RSS reduced; startup latency stayed in the ~7–8 ms range.

## Artifacts

- `rill-xray-agent-1.0.1.zip` (source/package archive)
- `rill-xray-agent-1.0.1-xray-bundle.tar.gz` (Xray bundle, sha256 `11d08427ee138ff4796dff9011eb21a9a7a9732bff63ffb4b83861182c3e007c`)
- `SHA256SUMS`

No `.sig` Release assets are produced (same as v1.0.0); verify with `SHA256SUMS`
and the pinned canonical manifest. `SHA256SUMS` is not a signature.

## Upgrade

- In-place upgrade from 1.0.0 is supported via the existing canonical bundle
  bootstrap/installer chain; configuration and runtime state are preserved.
- Downstream Xray canonical pin should be updated to the 1.0.1 bundle/digest
  after Release verification.

## What is NOT supported / not claimed

- Real bare-metal / VM qualification: **NOT RUN** (Docker/QEMU CI scope only).
- ARM real hardware / full ARM systemd PID1: **NOT RUN** (QEMU user-mode only).
- 12-hour soak on the exact 1.0.1 runtime: **NOT RUN**; see
  `KNOWN_LIMITATIONS.md` and `docs/RELEASE_GATES.md`.
- Rust runtime: not supported. `--impl python` / `RILL_AGENT_IMPL=python`:
  removed. Autonomous execution remains off.

## Known limitations

- P2 security hardening backlog is recorded in `KNOWN_LIMITATIONS.md`.
- Historical EXTERNAL P0 (orphan prompt blob `52d7632`) remains
  WAIVED / ACCEPTED_RISK per owner decision; see `docs/RELEASE_GATES.md`.
