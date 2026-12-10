#!/usr/bin/env python3
#
# tests/python/test_status_model.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Status model: counting, probe kinds never become OK/FAIL, real defects never become WARN or N/A."""

import unittest

from support import FakeRunner, SimTestCase, make_context, rows_of
from uos_diagnostics import checks
from uos_diagnostics.model import CheckResult, Fact, Section, Status, count, fail, na, ok, unknown, warn
from uos_diagnostics.probe import BUDGET, NOT_RUN, TIMEOUT, ProbeResult
from uos_diagnostics.render import make_palette, render_table


class CountingTest(unittest.TestCase):
    def test_fail_warn_and_unknown_have_separate_counters(self):
        section = Section("t", [ok("a"), warn("b"), fail("c"), unknown("d", "x"), na("e"), Fact("f", "v")])
        self.assertEqual(count([section]), (1, 1, 1))

    def test_unknown_carries_not_checkable_prefix_and_is_never_rendered_as_ok(self):
        row = unknown("Disk", "df timed out")
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertTrue(row.note.startswith("NOT CHECKABLE — "))
        text = render_table(Section("t", [row]), make_palette({}, False))
        self.assertNotIn("✔", text)
        self.assertIn("?  Disk", text)

    def test_na_and_fact_are_not_counted_and_not_ok_symbols(self):
        text = render_table(Section("t", [na("x", "n"), Fact("y", "v")]), make_palette({}, False))
        self.assertNotIn("✔", text)
        self.assertEqual(count([Section("t", [na("x"), Fact("y", "v")])]), (0, 0, 0))


class ProbeFailureTest(SimTestCase):
    """Every probe that did not complete yields UNKNOWN, never a statement about the system."""

    def _broken(self, kind):
        return FakeRunner(lambda _argv: ProbeResult(kind, reason=f"simulated {kind}"))

    def test_each_unavailable_probe_kind_yields_unknown_rows(self):
        for kind in (TIMEOUT, NOT_RUN, BUDGET):
            with self.subTest(kind=kind):
                ctx = make_context(self.sim, self._broken(kind))
                sections = {name: builder(ctx) for name, builder in checks.BUILDERS}
                self.assertEqual(rows_of(sections["resources"])["Disk"].status, Status.UNKNOWN)
                self.assertEqual(rows_of(sections["listeners"])["Listeners"].status, Status.UNKNOWN)
                self.assertEqual(rows_of(sections["configuration"])["Console model"].status, Status.UNKNOWN)
                self.assertEqual(rows_of(sections["postgresql"])["Databases"].status, Status.UNKNOWN)
                self.assertEqual(sections["journal"].rows[0].status, Status.UNKNOWN)
                for name in ("unifi-services", "supporting-services"):
                    statuses = [r.status for r in sections[name].rows]
                    self.assertNotIn(Status.OK, statuses)
                    self.assertNotIn(Status.FAIL, statuses)
                vol = [r for r in sections["volumes"].rows if isinstance(r, CheckResult)]
                self.assertTrue(all(r.status in (Status.UNKNOWN, Status.WARN) for r in vol))
                self.assertIn(Status.UNKNOWN, [r.status for r in vol])
                for section in sections.values():
                    for row in section.rows:
                        if isinstance(row, CheckResult) and row.status is Status.UNKNOWN:
                            self.assertNotIn("✔", row.note)

    def test_nonzero_exit_of_a_query_is_unknown_not_a_missing_database(self):
        self.sim.touch("pg/fail")
        result = self.sim.run()
        self.assertFalse(result.has("MISSING"))
        self.assertTrue(result.has("NOT CHECKABLE — psql query failed (exit status 2)"))
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_timeout_exit_code_of_a_query_is_unknown(self):
        self.sim.touch("pg/timeout")
        result = self.sim.run()
        self.assertFalse(result.has("MISSING"))
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))


class RealDefectTest(SimTestCase):
    REQUIRED = ("unifi-core", "unifi", "postgresql@14-apps", "unifi-mongodb", "rabbitmq-server", "nginx")

    def test_missing_required_unit_is_fail_never_warn_or_na(self):
        for unit in self.REQUIRED:
            with self.subTest(unit=unit):
                self.sim.remove("units/" + unit)
                result = self.sim.run()
                self.assertEqual(result.counts()[0], 1)
                self.assertTrue(result.line_with("unit not found").lstrip().startswith("✖"))
                self.sim.set_unit(unit)

    def test_inactive_and_failed_required_units_are_failures(self):
        for unit in self.REQUIRED:
            for state, enabled in (("inactive", "enabled"), ("inactive", "disabled"), ("failed", "enabled")):
                with self.subTest(unit=unit, state=state, enabled=enabled):
                    self.sim.set_unit(unit, state, enabled)
                    self.assertEqual(self.sim.run().counts()[0], 1)
                    self.sim.set_unit(unit)

    def test_missing_database_after_successful_query_is_fail(self):
        self.sim.set_unit("ucs-agent")
        self.sim.write("pg/databases", "ulp-go\nulp-go-syslog\nuid\nunifi-directory\n")
        result = self.sim.run()
        self.assertEqual(result.counts(), (1, 0))
        self.assertTrue(result.line_with("MISSING").lstrip().startswith("✖"))

    def test_missing_core_files_are_failures(self):
        self.sim.remove("usr/lib/version")
        self.sim.remove("data/uos_uuid")
        self.assertEqual(self.sim.run().counts(), (2, 0))

    def test_optional_unit_not_installed_is_na_without_counter(self):
        result = self.sim.run()
        self.assertTrue(result.line_with("not installed (optional component)").lstrip().startswith("·"))
        self.assertEqual(result.counts(), (0, 0))

    def test_optional_failed_unit_is_still_a_failure(self):
        self.sim.set_unit("ulp-go", "failed", "enabled")
        self.assertEqual(self.sim.run().counts(), (1, 0))


if __name__ == "__main__":
    unittest.main()
