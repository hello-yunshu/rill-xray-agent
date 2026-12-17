# Rill Xray Agent final convergence ledger

Task: `Rill-Xray-Agent-Final-Convergence-Goal.md` (2026-12-16). Two repositories:
`hello-yunshu/rill-xray-agent` (Agent) and `hello-yunshu/Xray_bash_onekey`
(Xray). No release, tag, version bump, historical Release edit or RillML/OpenWrt
change is part of this task.

Final state: `CONVERGED_MAIN_ONLY / DOWNSTREAM_NATIVE_READY / RELEASE_NOT_PUBLISHED`.

## 1. Baseline (recorded before any change)

| Item | Value |
|---|---|
| Agent `main` | `dfb060e7854319d532dab9d3dbbf135a2a0adec7` |
| Agent candidate | `trae/full-zig-convergence` @ `b36d27d2fba4adab058c4d730a562e54ddd1ee11` (PR #32, draft) |
| Xray `main` | `9560f394f6d4bf02b9faf420590ac4ca0d2773a6` |
| Agent open PRs | #32 (candidate), #25 (stale automation branch, DIRTY) |
| Agent tags | `v0.1.0`, `v0.1.0-rc.1`, `v0.9.0`, `v0.9.0-rc.1` (untouched) |
| Workflow pause rights | not available to this token (`gh workflow disable` → HTTP 403) |

## 2. G0 — bidirectional migration interlock

`gh workflow disable` is not permitted for the integration token, so the interlock
is committed and fail-closed:

- `.github/sync-interlock.json` (`enabled: false`) is the only switch, in both
  repositories.
- `sync-xray-host-contract.yml` and `sync-rill-canonical.yml` gained an
  `interlock` job that reads that committed file from `main`. A missing,
  malformed or `enabled != true` file skips the `sync` job entirely: no branch,
  no PR, no auto-merge.
- `publish-shell-version.yml` only publishes when `shell_version` increases and
  was never dispatched; `shell_version` stayed `3.3.6`, so no release ran.

Merged as Agent #33 (`cf60252`) and Xray #186. Both were live before any
canonical or host-contract change landed.

## 3. G1 — Agent production reliability

### A01 recovery restart (merged in the candidate)

`Exec.init` never called `Transaction.setRecoveryRestart`, so `recoverAll()`
restored the old bytes and generation while the daemon kept the new config and
then recorded a clean `rolledBack`.

- `apply.run()` binds `Exec.restartXray` after `Exec` has a stable address.
- `root_txn.rollbackRecover()` refuses to roll back a transaction that may have
  reached the live service without a restart callback
  (`RestartRequired` → `rollbackUnverified`, fail-closed).
- Recovery verifies the restored bytes against the private backup before the
  service may load them and re-reads the generation after writing it.
- Tests: missing callback stays unverified; successful recovery restarts exactly
  once and is not repeated for a completed transaction; a failed recovery
  restart keeps `rollbackUnverified` + `recovery_required`.

### A02 real Xray + systemd acceptance

`qualification/xray-systemd-apply.py` + the `Real Xray + systemd apply/recovery`
job in `zig-native.yml` run inside a Debian 12 systemd PID1 container with the
pinned upstream Xray 26.11.9 (`sha256 b651f7e1…`):

1. legal candidate → real `xray run -test` → real `systemctl restart` → loopback
   SOCKS data plane shows the new blackhole rule → commit + receipt;
2. the apply oneshot is SIGKILLed while the uncommitted candidate config is
   already live; the next unit start restores the committed bytes, generation
   and data plane (real restart);
3. with xray masked the recovery restart fails: the transaction stays
   `rollbackUnverified`, a new apply is refused with `recovery_required`, and the
   retry after unmask recovers and then applies.

Production defects fixed while building the gate:

1. the shipped apply oneshot had no `RILL_MANAGED_CONFIG`, so every real apply
   failed closed with `managed_config_missing`; the unit now carries the fixed
   host-owned path;
2. `ReadWritePaths=` named `/var/lib/rill-xray-agent-runtime/delivery`, which no
   installer step created, so systemd refused the whole oneshot with
   `226/NAMESPACE` before the binary ran; the installer now creates that state
   directory (0750, owned by the runtime account) and both the install suite and
   A02 assert it before an apply.

### A03 memory and large requests

`docs/full-zig/evidence/a03-targeted-2026-12-16.json` (runtime binary
`36fc3dee…`, unchanged by this task):

- 69,114-request and 70,283-request windows: RSS flat (5.4 → 6.2/6.4 MiB),
  31-33 retained allocations, no descriptor/thread growth;
- retained allocations scale with completed mutations (~5.7-6.5 each), bounded
  by `max_completed = 4096`, not with requests;
- 10-minute mixed window with 2,633 × 128 KiB requests: 65,815 requests, 0
  failures, RSS 5.4 → 7.7 MiB, VmHWM 20.4 MiB, fds 9, threads 17;
- oversized 1,052,672-byte frame → `transportError`, daemon healthy afterwards,
  legal 128 KiB request still accepted;
- the existing 60-minute soak evidence is reused because the runtime binary is
  byte-identical.

### A04 freeze and trust boundary

Rebuilt with the pinned Zig 0.17.1 / ReleaseSafe from the final tree (build
commit `f7a5562`, source digest `0763dab8`): three targets, ten entrypoints each,
static musl. Final canonical digest `ddab3e5a` → bundle `99938ee6` / 86 files
after the installer fix and the anchor updates; helper digests `e2de9579`,
`32f9a6e2`, `8556017e`.

- No Python implementation or launcher in the payload (one Python *validator*
  tool ships in `scripts/` for build verification only; it is not referenced by
  any install or runtime path).
- `--impl python` is rejected explicitly; `RILL_AGENT_IMPL` has no effect.
- RillML publisher keys 001/002 stay pinned and signature-verified; RillML itself
  is untouched.

## 4. G2 — Xray downstream native integration (D01-D08)

- **D01/D03**: released shells ≥ 3.3.7 install/upgrade Rill only through the
  helper of the same immutable Release: `uname` → one of three musl triples,
  strict `SHA256SUMS` parse (duplicate/malformed/missing = reject), helper
  verifies and extracts, then the extracted installer runs — no `tar -xzf`
  pre-extraction and no silent downgrade. ≤ 3.3.6 keeps the documented legacy
  path so existing users stay upgradeable.
- **D02/D05**: Canonical Pin v2 (`canonicalCommit`, `canonicalDigest`,
  `bundleSha256`, `nativeHelpers`) generated from the verified canonical
  manifest and round-tripped through a strict reader; v1 only for the historical
  payload; stale owned files deleted with `missing_ok` and empty owned
  directories pruned, so a second sync is a no-op; drift detection is
  digest/helper-identity only.
- **D04**: the three Python observer call sites now use the fixed native
  observer (`RILL_XRAY_AGENT_OBSERVER` override for tests); no Python observer
  fallback.
- **D06**: Host Contract v2 hashes the integration surface plus the release
  surface (`7169f3ab…`); generator/verifier enforce schema-specific surfaces.
- **D07**: the publish workflow validates the pin helper map against the
  canonical manifest and real helper bytes, ships the three helpers as Release
  assets of the same version, writes `release-manifest` schema 2 with
  `nativeHelpers`, and verifies both schemas for an existing Release. No
  release was created.
- **D08**: downstream tests were rewritten for the native reality (bundle
  layout, native observer/manage, real native runtime IPC lifecycle,
  manager→native delegation and fail-closed behaviour, helper-pin positive and
  negative bootstrap cases, native durable uninstall intent).

## 5. C01 — automation lifecycle

Both syncs only report drift from the semantic digest, keep a single automation
PR per digest (newer supersedes older, closing and deleting the branch) and
prune automation branches with no open PR. Resume is a reviewed main commit that
sets `enabled: true` after both mains carry the final pair.

## 6. Merge order actually executed

1. Agent #33 interlock → `cf60252`; Xray #186 interlock.
2. Xray #187 host release surface, Pin v2 writer, Host Contract v2 → `a711290`.
3. Agent #32 (A01/A02/A03/A04 + anchor + C01) → `51ab696`.
4. Xray re-pin to `41a9509` (bundle `99938ee6`, payload bytes unchanged) + Pin v2
   + D08 tests → #189 → Xray `15a711e4`.
5. Agent #34 sets `enabled: true` after both mains carry the final pair →
   `41a9509`; the Xray pin commit carries the same switch.

## 7. Final evidence

| Gate | Result |
|---|---|
| Agent Zig Native (incl. A02 real Xray/systemd) | SUCCESS — run 49912573455 |
| Agent Source Gates | SUCCESS — run 49912573675 |
| Agent PID1 Systemd | SUCCESS — run 49912573524 |
| Xray Test Install (24 checks incl. rill-qualification, five-mode, install matrix) | SUCCESS — run 49849514310 on the native payload PR |

## 8. Workflow runs

Green on head `9e6badd` (PR #32, squash-merged as `51ab696`, so the gate tree is
the main tree). Only retriggers, the interpreter-free image retry and this
ledger awaited those results; no product byte changed after the green run.

| Workflow | Run | Jobs |
|---|---|---|
| `zig-native.yml` | [49912573455](https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49912573455) | 12/12 SUCCESS, incl. `Real Xray + systemd apply/recovery (debian12 PID1)` |
| `source-gates` | [49912573675](https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49912573675) | SUCCESS |
| `pid1-systemd.yml` | [49912573524](https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49912573524) | SUCCESS |

The first fully green attempt of the same code was 49884115471 (13/13), taken
before the ledger-only commit; two later attempts failed on the Docker Hub token
endpoint (429/401) before any product check ran.

A02 output on that run: real Xray 26.11.9 under systemd PID1, apply commit with a
real restart and loopback SOCKS data-plane proof, SIGKILL mid-apply followed by a
recovery that restores the committed bytes/generation and restarts the real
service, and a deliberately broken restart that keeps
`rollbackUnverified` + `recovery_required` until the host is repaired and the
retry commits generation 2 — `A02 result: 45 passed, 0 failed` (the whole job,
including the 83-check native install suite that precedes it, is 126 PASS).

### Scheduled syncs after the resume

The fail-closed switch was flipped in both mains before these runs, and both
sync jobs actually executed (no skipped job, no branch, no PR):

| Repository | Run | Output |
|---|---|---|
| Agent `sync-xray-host-contract` | [49950843761](https://github.com/hello-yunshu/rill-xray-agent/actions/runs/49950843761) | `NO_CHANGE (audit metadata drift only: 686d65f6 -> 58fbc1a9 keeps host contract 7169f3ab)`, `PASS: Rill host contract matches install.sh source` |
| Xray `sync-rill-canonical` | [49946912831](https://github.com/hello-yunshu/Xray_bash_onekey/actions/runs/49946912831) | `NO_CHANGE` (pinned digest `fd64d8f8` = current, `pin_schema=2`) |

`58fbc1a9` is the translation-only Xray main that landed after the pin merge;
the host contract digest and the pinned canonical digest are unchanged, which is
exactly why neither run opened a PR. The interlock skip path itself was observed
earlier (run 49890943171: `interlock: success`, `sync: skipped`).

Xray gates on the native payload PR (#189) ran before the final Agent anchor:
24 checks SUCCESS (install matrix, minimal bootstrap, stats readout, true-fresh
modes, `integration`, `security-regression`, `rill-qualification`, `release-gate`)
with `release-candidate-gate` skipped by design (no release in this task). The
pin-only follow-up after the Agent merge re-runs the same workflows on the final
pair.
