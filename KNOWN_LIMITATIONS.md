# Known limitations and P2 backlog

Status: 1.0.1 candidate branch `trae/agent-23406c5f38a29615` (source/build commit
`2690256aaaddddeb0f3ce7b08bcd5de91509dff0`). This file records accepted P2
security hardening items and known limitations so they are not lost outside
the audit handoff. P0/P1 items are tracked in `docs/RELEASE_GATES.md`.

## P2 security backlog (reviewed 2026-12-20)

| ID | Area | Finding | Why it is P2 (not P0/P1) | Planned hardening |
| --- | --- | --- | --- | --- |
| KL-01 | IPC ACL / `rootResult` | `AccessControl.writePermitted` uses the same allowlist as reads; Runtime and Agent run as the same service UID, so a process already running as `rill-xray-agent` can connect to `runtime.sock` directly and bypass Agent's `ROOT_ONLY` check for `mode`. `rootResult` also has no separate write-permission check. | The service UID already owns runtime state, audit, route history and the apply spool. Root policy, root generation and root apply remain root-owned and release-gated (`routeAssist`/`boundedAuto` released=false). The bypass changes runtime shadow state/audit only, not root execution. | Add original-peer identity propagation (or a separate privileged socket/UID) and a distinct write ACL; gate `rootResult` explicitly. |
| KL-02 | `freshEpoch` | `manage.zig` checks `captured >= now - 3700` but has no future upper bound; a forward/backward clock jump could keep an observation considered fresh. | The observation file is root-owned in a root-owned `2750` directory and written by the root observer; an unprivileged peer cannot forge its timestamp. | Bound `captured <= now + skew` (e.g. 300 s) and add a clock-skew regression test. |
| KL-03 | Closed-ledger hash validation | `decisionIdHash` is used as a filename component without validating it is lowercase hex-64. | The runtime runs as `rill-xray-agent`; a tampered service-owned WAL/state file can only redirect reads/writes within paths writable by that same account (no root escalation). | Validate all ledger hashes as `[0-9a-f]{64}` before path construction and reject malformed mutations. |
| KL-04 | Backup directory mode | `backup.zig::createSecureDirs` creates missing output parents with mode `0777` (effective mode depends on umask). | `backup-create` is an operator CLI; default umask (`022`/`027`) yields non-world-writable directories. Only a `000` umask exposes a world-writable backup parent. | Create missing parents with `0700` or `0750` explicitly and test under umask `000`. |
| KL-05 | Route history locking | `RouteHistory.append`/`prune` have no cross-process lock; concurrent workers can lose an advisory plan/approve/reject entry or race a prune rewrite. | Route history is advisory, not the authoritative audit chain or apply gate; a lost plan fails closed (`unknown recommendation`) and cannot grant execution. | Serialize append/prune with the existing file-lock primitive and add a concurrent append regression test. |
| KL-06 | systemd `ReadWritePaths` | The production `rill-xray-agent-apply.service` lists `/etc/<host>/conf/xray` without the `-` prefix; if the host config directory is absent the unit fails with `226/NAMESPACE`. | This is fail-closed (no mutation can occur) and the managed Xray host always has the config directory. | Use `ReadWritePaths=-/etc/<host>/conf/xray` if missing-directory startup is desired; keep the apply-time `managed_config_missing` failure closed. |
| KL-07 | Uninstall boundaries | `rxa_uninstall_abort` always returns `1` instead of the host's exact non-zero code; `--purge` retry after a partial purge fails at the native marker when the manage binary is already gone; `uninstallIntent` append reads an existing path without an explicit final-component `O_NOFOLLOW` (rename still replaces a symlink, never its target). | Fail-closed behavior is preserved: failed markers never allow purge, symlinks are not overwritten through, and no root-only path is writable by the service account. | Preserve the exact host rc, make marker append symlink-safe with `O_NOFOLLOW`, and allow a verified already-purged terminal retry. |
| KL-08 | Other reviewed P2 hardening | `RuntimeState.load` does not validate `pending`/`completed` object types; `main_root-policy` root-dir guard is lexical; `rillml_consumer.runChild` timeout loop can spin if a descendant holds stdout/stderr open; `verify_static` hardcodes `released=false`; historical bench/log files contain low-sensitivity internal host/workspace names. | None grants privilege escalation or bypasses root-owned apply/generation gates; they are robustness/cleanup items. | Add schema validation, canonicalize the root-dir guard, add a deadline break in `runChild`, read release state from the manifest, and optionally scrub historical host metadata. |

## Non-security known limitations

- **12-hour soak on the exact candidate runtime: NOT RUN.** Earlier 60-minute
  soak evidence applies to older binaries; the candidate has unit, boundary
  fixture and short mixed-load benchmark evidence only.
- **Real bare-metal / VM qualification: NOT RUN** (Docker/QEMU scope only; the
  current sandbox has no Docker/QEMU/systemd).
- **ARM real hardware / full ARM systemd PID1: NOT RUN** (cross-builds are
  verified; QEMU install+IPC must be run in CI or a capable host).
- **Qualification evidence:** `qualification/QUALIFICATION_SUBJECT.json` is the
  generated native 1.0.1 subject; historical August 2026 Python logs remain in
  `qualification/` for provenance only. Docker/QEMU/real-host/12h soak on the
  exact 1.0.1 runtime are not yet run in this sandbox.
- **Historical EXTERNAL P0 (WAIVED / ACCEPTED_RISK):** orphan commit `52d7632`
  still serves `00_总执行提示词.md` by direct SHA; owner accepted the residual
  risk (no keys/credentials in the reviewed blob). See `docs/RELEASE_GATES.md`.
