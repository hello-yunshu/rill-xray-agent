# Xray_bash_onekey downstream handoff (read-only verification)

> **Status update (R2 closure, 2026-12-17):** sections 1.1-1.4 below are the
> original R1 handoff and are kept as history. The downstream owner has since
> implemented the helper pin, the native observer call sites, deletion-aware
> sync and the native test rewrites. The resulting clean-checkout / offline /
> recovery procedure is documented in section 5.

No downstream repository was modified, pushed, tagged or synchronized. The
following is the minimal compatibility work identified from a read-only clone
of `hello-yunshu/Xray_bash_onekey` main at
`e56d7134cbf3da0a9e564ef12952936b211aeb6f` (2026-12-16).

## 1. Required before releasing this Agent candidate downstream

### 1.1 Native bootstrap helper pin

`rill_xray_agent_bootstrap.sh` deliberately has no Python fallback and requires
an independently trusted native helper:

- `RILL_XRAY_AGENT_HELPER_FILE=<static install helper>` and
  `RILL_XRAY_AGENT_HELPER_SHA256=<external pin>`, or
- `RILL_XRAY_AGENT_INSTALL_HELPER=<path>` only when the caller independently
  established the helper's identity.

The existing `rxa_release_bundle_install()` in `install.sh` verifies only the
bundle SHA, extracts with system `tar`, and then calls the bootstrap with just
`RILL_XRAY_AGENT_BUNDLE_FILE` / `RILL_XRAY_AGENT_BUNDLE_SHA256`. That path fails
closed with exit 64 until it also supplies the helper.

Minimal downstream change:

1. Publish the three `rill-xray-agent-install` binaries as immutable release
   assets (or an equivalent per-release checksum manifest covered by the same
   trust channel as the bundle SHA).
2. Extend `RILL_CANONICAL_PIN.json` with a versioned `nativeHelpers` map:
   triple -> `{asset, sha256}`. Keep `schemaVersion` compatibility handling;
   old pins without this map must keep consuming old bundles.
3. In `rxa_release_bundle_install()`, download the helper for `uname -m`,
   verify its pinned SHA-256, then export
   `RILL_XRAY_AGENT_HELPER_FILE` / `RILL_XRAY_AGENT_HELPER_SHA256` to the
   bootstrap. For explicitly supplied local bundles, accept an explicitly
   supplied helper path/SHA from the existing test harness; never extract a
   helper from the same unverified bundle to authenticate that bundle.
4. `rxa_release_bundle_install()` currently extracts with system `tar` BEFORE
   invoking the bootstrap. That predates strict archive verification and must
   change for the new trust chain: after the outer bundle SHA check, fetch and
   verify the helper, then run
   `"$HELPER" bundle --file "$bundle" --sha256 "$expected" --extract "$tree"`
   and only then read `scripts/rill_xray_agent_install.sh`. The helper performs
   full member-name/type/allowlist/size/duplicate validation before extraction.
   Do not reintroduce a `tar -xzf` pre-extraction step "just to find the
   bootstrap"; the current top-level-directory check happens too late.
5. Update `.github/test/test_rill_bootstrap_delivery.sh`,
   `test_rill_upgrade_staged.sh` and CI install jobs to pass a helper pin.
   The Agent qualification script defaults to the checkout's built helper for
   test-side convenience; production callers must use the external pin.

### 1.2 Observer call sites

`install.sh` lines around 1289, 1295 and 1400 still invoke
`bash .../scripts/rill_xray_agent_observe.py`. Replace those calls with the
native observer at `/opt/rill-xray-agent/bin/rill-xray-agent-observer`
(or `${RILL_XRAY_AGENT_OBSERVER}` in tests). The file
`scripts/rill_xray_agent_observe.py` is intentionally deleted from the
canonical output.

The canonical manager/uninstall scripts in the Agent output already prefer the
native observer; no menu ABI changes are required.

### 1.3 Deletion-aware canonical sync

The Agent canonical tree now deletes:

