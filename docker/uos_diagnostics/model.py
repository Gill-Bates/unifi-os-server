#!/usr/bin/env python3
#
# docker/uos_diagnostics/model.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Status model and result structures; the only place where findings are counted."""

import enum
from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Union

SPEC_RAM_MB = 2048
SPEC_DISK_MB = 10240
RESTART_WARN_N = 5


class Status(enum.Enum):
    OK = "OK"
    WARN = "WARN"
    FAIL = "FAIL"
    UNKNOWN = "UNKNOWN"
    NA = "N/A"


@dataclass
class Detail:
    kind: str  # "detail" | "hint" | "log" | "trailer"
    text: str


@dataclass
class CheckResult:
    status: Status
    label: str
    note: str = ""
    details: list[Detail] = field(default_factory=list)

    def hint(self, text: str) -> "CheckResult":
        self.details.append(Detail("hint", text))
        return self


@dataclass
class Fact:
    label: str
    value: str
    details: list[Detail] = field(default_factory=list)


@dataclass
class Section:
    title: str
    rows: list[Union[CheckResult, Fact]] = field(default_factory=list)
    kind: str = "table"  # "table" | "journal"


def ok(label: str, note: str = "") -> CheckResult:
    return CheckResult(Status.OK, label, note)


def warn(label: str, note: str = "") -> CheckResult:
    return CheckResult(Status.WARN, label, note)


def fail(label: str, note: str = "") -> CheckResult:
    return CheckResult(Status.FAIL, label, note)


def na(label: str, note: str = "") -> CheckResult:
    return CheckResult(Status.NA, label, "N/A — " + note if note else "N/A")


def unknown(label: str, reason: str) -> CheckResult:
    return CheckResult(Status.UNKNOWN, label, "NOT CHECKABLE — " + reason)


def count(sections: Iterable[Section]) -> tuple[int, int, int]:
    """Returns (failures, warnings, unknowns); UNKNOWN is its own counter and never OK."""
    failures = warnings = unknowns = 0
    for section in sections:
        for row in section.rows:
            if not isinstance(row, CheckResult):
                continue
            if row.status is Status.FAIL:
                failures += 1
            elif row.status is Status.WARN:
                warnings += 1
            elif row.status is Status.UNKNOWN:
                unknowns += 1
    return failures, warnings, unknowns
