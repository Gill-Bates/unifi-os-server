#!/usr/bin/env python3
#
# docker/uos_diagnostics/render.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Palette, banner, tables, journal section and summary; build.sh parses the summary lines."""

import datetime
import os
import socket
from collections.abc import Mapping
from dataclasses import dataclass

from .banner import BANNER_LINES
from .checks.journal import JOURNAL_WINDOW_MIN
from .model import Detail, Fact, Section, Status
from .textutil import strip_ctl

REPORT_URL = "https://github.com/Gill-Bates/unifi-os-server/issues"


@dataclass
class Palette:
    R: str = ""
    BOLD: str = ""
    DIM: str = ""
    BLUE: str = ""
    CYAN: str = ""
    GREEN: str = ""
    YELLOW: str = ""
    RED: str = ""
    GRAY: str = ""
    WHITE: str = ""


def make_palette(environ: Mapping[str, str], isatty: bool) -> Palette:
    """NO_COLOR (non-empty) > FORCE_COLOR=1 > terminal unless TERM=dumb > none."""
    if environ.get("NO_COLOR"):
        color = False
    elif environ.get("FORCE_COLOR") == "1":
        color = True
    else:
        color = isatty and environ.get("TERM", "") != "dumb"
    if not color:
        return Palette()
    return Palette(
        "\033[0m",
        "\033[1m",
        "\033[2m",
        "\033[38;5;33m",
        "\033[38;5;45m",
        "\033[38;5;35m",
        "\033[38;5;214m",
        "\033[38;5;196m",
        "\033[38;5;244m",
        "\033[97m",
    )


def _icon(row: object, p: Palette) -> tuple[str, str]:
    if isinstance(row, Fact):
        return "·", p.GRAY
    status = row.status
    return {
        Status.OK: ("✔", p.GREEN),
        Status.WARN: ("⚠", p.YELLOW),
        Status.FAIL: ("✖", p.RED),
        Status.UNKNOWN: ("?", p.YELLOW),
        Status.NA: ("·", p.GRAY),
    }[status]


def _detail_text(detail: Detail) -> str:
    prefix = {"hint": "💡 ", "log": "   │ ", "detail": "   ", "trailer": "   "}[detail.kind]
    return strip_ctl(prefix + detail.text)


def banner(p: Palette, environ: Mapping[str, str]) -> str:
    host = socket.gethostname() or "unknown"
    stamp = datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S %Z")
    out = [
        p.BLUE + p.BOLD + "\n".join(BANNER_LINES) + "\n" + p.R,
        f"  {p.GRAY}────────────────────────────────────────────────────{p.R}\n",
        f"  {p.DIM}Diagnostics{p.R}  {p.CYAN}https://github.com/Gill-Bates/unifi-os-server{p.R}\n",
        f"  {p.GRAY}────────────────────────────────────────────────────{p.R}\n\n",
        f"  {p.GRAY}⚠ This tool is NOT affiliated with Ubiquiti Inc.{p.R}\n",
        f"  {p.GRAY}   UniFi® is a registered trademark of Ubiquiti Inc.{p.R}\n\n",
        f"  {p.GRAY}Timestamp : {p.R}{p.CYAN}{stamp}{p.R}\n",
        f"  {p.GRAY}Container : {p.R}{p.WHITE}{host}{p.R}\n",
        "  {}Image     : {}{}{} ({}){}\n".format(
            p.GRAY, p.R, p.WHITE, environ.get("UOS_SERVER_VERSION") or "unknown", os.uname().machine, p.R
        ),
    ]
    return "".join(out)


def render_table(section: Section, p: Palette) -> str:
    rows = section.rows
    labels = [strip_ctl(r.label) for r in rows]
    notes = [strip_ctl(r.value if isinstance(r, Fact) else r.note) for r in rows]
    w_label = max([5] + [len(x) for x in labels])
    w_note = max([4] + [len(x) for x in notes])
    dashes = "-" * (w_label + w_note + 10)
    out = [
        f"\n{p.BLUE}{p.BOLD}▶ {section.title}{p.R}\n",
        f"{p.GRAY}       {'Check':<{w_label}}  Info{p.R}\n",
        f"{p.GRAY}  {dashes}{p.R}\n",
    ]
    for row, label, note in zip(rows, labels, notes):
        icon, color = _icon(row, p)
        out.append(f"  {color}{icon}{p.R}  {label:<{w_label}}  {p.DIM}{note}{p.R}\n")
        out.extend(f"  {p.CYAN}     {_detail_text(detail)}{p.R}\n" for detail in getattr(row, "details", []))
    out.append(f"{p.GRAY}  {dashes}{p.R}\n")
    return "".join(out)


