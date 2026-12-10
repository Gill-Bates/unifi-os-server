#!/usr/bin/env python3
#
# tests/python/test_config.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Config defaults and environment validation."""

import unittest

from uos_diagnostics.config import Config, load

FIELDS = ("warn_ram_mb", "crit_disk_mb", "journal_max_lines", "query_timeout", "time_budget")


class ConfigTest(unittest.TestCase):
    def test_load_defaults_equal_dataclass_defaults(self):
        base, loaded = Config(), load({})
        for name in FIELDS:
            self.assertEqual(getattr(loaded, name), getattr(base, name), name)

    def test_invalid_number_falls_back_to_the_dataclass_default(self):
        cfg = load({"DIAGNOSTICS_QUERY_TIMEOUT": "abc"})
        self.assertEqual(cfg.query_timeout, Config().query_timeout)
        self.assertEqual(cfg.env_notes[0][0], "DIAGNOSTICS_QUERY_TIMEOUT")
        self.assertIn(f"using default {Config().query_timeout}", cfg.env_notes[0][1])

    def test_data_dir_is_validated_like_the_other_paths(self):
        cfg = load({"DIAGNOSTICS_DATA_DIR": "relative"})
        self.assertIsNone(cfg.data_dir)
        self.assertEqual(cfg.env_notes[0][0], "DIAGNOSTICS_DATA_DIR")
        self.assertEqual(load({"DIAGNOSTICS_DATA_DIR": "/data"}).data_dir, "/data")
        self.assertIsNone(load({"DIAGNOSTICS_DATA_DIR": "/a/../b"}).data_dir)


if __name__ == "__main__":
    unittest.main()
