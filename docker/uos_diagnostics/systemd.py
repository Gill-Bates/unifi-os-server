#!/usr/bin/env python3
#
# docker/uos_diagnostics/systemd.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""systemctl client. The reachability latch closes only when systemctl cannot be executed or
ensure_reachable() finds systemd unreachable; a single timeout makes just that call UNKNOWN."""

import re
from dataclasses import dataclass
from typing import Optional

from .probe import NOT_RUN, ProbeResult, Runner

_DIGITS = re.compile(r"\A[0-9]+\Z")
_NO_UNIT = re.compile(r"No files found for ")


@dataclass
class UnitProbe:
    status: str  # "found" | "missing" | "unknown"
    state: str = ""
    reason: str = ""
    text: str = ""


class Systemd:
    def __init__(self, runner: Runner) -> None:
        self._runner = runner
        self.reachable = True
        self.reason = ""
        self._checked = False
        self._probing = False
        self._units: dict[str, UnitProbe] = {}

    def call(self, args: list[str], limit: Optional[int] = None) -> ProbeResult:
        if not self.reachable:
            return ProbeResult(NOT_RUN, reason=self.reason)
        result = self._runner.run(["systemctl", *args], limit)
        if not result.ran:
            reason = "systemctl " + result.reason
            if result.kind == NOT_RUN or self._probing:
                self.reachable = False
                self.reason = reason
            return ProbeResult(result.kind, reason=reason)
        return result

    def ensure_reachable(self) -> None:
        """Probes once: with systemd unreachable every per-unit result would be a false 'missing'."""
        if self._checked:
            return
        self._checked = True
        self._probing = True
        try:
            result = self.call(["is-system-running"])
        finally:
            self._probing = False
        if result.ran and result.rc != 0 and result.stdout in ("", "offline", "unknown"):
            self.reachable = False
            self.reason = f"systemctl cannot reach systemd (exit {result.rc})"

    def unit(self, name: str) -> UnitProbe:
        if name in self._units:
            return self._units[name]
        probe = self._probe(name)
        self._units[name] = probe
        return probe

    def _probe(self, name: str) -> UnitProbe:
        cat = self.call(["cat", name + ".service"])
        if not cat.ran:
            return UnitProbe("unknown", reason=cat.reason)
        if cat.rc != 0:
            if _NO_UNIT.search(cat.stderr):
                return UnitProbe("missing")
            return UnitProbe(
                "unknown", reason="systemctl cat failed (exit {}): {}".format(cat.rc, cat.stderr or "no error output")
            )
        active = self.call(["is-active", name])
        if not active.ran:
            return UnitProbe("unknown", reason=active.reason)
        return UnitProbe("found", state=active.stdout, text=cat.stdout)

    def is_active_quiet(self, name: str) -> tuple[Optional[bool], str]:
        """(True/False, "") or (None, reason) when the state cannot be determined."""
        result = self.call(["is-active", "--quiet", name])
        if not result.ran:
            return None, result.reason
        return result.rc == 0, ""

    def is_enabled(self, name: str) -> tuple[Optional[str], str]:
        result = self.call(["is-enabled", name])
        if not result.ran:
            return None, result.reason
        return result.stdout, ""

    def restarts(self, name: str) -> tuple[int, str]:
        """(count, "") or (0, reason) when the count cannot be determined."""
        result = self.call(["show", name, "-p", "NRestarts", "--value"])
        if not result.ran:
            return 0, result.reason
        if result.rc != 0:
            return 0, f"systemctl show exit status {result.rc}"
        if not _DIGITS.match(result.stdout):
            return 0, "systemctl show returned no restart count"
        return int(result.stdout), ""

    def properties(self, name: str, props: tuple[str, ...]) -> tuple[dict[str, str], str]:
        """({property: value}, "") from `systemctl show -p ...`, or ({}, reason) when it cannot be read."""
        result = self.call(["show", name, "-p", ",".join(props)])
        if not result.ran:
            return {}, result.reason
        if result.rc != 0:
            return {}, f"systemctl show exit status {result.rc}"
        values: dict[str, str] = {}
        for line in result.stdout.splitlines():
            key, sep, value = line.partition("=")
            if sep:
                values[key] = value.strip()
        return values, ""
