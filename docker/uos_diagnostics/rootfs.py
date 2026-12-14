#!/usr/bin/env python3
#
# docker/uos_diagnostics/rootfs.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Maps absolute container paths under the (possibly simulated) root prefix."""

import os
import time
from collections.abc import Callable
from pathlib import Path
from typing import Optional


class ScanLimitError(Exception):
    """A bounded glob stopped at its entry cap or deadline; the result would be incomplete."""


class RootFS:
    def __init__(self, prefix: str = "") -> None:
        self.prefix = prefix

    def path(self, container_path: str) -> str:
        if self.prefix and ".." in container_path.split("/"):
            container_path = os.path.normpath("/" + container_path)  # '..' cannot climb above '/'
        return self.prefix + container_path

    def read_text(self, container_path: str, limit: Optional[int] = None) -> Optional[str]:
        try:
            with Path(self.path(container_path)).open("rb") as handle:
                data = handle.read() if limit is None else handle.read(limit)
        except OSError:
            return None
        return data.decode("utf-8", "replace")

    def owner(self, container_path: str) -> Optional[tuple[int, int]]:
        """Numeric (uid, gid) of the path itself, or None when it cannot be statted."""
        try:
            info = Path(self.path(container_path)).lstat()
        except OSError:
            return None
        return info.st_uid, info.st_gid

    def readlink(self, container_path: str) -> Optional[str]:
        try:
            return str(Path(self.path(container_path)).readlink())
        except OSError:
            return None

    def is_file(self, container_path: str) -> bool:
        return self._stat_ok(container_path, Path.is_file)

    def is_dir(self, container_path: str) -> bool:
        return self._stat_ok(container_path, Path.is_dir)

    def is_executable(self, container_path: str) -> bool:
        real = self.path(container_path)
        return self._stat_ok(container_path, Path.is_file) and os.access(real, os.X_OK)

    def _stat_ok(self, container_path: str, test: Callable[[Path], bool]) -> bool:
        # Python 3.9 raises PermissionError from is_file()/is_dir(); an unreadable path counts as absent.
        try:
            return test(Path(self.path(container_path)))
        except OSError:
            return False

    def glob(self, pattern: str, limit: Optional[int] = None, deadline: Optional[float] = None) -> list[str]:
        """Container paths matching the pattern, sorted; an unreadable directory yields no match.

        With limit or deadline (time.monotonic()) set, ScanLimitError is raised instead of a partial result.
        """
        base = Path(self.prefix or "/")
        found: list[Path] = []
        try:
            for item in base.glob(self.path(pattern)[len(self.prefix) :].lstrip("/")):
                if (limit is not None and len(found) >= limit) or (deadline is not None and time.monotonic() > deadline):
                    raise ScanLimitError(pattern)
                found.append(item)
        except OSError:
            return []
        return sorted("/" + item.relative_to(base).as_posix() for item in found)
