#!/usr/bin/env python3
#
# tests/python/test_probe.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Runner (timeouts, budget, missing commands) and the systemd reachability latch."""

import os
import signal
import sys
import tempfile
import time
import unittest
from pathlib import Path

from support import FakeRunner
from uos_diagnostics.config import Config
from uos_diagnostics.probe import BUDGET, EXIT, NOT_RUN, OK, OUTPUT_CAP, TIMEOUT, TRUNCATED, ProbeResult, Runner
from uos_diagnostics.systemd import Systemd

ENV = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}


class RunnerTest(unittest.TestCase):
    def runner(self, **kw):
        return Runner(Config(**kw), ENV)

    def test_success_and_exit_codes(self):
        self.assertEqual(self.runner().run(["true"]).kind, OK)
        result = self.runner().run(["sh", "-c", "echo out; echo err >&2; exit 3"])
        self.assertEqual(
            (result.kind, result.rc, result.stdout, result.stderr, result.reason),
            (EXIT, 3, "out", "err", "exit status 3"),
        )

    def test_hanging_command_is_killed_after_the_limit(self):
        started = time.monotonic()
        result = self.runner(query_timeout=1).run(["sleep", "30"])
        self.assertEqual(result.kind, TIMEOUT)
        self.assertEqual(result.reason, "timed out after 1s")
        self.assertLess(time.monotonic() - started, 4)

    def test_process_group_is_killed_not_only_the_child(self):
        marker = str(Path(tempfile.mkdtemp(), "late"))
        result = self.runner(query_timeout=1).run(["sh", "-c", f"(sleep 2; touch {marker}) & sleep 30"])
        self.assertEqual(result.kind, TIMEOUT)
        time.sleep(2.5)
        self.assertFalse(Path(marker).exists())

    def test_child_ignoring_term_dies_when_parent_exits(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory, "late"))
            code = (
                "import os,signal,time\n"
                "if os.fork()==0:\n"
                " signal.signal(signal.SIGTERM,signal.SIG_IGN); time.sleep(2)\n"
                f" open({marker!r},'w').write('alive'); os._exit(0)\n"
                "time.sleep(30)"
            )
            result = self.runner(query_timeout=1).run([sys.executable, "-c", code])
            self.assertEqual(result.kind, TIMEOUT)
            time.sleep(2)
            self.assertFalse(Path(marker).exists())

    def test_exit_codes_are_the_commands_own(self):
        for code in (1, 124, 125, 137):
            with self.subTest(code=code):
                result = self.runner().run(["sh", "-c", f"exit {code}"])
                self.assertEqual((result.kind, result.rc, result.reason), (EXIT, code, f"exit status {code}"))
        self.assertEqual(self.runner().run(["sh", "-c", "exit 0"]).kind, OK)

    def test_real_timeout_is_a_timeout(self):
        self.assertEqual(self.runner(query_timeout=1).run(["sleep", "30"]).kind, TIMEOUT)

    def test_survivor_holding_the_pipe_does_not_stall_the_timeout(self):
        pidfile = str(Path(tempfile.mkdtemp(), "pid"))
        code = (
            f"import os,sys,time\nif os.fork()==0:\n os.setsid(); open({pidfile!r},'w').write(str(os.getpid()))\n"
            " time.sleep(20); sys.exit()\ntime.sleep(30)"
        )
        started = time.monotonic()
        try:
            result = self.runner(query_timeout=1).run([sys.executable, "-c", code])
            self.assertEqual(result.kind, TIMEOUT)
            self.assertLess(time.monotonic() - started, 5)
        finally:
            if Path(pidfile).exists():
                with Path(pidfile).open() as handle:
                    os.kill(int(handle.read()), signal.SIGKILL)

    def test_output_is_capped_without_deadlock(self):
        size = OUTPUT_CAP * 3
        code = f"import sys; sys.stdout.write('a'*{size}); sys.stderr.write('b'*{size})"
        result = self.runner(query_timeout=20).run([sys.executable, "-c", code])
        self.assertEqual(result.kind, OK)
        for text in (result.stdout, result.stderr):
            self.assertEqual(len(text), OUTPUT_CAP + len(TRUNCATED))
            self.assertTrue(text.endswith(TRUNCATED))

    def test_small_output_has_no_truncation_marker(self):
        self.assertNotIn("truncated", self.runner().run(["echo", "hi"]).stdout)

    def test_signal_death_is_not_run(self):
        result = self.runner().run(["sh", "-c", "kill -SEGV $$"])
        self.assertEqual(result.kind, NOT_RUN)
        self.assertIn("signal", result.reason)

    def test_missing_command(self):
        result = self.runner().run(["no-such-command-uosdiag"])
        self.assertEqual((result.kind, result.reason), (NOT_RUN, "could not be run (command not found)"))
        self.assertFalse(result.ran)

    def test_absolute_path_that_is_not_executable(self):
        with tempfile.NamedTemporaryFile() as handle:
            result = self.runner().run([handle.name])
        self.assertEqual(result.kind, NOT_RUN)
        self.assertIn("not executable", result.reason)

    def test_budget_exhausted_runs_nothing(self):
        marker = str(Path(tempfile.mkdtemp(), "ran"))
        now = [0.0]
        runner = Runner(Config(time_budget=10), ENV, clock=lambda: now[0])
        now[0] = 10.2
        result = runner.run(["touch", marker])
        self.assertEqual((result.kind, result.reason), (BUDGET, "time budget of 10s exhausted"))
        self.assertFalse(Path(marker).exists())

    def test_remaining_budget_caps_the_limit_without_rounding(self):
        now = [0.0]
        runner = Runner(Config(time_budget=10, query_timeout=5), ENV, clock=lambda: now[0])
        now[0] = 9.9
        result = runner.run(["sleep", "30"])
        self.assertEqual(result.reason, "timed out after 0.1s")

    def test_command_comes_from_path_first(self):
        directory = tempfile.mkdtemp()
        script = str(Path(directory, "probe-stub"))
        with Path(script).open("w") as handle:
            handle.write("#!/bin/sh\necho stub\n")
        Path(script).chmod(0o700)
        result = Runner(Config(), {"PATH": directory}).run(["probe-stub"])
        self.assertEqual(result.stdout, "stub")

    def test_output_is_decoded_leniently_and_trailing_newlines_stripped(self):
        result = self.runner().run(["printf", "a\\377b\\n\\n"])
        self.assertEqual(result.stdout, "a\ufffdb")


