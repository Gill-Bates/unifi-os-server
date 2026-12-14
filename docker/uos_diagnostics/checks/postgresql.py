#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/postgresql.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""PostgreSQL databases of the detected instance."""

import os
from typing import Optional, Union

from ..context import Context, Environment
from ..detect import NO_CLUSTER, NO_SERVER, SERVER_HINT, PgConnection, PgSelection
from ..model import CheckResult, Fact, Section, Status, fail, na, ok, unknown, warn
from ..running import PgInstance

# (database, owner unit that makes it optional when the unit is proven missing)
REQUIRED_DBS = [
    ("ulp-go", "ulp-go"),
    ("ulp-go-syslog", "ulp-go"),
    ("ucs-agent", "ucs-agent"),
    ("unifi-directory", "unifi-directory"),
    ("unifi-identity-update", ""),
]


def _same_dir(ctx: Context, reported: str, expected: str) -> bool:
    if reported.rstrip("/") == expected.rstrip("/"):
        return True
    return os.path.realpath(ctx.rootfs.path(reported)) == os.path.realpath(ctx.rootfs.path(expected))


Rows = list[Union[CheckResult, Fact]]
TITLE = "PostgreSQL Databases"
INIT_HINT = (
    "Seen: no initialized cluster. Possible cause: a new volume, or the upstream initialization did not finish. "
    "Next: check docker logs <container> and the service journal; do not delete data."
)
MISSING_DB_HINTS = (
    "Seen: a database needed by {owner} is absent. Possible cause: the service has not created it yet.",
    "Next: journalctl -u {owner} -n 50 and docker logs <container>; the service creates its own databases.",
)


def _no_instance_rows(env: Environment) -> Rows:
    """Rows for a missing selection, or [] when an instance was selected."""
    if env.pg is not None:
        return []
    if env.pg_reason.startswith(NO_CLUSTER):
        return [Fact("Instance", "none found"), fail("Cluster", env.pg_reason).hint(INIT_HINT)]
    if env.pg_reason.startswith(NO_SERVER):
        names = env.pg_reason[len(NO_SERVER) + 2 :].split(";")[0]
        return [
            Fact("Instance", f"cluster {names} (no matching server binaries)"),
            fail("Cluster", env.pg_reason).hint(SERVER_HINT),
        ]
    return [
        Fact("Instance", "not determinable"),
        unknown("Databases", "PostgreSQL version not determinable — database checks not executable"),
    ]


def _unready_row(ctx: Context, sel: PgSelection) -> Optional[CheckResult]:
    """The row that stops the database queries for the selected instance, or None when they can run."""
    if not ctx.rootfs.is_file(sel.data_dir + "/PG_VERSION"):
        return fail("Cluster", f"not initialized — {ctx.rootfs.path(sel.data_dir)}/PG_VERSION missing").hint(INIT_HINT)
    active, reason = ctx.systemd.is_active_quiet(sel.unit)
    if active is None:
        return unknown("Databases", f"PostgreSQL state unknown ({reason}) — database checks not executable")
    if not active:
        return warn("Databases", "PostgreSQL not running — skipped")
    return None


def _query_databases(
    ctx: Context, label: str, bin_dir: str, data_dir: str, conn: Optional[PgConnection]
) -> tuple[set[str], Optional[CheckResult]]:
    """Names of the databases of one instance, or the row that explains why they are unknown."""
    if conn is None:
        return set(), unknown(
            "Databases",
            f"no connection data for {label} (no postmaster.pid, no usable postgresql.conf) — "
            "an assumed default could reach another instance",
        )
    argv = ["runuser", "-u", "postgres", "--", ctx.rootfs.path(bin_dir + "/psql")]
    argv += conn.psql_args()
    argv += [
        "-X",
        "-tAc",
        ("SELECT 'D:' || current_setting('data_directory') UNION ALL SELECT 'N:' || datname FROM pg_database"),
    ]
    result = ctx.runner.run(argv, ctx.config.long_timeout)
    if not result.ok:
        return set(), unknown(
            "Databases",
            "psql query failed (%s) — database presence unknown" % (result.reason or f"exit status {result.rc}"),
        )
    lines = result.stdout.split("\n")
    served = [line[2:] for line in lines if line.startswith("D:")]
    if len(served) != 1 or not _same_dir(ctx, served[0], data_dir):
        return set(), unknown(
            "Databases",
            "the answering server reports data_directory {}, expected {} — "
            "database presence of the detected instance unknown".format(
                served[0] if len(served) == 1 else "none", data_dir
            ),
        )
    return {line[2:] for line in lines if line.startswith("N:")}, None


