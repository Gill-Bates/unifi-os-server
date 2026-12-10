#!/usr/bin/env python3
#
# docker/uos_diagnostics/cli.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Argument parsing, preflight, section orchestration and exit codes (0, 1, 2, 64, 70, 130, 143)."""

import os
import shutil
import signal
import sys
import traceback
from collections.abc import Mapping
from typing import Optional, TextIO

from . import config as config_mod
from .checks import BUILDERS
from .context import Context
from .model import Section, count
from .probe import Runner
from .render import banner, make_palette, render_preflight, render_section, render_summary
from .rootfs import RootFS
from .systemd import Systemd
from .textutil import shorten

REQUIRED_COMMANDS = ["systemctl", "journalctl", "ss", "mountpoint", "df", "runuser"]

USAGE = """usage: diagnostics [-h|--help]

Checks resources, services, databases, listeners, volumes and configuration
of a UniFi OS Server container. Run it as: docker exec -it <container> diagnostics

Status of every row:
  OK       verified
  WARN     suspected problem, limitation or recommended action
  FAIL     proven malfunction
  UNKNOWN  not checkable; says nothing either way and is never counted as OK
  N/A      component not installed or not intended for this version
Detected units, listeners and data directories are shown as information only.
Exit codes: 0 all checks passed, 1 failures, warnings or unknown results,
2 required tools missing, 64 unknown argument, 70 internal error.

Colour priority (highest first):
  NO_COLOR (non-empty)  never colour
  FORCE_COLOR=1         colour, also without a terminal and with TERM=dumb
  terminal on stdout    colour, unless TERM=dumb
  otherwise             no colour

Environment (invalid values fall back to the default and raise a warning):
  DIAGNOSTICS_WARN_RAM_MB, DIAGNOSTICS_CRIT_DISK_MB   thresholds in MB
  DIAGNOSTICS_JOURNAL_MAX_LINES                       cap for the error journal read
  DIAGNOSTICS_QUERY_TIMEOUT, DIAGNOSTICS_TIME_BUDGET  seconds per query / for the whole run
  DIAGNOSTICS_DATA_DIR                                directory checked for free space
  DIAGNOSTICS_HEALTHCHECK                             readiness probe run first (default
                                                      /usr/local/bin/healthcheck)
  DIAGNOSTICS_ROOT                                    test hook, empty in normal use: prefixes
                                                      /proc, /sys, /data ... and also selects the
                                                      ubnt-tools and psql binaries under the prefix
"""


EX_SOFTWARE = 70


def main(
    argv: list[str],
    environ: Optional[Mapping[str, str]] = None,
    out: Optional[TextIO] = None,
    err: Optional[TextIO] = None,
    isatty: Optional[bool] = None,
) -> int:
    environ = os.environ if environ is None else environ
    out = sys.stdout if out is None else out
    err = sys.stderr if err is None else err
    for arg in argv:
        if arg in ("-h", "--help"):
            out.write(USAGE)
            return 0
        err.write(f"diagnostics: unknown argument: {shorten(arg)}\n")
        err.write(USAGE)
        return 64

    if isatty is None:
        isatty = out.isatty()
    palette = make_palette(environ, isatty)
    path = environ.get("PATH", os.defpath)
    missing = [tool for tool in REQUIRED_COMMANDS if shutil.which(tool, path=path) is None]
    if missing:
        out.write(render_preflight(missing, palette))
        return 2

    cfg = config_mod.load(environ)
    runner = Runner(cfg, environ)
    ctx = Context(cfg, environ, runner, RootFS(cfg.root), Systemd(runner))

    out.write(banner(palette, environ))
    sections: list[Section] = []
    for _name, builder in BUILDERS:
        section = builder(ctx)
        sections.append(section)
        out.write(render_section(section, palette))
        out.flush()
    failures, warnings, unknowns = count(sections)
    text, code = render_summary(failures, warnings, unknowns, palette)
    out.write(text)
    out.flush()
    return code


def _on_term(_signum: int, _frame: object) -> None:
    raise SystemExit(143)


def run() -> int:
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            reconfigure(encoding="utf-8", errors="replace")
    signal.signal(signal.SIGTERM, _on_term)
    try:
        return main(sys.argv[1:])
    except KeyboardInterrupt:
        return 130
    except BrokenPipeError:
        return 1
    except Exception:  # noqa: BLE001  # intentional catch-all: an internal error becomes exit 70, not a probe result
        sys.stdout.flush()
        sys.stderr.write(
            f"diagnostics: internal error (exit {EX_SOFTWARE}); this is a bug in the tool, not a finding:\n"
        )
        traceback.print_exc(file=sys.stderr)
        return EX_SOFTWARE
