#!/usr/bin/env python3
#
# docker/uos_diagnostics/probe.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Runs external commands with per-probe timeouts, a global time budget and no shell."""

import contextlib
import os
import selectors
import shutil
import signal
import subprocess
import time
from collections.abc import Mapping
from dataclasses import dataclass
from typing import Callable, Optional

from .config import Config

OK = "OK"  # exit status 0
EXIT = "EXIT"  # ran, non-zero exit status
TIMEOUT = "TIMEOUT"  # killed after the limit
NOT_RUN = "NOT_RUN"  # command missing, not executable, killed by a signal
BUDGET = "BUDGET"  # global time budget exhausted, nothing was executed


@dataclass
class ProbeResult:
    kind: str
    rc: Optional[int] = None
    stdout: str = ""
    stderr: str = ""
    reason: str = ""

    @property
    def ran(self) -> bool:
        """True when the command ran to completion; only then is its output a statement."""
        return self.kind in (OK, EXIT)

    @property
    def ok(self) -> bool:
        return self.kind == OK


OUTPUT_CAP = 1024 * 1024  # bytes kept per stream; the rest is read and dropped
TRUNCATED = f"\n[output truncated at {OUTPUT_CAP} bytes]"


def _text(data: bytes, truncated: bool = False) -> str:
    text = data.decode("utf-8", "replace").rstrip("\n")
    return text + TRUNCATED if truncated else text


def _collect(proc: "subprocess.Popen[bytes]", timeout: float) -> tuple[bytes, bytes, bool, bool]:
    """Reads both pipes up to OUTPUT_CAP each (draining the rest) and waits for exit within timeout."""
    deadline = time.monotonic() + timeout
    bufs: dict[int, bytearray] = {}
    cut: dict[int, bool] = {}
    with selectors.DefaultSelector() as sel:
        for name, pipe in (("out", proc.stdout), ("err", proc.stderr)):
            sel.register(pipe, selectors.EVENT_READ, name)
            bufs[name] = bytearray()
            cut[name] = False
        while sel.get_map():
            left = deadline - time.monotonic()
            if left <= 0:
                raise subprocess.TimeoutExpired(proc.args, timeout)
            for key, _ in sel.select(left):
                data = os.read(key.fd, 65536)
                if not data:
                    sel.unregister(key.fileobj)
                    continue
                buf = bufs[key.data]
                room = OUTPUT_CAP - len(buf)
                buf += data[:room]
                if len(data) > room:
                    cut[key.data] = True
    proc.wait(timeout=max(deadline - time.monotonic(), 0.001))
    return bytes(bufs["out"]), bytes(bufs["err"]), cut["out"], cut["err"]


def _outcome(rc: int, stdout: str, stderr: str) -> ProbeResult:
    if rc < 0:
        return ProbeResult(NOT_RUN, rc, stdout, stderr, f"could not be run (signal {-rc})")
    # No timeout wrapper is used, so every other exit code, 124 and 137 included, is the command's own.
    if rc == 0:
        return ProbeResult(OK, 0, stdout, stderr)
    return ProbeResult(EXIT, rc, stdout, stderr, f"exit status {rc}")


class Runner:
    def __init__(self, config: Config, environ: Mapping[str, str], clock: Callable[[], float] = time.monotonic) -> None:
        self._config = config
        self._environ = dict(environ)
        self._clock = clock
        self._start = clock()

    def _resolve(self, name: str) -> tuple[str, Optional[ProbeResult]]:
        if os.sep in name:
            return name, None
        exe = shutil.which(name, path=self._environ.get("PATH", os.defpath)) or ""
        if not exe:
            return "", ProbeResult(NOT_RUN, reason="could not be run (command not found)")
        return exe, None

    def _spawn(self, argv: list[str]) -> tuple[Optional["subprocess.Popen[bytes]"], Optional[ProbeResult]]:
        try:
            # Fixed argv list without a shell; diagnostics must run system commands.
            proc = subprocess.Popen(  # noqa: S603
                argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=self._environ,
                start_new_session=True,
            )
        except FileNotFoundError:
            return None, ProbeResult(NOT_RUN, reason="could not be run (command not found)")
        except PermissionError:
            return None, ProbeResult(NOT_RUN, reason="could not be run (not executable)")
        except OSError as exc:
            return None, ProbeResult(NOT_RUN, reason=f"could not be run ({exc.strerror or exc})")
        return proc, None

    def run(self, argv: list[str], limit: Optional[int] = None) -> ProbeResult:
        limit = limit or self._config.query_timeout
        left = self._config.time_budget - (self._clock() - self._start)
        timeout = min(limit, left)
        if timeout <= 0:
            return ProbeResult(BUDGET, reason=f"time budget of {self._config.time_budget}s exhausted")
        exe, failure = self._resolve(argv[0])
        if failure:
            return failure
        proc, failure = self._spawn([exe, *argv[1:]])
        if failure or proc is None:
            return failure or ProbeResult(NOT_RUN, reason="could not be run")
        try:
            try:
                out, err, out_cut, err_cut = _collect(proc, timeout)
            except subprocess.TimeoutExpired:
                self._terminate(proc)
                return ProbeResult(TIMEOUT, reason=f"timed out after {timeout:g}s")
        finally:
            for pipe in (proc.stdout, proc.stderr):
                if pipe is not None:
                    pipe.close()
        return _outcome(proc.returncode, _text(out, out_cut), _text(err, err_cut))

    @staticmethod
    def _terminate(proc: "subprocess.Popen[bytes]") -> None:
        with contextlib.suppress(OSError):
            os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        else:
            return
        with contextlib.suppress(OSError):
            os.killpg(proc.pid, signal.SIGKILL)
        # bounded: a process in uninterruptible sleep must not stall the budget
        with contextlib.suppress(subprocess.TimeoutExpired):
            proc.wait(timeout=1)
