# Release gates

## 1.0.0 (Stable) — qualified; no remaining mandatory blocker

Current frozen production identity on `main` / tag `v1.0.0`
(`6ccf88fd1eece5bfeedd94916c22501fbbdd6ce1`; the native payload was built at
`d97cf0c1f105490d5a6f728587ac67e2a79cc91b`, followed by docs-only commits):

- bundle sha256 `d8d09d2620486afa9fa2c660ad4fdffcdb28d35809083c64e52f8000849796ce`
- canonical manifest digest `82692609553ca32eeee373759fab80f9a5a055721c92b6b29aaef55ccc5d96e8`
- native payload source digest `382c20364280da3dc08db2dad8705ce65ae2a3f1b8038834de718a273c077b17`
- Zig 0.17.1 / ReleaseSafe static payload for `x86_64-linux-musl`,
  `aarch64-linux-musl` and `arm-linux-musleabihf` (10 ELF entrypoints per
  target); the Python implementation is retired.

The `14371ba7d078…` bundle recorded in `qualification/QUALIFICATION_SUBJECT.json`
and `qualification/README.md` is the historical August 2026 qualification
subject for the retired Python implementation; it is not the current production
identity. The CHANGELOG 1.0.0 entry records the current native bundle
`d8d09d26…`. `VERSION` remains `1.0.0`.

Mandatory gates (verified on the production commit `d97cf0c` / docs tag `6ccf88f`, Docker systemd-PID1 scope):

- exact release-byte source gates (`run_all_checks`, native test suite,
  canonical manifest / package sums / package tree verification, shellcheck,
  public-history hygiene) — PASS (Source Gates run 50510999093, 2026-12-19;
  local native unit suite 74 pass / 2 skip, boundary fixtures PASS)
- Rill Source Gates PASS on exact HEAD — PASS (run 50510999093)
- Docker qualification (Docker-only scope; not real host), fresh systemd-PID1
  containers on the current canonical identity — PASS (Zig Native run
  50510999064; PID1 Systemd run 50510999054):
  - Debian 12 systemd PID1 suite / Ubuntu 24.04 systemd PID1 suite — PASS
  - no-Python PID1 (debian12, ubuntu2404) — PASS
  - Frozen bundle install (debian12 PID1) — PASS
  - Real Xray + systemd apply/recovery (debian12 PID1) — PASS
  - build+test (debian-12, ubuntu-24.04), payload manifest/ELF negative tests,
    RX-FINAL boundary fixtures, cross-arch builds and payload size gate — PASS
  - QEMU install+IPC (aarch64, armv7) — PASS (user-mode; not full ARM
    systemd PID1)
- Xray downstream: `RILL_CANONICAL_PIN.json` on
  `hello-yunshu/Xray_bash_onekey` main matches the canonical manifest built at
  `d97cf0c` (bundle `d8d09d26…`,
  canonical digest `82692609…`, native helper digests included). Xray
  Test Install / release-gate umbrella, five-mode matrix, upgrade and
  deterministic A/B evidence is recorded in `docs/full-zig/final-convergence.md`;
  Xray was not modified for this document update.
- canonical consistency (source/config/payload/bundle/manifest byte-identical,
  version identity 1.0.0; cross-repo pin drift-free) — PASS
- safety invariants: routeAssistEnabled=false, boundedAutoAllowed=false,
  executionAllowed=false, Doctor canApply=false — PASS
- zero runtime P0 / P1 — PASS

## Candidate branch (unreleased — 2026-12-20 audit)

The audit fixes live on `trae/agent-23406c5f38a29615` and are **not tagged or
released**. The `v1.0.0` tag and its three Release assets are unchanged.

- source/build commit `56af10e9d2cab0ca8f4ca187a6023c292d672b92`
- candidate bundle `a4388b56ef18dcb4f3140a6ccb62621ea8442f00dae86486699928644d426182`
- candidate canonical manifest digest `42fcf786d6f08fa5808acdb33559c74f0b4a42ece248b4340e6e1ba4e630d0d4`
- candidate source digest `b08aa20484ee48fbdb375980acce5385062f702ac8a048136aeccdfd74d3ab28`
- local verification: `run_all_checks.py` PASS (17 Python modules, 81 pass / 2 skip
  native unit tests), `rx_boundaries.py` PASS (ledger, pending, replay, 50
  restart cycles), shellcheck PASS, public-history hygiene PASS, upstream
  anchor PASS. Performance before/after data is in
  `docs/bench/performance-audit-2026-12-20.json`.
