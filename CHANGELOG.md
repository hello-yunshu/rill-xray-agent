# Changelog

## 1.0.1 (2026-12-20) — patch release

Security, reliability and payload-size maintenance release on the native Zig
1.0 line. Version identity is `1.0.1` everywhere; `v1.0.0` tag and Release
assets remain unchanged.

### Fixed
- Request-arena ownership / UAF in `AutoPolicy` and `RootExecutionPolicy`
  (mutex-protected, process-owned state; read-only evaluate).
- Feedback memory leak: sanitized feedback payload/entry now live in the
  request arena (process-allocator live bytes bounded; regression test added).
- Root transaction recovery: cleanup of unstarted work dirs, replay/stale
  delivery guards, recovery of interrupted commit/rollback with prior delivery,
  symlink fail-closed recovery scan, and fd-relative `O_NOFOLLOW` delivery
  writes.
- Health scan fails closed on unreadable/symlinked transaction roots; fuse
  acknowledgment now reopens root-policy auto gating.
- Installer: lock moved outside service-owned RuntimeDirectory, stale upgrade
  recovery preserves evidence and propagates copy/unit-state failures, fresh
  reinstall after retained safe-disabled config no longer fails.
- systemd production apply unit carries managed-config env/ReadWritePaths;
  auto-evaluate orders after Runtime; runtime directories are `0750`.
- Host-contract sync workflow validates strict hex64 digest, scopes write token
  to gh steps, and no longer executes untrusted upstream script with a token.
- Qualification subject generator targets the native harness; historical Python
  subject is clearly labelled.

### Changed / Performance
- ReleaseSafe production binaries strip DWARF/symtab (safety checks retained):
  three-arch payload total 153.7 MB → 18.0 MB, bundle 46.1 MB → 7.97 MB,
  x86_64 cold build 207.5 s → 171.2 s; idle RSS reduced; startup latency stayed in the ~7–8 ms range.
- Removed dead Rust experimental workflow/script and stale downstream test
  copies; `apply_to_repo.py` preserves host-owned `.github`.
- P2 security backlog documented in `KNOWN_LIMITATIONS.md`.

### Qualification / limitations
- Candidate bundle `11d08427ee138ff4796dff9011eb21a9a7a9732bff63ffb4b83861182c3e007c`; see `docs/RELEASE_GATES.md` for
  candidate identity and gate status.
- No `.sig` Release assets (same as v1.0.0); only `SHA256SUMS` is attached.
- 12-hour soak on exact runtime, real bare-metal/VM and ARM real hardware
  remain NOT RUN; see `KNOWN_LIMITATIONS.md`.

## 1.0.0 (2026-08-12; released 2026-12-20) — stable release

First stable release line. Canonical production identity for the native 1.0.0
release (bundle `d8d09d2620486afa9fa2c660ad4fdffcdb28d35809083c64e52f8000849796ce`).
All release gates pass on exact HEAD (Docker
systemd-PID1 scope). Version identity 1.0.0 everywhere; cross-repo
drift-free. The former EXTERNAL P0 prompt-purge gate is WAIVED /
ACCEPTED_RISK (owner decision, 2026-12-20) and no longer blocks the stable
tag; owner approved the v1.0.0 release on 2026-12-20. See RELEASE_NOTES.md
and docs/RELEASE_GATES.md.

### Waived / accepted risks and known limitations
- EXTERNAL P0 (historical orphan prompt blob `00_总执行提示词.md` @
  `52d7632`): **WAIVED / ACCEPTED_RISK** by owner decision (2026-12-20); it
  remains retrievable by direct commit SHA (HTTP 200), the reviewed content
  has no keys or credentials, and force-push/history rewrite, repository
  deletion and visibility changes are rejected. See docs/RELEASE_GATES.md.
- 12-hour soak on the current exact runtime: **BLOCKED / NOT RUN** (60-minute
  evidence exists only for earlier binaries); real bare-metal/VM qualification:
  **BLOCKED / NOT RUN** (Docker-only policy); ARM real hardware / full ARM
  systemd PID1: **NOT RUN** (QEMU user-mode only).

## 0.9.0 (2026-08-12) — stable release

First stable milestone. Re-sealed canonical production identity for 0.9.0
(bundle `1ec9166826d9`). Supersedes 0.9.0-rc.1.

## 0.9.0-rc.1 (2026-08-12) — release candidate

Feature-complete release candidate converging toward 1.0.0. From this point
only P0/P1, release engineering, qualification, compatibility, documentation,
packaging and security fixes are allowed.

### Added
- Safe Event Timeline: bounded, segmented, crash-safe journal of meaningful
  state-change events with sequence continuity, segment continuity and
  torn-tail fail-closed.
- Observer: crash-idempotent exactly-once transitions, recoverable pending
  transitions across live-state changes, process-level mutex, nested
  symlink fail-closed, checkpoint digest verification.
- Doctor v1: deterministic advisory-only diagnosis (`canApply=false`).
- Structured feedback: enum/boolean/bounded-scalar only; free-text, secret and
  config-like content rejected.
- Runtime timeline/diagnose API; CLI timeline/diagnose/feedback.
- Xray integration: lifecycle, normal/observe-only/safe-disabled, capability
  floor, diagnose/timeline, safe reinstall, config/Nginx preservation,
  rollback, uninstall/firewall/Xray update transactions, Fail2ban safety,
  offline-safe commands.
- Two-phase uninstall, bootstrap with canonical payload verification, public
  history hygiene gate.

### Fixed
- Upgrade path: re-install over a running installation now restarts every
  active Rill unit so the installed payload is the code that actually runs.
- CLI feedback dispatch: `feedback` subparser was registered but missing from
  the dispatch dict (`--json feedback` crashed with KeyError); now wired and
  regression-tested.
- DAC observation permission contract (root observer / unprivileged runtime).
- CI: passive verification workflows use minimal `contents: read` permissions
  and `persist-credentials: false`; i18n PR workflow is fail-closed; Xray
  release-gate umbrella added.

### Changed
- Version advanced to `0.9.0-rc.1` (single version source).
- Canonical production identity resealed: bundle
  `0f3fed6339255e8fa7d3b8c40b80fc51f264332f60dd95b2589e7d4c64507259`,
  Rill canonical commit `ddd83d7`, Xray `RILL_CANONICAL_COMMIT` pinned
  accordingly.

### Qualification (Docker systemd-PID1 scope)
- Rill Source Gates PASS; Xray Rill Xray Agent + Test Install PASS.
- Debian 12 PID1 66/66; Ubuntu 24.04 PID1 66/66.
- Five-mode matrix 34/0 each.
- Upgrade v0.1.0 -> 0.9.0-rc.1 34/0; deterministic A/B byte-identical;
  bootstrap delivery PASS; package checksum PASS.

### Known limitations
- Real bare-metal/VM qualification: NOT RUN (Docker-only policy).
- Historical Rill prompt blob remains fetchable (EXTERNAL P0, GitHub Support
  purge required); does not block this prerelease.

## 0.1.0 (2026-08-10) — stable

- observe-first, local-first agent with Doctor, safe Event Timeline, structured
  feedback, bootstrap and canonical payload verification; Xray integration EOF
  for the v0.1.0 subject.