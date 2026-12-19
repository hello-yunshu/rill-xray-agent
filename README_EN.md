# Rill Xray Agent 1.0.1

> A local-first, fail-closed (disabled by default) observation and
> decision-support agent for Xray management hosts.
> The single business implementation is the native code under `zig/`: runtime,
> restricted agent, CLI, apply executor, observer, manager/installer, root
> policy and the RillML lifecycle. Target hosts need no Python, Zig or Rust.

[中文](./README.md) · [Usage](./docs/USAGE.md) · [Release gates](./docs/RELEASE_GATES.md) · [Test migration map](./docs/TEST_MIGRATION.md)

## What it is

Rill Xray Agent provides observation, audit and bounded decision support for
Xray hosts. It never takes ownership of the Xray configuration: validation,
reload, rollback and service lifecycle stay with the Xray host project.

## Secure defaults

- `observe-only` by default; route assist and bounded auto are off
- No configuration upload, no user key collection
- Every apply request is bound to the current generation, config digest and
  root-policy epoch; any mismatch fails closed

## Implementation and artifacts

| Component | Purpose |
| --- | --- |
| `zig/src/main_runtime.zig` | `rill-xray-agent-runtime`: state, audit chain, decision lifecycle |
| `zig/src/main_agent.zig` | `rill-xray-agent-agent`: restricted Unix-socket method set |
| `zig/src/main_cli.zig` | `rill-xray-agent`: `status` / `health` / `metrics` / `config` / `snapshot` / `mode` / `inspect` and the RillML lifecycle |
| `zig/src/main_apply.zig`, `main_observer.zig`, `main_manage.zig`, `main_install.zig`, `main_root-policy.zig`, `main_auto-evaluate.zig`, `main_rillml.zig` | remaining production entrypoints |
| `integrations/xray_bash_onekey/` | downstream (Xray_bash_onekey) integration source: payload scripts, systemd units, the canonical manifest and the frozen three-architecture assets |

`bin/` only forwards to a locally built native binary; there is no second
implementation behind it.

## Build and test

Zig 0.17.1 is required (CI verifies the download checksum).

```bash
cd zig
zig build --release=safe          # all production entrypoints for the host target
zig build -Dtarget=x86_64-linux-musl --release=safe
zig build test                    # native unit tests
```

Source and artifact gates (build first, or use the committed native payload):

```bash
python3 scripts/verify_package_tree.py
python3 scripts/verify_package_sums.py
python3 scripts/run_all_checks.py      # schema/integration/manifest/sums/bench
```

Python is a development and acceptance language only (manifest builders,
cross-repository sync, black-box test drivers). It is not part of install or
runtime; see [docs/TEST_MIGRATION.md](./docs/TEST_MIGRATION.md).

## Downstream sync

`integrations/xray_bash_onekey/` is the only generation source for
Xray_bash_onekey:

```bash
bash scripts/build_zig_targets.sh        # three-arch frozen assets (ZIG=...)
python3 scripts/sync_xray_payload.py        # payload mirrors + deterministic bundle
python3 scripts/build_canonical_manifest.py --check
python3 scripts/verify_zig_distribution.py --commit <sha> --assets integrations/xray_bash_onekey/assets/zig \
  --bundle integrations/xray_bash_onekey/assets/rill-xray-agent-xray-bundle.tar.gz --sha-file /tmp/bundle.sha
```

## Install entry

On an Xray host, install through the Xray Rill submenu (`9)`) or the
non-interactive flags `--rill-agent`, `--rill-agent-status`,
`--rill-agent-safe-disable`, `--rill-agent-verify`, `--rill-agent-uninstall`.
The install uses the Canonical Pin v2 verified native helper chain; see
[docs/USAGE.md](./docs/USAGE.md).

## Status

**1.0.1**. Release gates and qualification evidence are in
[docs/RELEASE_GATES.md](./docs/RELEASE_GATES.md); historical decisions live in
[docs/full-zig/final-convergence.md](./docs/full-zig/final-convergence.md).
