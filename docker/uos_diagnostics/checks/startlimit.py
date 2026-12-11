#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/startlimit.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Units that systemd stopped restarting (Result=start-limit-hit). Read-only; recovery is a manual step."""

from ..context import Context
from ..model import CheckResult, Section, fail, ok, unknown

TITLE = "Start Limits"
MAX_UNITS = 20


def _hints(row: CheckResult, unit: str) -> CheckResult:
    row.hint(f"Seen: {unit} reached its start limit; systemd stopped restarting it after repeated quick failures.")
    row.hint("Possible cause: the fault behind the failed starts (for example a database that did not start) persists.")
    return row.hint(
        f"Next (manual, after the cause is fixed): systemctl reset-failed {unit}, then systemctl start {unit}."
    )


def build(ctx: Context) -> Section:
    ctx.systemd.ensure_reachable()
    listing = ctx.systemd.call(["--failed", "--plain", "--no-legend", "--no-pager"])
    if not listing.ok:
        why = listing.reason or f"exit status {listing.rc}"
        return Section(TITLE, [unknown("Failed units", f"{why} — start limits not checked")])
    units: list[str] = []
    for line in listing.stdout.splitlines():
        fields = line.replace("●", " ").replace("*", " ").split()
        if fields and fields[0].endswith((".service", ".socket", ".timer", ".mount")):
            units.append(fields[0])
    rows: list = []
    for unit in units[:MAX_UNITS]:
        props, reason = ctx.systemd.properties(unit, ("Result", "ActiveState"))
        if reason:
            rows.append(unknown(unit, f"Result not readable ({reason})"))
        elif props.get("Result") == "start-limit-hit":
            rows.append(_hints(fail(unit, f"start-limit-hit (ActiveState={props.get('ActiveState', '?')})"), unit))
    if len(units) > MAX_UNITS:
        rows.append(unknown("Failed units", f"only the first {MAX_UNITS} of {len(units)} failed units were checked"))
    elif not rows:
        note = f"none of {len(units)} failed unit(s) is in start-limit-hit" if units else "no failed unit"
        rows.append(ok("Failed units", note))
    return Section(TITLE, rows)
