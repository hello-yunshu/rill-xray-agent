# Current state

`1.0.0` is the current stable production identity on `main`
(`cb84023a58893f61abfdce878ba3a43c52dbb666`; native Zig implementation).
All release gates pass on exact HEAD (Docker scope). The former EXTERNAL P0
(public prompt orphan) is **WAIVED / ACCEPTED_RISK** by owner decision
(2026-12-20) and no longer blocks the stable 1.0 tag; owner approved the
v1.0.0 release on 2026-12-20. `0.9.0` was released as stable tag `v0.9.0` (2026-08-12);
`v0.1.0` remains RELEASED and frozen.

## Frozen 1.0 production identity (canonical)
- Bundle sha256 `d8d09d2620486afa9fa2c660ad4fdffcdb28d35809083c64e52f8000849796ce`.
- Canonical manifest digest `82692609553ca32eeee373759fab80f9a5a055721c92b6b29aaef55ccc5d96e8`;
  native payload source digest `382c2036…`.
- `VERSION` `1.0.0` (single version source); static Zig entrypoints for
  x86_64-linux-musl, aarch64-linux-musl and arm-linux-musleabihf (10 per
  target); the Python implementation is retired (R3).
- Xray `RILL_CANONICAL_PIN.json` on `hello-yunshu/Xray_bash_onekey` main matches
  this identity (canonical commit `cb84023`, bundle `d8d09d26…`, digest
  `82692609…`, native helper digests included); cross-repo drift-free.
- The `14371ba7d078…` bundle in older qualification logs is the August 2026
  subject for the retired Python implementation.

## Core capabilities (stable assets, not to be broken)
- observe-first, local-first; `routeAssistEnabled=false`, `boundedAutoAllowed=false`,
  `executionAllowed=false`, Doctor advisory-only `canApply=false`.
- Safe Event Timeline: segmented bounded journal, sequence/segment continuity,
  torn-tail fail-closed, observer checkpoint crash idempotency, exactly-once
  transition, process-level mutex, nested symlink fail-closed.
- Doctor v1, structured feedback (enum/bool/scalar only; free-text/secret/config
  rejected), timeline/diagnose/feedback CLI + runtime API, read-only runtime, DAC.
- systemd observer (timer/path), safe-disabled, two-phase uninstall, bootstrap,
  canonical payload verification, public history hygiene gate.
- Xray: lifecycle integration, normal/observe-only/safe-disabled, capability
  floor, diagnose/timeline, safe reinstall, config/Nginx preservation, rollback,
  uninstall/firewall/Xray update transactions, Fail2ban safety, offline-safe
  commands, translation PR workflow.

## 1.0 qualification (fresh systemd-PID1 containers, Docker scope)
- Current main (`cb84023`) push CI on 2026-12-19: Source Gates (source +
  RillML remote gnu/musl) PASS; PID1 Systemd (debian12, ubuntu2404) PASS;
  Zig Native PASS (build+test on debian12/ubuntu2404, no-Python PID1, PID1
  install, Frozen bundle install, real Xray + systemd apply/recovery,
  systemd PID1 smoke, QEMU install+IPC aarch64/armv7, boundary fixtures,
  payload size). Local native unit suite: 74 pass / 2 skip; boundary fixtures
  PASS.
- Earlier v0.1.0 upgrade, five-mode matrix and deterministic A/B evidence is
  recorded in `qualification/README.md` and `docs/full-zig/final-convergence.md`.

## Governance
- Passive verification workflows: `contents: read` + `persist-credentials: false`;
  i18n workflows keep scoped write only. i18n PR fail-open closed. Xray
  release-gate umbrella added. Public history hygiene current refs/tags PASS.
- main Rulesets active: require PR + required status checks (Rill `source`;
  Xray `release-gate` + `integration`), block force push + deletion.

## External / deferred (not reported as PASS)
- EXTERNAL P0 — **WAIVED / ACCEPTED_RISK** (owner decision, 2026-12-20):
  orphan commit `52d7632` still serves `00_总执行提示词.md` by direct SHA
  (HTTP 200); the reviewed blob has no keys or credentials; force-push/history
  rewrite, repository deletion and visibility changes are rejected. No longer
  blocks the stable 1.0 tag; the known-blob denylist and hygiene gate stay
  active.
- 12-hour soak on the current exact runtime (`b20bb440…`): **BLOCKED / NOT
  RUN**; earlier 60-minute evidence is for older binaries (`9e4cc266…`,
  `36fc3dee…`), and only a 120-second local smoke (11,784 requests, 0
  failures, `completed:true`) was run on the current binary.
- Real bare-metal/VM qualification: **BLOCKED / NOT RUN** (Docker-only policy).
- ARM real hardware / full ARM systemd PID1: NOT RUN (QEMU user-mode only).
