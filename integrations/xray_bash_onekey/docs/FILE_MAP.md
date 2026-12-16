# Files added to the host repository

- `scripts/rill_xray_agent_*.sh` (thin host adapters; business logic lives in
  the static Zig payload under `assets/zig/<triple>/bin/`)
- `assets/zig/<triple>/bin/rill-xray-agent-*` native entrypoints
- `systemd/rill-xray-agent-*`
- `rill_payload/`
- `assets/rill-xray-agent-xray-bundle.tar.gz`
- `.github/test/test_rill_xray_agent.sh`
- `.github/workflows/rill-xray-agent.yml`

`install.sh` is modified for the status header, menu item 9 and offline commands. The host's mandatory test workflow must invoke the new test; the separate workflow is supplementary.