- **Not re-run for this candidate:** Docker systemd-PID1 suites, QEMU ARM
  install+IPC, real-host/VM qualification, 12-hour soak, ARM real hardware.
  A new release requires those gates on the candidate commit.
- **Focused security re-review (2026-12-20):** the P2 security items (same-UID
  ACL/`rootResult`, `freshEpoch` future bound, ledger hash hex validation,
  backup parent mode, route-history locking, systemd `ReadWritePaths`, and
  uninstall boundaries) were reviewed and classified as acceptable P2 with no
  new P0/P1. The full P2 backlog is recorded in `KNOWN_LIMITATIONS.md`; it is
  not left only in the audit handoff.

## Waived / accepted risks (WAIVED / ACCEPTED_RISK)

- **EXTERNAL P0 — WAIVED / ACCEPTED_RISK (owner decision, 2026-12-20).**
  The historical orphan commit `52d7632ddb420e0e2d3b894e17bf96240dae32e8`
  still serves `00_总执行提示词.md` (blob
  `a414375f6126f9ea06872f6a8d07442ff69e2909`, 2270 bytes, sha256
  `7b7a2ccf1d65925fe8594afb651646f04694d632aa7dc05bf60d16853f4b80ea`)
  when addressed directly by commit SHA: raw, blob, commit and codeload URLs
  returned HTTP 200 when re-checked on 2026-12-20. The file is absent from the
  current `main` tree and from tags, and the commit has no common ancestor with
  `main` (orphan root commit; no ref points at it).
  - Residual risk: the internal prompt text remains publicly retrievable by
    anyone who knows the commit SHA.
  - Content review: no keys, tokens, passwords or credentials were found in
    the reviewed blob (secret-pattern scan: 0 matches); it contains
    instruction-guidance prose only.
  - Rejected mitigations: force-push / history rewrite, repository deletion
    and visibility changes are explicitly not accepted. No GitHub Support
    purge was submitted.
  - Compensating controls remain active: the known-blob denylist and the
    public-history hygiene gate block the file from re-entering the tree.
  - Release effect: no longer a blocker for the 1.0.0 stable tag.

## Deferred / known limitations (not reported as PASS; not release blockers under current policy)

- **12-hour soak on the current exact 1.0.0 runtime — BLOCKED / NOT RUN.**
  The earlier RX-FINAL decision retired the 12-hour soak gate in favor of a
  60-minute mixed-load acceptance (`docs/zig-rx-convergence-report.md`). The
  available 60-minute evidence was measured on earlier frozen binaries
  (`9e4cc266b6cb…`, 225,091 requests, 0 failures; `36fc3dee4c00…`, 159,276
  requests, 0 failures), not on the current frozen runtime
  `b20bb440b0e585768b826bcf43f0977eea68ba1e103be36814de3b6bb0548601`
  (`x86_64-linux-musl`). The current binary passed the native unit suite
  (74 pass / 2 skip), the boundary fixtures (ledger-entries, ledger-bytes,
  pending, replay and 50 restart cycles) and a 120-second local mixed-load
  smoke (8 clients, 11,784 requests, 0 failures, `completed:true`, daemon
  alive at end, threads 17, fds 10, VmHWM 27,272 kB) only; a full 60-minute or
  12-hour soak on this exact binary has not been executed. This environment
  cannot host a 12-hour run. If the owner requires a long soak on the exact
  current binary, this is a blocking gate until completed.
- **Real bare-metal / VM qualification — BLOCKED / NOT RUN.** Docker-only
  qualification was completed; no VPS, VM or bare-metal systemd host was
  exercised, so no real-host claim is made. This sandbox has no systemd PID1,
  Docker or QEMU; the Docker PID1 results cited above come from GitHub Actions.
- **ARM real hardware / full ARM systemd PID1 — NOT RUN.** aarch64/armv7
  coverage is QEMU user-mode install + business IPC plus frozen-artifact
  digest checks; it is not a real ARM kernel/systemd lifecycle.

Deferred/blocked items are never reported as PASS.
