#!/usr/bin/env python3
#
# tests/python/test_render.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Rendering: table layout, detail placement, sanitising, colour priority, banner, build.sh summary parsing."""

import re
import unittest

from support import SimTestCase
from uos_diagnostics.model import CheckResult, Detail, Fact, Section, Status, fail, ok, warn
from uos_diagnostics.render import make_palette, render_summary, render_table

PLAIN = make_palette({}, False)


class TableTest(unittest.TestCase):
    def test_widths_follow_the_longest_label_and_note(self):
        text = render_table(Section("Title", [ok("RAM", "8192 MB"), ok("A longer label", "x")]), PLAIN)
        lines = text.split("\n")
        self.assertEqual(lines[1], "▶ Title")
        self.assertEqual(lines[2], "       Check           Info")
        dashes = "-" * (len("A longer label") + len("8192 MB") + 10)
        self.assertEqual(lines[3], "  " + dashes)
        self.assertEqual(lines[4], "  ✔  RAM             8192 MB")

    def test_minimum_widths(self):
        lines = render_table(Section("T", [ok("a", "b")]), PLAIN).split("\n")
        self.assertEqual(lines[3], "  " + "-" * (5 + 4 + 10))
        self.assertEqual(lines[4], "  ✔  a      b")

    def test_hints_and_details_sit_directly_below_their_row(self):
        row = fail("Disk", "low")
        row.hint("Free space")
        row.details.append(Detail("detail", "extra"))
        row.details.append(Detail("log", "journal line"))
        lines = render_table(Section("T", [row, ok("Next", "fine")]), PLAIN).split("\n")
        i = next(n for n, line in enumerate(lines) if "✖  Disk" in line)
        self.assertEqual(lines[i + 1], "       💡 Free space")
        self.assertEqual(lines[i + 2], "          extra")
        self.assertEqual(lines[i + 3], "          │ journal line")
        self.assertIn("✔  Next", lines[i + 4])

    def test_symbols_per_status(self):
        rows = [
            ok("o"),
            warn("w"),
            fail("f"),
            CheckResult(Status.UNKNOWN, "u"),
            CheckResult(Status.NA, "n"),
            Fact("x", "v"),
        ]
        text = render_table(Section("T", rows), PLAIN)
        for symbol, label in (("✔", "o"), ("⚠", "w"), ("✖", "f"), ("?", "u"), ("·", "n"), ("·", "x")):
            self.assertRegex(text, rf"  {re.escape(symbol)}  {label} ")

    def test_control_characters_are_removed_from_notes_and_details(self):
        row = warn("w", "a\x1b[31mb\x07")
        row.hint("c\x1bd")
        text = render_table(Section("T", [row]), PLAIN)
        self.assertNotIn("\x1b", text)
        self.assertIn("ab", text.replace("[31m", ""))


class PaletteTest(unittest.TestCase):
    def test_priority_no_color_over_force_color_over_terminal(self):
        self.assertEqual(make_palette({"NO_COLOR": "1", "FORCE_COLOR": "1"}, True).R, "")
        self.assertNotEqual(make_palette({"FORCE_COLOR": "1", "TERM": "dumb"}, False).R, "")
        self.assertNotEqual(make_palette({"TERM": "xterm"}, True).R, "")
        self.assertEqual(make_palette({"TERM": "dumb"}, True).R, "")
        self.assertEqual(make_palette({}, False).R, "")
        self.assertEqual(make_palette({"NO_COLOR": ""}, True).R, "\033[0m")

    def test_forced_colour_uses_the_256_colour_palette(self):
        p = make_palette({"FORCE_COLOR": "1"}, False)
        self.assertEqual(
            (p.BLUE, p.GREEN, p.YELLOW, p.RED, p.GRAY, p.CYAN),
            ("\033[38;5;33m", "\033[38;5;35m", "\033[38;5;214m", "\033[38;5;196m", "\033[38;5;244m", "\033[38;5;45m"),
        )


class SummaryTest(unittest.TestCase):
    def test_exit_codes_and_texts(self):
        text, code = render_summary(0, 0, 0, PLAIN)
        self.assertEqual((code, "✔  All checks passed." in text), (0, True))
        text, code = render_summary(0, 2, 0, PLAIN)
        self.assertEqual(code, 1)
        self.assertIn("⚠  2 warning(s) — no hard failures.", text)
        text, code = render_summary(1, 2, 0, PLAIN)
        self.assertEqual(code, 1)
        self.assertIn("✖  1 failure(s), 2 warning(s), 0 unknown.", text)
        self.assertIn("Report: https://github.com/Gill-Bates/unifi-os-server/issues", text)

    def test_counter_lines_are_byte_compatible(self):
        text, _ = render_summary(3, 4, 5, PLAIN)
        self.assertIn("\n  Failures  : 3\n  Warnings  : 4\n  Unknown   : 5\n", text)

    def test_unknown_alone_is_never_clean(self):
        text, code = render_summary(0, 0, 2, PLAIN)
        self.assertEqual(code, 1)
        self.assertNotIn("All checks passed", text)
        self.assertIn("2 check(s) could not be verified", text)


class BuildParserContractTest(SimTestCase):
    """The exact expressions of docker/build.sh must read the uncoloured output."""

    def test_summary_is_parseable_and_unique(self):
        self.sim.remove("units/nginx")
        self.sim.write("data/unifi/data/system.properties", "foo=bar\n")
        out = self.sim.run().out
        self.assertEqual(len(re.findall(r"(Failures|Warnings)\s*:", out)), 2)
        self.assertEqual(len(re.findall(r"Unknown\s*:", out)), 1)
        failures = re.search(r".*Failures\s*:\s*([0-9]+).*", out).group(1)
        warnings = re.search(r".*Warnings\s*:\s*([0-9]+).*", out).group(1)
        self.assertEqual((failures, warnings), ("1", "1"))

    def test_no_colour_without_terminal(self):
        self.assertNotIn("\x1b", self.sim.run().out)

    def test_force_colour(self):
        self.assertIn("\x1b[", self.sim.run(extra={"FORCE_COLOR": "1"}).out)

    def test_banner_header(self):
        out = self.sim.run(extra={"UOS_SERVER_VERSION": "6.0.24"}).out
        for text in (
            "Diagnostics  https://github.com/Gill-Bates/unifi-os-server",
            "NOT affiliated with Ubiquiti Inc.",
            "Timestamp : ",
            "Container : ",
            "Image     : 6.0.24 (",
        ):
            self.assertIn(text, out)
        self.assertIn("|___/", out)


if __name__ == "__main__":
    unittest.main()
