# Test migration map (R3)

The Python reference implementation (`python/rill_xray_agent/`, 34 modules,
10 168 lines) and its 38 dedicated test modules were retired after the native
implementation became the only business path. This page maps what used to be
asserted to where it is asserted now, so no guarantee silently disappeared.

## Baseline taken before removal

| Check | Result |
| --- | --- |
| `zig build test` on `2b9b362` | 61 pass / 2 skip (63) |
| `python3 scripts/run_all_checks.py` on `2b9b362` | pass (54 Python modules, 414 sums, 86 manifest files, bundle `fb5e4d94`) |
| `PYTHONPATH=python pytest tests/zig_equivalence -q` | 11 passed — the locked Python implementation and the current Zig agreed on every differential case |

The differential run was the gate for deletion: it had to be green *before* the
reference tree was removed, and its deterministic cases (canonical JSON,
digest, UUID5) are pinned in `zig/src/tests.zig` plus the new
`zig/src/tests_migrated.zig`.

## Where each removed suite's behaviour lives now

| Removed (Python reference) | Native replacement |
| --- | --- |
| `test_route_analyzer`, `test_route_planner`, `test_route_policy_invariant`, `test_route_gate_open`, `test_route_shadow`, `test_route_topology`, `test_route_history`, `test_route_acl`, `test_route_executor` (153 tests) | `zig/src/tests_migrated.zig`: managed-rule identity, risk classes, auto eligibility, duplicate-key rejection, release-capability gating and the assist/auto effective-stage matrix. Dynamic apply/rollback stays in `tests/test_apply_native_blackbox.py` + the PID1 and real-Xray/systemd CI jobs |
| `test_root_policy`, `test_root_policy_cli`, `test_auto_policy`, `test_release_capabilities` (32) | `tests_migrated.zig` policy matrix (`featureStatus`, `evaluateRoute`, auto gates) + native root-policy/auto-evaluate entrypoints exercised by the apply black-box suite and PID1 install |
| `test_event_journal*` (4 modules), `test_operation_atomicity`, `test_operation_ledger_fault_matrix`, `test_wal_mutation_fence`, `test_reliability`, `test_closed_ledger`, `test_closed_feedback_replay` (≈60) | `zig/src/journal.zig`, `operation.zig`, `audit.zig`, `state.zig` unit tests (sequence/segment continuity, meta-ahead, torn tail) + `scripts/rx_boundaries.py` (capacity/pending/replay, 50 restart cycles) + the earlier 60-minute soak evidence for older binaries (not the current exact runtime) |
| `test_runtime`, `test_runtime_timeline`, `test_runtime_feedback_e2e`, `test_doctor`, `test_doctor_feedback`, `test_cli_dispatch` (≈25) | Native runtime IPC lifecycle in `tests/test_manage_native_contract.py`, `qualification/zig-ipc-client.py`, `scripts/rx_boundaries.py`, and the PID1/QEMU jobs that start the real ELF and speak the real protocol |
| `test_backup_security` | `zig/src/backup.zig` unit tests (archive limits, path/mode checks) + native uninstall/upgrade acceptance in the PID1 suite |
| `test_peer_credentials`, `test_agent_acl` | `zig/src/auth.zig` and `ipc.zig` unit tests (peer credentials, allowed-uid, method ACL) + native manage/observer IPC runs |
| `test_rillml_artifact`, `test_rillml_safety` | `zig/src/rillml.zig`, `rillml_consumer.zig` unit tests + `tests/test_rillml_native_consumer.py` (signed fixtures, TLS, failure paths) + the remote consumer CI job |
| `test_observer_transition_recovery` | `zig/src/observer.zig` checkpoint/recovery unit tests + rewritten `tests/test_observer_concurrency.py` (2 and 3 concurrent native observers, exactly-once journal, symlinked lock refused) |
| `test_installer_transaction`, `test_mode_transaction`, `test_legacy_closed_migration` | `qualification/zig-install.sh` inside real systemd PID1 (install, reinstall, upgrade, Zig→Zig switch, post-commit failure rollback, uninstall, purge) and `tests/test_update_guard.py` for shell candidate guards |
| `test_package_identity` | `scripts/verify_package_tree.py` + `scripts/verify_package_sums.py` + `scripts/verify_public_history_hygiene.py` |
| `tests/zig_equivalence` (harness + 11 cases) | differential evidence above; canonical JSON/digest/UUID5 pinned as fixed vectors in `zig/src/tests.zig` |

## Python that intentionally remains

| Path | Why it stays |
| --- | --- |
| `tests/rxa_test_support.py` | test-only canonical-JSON/digest/Ed25519 helpers so black-box tests can build fixtures and compute expectations without a second implementation |
| `scripts/*.py` | builders and gates: canonical manifest, deterministic bundle, package sums/tree, project memory, bench summary, schema validation, cross-repo sync/verify, soak/boundary drivers, payload size, qualification subject |
| `scripts/rillml_consumer_oracle/` | CI-only oracle for the remote stable-index gate: it independently fetches the signed index and verifies a real published RillML release, so the gate is not grading the product with the product. Never shipped; the product consumes RillML through `zig/src/rillml*.zig` |
| `qualification/*.py` | acceptance drivers executed inside CI containers (`zig-ipc-client`, `verify-native-identity`, `xray-systemd-apply`) |
| `integrations/xray_bash_onekey/tools/*.py` | downstream repository sync/verification tools consumed by Xray CI |

No Python file is installed, executed by systemd, or part of the canonical
bundle payload; the installer explicitly rejects `--impl python`.

## Running the current core suite

```bash
cd zig && zig build --release=safe && zig build test
cd .. && python3 scripts/run_all_checks.py
```

The removed code stays reachable through Git history (`2b9b362` and earlier);
nothing was copied into an archive directory.
