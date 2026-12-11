#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/system.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""System: cgroup v2, PID 1, uptime and architecture."""

import platform

from ..context import Context
from ..model import Section, fail, ok, unknown, warn


def build(ctx: Context) -> Section:
    rows = []
    if ctx.rootfs.is_file("/sys/fs/cgroup/cgroup.controllers"):
        rows.append(ok("cgroup v2", "active"))
    else:
        rows.append(
            warn("cgroup v2", "not detected").hint(
                "Ensure Docker host uses cgroup v2 and 'cgroup: host' is set in compose."
            )
        )

    comm = ctx.rootfs.read_text("/proc/1/comm")
    pid1 = comm.rstrip("\n") if comm is not None else None
    if pid1 is None:
        rows.append(unknown("PID 1", "/proc/1/comm not readable — init system not determinable"))
    elif pid1 == "systemd":
        rows.append(ok("PID 1", "systemd"))
    else:
        rows.append(
            fail("PID 1", f"{pid1} (systemd expected)").hint(
                "Container did not start correctly. Check: docker logs <container>"
            )
        )

    uptime = ctx.runner.run(["uptime", "-p"])
    if uptime.ok and uptime.stdout:
        rows.append(ok("Uptime", uptime.stdout))
    else:
        why = uptime.reason or (f"exit status {uptime.rc}" if not uptime.ok else "no output")
        rows.append(unknown("Uptime", f"uptime failed ({why})"))
    dpkg = ctx.runner.run(["dpkg", "--print-architecture"])
    rows.append(ok("Architecture", dpkg.stdout if dpkg.ok and dpkg.stdout else platform.machine()))
    return Section("System", rows)
