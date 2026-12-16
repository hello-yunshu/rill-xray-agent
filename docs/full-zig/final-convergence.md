# Rill Xray Agent final convergence ledger

Task: `Rill-Xray-Agent-Final-Convergence-Goal.md` (2026-12-16).
Scope: `hello-yunshu/rill-xray-agent` (Agent) plus its downstream
`hello-yunshu/Xray_bash_onekey` (Xray).  No release, tag, version bump or
historical Release edit is part of this task.

## 1. Baseline (recorded before any change)

| Item | Value |
|---|---|
| Agent `main` | `dfb060e7854319d532dab9d3dbbf135a2a0adec7` |
| Agent candidate branch | `trae/full-zig-convergence` @ `b36d27d2fba4adab058c4d730a562e54ddd1ee11` (PR #32, draft, CLEAN) |
| Xray `main` | `9560f394f6d4bf02b9faf420590ac4ca0d2773a6` |
| Agent open PRs | #32 (candidate), #25 (stale `automation/sync-xray-host-contract-*`, DIRTY) |
| Agent tags | `v0.1.0`, `v0.1.0-rc.1`, `v0.9.0`, `v0.9.0-rc.1` (preserved) |
| Workflow pause permission | unavailable to this token (`gh workflow disable` → HTTP 403) |

## 2. G0 — migration interlock

`gh workflow disable` is not permitted for the integration token, so the
interlock is committed and fail-closed instead:

- `.github/sync-interlock.json` (`enabled: false`) is the single switch.
- `.github/workflows/sync-xray-host-contract.yml` gained an `interlock` job
  that reads the committed file from `main`.  A missing, malformed or
  `enabled != true` file skips the `sync` job entirely: no branch, no PR, no
  auto-merge.
- The same guard is required in Xray's `sync-rill-canonical.yml` before any
  host-contract or canonical change lands in either `main`.

Recovery condition: both `main` branches carry the final canonical/Pin pair,
a bidirectional dry run reports `NO_CHANGE`, then `enabled` is set to `true`
in a reviewed main commit of each repository.

## 3. Open P0 findings carried into this task

| ID | Finding | Status |
|---|---|---|
| A01 | `Transaction.setRecoveryRestart` is never called on the production apply path, so crash recovery restores bytes without restarting the service | fixing |
| A02 | No real Xray + systemd PID1 apply/crash-recovery acceptance | pending |
| A03 | Memory attribution and large-request coverage | pending |
| A04 | Frozen triple-architecture artifacts and no-Python runtime | pending |
| D01–D08 | Native helper assets, Pin v2, install/upgrade paths, observer, canonical deletion, Host Contract v2, release qualification, downstream tests | pending |
| C01–C05 | Sync anti-loop, final joint qualification, main merges, branch cleanup, automation recovery | pending |

Evidence for each item is appended below with commit SHAs, workflow run IDs and
the exact commands used.
