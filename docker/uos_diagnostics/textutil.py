#!/usr/bin/env python3
#
# docker/uos_diagnostics/textutil.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Sanitising helpers for text taken from logs, files and the environment."""

import re

_CTL = re.compile("[\x00-\x08\x0b-\x1f\x7f]")
MAX_PATH_LEN = 4096
_ABS_PATH = re.compile("\\A/[^\x00-\x1f\x7f]*\\Z")


def strip_ctl(text: str) -> str:
    """Removes ASCII control characters except tab and newline."""
    return _CTL.sub("", text)


def is_abs_path(value: str) -> bool:
    """Absolute path without control characters and without '..' segments (no escape from a root prefix)."""
    return len(value) <= MAX_PATH_LEN and _ABS_PATH.match(value) is not None and ".." not in value.split("/")


def shorten(value: str, limit: int = 40) -> str:
    return strip_ctl(value[:limit])