def render_journal(section: Section, p: Palette) -> str:
    out = [
        f"\n{p.BLUE}{p.BOLD}▶ Recent Errors {p.DIM}(last {JOURNAL_WINDOW_MIN} min, all units){p.R}\n",
        f"{p.GRAY}  ──────────────────────────────────────────────{p.R}\n",
    ]
    result = section.rows[0]
    icon, color = _icon(result, p)
    note = strip_ctl(result.value if isinstance(result, Fact) else result.note)
    logs = [d for d in result.details if d.kind == "log"]
    trailers = [d for d in result.details if d.kind == "trailer"]
    hints = [d for d in result.details if d.kind == "hint"]
    if not logs:
        out.append(f"  {color}{icon}{p.R}  {note}\n")
        return "".join(out)
    out.append(f"  {color}{icon}{p.R}  {color}{note}{p.R}\n\n")
    out.extend(f"  {p.DIM}   │ {strip_ctl(detail.text)}{p.R}\n" for detail in logs)
    out.extend(f"\n  {p.GRAY}   {strip_ctl(detail.text)}{p.R}\n" for detail in trailers)
    out.append("\n")
    out.extend(f"  {p.CYAN}   💡 {strip_ctl(detail.text)}{p.R}\n" for detail in hints)
    return "".join(out)


def render_section(section: Section, p: Palette) -> str:
    return render_journal(section, p) if section.kind == "journal" else render_table(section, p)


def render_summary(failures: int, warnings: int, unknowns: int, p: Palette) -> tuple[str, int]:
    """Failures and Warnings lines are parsed by docker/build.sh; Unknown follows them."""
    rule = "════════════════════════════════════════════════════════"

    def line(name: str, value: int, color: str) -> str:
        return f"  {p.GRAY}{name}:{p.R} {(color if value else p.GREEN)}{p.BOLD}{value}{p.R}\n"

    out = [
        f"\n{p.GRAY}  {rule}{p.R}\n",
        line("Failures  ", failures, p.RED),
        line("Warnings  ", warnings, p.YELLOW),
        line("Unknown   ", unknowns, p.YELLOW),
        f"{p.GRAY}  {rule}{p.R}\n",
    ]
    if not failures and not warnings and not unknowns:
        out.append(f"\n  {p.GREEN}{p.BOLD}✔  All checks passed.{p.R}\n\n")
        return "".join(out), 0
    if not failures:
        if warnings:
            out.append(f"\n  {p.YELLOW}{p.BOLD}⚠  {warnings} warning(s) — no hard failures.{p.R}\n")
        else:
            out.append("\n")
        if unknowns:
            out.append(
                f"  {p.YELLOW}{p.BOLD}?  {unknowns} check(s) could not be verified"
                f" — no statement either way, not counted as OK.{p.R}\n"
            )
        out.append(f"  {p.DIM}   Review the rows above.{p.R}\n\n")
    else:
        out.append(f"\n  {p.RED}{p.BOLD}✖  {failures} failure(s), {warnings} warning(s), {unknowns} unknown.{p.R}\n")
        out.append(f"  {p.DIM}   Follow the 💡 hints above.{p.R}\n")
        out.append(f"  {p.CYAN}   Report: {REPORT_URL}{p.R}\n\n")
    return "".join(out), 1


def render_preflight(missing: list[str], p: Palette) -> str:
    return "{}{}✖  Missing required tools: {}{}\n   Report this with your architecture ({}) at:\n   {}\n".format(
        p.RED, p.BOLD, " ".join(missing), p.R, os.uname().machine, REPORT_URL
    )
