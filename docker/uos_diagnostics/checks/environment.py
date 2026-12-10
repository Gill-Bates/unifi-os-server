#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/environment.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Environment detection: what runs here, shown as facts (no statement about health)."""

from ..context import Context
from ..model import Fact, Section


def build(ctx: Context) -> Section:
    env = ctx.environment()
    mongo = env.mongo
    version = (ctx.rootfs.read_text("/usr/lib/version", 4096) or "").strip()
    rows = [Fact("UniFi OS version", version.splitlines()[0] if version else "not detected")]
    if ctx.systemd.reachable:
        rows.append(Fact("systemd", "reachable"))
    else:
        rows.append(Fact("systemd", f"not reachable ({ctx.systemd.reason})"))
    rows.append(Fact("MongoDB unit", mongo.unit if mongo.unit_found else "not detected"))
    rows.append(Fact("MongoDB port", f"{mongo.port} ({mongo.port_source})" if mongo.port else "not detected"))
    rows.append(Fact("MongoDB data", f"{mongo.data_dir} ({mongo.data_source})" if mongo.data_dir else "not detected"))
    if env.pg_running:
        rows.extend(Fact(f"PostgreSQL {inst.name}", inst.describe()) for inst in env.pg_running)
    elif env.pg:
        rows.append(
            Fact("PostgreSQL instance", f"{env.pg.unit} · PG {env.pg.major} · {env.pg.data_dir} ({env.pg.source})")
        )
        rows.append(
            Fact(
                "PostgreSQL connection",
                env.pg_conn.describe()
                if env.pg_conn
                else "not derivable (no postmaster.pid, no usable postgresql.conf)",
            )
        )
    else:
        rows.append(Fact("PostgreSQL instance", f"not determinable ({env.pg_reason})"))
    rows.append(Fact("UniFi config path", "/var/lib/unifi" if ctx.rootfs.is_dir("/var/lib/unifi") else "absent"))
    return Section("Environment (detected)", rows)
