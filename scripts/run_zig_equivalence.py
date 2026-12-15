#!/usr/bin/env python3
"""Build (optionally) and run the Python-oracle vs Zig equivalence suite."""
from __future__ import annotations
import argparse
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ZIG = os.environ.get('ZIG_BIN', str(Path.home() / '.local/lib/python3.13/site-packages/ziglang/zig'))


def build() -> int:
    print(f'+ {ZIG} build (ReleaseSafe)', flush=True)
    return subprocess.run([ZIG, 'build'], cwd=ROOT / 'zig').returncode


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--build', action='store_true', help='build Zig binaries first')
    parser.add_argument('--optimize', default=None, help='zig optimize mode (debug/safe/fast/small)')
    parser.add_argument('unittest_args', nargs='*')
    args = parser.parse_args()
    if args.build:
        rc = build()
        if rc:
            return rc
    env = dict(os.environ)
    env['PYTHONPATH'] = f'{ROOT}:{ROOT / "python"}'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    cmd = [sys.executable, '-m', 'unittest', '-v', 'test_equivalence']
    cmd += args.unittest_args
    print('+ ' + ' '.join(cmd), flush=True)
    return subprocess.run(cmd, cwd=ROOT / 'tests' / 'zig_equivalence', env=env).returncode


if __name__ == '__main__':
    raise SystemExit(main())
