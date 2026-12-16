#!/usr/bin/env python3
"""Root-only isolated permission check for the native RillML consumer.

Run on the Linux test host through sudo. Creates a temporary group with the
production service name only if absent and removes it afterwards. All asset
traffic stays on the loopback TLS fixture supplied by the parent test module.
"""
import os
import stat
import subprocess
import unittest

# Reuse the fixture server/signing helpers, but invoke one command as root.
import test_rillml_native_consumer as native


class RootPermissionTest(native.NativeRillMLTest):
    def test_root_install_modes_and_group(self):
        if os.geteuid() != 0:
            self.skipTest("must run as root")
        group_existed = subprocess.run(
            ["getent", "group", "rill-xray-agent"], capture_output=True
        ).returncode == 0
        if not group_existed:
            subprocess.run(["groupadd", "--system", "rill-xray-agent"], check=True)
        try:
            script = b"#!/bin/sh\nexit 0\n"
            self.install_fixture(script=script)
            env = self.env()
            proc = subprocess.run(
                [native.NATIVE, "--rillml-root", str(self.root), "install"],
                env=env, text=True, capture_output=True, timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            # A second activation creates the previous-good rollback tree.
            proc = subprocess.run(
                [native.NATIVE, "--rillml-root", str(self.root), "install"],
                env=env, text=True, capture_output=True, timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            gid = int(subprocess.check_output(
                ["getent", "group", "rill-xray-agent"], text=True
            ).split(":")[2])
            expected = {
                self.root: 0o2750,
                self.root / "current": 0o2750,
                self.root / "rollback": 0o2750,
                self.root / "staging": 0o2750,
                self.root / "state.json": 0o640,
                self.root / ".lifecycle.lock": 0o640,
                self.root / "current" / "rill-runtime": 0o750,
                self.root / "rollback" / "rill-runtime": 0o750,
            }
            for path, mode in expected.items():
                st = path.stat()
                self.assertEqual(stat.S_IMODE(st.st_mode), mode, str(path))
                self.assertEqual(st.st_uid, 0, str(path))
                self.assertEqual(st.st_gid, gid, str(path))
        finally:
            if not group_existed:
                subprocess.run(["groupdel", "rill-xray-agent"], check=False)


# The class inherits the signed-fixture helpers, not the unprivileged matrix:
# those tests were already executed as the build user and contain root-only
# assertions (for example rootRequired). Keep this add-on to its single
# privileged permission case.
for _name in dir(RootPermissionTest):
    if _name.startswith("test_") and _name != "test_root_install_modes_and_group":
        setattr(RootPermissionTest, _name, None)


if __name__ == "__main__":
    unittest.main(verbosity=2)