- `rill_payload/python/` (entire implementation + rollback_bin),
- `rill_payload/bin/rill-xray-agent*` Python launchers,
- `scripts/rill_xray_agent_observe.py`.

`release_automation.py::apply_rill()` deletes stale candidates with
`stale.unlink()` without `missing_ok`. Re-running apply on an already-synced
worktree raises `FileNotFoundError`. Minimal fix:

```python
for stale in _canonical_stale_candidates(xray):
    if stale.relative_to(xray) not in expected:
        stale.unlink(missing_ok=True)
```

Remove empty owned directories if needed; do not broaden deletion beyond the
existing canonical candidate set.

### 1.4 Downstream tests that encode the Python implementation

The following host-owned checks need native equivalents (test-side Python may
remain): `.github/test/test_rill_xray_agent.sh`,
`test_rill_xray_agent_operational_intelligence.sh`,
`test_rill_xray_agent_uninstall.sh`,
`test_rill_uninstall_durability.sh`,
`test_rill_xray_agent_verify_modes.sh`. Replace `py_compile`, source grep and
fixture observer invocation with checks of the installed ELF, native observer
behavior and native manage/verify commands. Do not delete the security
assertions themselves.

## 2. Compatibility preserved

- CLI/IPC method names, schema version 3 envelopes, state paths, permissions,
  config schemaVersion 4, release gates and Runtime production arguments.
- Ordinary uninstall keeps config/state; purge removes all Agent state
  including `/var/lib/rill-xray-agent-rillml`.
- Previous immutable bundle `6efa596f…` was used successfully to roll back a
  native install, then switch to its Python implementation and upgrade forward
  again on Debian 12.

## 3. Verification status

- Canonical apply/byte verification is run only in `/tmp` isolated clones.
- No downstream PR, pin update, release, tag or sync trigger was created.
- Overall status is therefore `AGENT_NATIVE_READY /
  DOWNSTREAM_INTEGRATION_BLOCKED` until the helper-pin and observer call-site
  changes above are reviewed and applied by the downstream owner.

## 4. Re-check on 2026-12-16 (convergence round)

Read-only re-check against downstream `main` at
`9560f394f6d4bf02b9faf420590ac4ca0d2773a6` (GitHub contents API, nothing
written downstream):

| Item | Observed | Status |
|---|---|---|
| `repository_files/rill_integration/RILL_CANONICAL_PIN.json` | schemaVersion 1, `canonicalCommit` a3e929b, `canonicalDigest`, **no `nativeHelpers` map** | unchanged, still needs the helper pin |
| `install.sh` `rxa_release_bundle_install()` | verifies the bundle SHA, then `tar -xzf` **before** running the in-bundle bootstrap; exports only `RILL_XRAY_AGENT_BUNDLE_FILE`/`_SHA256` | must become verify-helper → verify-bundle → extract |
| `install.sh` Python observer calls | lines 1289, 1295, 1400 still invoke `$(rxa_agent_dir)/scripts/rill_xray_agent_observe.py` | that file is no longer shipped; must call the native observer |
| Release assets | bundle + `SHA256SUMS` only; no per-triple `rill-xray-agent-install` | needs the three helper assets before a new pin can be published |

Consequence: merging this candidate into `main` would update the canonical
payload while the downstream host still boots the removed Python observer, so
the automatic sync must not run until the downstream owner applies §1.1/§1.2.
Release order that is safe: publish helper assets + pin (downstream) → activate
`nativeHelpers` in `rxa_release_bundle_install()` → switch the observer call
sites → then sync the canonical payload.

## 5. Implemented downstream procedure (R2, 2026-12-17)

The trust chain is now implemented in `install.sh` (release surface) and in
`scripts/rill_xray_agent_bootstrap.sh`. Every expected digest comes from the
Canonical Pin v2 (`repository_files/rill_integration/RILL_CANONICAL_PIN.json`)
or from an equally explicit caller pin; no digest is recomputed from the file
about to be trusted.

### 5.1 Clean checkout (offline, no environment variables)

A checkout already carries the whole offline kit: the pinned bundle in
`assets/rill-xray-agent-xray-bundle.tar.gz`, the Canonical Pin, and the
per-architecture helper **inside** that pinned bundle.