def _disabled_owner_row(ctx: Context, name: str, owner: str) -> Optional[CheckResult]:
    """N/A or UNKNOWN for a missing database whose installed owner unit is inactive and not enabled."""
    enabled, reason = ctx.systemd.is_enabled(owner)
    if enabled in ("disabled", "masked"):
        return na(name, f"absent; {owner} is installed but {enabled}")
    if enabled is None:
        return unknown(name, f"absent; whether {owner} is enabled is unknown ({reason})")
    return None


def _database_row(ctx: Context, name: str, owner: str, present: set[str]) -> CheckResult:
    if name in present:
        return ok(name, "present")
    if not owner:
        return unknown(name, "absent, and the component that needs it is not established")
    probe = ctx.systemd.unit(owner)
    if probe.status == "missing":
        return na(name, f"absent; {owner} is not installed")
    if probe.status == "unknown":
        return unknown(name, f"absent; whether {owner} needs it is unknown ({probe.reason})")
    optional = _disabled_owner_row(ctx, name, owner) if probe.state == "inactive" else None
    if optional is not None:
        return optional
    return fail(name, "MISSING")


def _expected_rows(ctx: Context, present: set[str]) -> Rows:
    rows: Rows = []
    hint_done = False
    for name, owner in REQUIRED_DBS:
        row = _database_row(ctx, name, owner, present)
        if row.status is Status.FAIL and not hint_done:
            for text in MISSING_DB_HINTS:
                row.hint(text.format(owner=owner))
            hint_done = True
        rows.append(row)
    return rows


def _running_rows(ctx: Context, running: list[PgInstance]) -> Rows:
    """Each running cluster is checked on its own; the expected databases only follow a proven mapping."""
    rows: Rows = []
    answered: list[set[str]] = []
    for inst in running:
        rows.append(Fact(f"Cluster {inst.name}", inst.describe()))
        if not inst.major:
            rows.append(unknown(f"Connection {inst.name}", "PostgreSQL major not determinable — no matching psql"))
            continue
        conn = PgConnection(inst.port, inst.socket_dir, inst.source)
        present, stop = _query_databases(ctx, inst.name, f"/usr/lib/postgresql/{inst.major}/bin", inst.data_dir, conn)
        if stop is not None:
            stop.label = f"Connection {inst.name}"
            rows.append(stop)
            continue
        answered.append(present)
        ctx.pg_databases[inst.name] = present
        rows.append(ok(f"Connection {inst.name}", f"psql via {conn.describe()}; data_directory matches"))
        rows.append(Fact(f"Databases {inst.name}", ", ".join(sorted(present)) or "none"))
    if len(running) == 1:
        if answered:
            rows += _expected_rows(ctx, answered[0])
        return rows
    names = ", ".join(name for name, _ in REQUIRED_DBS)
    rows.append(
        Fact(
            "Component databases",
            f"{len(running)} clusters run; which one serves a component is not proven, so {names} are not judged",
        )
    )
    return rows


def _lock_rows(env: Environment) -> Rows:
    return [unknown("PostgreSQL lock", f"{problem} — not used as evidence") for problem in env.pg_problems]


def build(ctx: Context) -> Section:
    env = ctx.environment()
    if env.pg_running:
        return Section(TITLE, _lock_rows(env) + _running_rows(ctx, env.pg_running))
    rows: Rows = _lock_rows(env) + _no_instance_rows(env)
    sel = env.pg
    if sel is None:
        return Section(TITLE, rows)
    conn = env.pg_conn.describe() if env.pg_conn else "connection data not derivable"
    rows.append(Fact("Instance", f"{sel.unit} · PG {sel.major} · {sel.data_dir} · {conn}"))
    stop = _unready_row(ctx, sel)
    present: set[str] = set()
    if stop is None:
        present, stop = _query_databases(ctx, sel.unit, sel.bin_dir, sel.data_dir, env.pg_conn)
    if stop is not None:
        rows.append(stop)
        return Section(TITLE, rows)
    rows.extend(_expected_rows(ctx, present))
    return Section(TITLE, rows)
