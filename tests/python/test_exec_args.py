#!/usr/bin/env python3
#
# tests/python/test_exec_args.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""ExecStart resolution over `systemctl cat` output (main unit followed by drop-ins)."""

import unittest

from uos_diagnostics.detect import _exec_args


class ExecArgsTest(unittest.TestCase):
    def test_plain_unit(self):
        self.assertEqual(
            _exec_args("[Service]\nExecStart=/usr/bin/mongod --port 1\n"), ["/usr/bin/mongod", "--port", "1"]
        )

    def test_reset_and_override_in_a_drop_in(self):
        text = (
            "[Service]\nExecStart=/usr/bin/mongod --port 1\n\n# drop-in\n[Service]\nExecStart=\n"
            "ExecStart=/usr/bin/mongod --port 2\n"
        )
        self.assertEqual(_exec_args(text), ["/usr/bin/mongod", "--port", "2"])

    def test_reset_without_new_value_has_no_args(self):
        self.assertEqual(_exec_args("[Service]\nExecStart=/usr/bin/mongod --port 1\n[Service]\nExecStart=\n"), [])


if __name__ == "__main__":
    unittest.main()