```bash
git clone https://github.com/hello-yunshu/Xray_bash_onekey.git
cd Xray_bash_onekey
sudo bash install.sh          # 9) Rill Xray AI 运维助手 → 1) 安装 AI 判断引擎
```

`rxa_install_bootstrap` then:

1. maps `uname -m` to `x86_64-linux-musl`, `aarch64-linux-musl` or
   `arm-linux-musleabihf` (anything else is refused with the supported list);
2. reads `bundleSha256` from the pin and refuses a bundle whose bytes differ;
3. extracts `assets/zig/<triple>/bin/rill-xray-agent-install` from that already
   verified bundle into a private 0700 directory and checks its SHA-256 against
   `nativeHelpers[<triple>].sha256`;
4. hands the verified helper and both digests to the bootstrap script, which
   re-checks the helper (regular file, not a symlink, not group/other writable,
   executable, digest before exec) and lets the helper verify + unpack the
   bundle;
5. the extracted installer performs the real install. No network access happens
   in this path.

The run prints the helper that was actually used, for example:

```
使用已校验的 native helper：rill-xray-agent-install-x86_64-linux-musl (sha256 e2de9579…)
```

### 5.2 Offline kit for a host without the checkout

Copy the checkout (or `install.sh`, `scripts/rill_xray_agent_bootstrap.sh`,
`repository_files/rill_integration/RILL_CANONICAL_PIN.json` and `assets/`) and
run the same command with the network disabled. If a piece is missing the run
fails before executing anything and names the missing item:

| missing piece | message |
|---|---|
| bundle digest / pin | `缺少可信的 Rill bundle 摘要` |
| pin without this architecture | `Canonical Pin 缺少当前架构` |
| bundle without the helper member | `已校验的 Rill bundle 不包含 <triple> 的 helper` |
| helper without its digest | `必须同时提供外部可信的 RILL_XRAY_AGENT_HELPER_SHA256` |
| helper digest conflicting with the pin | `与 Canonical Pin 冲突` |
| unsupported CPU | `不支持的 CPU 架构` (lists x86_64/aarch64/armv7) |

Explicit pins are supported for a locally built (unreleased) payload:

```bash
sudo RILL_XRAY_AGENT_BUNDLE_SHA256=<sha256 of the local bundle> \
     RILL_XRAY_AGENT_HELPER_FILE=/path/to/rill-xray-agent-install-<triple> \
     RILL_XRAY_AGENT_HELPER_SHA256=<sha256 of that helper> \
     bash install.sh
```

Both values are external pins. `RILL_XRAY_AGENT_INSTALL_HELPER` is only an alias
for `RILL_XRAY_AGENT_HELPER_FILE`: it never waives the digest and is rejected
when it names a different file.

### 5.3 Failure recovery

Every refusal happens before the untrusted program runs and before the installed
payload is touched: the previous `/opt/rill-xray-agent` tree, the configuration
under `/etc/rill-xray-agent` and the running units stay exactly as they were.
To recover, fix the named piece and re-run the same command; a successful
install preserves the existing `config.json` (mode/route-assist/bounded-auto
settings are carried over).

### 5.4 Version routing

`rxa_release_channel` accepts only canonical `MAJOR.MINOR.PATCH` versions
(no leading zeros, no suffixes, no extra segments) and compares them in decimal
against `RILL_NATIVE_HELPER_MIN_VERSION` (also read by the release workflow, so
the floor cannot drift):

| version | channel |
|---|---|
| `< 3.3.7` (e.g. `3.3.6`) | documented legacy extraction path |
| `>= 3.3.7` (e.g. `3.3.7`, `3.3.10`, `3.4.0`, `4.0.0`) | trusted helper chain |
| non-canonical (`3.3.08`, `03.3.7`, `3.3`, `3.3.7-rc1`, empty, overlong) | hard error before download/unpack |

The local checkout path uses the native channel explicitly, because the payload
it carries is native regardless of the still-unbumped `shell_version`.

