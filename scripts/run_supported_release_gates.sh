#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
python3 scripts/run_all_checks.py
command -v shellcheck >/dev/null || { echo 'ShellCheck required' >&2; exit 2; }
# bin/ now ships the native Zig payload (ELF) plus the Python operator CLI, so
# ShellCheck only covers the shell surface that the Xray host actually sources
# and executes. This matches the source-gates workflow.
shellcheck --exclude=SC1091 integrations/xray_bash_onekey/repository_files/scripts/*.sh
