#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/health.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Functional Health: CHECK lines of 'healthcheck' become rows; its exit status and RESULT line must agree."""

import os
import re
from pathlib import Path
from typing import Optional

from ..context import Context
from ..model import CheckResult, Section, fail, ok, unknown, warn
from ..textutil import strip_ctl

TITLE = "Functional Health  (same checks as 'healthcheck')"
_LINE = re.compile(r"\ACHECK[ \t]+([A-Za-z0-9._-]{1,40})[ \t]+([A-Z]+)[ \t]*(.*)\Z")
_RESULT = re.compile(r"\ARESULT[ \t]+([A-Z]+)[ \t]*\Z")
_EXPECTED_RESULT = {0: "PASS", 1: "FAIL", 2: "UNKNOWN"}
MAX_ROWS = 50
RUN_LIMIT = 30
RC_UNKNOWN = 2  # healthcheck exit status for "not determinable"
STARTING_PREFIX = "still starting"


def _state_row(ident: str, state: str, detail: str) -> CheckResult:
    if state == "OK":
        return ok(ident, detail)
    if state == "FAIL":
        # healthcheck exits 1 while systemd boots; that is not-ready-yet, not a broken system.
        if ident == "systemd" and detail.startswith(STARTING_PREFIX):
            return warn(ident, detail)
        return fail(ident, detail)
    if state == "UNKNOWN":
        return unknown(ident, detail)
    return unknown(ident, f"unrecognised state '{state}'")


def _parse(stdout: str) -> tuple[list[CheckResult], int, int, int, list[str]]:
    """Rows, FAIL count, non-OK-non-FAIL count, hidden CHECK lines and RESULT values of the output."""
    rows: list[CheckResult] = []
    n_fail = n_other = hidden = 0
    results: list[str] = []
    for line in stdout.splitlines():
        text = strip_ctl(line)
        res = _RESULT.match(text)
        if res:
            results.append(res.group(1))
            continue
        match = _LINE.match(text)
        if not match:
            continue
        ident, state, detail = match.group(1), match.group(2), match.group(3)
        if state == "FAIL":
            n_fail += 1
        elif state != "OK":
            n_other += 1
        if len(rows) >= MAX_ROWS:
            hidden += 1
            continue
        rows.append(_state_row(ident, state, detail))
    return rows, n_fail, n_other, hidden, results


def _exit_problems(rc: Optional[int], n_fail: int, n_other: int) -> list[str]:
    if rc == 0 and (n_fail or n_other):
        return [f"exit 0 but {n_fail + n_other} check(s) are not OK"]
    if rc == RC_UNKNOWN and n_fail:
        return ["exit 2 (not determinable) but a check reported FAIL"]
    if rc == RC_UNKNOWN and not n_other:
        return ["exit 2 (not determinable) but no check reported UNKNOWN"]
    return []


def _result_problems(rc: Optional[int], results: list[str]) -> list[str]:
    expected = _EXPECTED_RESULT.get(rc if rc is not None else -1)
    if not results:
        return ["no RESULT line"]
    if expected is not None and set(results) != {expected}:
        return ["RESULT line {} contradicts exit {}".format("/".join(sorted(set(results))), rc)]
    return []


def build(ctx: Context) -> Section:
    path = ctx.config.healthcheck
    if not (Path(path).is_file() and os.access(path, os.X_OK)):
        row = unknown("Readiness", f"healthcheck not executable: {path}")
        row.hint("Next: the image should ship it as /usr/local/bin/healthcheck; check the image version.")
        return Section(TITLE, [row])
    result = ctx.runner.run([path], RUN_LIMIT)
    if not result.ran:
        return Section(TITLE, [unknown("Readiness", f"healthcheck {result.reason}")])
    if result.rc is not None and result.rc > RC_UNKNOWN:
        return Section(TITLE, [unknown("Readiness", f"healthcheck exited with status {result.rc}")])
    rows, n_fail, n_other, hidden, results = _parse(result.stdout)
    if hidden:
        rows.append(unknown("Readiness", f"output truncated, {hidden} more CHECK lines not shown"))
    rc = result.rc
    if not rows:
        if rc == 1:
            rows.append(fail("Readiness", "healthcheck reports not ready (exit 1) without any CHECK line"))
        else:
            rows.append(unknown("Readiness", f"healthcheck printed no CHECK lines (exit {rc})"))
        return Section(TITLE, rows)
    if rc == 1 and not n_fail:
        rows.append(fail("Readiness", "healthcheck reports not ready (exit 1) without naming a failed check"))
    problems = _exit_problems(rc, n_fail, n_other) + _result_problems(rc, results)
    if problems:
        rows.append(unknown("Readiness", "healthcheck output inconsistent: " + "; ".join(problems)))
    return Section(TITLE, rows)
