#!/usr/bin/env python3
#
# tests/python/test_rootfs.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""RootFS prefix confinement and path validation."""

import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from uos_diagnostics.detect import select_pg
from uos_diagnostics.rootfs import RootFS
from uos_diagnostics.textutil import is_abs_path


class ConfinementTest(unittest.TestCase):
    def test_dotdot_cannot_leave_the_prefix(self):
        fs = RootFS("/sim/root")
        for path in ("/../../etc/passwd", "/a/../../etc/passwd"):
            self.assertTrue(fs.path(path).startswith("/sim/root/"), path)
        self.assertEqual(fs.path("/a/b"), "/sim/root/a/b")

    def test_is_abs_path_rejects_dotdot_segments_only(self):
        self.assertFalse(is_abs_path("/a/../b"))
        self.assertFalse(is_abs_path("/.."))
        self.assertTrue(is_abs_path("/a/..b/c.."))
        self.assertFalse(is_abs_path("a/b"))


class UnreadablePathTest(unittest.TestCase):
    """Python 3.9 raises PermissionError from Path.is_file(); detection must never crash on it."""

    def test_unreadable_pg_version_does_not_raise(self):
        root = tempfile.mkdtemp(prefix="uosdiag-rootfs-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        for rel in ("usr/lib/postgresql/14/bin", "var/lib/postgresql/14/main"):
            Path(root, rel).mkdir(parents=True)
        Path(root, "usr/lib/postgresql/14/bin/postgres").write_text("")
        Path(root, "usr/lib/postgresql/14/bin/postgres").chmod(0o755)
        Path(root, "var/lib/postgresql/14/main/PG_VERSION").write_text("14\n")
        real_stat = Path.stat

        def deny(self, *args, **kwargs):
            if self.name == "PG_VERSION":
                raise PermissionError(13, "Permission denied", str(self))
            return real_stat(self, *args, **kwargs)

        fs = RootFS(root)
        with mock.patch.object(Path, "stat", deny):
            self.assertFalse(fs.is_file("/var/lib/postgresql/14/main/PG_VERSION"))
            sel, reason = select_pg(fs, lambda _unit: False)
        self.assertTrue(sel is not None or reason)


if __name__ == "__main__":
    unittest.main()
