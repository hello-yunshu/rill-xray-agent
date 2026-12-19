# Rill Xray Agent 1.0.0 Release Notes

1.0.0 stable release (owner-approved 2026-12-20). Code is fully qualified in
the Docker systemd-PID1 scope. The former external governance P0 (historical
public prompt blob) is **WAIVED / ACCEPTED_RISK** by owner decision
(2026-12-20) and no longer blocks the stable Git tag.

## What this is

Rill Xray Agent is a local-first, observe-first agent that safely observes a
host's Xray installation and provides a Doctor, a Safe Event Timeline, and
structured feedback, without ever enabling autonomous route changes or
execution (`routeAssistEnabled=false`, `boundedAutoAllowed=false`,
`executionAllowed=false`). It integrates with Xray_bash_onekey for lifecycle,
mode management, safe reinstall, rollback and uninstall.

## What is supported

- Static Zig production implementation: Runtime, Agent, CLI, Auto Evaluate,
  Root Policy, Observer, Apply, RillML consumer, Manager/Verify helpers and
  install-time payload verification. End users do not need Python or Zig;
  Python is a development/acceptance tool only and is not shipped.
- Safe risk posture: observe-only by default; Doctor is advisory only
  (`canApply=false`).
- Debian 12 and Ubuntu 24.04, systemd PID 1 (qualified in Docker).
- Xray five installation modes: xtls_only, ws_grpc_xhttp, reality,
  reality_nginx, tls.

## What is NOT supported / not claimed

- Real bare-metal / VM qualification: **NOT RUN** (Docker-only policy).
- ARM real hardware / full ARM systemd PID1: **NOT RUN** (QEMU user-mode
  install+IPC only).
- Rust runtime: **not a supported runtime**.
- `--impl python` / `RILL_AGENT_IMPL=python`: **removed** (installer exits 64,
  CLI exits 2). Roll back with the previous immutable bundle; configuration
  and state are preserved.
- Autonomous execution: Route Assist, bounded auto and execution remain **off**.

## Upgrade

- Upgrading from v0.1.0 is supported and qualified (config preserved, runtime
  state migrates, upgrade-path restart verified). See Upgrade Notes.

## Artifacts

- `rill-xray-agent-1.0.0.zip` (source/package archive)
- `rill-xray-agent-1.0.0-xray-bundle.tar.gz` (Xray bundle, sha256 `d8d09d2620486afa9fa2c660ad4fdffcdb28d35809083c64e52f8000849796ce`)
- `SHA256SUMS`

## Known limitations

- Real-host qualification: **BLOCKED / NOT RUN** (see above).
- 12-hour soak on the current exact runtime (`b20bb440…`): **BLOCKED / NOT
  RUN**; earlier 60-minute soak evidence applies to older binaries only.
- The historical public prompt blob `00_总执行提示词.md` @ orphan commit
  `52d7632` remains retrievable by direct commit SHA (HTTP 200).
  **WAIVED / ACCEPTED_RISK** (owner decision 2026-12-20): the reviewed blob
  contains no keys or credentials; force-push/history rewrite, repository
  deletion and visibility changes are rejected. See `docs/RELEASE_GATES.md`.