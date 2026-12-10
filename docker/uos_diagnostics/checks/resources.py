#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/resources.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""System Resources: RAM (cgroup limit before host total) and free disk space."""

import re

from ..context import Context
from ..model import SPEC_DISK_MB, SPEC_RAM_MB, Section, fail, ok, unknown, warn

CGROUP_PATH_FIELD = 2  # path column of a /proc/self/cgroup line
DF_AVAILABLE_FIELD = 3  # available-space column of `df -Pk` output


def _memory(ctx: Context):
    cgroup = ctx.rootfs.read_text("/proc/self/cgroup") or ""
    cg_path = ""
    for line in cgroup.splitlines():
        fields = line.split(":")
        if fields[0] == "0" and len(fields) > CGROUP_PATH_FIELD:
            cg_path = fields[CGROUP_PATH_FIELD]
            break
    raw = ctx.rootfs.read_text(f"/sys/fs/cgroup{cg_path}/memory.max")
    mem_max = raw.rstrip("\n") if raw is not None else None
    meminfo = ctx.rootfs.read_text("/proc/meminfo") or ""
    match = re.search(r"^MemTotal:\s+([0-9]+)", meminfo, re.MULTILINE)
    host_mb = str(int(match.group(1)) // 1024) if match else ""
    if mem_max is None:
        return None, "", None, host_mb
    if mem_max == "max":
        return (int(host_mb) if host_mb.isdigit() else None), "host total, no container limit set", mem_max, host_mb
    return (int(mem_max) // 1024 // 1024 if mem_max.isdigit() else None), "container limit", mem_max, host_mb


def build(ctx: Context) -> Section:
    cfg = ctx.config
    rows = [warn(name, note) for name, note in cfg.env_notes]

    mem_mb, source, mem_max, host_mb = _memory(ctx)
    if mem_mb is None and mem_max is None:
        rows.append(
            unknown(
                "RAM",
                "container memory limit unknown (memory.max unreadable, host MemTotal %s MB)" % (host_mb or "unknown"),
            )
        )
    elif mem_mb is None:
        rows.append(unknown("RAM", f"memory size unknown (memory.max='{mem_max}', MemTotal='{host_mb}')"))
    elif mem_mb < SPEC_RAM_MB:
        rows.append(
            fail("RAM", f"{mem_mb} MB ({source}) — below official minimum of {SPEC_RAM_MB} MB").hint(
                "Increase the container memory limit or add more host RAM."
            )
        )
    elif mem_mb < cfg.warn_ram_mb:
        rows.append(
            warn("RAM", f"{mem_mb} MB ({source}) — meets spec minimum, OOM-prone under load").hint(
                "MongoDB + PostgreSQL + RabbitMQ + JVM often exceed 2 GB. Recommend ≥3 GB."
            )
        )
    else:
        rows.append(ok("RAM", f"{mem_mb} MB ({source})"))

    data_dir = cfg.data_dir if cfg.data_dir is not None else cfg.root + "/var/lib"
    result = ctx.runner.run(["df", "-P", "-k", data_dir])
    free_mb = None
    if result.ran:
        lines = result.stdout.splitlines()
        fields = lines[1].split() if len(lines) > 1 else []
        if len(fields) > DF_AVAILABLE_FIELD and fields[DF_AVAILABLE_FIELD].isdigit():
            free_mb = int(fields[DF_AVAILABLE_FIELD]) // 1024
    if free_mb is None:
        rows.append(
            unknown(
                "Disk",
                "free space on {} unknown (df {})".format(data_dir, result.reason or "returned no usable output"),
            )
        )
    elif free_mb < cfg.crit_disk_mb:
        rows.append(
            fail("Disk", f"{free_mb} MB free on {data_dir} — databases will degrade or stop").hint(
                "Free disk space immediately. MongoDB and PostgreSQL will corrupt data on full disk."
            )
        )
    elif free_mb < SPEC_DISK_MB:
        rows.append(
            warn("Disk", f"{free_mb} MB free on {data_dir} — spec recommends ≥{SPEC_DISK_MB} MB free").hint(
                "Official spec: at least 10 GB free. Monitor and expand before it runs out."
            )
        )
    else:
        rows.append(ok("Disk", f"{free_mb} MB free on {data_dir}"))
    return Section("System Resources  (spec: ≥2 GB RAM, ≥10 GB disk)", rows)
