#!/usr/bin/env python3
#
# tests/python/test_cli.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""End to end: exit codes, arguments, preflight, module entry point, timing under hanging commands."""

import contextlib
import io
import subprocess
import sys
import time
import unittest
from unittest import mock

from support import DOCKER, SimRoot, SimTestCase
from uos_diagnostics import cli


class InternalErrorTest(unittest.TestCase):
    def test_internal_exception_exits_70_with_traceback(self):

        err = io.StringIO()
        with (
            mock.patch.object(cli, "main", side_effect=RuntimeError("boom")),
            mock.patch("sys.stderr", err),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            rc = cli.run()
        self.assertEqual(rc, 70)
        self.assertIn("Traceback", err.getvalue())
        self.assertIn("RuntimeError: boom", err.getvalue())

    def test_failing_section_is_not_turned_into_an_unknown_row(self):

        sim = SimRoot()
        self.addCleanup(sim.cleanup)
        builders = [("broken", mock.Mock(side_effect=ValueError("x")))]
        with mock.patch.object(cli, "BUILDERS", builders), self.assertRaises(ValueError):
            cli.main([], sim.environ(), io.StringIO(), io.StringIO(), isatty=False)


class ExitCodeTest(SimTestCase):
    def test_healthy_6x_exits_zero(self):
        result = self.sim.run()
        self.assertEqual((result.rc, result.counts()), (0, (0, 0)))
        self.assertIn("All checks passed.", result.out)

    def test_warnings_and_failures_exit_one(self):
        self.sim.write("data/unifi/data/system.properties", "foo=bar\n")
        self.assertEqual((self.sim.run().rc, self.sim.run().counts()), (1, (0, 1)))
        self.sim.remove("units/nginx")
        self.assertEqual(self.sim.run().rc, 1)

    def test_every_section_is_rendered(self):
        out = self.sim.run().out
        for title in (
            "System Resources",
            "System",
            "Environment",
            "UniFi Services",
            "Supporting Services",
            "PostgreSQL Databases",
            "Network Listeners",
            "Bind-Mounts & Volume Paths",
            "Configuration",
            "Recent Errors",
        ):
            self.assertIn("▶ " + title, out)

    def test_help_and_unknown_argument(self):
        result = self.sim.run(args=("--help",))
        self.assertEqual(result.rc, 0)
        self.assertIn("usage: diagnostics", result.out)
        result = self.sim.run(args=("--json",))
        self.assertEqual(result.rc, 64)
        self.assertIn("diagnostics: unknown argument: --json", result.err)
        self.assertEqual(result.out, "")
        result = self.sim.run(args=("x\x1b[31m" + "y" * 80,))
        self.assertNotIn("\x1b", result.err.splitlines()[0])
        self.assertLessEqual(len(result.err.splitlines()[0]), len("diagnostics: unknown argument: ") + 40)


class PreflightTest(SimTestCase):
    def test_each_required_command_missing_exits_two(self):
        for tool in ("systemctl", "journalctl", "ss", "mountpoint", "df", "runuser"):
            with self.subTest(tool=tool):
                result = self.sim.run(without=(tool,))
                self.assertEqual(result.rc, 2)
                self.assertIn(f"Missing required tools: {tool}", result.out)
                self.assertNotIn("Failures", result.out)

    def test_several_missing_commands_are_all_named(self):
        result = self.sim.run(without=("ss", "df"))
        self.assertIn("Missing required tools: ss df", result.out)
        self.assertIn("https://github.com/Gill-Bates/unifi-os-server/issues", result.out)

    def test_optional_tools_may_be_missing(self):
        for tool in ("dpkg", "hostname", "mktemp", "timeout"):
            with self.subTest(tool=tool):
                result = self.sim.run(without=(tool,))
                self.assertEqual(result.rc, 0)


class TimingTest(SimTestCase):
    def test_all_probes_hanging_stays_within_the_budget(self):
        for rel in ("ctl/hang", "journal/hang", "ss.hang", "pg/hang"):
            self.sim.touch(rel)
        started = time.monotonic()
        result = self.sim.run(extra={"DIAGNOSTICS_QUERY_TIMEOUT": "1", "DIAGNOSTICS_TIME_BUDGET": "20"})
        self.assertLess(time.monotonic() - started, 20)
        self.assertEqual(result.counts()[0], 0)
        self.assertIn("Failures  :", result.out)


class ModuleEntryTest(SimTestCase):
    def run_module(self, *args, **env):
        return subprocess.run(
            [sys.executable, "-m", "uos_diagnostics", *list(args)],
            check=False,
            cwd=DOCKER,
            env=self.sim.environ(env),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=120,
        )

    def test_module_runs_the_tool(self):
        proc = self.run_module()
        self.assertEqual(proc.returncode, 0)
        self.assertIn("All checks passed.", proc.stdout.decode("utf-8"))

    def test_module_help_exits_zero(self):
        self.assertEqual(self.run_module("-h").returncode, 0)

    def test_sigterm_exits_143(self):
        self.sim.touch("ctl/hang")
        environ = self.sim.environ({"DIAGNOSTICS_QUERY_TIMEOUT": "30"})
        proc = subprocess.Popen(
            [sys.executable, "-m", "uos_diagnostics"],
            cwd=DOCKER,
            env=environ,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
        )
        time.sleep(1.5)
        proc.terminate()
        proc.communicate(timeout=30)
        self.assertEqual(proc.returncode, 143)


if __name__ == "__main__":
    unittest.main()