class SystemdLatchTest(unittest.TestCase):
    def test_single_timeout_is_unknown_for_that_call_only(self):
        def handler(argv):
            if argv[2] == "slow.service":
                return ProbeResult(TIMEOUT, reason="timed out after 5s")
            return ProbeResult(OK, 0, "x")

        systemd = Systemd(FakeRunner(handler))
        slow = systemd.unit("slow")
        self.assertEqual((slow.status, slow.reason), ("unknown", "systemctl timed out after 5s"))
        self.assertTrue(systemd.reachable)
        self.assertEqual(systemd.unit("other").status, "found")

    def test_command_that_cannot_run_latches_all_later_calls(self):
        runner = FakeRunner(lambda _argv: ProbeResult(NOT_RUN, reason="could not be run (command not found)"))
        systemd = Systemd(runner)
        self.assertEqual(systemd.unit("a").status, "unknown")
        self.assertEqual(systemd.unit("b").reason, "systemctl could not be run (command not found)")
        self.assertEqual(len(runner.calls), 1)
        self.assertFalse(systemd.reachable)

    def test_timeout_of_the_reachability_probe_latches(self):
        runner = FakeRunner(lambda _argv: ProbeResult(TIMEOUT, reason="timed out after 5s"))
        systemd = Systemd(runner)
        systemd.ensure_reachable()
        self.assertFalse(systemd.reachable)
        self.assertEqual(systemd.unit("a").reason, "systemctl timed out after 5s")
        self.assertEqual(len(runner.calls), 1)

    def test_cat_failure_is_missing_only_when_the_unit_is_proven_absent(self):
        def handler(argv):
            if argv[2] == "gone.service":
                return ProbeResult(EXIT, 1, "", "No files found for gone.service.", "exit status 1")
            return ProbeResult(EXIT, 1, "", "Failed to connect to bus: Permission denied", "exit status 1")

        systemd = Systemd(FakeRunner(handler))
        self.assertEqual(systemd.unit("gone").status, "missing")
        broken = systemd.unit("other")
        self.assertEqual(broken.status, "unknown")
        self.assertIn("Permission denied", broken.reason)

    def test_cannot_reach_systemd(self):
        runner = FakeRunner(lambda _argv: ProbeResult(EXIT, 1, "offline", "", "exit status 1"))
        systemd = Systemd(runner)
        systemd.ensure_reachable()
        self.assertFalse(systemd.reachable)
        self.assertEqual(systemd.reason, "systemctl cannot reach systemd (exit 1)")
        self.assertEqual(systemd.unit("x").status, "unknown")

    def test_degraded_system_is_still_reachable(self):
        runner = FakeRunner(lambda _argv: ProbeResult(EXIT, 1, "degraded", "", "exit status 1"))
        systemd = Systemd(runner)
        systemd.ensure_reachable()
        self.assertTrue(systemd.reachable)

    def test_unit_probe_outcomes(self):
        def handler(argv):
            sub, unit = argv[1], argv[2]
            if unit.startswith("gone"):
                return ProbeResult(EXIT, 1, "", f"No files found for {unit}.", "exit status 1")
            if sub == "cat":
                return ProbeResult(OK, 0, "[Unit]")
            return ProbeResult(EXIT, 3, "inactive", "", "exit status 3")

        systemd = Systemd(FakeRunner(handler))
        self.assertEqual(systemd.unit("gone.service").status, "missing")
        found = systemd.unit("present")
        self.assertEqual((found.status, found.state, found.text), ("found", "inactive", "[Unit]"))

    def test_restart_count_parsing(self):
        systemd = Systemd(FakeRunner(lambda _argv: ProbeResult(OK, 0, "7")))
        self.assertEqual(systemd.restarts("u"), (7, ""))
        for out in ("", "n/a"):
            systemd = Systemd(FakeRunner(lambda _argv, out=out: ProbeResult(OK, 0, out)))
            count, reason = systemd.restarts("u")
            self.assertEqual(count, 0)
            self.assertNotEqual(reason, "")
        systemd = Systemd(FakeRunner(lambda _argv: ProbeResult(EXIT, 1, "", "", "exit status 1")))
        self.assertNotEqual(systemd.restarts("u")[1], "")
        systemd = Systemd(FakeRunner(lambda _argv: ProbeResult(TIMEOUT, reason="timed out after 5s")))
        self.assertEqual(systemd.restarts("u")[0], 0)
        self.assertNotEqual(systemd.restarts("u")[1], "")


if __name__ == "__main__":
    unittest.main()
