#!/usr/bin/env python3
#
# tests/python/test_hints.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Crash-loop thresholds of the journal hints."""

import unittest

from uos_diagnostics.hints import global_hints, unit_hints
from uos_diagnostics.model import RESTART_WARN_N


class CrashLoopThresholdTest(unittest.TestCase):
    def test_both_functions_use_the_same_threshold(self):
        for n in (1, 4, 5, 10):
            line = f"Jan 1 host systemd[1]: foo.service: Scheduled restart job, restart counter is at {n}."
            with self.subTest(n=n):
                expected = n >= RESTART_WARN_N
                self.assertEqual(any("Crash loop" in h for h in unit_hints("foo", line)), expected)
                self.assertEqual(any("Crash loop" in h for h in global_hints(line)), expected)

    def test_global_hint_names_the_last_counter(self):
        text = "\n".join(f"x foo.service: Scheduled restart job, restart counter is at {n}." for n in (4, 7))
        self.assertIn("restarted 7x", global_hints(text)[0])


if __name__ == "__main__":
    unittest.main()
