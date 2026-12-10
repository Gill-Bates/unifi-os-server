#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/journal.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Recent Errors: error-level journal entries of the recent window, all units."""

from typing import Union

from ..context import Context
from ..hints import ERR_CLASS, NOISE, global_hints, info_hints
from ..model import CheckResult, Detail, Fact, Section, Status, ok, unknown, warn
from ..textutil import strip_ctl

TITLE = "Recent Errors"
JOURNAL_WINDOW_MIN = 15
MAX_LOG_LINES = 50
FULL_VIEW = f"journalctl -p err --since '{JOURNAL_WINDOW_MIN} min ago' --no-pager"


def _section(row: Union[CheckResult, Fact]) -> Section:
    return Section(TITLE, [row], kind="journal")


def build(ctx: Context) -> Section:
    active, reason = ctx.systemd.is_active_quiet("systemd-journald")
    if active is None:
        return _section(unknown("Journal", f"journald state unknown ({reason})"))
    if not active:
        return _section(warn("Journal", "journald not running — cannot read error log"))

    cfg = ctx.config
    result = ctx.runner.run(
        [
            "journalctl",
            "--since",
            f"{JOURNAL_WINDOW_MIN} minutes ago",
            "-p",
            "err..emerg",
            "-n",
            str(cfg.journal_max_lines),
            "--no-pager",
            "--output=short-iso",
        ],
        cfg.long_timeout,
    )
    if not result.ok:
        if not result.ran:
            why = f"NOT CHECKABLE: journalctl {result.reason}"
        else:
            lines = strip_ctl(result.stderr).splitlines()
            why = (lines[0] if lines else "") or "journalctl failed"
        return _section(CheckResult(Status.UNKNOWN, "Journal", f"Journal unavailable — error status unknown ({why})"))

    raw = result.stdout
    raw_count = len(raw.split("\n")) if raw else 0
    lines = [line for line in strip_ctl(raw).split("\n") if not NOISE.search(line)] if raw else []
    count = sum(1 for line in lines if line.strip())
    if count == 0:
        return _section(ok("Journal", f"No error-level journal entries in the last {JOURNAL_WINDOW_MIN} minutes"))

    capped = raw_count >= cfg.journal_max_lines
    classified = ERR_CLASS.search("\n".join(lines)) is not None
    known = [] if classified else info_hints("\n".join(lines))
    if classified:
        head = "error-level entries, matching a known problem class"
    elif known:
        head = "error-level entries, a known non-fatal condition among them (informational)"
    else:
        head = "error-level entries, none matching a known problem class (informational)"
    note = ("at least %d %s:" if capped else "%d %s:") % (count, head)
    row = warn("Journal", note) if classified else Fact("Journal", note)
    row.details += [Detail("log", line) for line in lines[:MAX_LOG_LINES]]
    if capped:
        row.details.append(
            Detail(
                "trailer",
                f"… at least {count} (journal read capped at {cfg.journal_max_lines} lines). Full view: {FULL_VIEW}",
            )
        )
    elif count > MAX_LOG_LINES:
        row.details.append(Detail("trailer", f"… {count} total. Full view: {FULL_VIEW}"))
    if classified:
        row.details += [Detail("hint", text) for text in global_hints("\n".join(lines))]
    row.details += [Detail("hint", text) for text in known]
    return _section(row)
