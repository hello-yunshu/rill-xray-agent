# Open blockers — 1.0.0 convergence

- WAIVED / ACCEPTED_RISK — PUBLIC PROMPT ORPHAN (EXTERNAL P0): the historical
  `00_总执行提示词.md` blob (orphan commit
  `52d7632ddb420e0e2d3b894e17bf96240dae32e8`, blob
  `a414375f6126f9ea06872f6a8d07442ff69e2909`, 2270 bytes) remains retrievable
  by direct commit SHA (raw/blob/commit/codeload returned HTTP 200 when
  re-checked on 2026-12-20). It is absent from `main` and tags and not
  reachable from any ref. Owner decision 2026-12-20: **WAIVED /
  ACCEPTED_RISK**, no longer a release blocker for the stable 1.0 tag.
  Residual risk: public retrieval by SHA of internal prompt text. Review found
  no keys, tokens or credentials (secret-pattern scan: 0 matches).
  Force-push / history rewrite, repository deletion and visibility changes are
  rejected; no GitHub Support purge was submitted. Compensating controls:
  known-blob denylist + docs-only content signatures + public-history hygiene
  gate. Not reported as resolved.
- Remaining verification not run (not reported as PASS):
  - 12-hour soak on the current exact runtime (`b20bb440…`): **BLOCKED / NOT
    RUN** (earlier 60-minute evidence is tied to older binaries `9e4cc266…`
    and `36fc3dee…`; the 12-hour gate was retired in RX-FINAL in favor of 60
    minutes, but the exact current binary has native unit, boundary and
    short-smoke evidence only).
  - Real-host (non-Docker) systemd / Xray / Nginx / Fail2ban qualification:
    **BLOCKED / NOT RUN** (Docker-only policy; Stable cannot claim real-host
    coverage).
  - ARM real hardware / full ARM systemd PID1: NOT RUN (QEMU user-mode
    install+IPC is green).
- Stable 1.0 **tag**: no mandatory blocker remains after the P0 waiver;
  `stableAllowed=true`; the tag has not been created — awaiting owner
  confirmation.
- CLOSED previously: 0.9.0 released as stable `v0.9.0`; source gates PASS on
  exact HEAD; five-mode; upgrade; deterministic A/B; bootstrap; checksum; CI
  minimal permissions; i18n PR fail-closed; Xray release-gate umbrella; main
  Rulesets (Rill `source`; Xray `release-gate` + `integration`).
