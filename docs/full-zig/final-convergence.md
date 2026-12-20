# Rill Xray Agent final convergence ledger

> **Superseded identity note:** the digests in this ledger describe the
> 2026-12-16 convergence point. The current 1.0.0 release identity is in
> `docs/RELEASE_GATES.md` and `integrations/xray_bash_onekey/CANONICAL_MANIFEST.json`.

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
commit `f7a5562`, source digest `0763dab8` = `nativePayloads[*].sourceSha256`):
three targets, ten entrypoints each, static musl. Helper digests `e2de9579`,
`32f9a6e2`, `8556017e`.

Digest of record: the canonical digest this section originally quoted,
`ddab3e5a`, was an **intermediate** value — it was captured on the candidate
branch `b36d27d2` while the anchor/payload bytes were still being synced, so it
never described a merged tree. The machine-computed digest of the merged payload
was `fd64d8f8` (bundle `99938ee6` / 86 files), which is the value Pin v2 commit
`41a9509` recorded and the value both scheduled syncs later reported as
`NO_CHANGE`. R2 moved it once more to `12eaf162` (bundle `fb5e4d94`) without
touching any Zig source, so the three helper digests are unchanged. See §9.4.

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

## 9. R2 closure (2026-12-17)

Task: `Rill-Xray-Agent-Closure-R2-Goal.md`. Scope: R1 clean-checkout / offline
trust chain, R2 release-version routing, R3 ledger correction. No version bump
(`shell_version` stays `3.3.6`), no tag, no Release edit, no RillML/OpenWrt
change, and the Go refactor line (`develop/go-native`, PR #182) was untouched.

### 9.1 Baseline

| Item | Value |
|---|---|
| Agent `main` | `d034cc0f` (remote: `main` only) |
| Xray `main` | `58fbc1a9` |
| Xray Pin v2 | `canonicalCommit 41a95096`, `canonicalDigest fd64d8f8`, bundle `99938ee6` |
| Host Contract v2 | `7169f3ab` |
| Agent Zig Native run 49992387398 (on `d034cc0f`) | **failure** in `no-Python PID1 (debian12)`: `mkdir /tmp/rill-xray-agent.XXXX/tree: No such file or directory` — the private temp dir disappeared while the container booted. The same tree was green in 49988032657 / 49912573455, so this was an environment race, not a payload regression; the bootstrap now creates its workspace with `mkdir -p` + `chmod 700` so a remount cannot produce that diagnostic |

### 9.2 R2 — release-version routing (fixed)

- `rxa_version_canonical` / `rxa_version_lt` / `rxa_release_channel`: only
  canonical `MAJOR.MINOR.PATCH` (exactly three decimal segments, no leading
  zeros, no suffix, no whitespace, ≤ 9 digits per segment, ≤ 32 chars), compared
  with `10#` decimal arithmetic.
- An invalid version returns **2**; `rxa_release_bundle_install` and
  `rxa_reconcile_release` turn that into a hard error *before* any download or
  unpack. Previously `3.3.08` produced a Bash octal error (`value too great for
  base`) and the failing `(( ))` sent the native package down the legacy tar
  path.
- `publish-shell-version.yml` reads `RILL_NATIVE_HELPER_MIN_VERSION` from
  `install.sh` and applies the same canonical parse (previously a hardcoded
  `(3,3,7)` plus `int()` on raw segments).
- `test_rill_native_version_gate.sh`: 90 assertions — 3.3.6, 3.3.7, 3.3.8,
  3.3.10, 3.4.0, 4.0.0 routing; `3.3.08`, `03.3.7`, `3.3.07`, `3.3`, `3.3.7.1`,
  `3.3.7-rc1`, empty, spaces, `v3.3.7`, overlong rejected with rc 2; entry-level
  proof that no `curl`/`tar` is reached and the existing configuration is
  untouched; the documented 3.3.6 legacy path still installs end to end.

### 9.3 R1 — helper source and offline trust chain (fixed)

- A clean Xray checkout is the offline kit: pinned bundle
  (`assets/rill-xray-agent-xray-bundle.tar.gz`) + Canonical Pin v2. The expected
  bundle digest comes from the pin (or an explicit caller pin), never from the
  bundle; the per-architecture helper is extracted from the pin-verified bundle
  into a private `0700` directory and its SHA-256 is checked against
  `nativeHelpers[<triple>]` before it runs.
- Explicit pins must be independent: a helper without
  `RILL_XRAY_AGENT_HELPER_SHA256`, a digest that conflicts with the pin, a
  symlink, a group/other-writable file, a missing executable bit, a bundle
  without the helper member, an unknown architecture and a missing pin all fail
  closed before any untrusted program runs; the installed payload,
  configuration and units stay byte-identical.
- `RILL_XRAY_AGENT_INSTALL_HELPER` is now only an alias: it never waives the
  digest and is rejected when it names a different file than
  `RILL_XRAY_AGENT_HELPER_FILE` (“verify A, execute B”).
- A local native bundle is routed explicitly to the native channel, so the still
  unbumped `shell_version` cannot send it to the legacy extraction path.
- Real install gate (`clean-checkout-install`, debian12 systemd PID1, no
  interpreter in the image, `unshare -n`): clean checkout install, pinned helper
  recorded, units active, health ready, native observer/manage/root-policy,
  no Python files, reinstall through the installed manager preserving the
  configuration, tampered bundle / missing-architecture refused with the old
  service intact — **34 PASS, 0 FAIL**.
- Defects found and fixed by that gate (all in the delivered pair):
  1. the manager resolved `scripts_dir` from Xray and ran a missing/stale
     `rill_xray_agent_install.sh` (#37);
  2. the manager’s “install or repair” re-ran the installed installer without a
     `rill_payload` tree next to it (#38);
  3. a plain reinstall over live binaries failed with `ETXTBSY`; the bootstrap
     now selects the transactional `--upgrade` path when a payload exists;
  4. the release gate’s helper-byte check pointed at a `native/zig` path that
     never existed (would crash the first real publish) — now `assets/zig`;
  5. `PACKAGE_SHA256SUMS` generation pulled local-only directories
     (`.attachments`, worktrees) into the digest list.

### 9.4 R3 — ledger correction

A04 is corrected in place. `ddab3e5a` belonged to the candidate tree
`b36d27d2` before the anchor/payload sync, so it was an intermediate artifact and
not a merged identity; the merged payload computed `fd64d8f8` (bundle
`99938ee6`), which Pin v2 `41a9509` recorded, and R2 moved it to `12eaf162`
(bundle `fb5e4d94`) after the host-surface work. Helper digests stayed
`e2de9579 / 32f9a6e2 / 8556017e` because no Zig source changed. Every digest in
this ledger is produced by `scripts/build_canonical_manifest.py`; none is
hand-written.
`PACKAGE_SHA256SUMS` is regenerated from the tree with the repository ignore set
(414 entries) rather than hand-edited.

### 9.5 Merge order actually executed

1. Agent #36 — bootstrap pin hardening + downstream/offline docs → `f536e05`
2. Agent #37 — manager script resolution → `c645cf6`
3. Agent #38 — manager install route → `db8d984`
4. Xray #191 — version gate, checkout pin trust chain, four test files + CI
   wiring, publish-gate fix, Host Contract `9789b28a`, payload/pin through
   `db8d984` → `6ea7fa75`
5. Agent #39 — Host Contract sync `9789b28a` → `65e799e`
6. Xray #193 — canonical re-pin `12eaf162` / bundle `fb5e4d94` / commit
   `65e799e` → `902c607`
7. This ledger update (documents only; it does not touch the canonical payload,
   so the pin above stays valid)

### 9.6 Final evidence

| Gate | Result |
|---|---|
| Agent Zig Native (13 jobs incl. A02 real Xray+systemd, no-Python PID1, QEMU armv7) | SUCCESS on `b9ba687` (run 50044819901) and again on `65e799e` |
| Agent Source Gates | SUCCESS on `b9ba687` (run 50044819820) |
| Agent PID1 Systemd | SUCCESS on `b9ba687` (run 50044819798) |
| Xray Rill Xray Agent (integration + clean-checkout PID1 install 34/0) | SUCCESS on `dea5ba9` (run 50033143030) |
| Xray Test Install (24 checks) | SUCCESS on `dea5ba9` (run 50033143142) |
| Agent `main` after merge (product tree) | SUCCESS on `b1d89be` — Zig Native 50064501052, Source Gates 50064501234, PID1 50064501059 |
| Xray `main` after re-pin | SUCCESS on `902c607` — Rill Xray Agent 50054133146, Test Install 50054133042 |

| Item | Final value |
|---|---|
| Agent `main` (product/canonical head) | `65e799e` — the following ledger commit is documents-only |
| Xray `main` | `902c607` |
| Xray Pin v2 | `canonicalCommit 65e799e`, `canonicalDigest 12eaf162`, bundle `fb5e4d94`, helpers `e2de9579 / 32f9a6e2 / 8556017e` |
| Host Contract v2 | `9789b28a` |
| Bidirectional sync | `check-rill-drift` → `changed=false`; Agent host-contract sync → `NO_CHANGE` |
| Release state | `shell_version 3.3.6`, no tag, no Release, CDN/API untouched |

### 9.7 Remaining risk

- The pinned payload is native while `shell_version` is still `3.3.6`. A host
  that installs from a checkout and later uses the installed menu **without** a
  checkout falls back to the documented 3.3.6 legacy Release path (the old
  published payload). That is the D01 compatibility rule, not a regression, and
  the next version bump (≥ 3.3.7) removes it.
- Real install evidence is x86_64 only (this sandbox has no root/systemd).
  aarch64/armv7 are covered by static digest checks of the frozen helpers plus
  the Agent QEMU armv7 payload job; no QEMU run exercises the Xray host path.
- The integration token cannot dispatch or re-run workflows, so every result
  cited here comes from a push-triggered run on the final commit of each branch.
