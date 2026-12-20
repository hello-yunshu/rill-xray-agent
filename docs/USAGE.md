# Usage

Rill Xray Agent 1.0.1 is a local-first observation and decision-support agent
for Xray hosts. This document is the user-facing manual; the developer
integration workflow is covered in [Developer / integration](#developer--integration).

## Install / integration entry

On an Xray host running the Xray Bash Onekey project, the agent is delivered
through the Xray-tied bootstrap and installer:

```bash
bash scripts/rill_xray_agent_bootstrap.sh
```

After installation the following paths exist:

| Path | Purpose |
| --- | --- |
| `/etc/rill-xray-agent/config.json` | committed host config (installed from the canonical `default.json`) |
| `/etc/rill-xray-agent/scripts/` | manager, install, verify, uninstall, observe, bootstrap scripts |
| `/opt/rill-xray-agent/` | Runtime, Agent and CLI payload |
| `/etc/systemd/system/rill-xray-agent-*.{service,path,timer}` | systemd units |
| `/run/rill-xray-agent/runtime.sock` | Runtime socket (operator-facing) |
| `/run/rill-xray-agent/agent.sock` | Agent socket (restricted method set) |
| `/var/lib/rill-xray-agent-xray/status/xray-observation.json` | sanitized observation snapshot |

Integration entry from the Xray script: main menu item `9)` opens the Rill
submenu; non-interactive flags are `--rill-agent`, `--rill-agent-status`,
`--rill-agent-safe-disable`, `--rill-agent-verify` and
`--rill-agent-uninstall`.

## Status

```bash
rill-xray-agent --json status
```

Returns mode, Runtime/Agent service activity, route stage and the safety
flags (`routeAssistEnabled=false`, `boundedAutoAllowed=false`).

## Health

```bash
rill-xray-agent --json health
```

Runtime health including WAL / audit / recovery state. Either the CLI or the
manager route `rxa_health` can be used for live checks.

## Snapshot

```bash
rill-xray-agent --json snapshot
```

Current decision lifecycle snapshot (pending / completed / closed ledger
summaries and audit head).

## Modes

```bash
rill-xray-agent mode observe-only   # default
rill-xray-agent mode normal
rill-xray-agent mode safe-disabled
```

Mode switching is a four-party transaction (config, Runtime WAL, systemd
units, observation snapshot) with rollback on any failure. `routeAssistEnabled`
stays false in every mode. In `safe-disabled` the Agent and observation units
are stopped; the Runtime stays up for live verification.

## Verify

```bash
rill-xray-agent --json health && /etc/rill-xray-agent/scripts/rill_xray_agent_verify.sh
```

or from the Xray menu (`--rill-agent-verify`). Verification covers config
defaults, Runtime WAL mode vs config mode, per-mode unit states, observation
freshness and per-mode socket rules.

## Uninstall

```bash
--rill-agent-uninstall
```

Durable two-phase uninstall: `prepare` persists an intent file, `abort`
keeps the host intact with a persisted aborted marker, `commit` writes a
durable `committed` marker before the purge removes the Runtime, units and
payload.

## Safe-disabled

`rill-xray-agent mode safe-disabled` stops the Agent and observer while the
Runtime remains active so the runtime state can be verified live. The agent
socket is refused while present (stale inode must never pass); the runtime
socket still connects.

## Paths

See the table in [Install / integration entry](#install--integration-entry).
State and audit live under `/var/lib/rill-xray-agent-runtime` (owned by the
Runtime) and `/var/lib/rill-xray-agent-root/transactions` (root-owned
transactions). `/var/lib/rill-xray-agent-xray/status` holds the sanitized
observation snapshot.

## Known limitations

- Real bare-metal / VM qualification: **NOT RUN**. Docker-only qualification
  was completed; no real-host claim is made.
- 12-hour soak on the current exact runtime (`b20bb440…`): **BLOCKED / NOT RUN**.
  Earlier 60-minute soak evidence was measured on older frozen binaries
  (`9e4cc266…`, `36fc3dee…`); the current binary has native unit, boundary and
  short-smoke evidence only. See `docs/RELEASE_GATES.md`.
- The production runtime and all operator/root entrypoints are static Zig
  binaries (`nativeRuntimeSupported=true`, `supportedRuntime=static-zig`).
  The retired Python reference implementation is gone from the tree; Python is
  used only by developer/acceptance tooling and is absent from the installed
  payload. Zig is needed only when building from source.
- Bootstrap requires an externally pinned native helper
  (`RILL_XRAY_AGENT_HELPER_FILE` + `RILL_XRAY_AGENT_HELPER_SHA256`, or an
  independently pre-verified `RILL_XRAY_AGENT_INSTALL_HELPER`). The alias never
  waives the digest, and every run re-checks the exact file it executes.
  A clean Xray checkout needs no pre-set variables: the pinned bundle and the
  Canonical Pin v2 it carries fix both digests, and the matching helper is taken
  from that pin-verified bundle (see
  `docs/full-zig/downstream-handoff.md` §5). Supplying only the bundle SHA, or
  any digest that conflicts with the pin, still fails closed.
- Public prompt orphan `00_总执行提示词.md` @ orphan commit `52d7632` remains
  retrievable by direct commit SHA (HTTP 200). **WAIVED / ACCEPTED_RISK**
  (owner decision 2026-12-20): the reviewed blob contains no keys or
  credentials; force-push/history rewrite, repository deletion and visibility
  changes are rejected. See `docs/RELEASE_GATES.md`.
- The agent never executes mode changes or Xray lifecycle actions beyond the
  explicit installed contract; configuration validation, reload, rollback and
  service lifecycle remain owned by the Xray host project.

## Developer / integration

For Xray repository integration, the `integrations/xray_bash_onekey/tools/`
tooling applies the canonical payload:

```bash
python3 /path/to/rill-xray-agent/integrations/xray_bash_onekey/tools/verify_repo.py .
python3 /path/to/rill-xray-agent/integrations/xray_bash_onekey/tools/apply_to_repo.py .
python3 /path/to/rill-xray-agent/integrations/xray_bash_onekey/tools/verify_repo.py . --post-integration
```

These are developer tools; end users do not run them on hosts.