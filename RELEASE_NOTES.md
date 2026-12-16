# Rill Xray Agent 1.0.0 Release Notes

1.0.0 prepared stable release. Code is fully qualified in the Docker
systemd-PID1 scope; the stable Git tag is blocked by an external governance
P0 (historical public prompt blob pending GitHub Support purge).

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
  Python remains a build/test-only reference and is not shipped.
- Safe risk posture: observe-only by default; Doctor is advisory only
  (`canApply=false`).
- Debian 12 and Ubuntu 24.04, systemd PID 1 (qualified in Docker).
- Xray five installation modes: xtls_only, ws_grpc_xhttp, reality,
  reality_nginx, tls.

## What is NOT supported / not claimed

- Real bare-metal / VM qualification: **NOT RUN** (Docker-only policy).
- Rust runtime: **not a supported runtime**.
- `--impl python` / `RILL_AGENT_IMPL=python`: **removed** (installer exits 64,
  CLI exits 2). Roll back with the previous immutable bundle; configuration
  and state are preserved.
- Autonomous execution: Route Assist, bounded auto and execution remain **off**.

## Upgrade

- Upgrading from v0.1.0 is supported and qualified (config preserved, runtime
  state migrates, upgrade-path restart verified). See Upgrade Notes.

## Artifacts

- source/package archive
- Xray bundle (`14371ba7d078e849f5dd3648624da05c8e9e23c599edaf834af73463d8dfb9ac`)
- SHA256SUMS
- Qualification summary

## Known limitations

- Real-host qualification not run (see above).
- A historical public prompt blob remains fetchable (external P0; GitHub
  Support purge required). This is a governance item that blocks the 1.0
  stable tag and does not affect the qualified release bytes' functionality.