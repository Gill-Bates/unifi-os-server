#!/usr/bin/env python3
#
# docker/uos_diagnostics/config.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Configuration from the environment; invalid values fall back to the defaults with a note."""

import re
from collections.abc import Mapping
from dataclasses import dataclass, field
from typing import Optional

from .textutil import is_abs_path, shorten

DEFAULT_HEALTHCHECK = "/usr/local/bin/healthcheck"
_INT = re.compile(r"\A[0-9]{1,9}\Z")


@dataclass
class Config:
    root: str = ""
    warn_ram_mb: int = 3072
    crit_disk_mb: int = 2048
    journal_max_lines: int = 5000
    query_timeout: int = 5
    time_budget: int = 90
    data_dir: Optional[str] = None
    healthcheck: str = DEFAULT_HEALTHCHECK
    env_notes: list[tuple[str, str]] = field(default_factory=list)

    @property
    def long_timeout(self) -> int:
        return self.query_timeout * 3


def _num_env(
    environ: Mapping[str, str], notes: list[tuple[str, str]], var: str, default: int, bounds: tuple[int, int]
) -> int:
    low, high = bounds
    name = "DIAGNOSTICS_" + var
    raw = environ.get(name, "")
    if not raw:
        return default
    if _INT.match(raw) and low <= int(raw) <= high:
        return int(raw)
    notes.append(
        (
            name,
            f"invalid value '{shorten(raw)}' (expected an integer from {low} to {high}) — using default {default}",
        )
    )
    return default


def _path_env(environ: Mapping[str, str], notes: list[tuple[str, str]], name: str, fallback: str) -> str:
    """The variable's value, or "" with a note when it is not a safe absolute path."""
    raw = environ.get(name, "")
    if raw and not is_abs_path(raw):
        notes.append((name, f"invalid value (expected an absolute path without control characters) — using {fallback}"))
        return ""
    return raw


def load(environ: Mapping[str, str]) -> Config:
    cfg = Config()
    n = cfg.env_notes
    cfg.root = _path_env(environ, n, "DIAGNOSTICS_ROOT", "the real root").rstrip("/")
    cfg.healthcheck = _path_env(environ, n, "DIAGNOSTICS_HEALTHCHECK", "the default") or DEFAULT_HEALTHCHECK
    cfg.warn_ram_mb = _num_env(environ, n, "WARN_RAM_MB", cfg.warn_ram_mb, (1, 4194304))
    cfg.crit_disk_mb = _num_env(environ, n, "CRIT_DISK_MB", cfg.crit_disk_mb, (1, 4194304))
    cfg.journal_max_lines = _num_env(environ, n, "JOURNAL_MAX_LINES", cfg.journal_max_lines, (1, 1000000))
    cfg.query_timeout = _num_env(environ, n, "QUERY_TIMEOUT", cfg.query_timeout, (1, 60))
    cfg.time_budget = _num_env(environ, n, "TIME_BUDGET", cfg.time_budget, (1, 110))
    cfg.data_dir = _path_env(environ, n, "DIAGNOSTICS_DATA_DIR", "the default") or None
    return cfg
